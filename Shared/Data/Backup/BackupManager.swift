import BackgroundTasks
import CryptoKit
import Foundation

struct NyoraBackupExportResult: Sendable {
    let bytes: Data
    let snapshot: NyoraBackupSnapshot
}

struct NyoraBackupOperations: Sendable {
    let export: @Sendable (_ archiveID: String, _ observedAt: String) async throws -> NyoraBackupExportResult
    let plan: @Sendable (_ bytes: Data, _ mode: NyoraRestoreMode, _ observedAt: String) async throws -> NyoraRestorePlan
    let apply: @Sendable (_ bytes: Data, _ mode: NyoraRestoreMode, _ observedAt: String) async throws -> NyoraRestorePlan

    static let live: NyoraBackupOperations = {
        let repository = NyoraCoreDataBackupRepository(
            container: CoreDataManager.shared.container,
            bookmarkSink: NyoraApplicationBookmarkSink.shared,
            syncBarrier: NyoraIOSSyncBarrier.shared
        )
        return NyoraBackupOperations(
            export: { archiveID, observedAt in
                let result = try await repository.export(archiveID: archiveID, observedAt: observedAt)
                return .init(bytes: result.bytes, snapshot: result.snapshot)
            },
            plan: { bytes, mode, observedAt in
                try await repository.plan(bytes: bytes, mode: mode, observedAt: observedAt)
            },
            apply: { bytes, mode, observedAt in
                try await repository.apply(bytes: bytes, mode: mode, observedAt: observedAt)
            }
        )
    }()
}

struct NyoraBackupFile: Identifiable, Equatable, Sendable {
    let url: URL
    let bytes: Data
    let snapshot: NyoraBackupSnapshot
    let automatic: Bool

    var id: URL { url }
    var date: Date { NyoraBackupDate.parse(snapshot.createdAt) ?? .distantPast }
    var displayName: String? {
        let value = url.deletingPathExtension().lastPathComponent
        guard !value.hasPrefix("nyora_") else { return nil }
        return value
    }
}

actor NyoraBackupRestoreSession {
    enum Phase: Equatable, Sendable {
        case empty
        case planning
        case ready
        case applying
        case applied
        case failed
    }

    enum FlowError: Swift.Error, Equatable {
        case previewRequired
        case replaceConfirmationRequired
        case staleOperation
        case operationInProgress
    }

    struct State: Equatable, Sendable {
        var phase: Phase = .empty
        var bufferedBytes: Data?
        var mode: NyoraRestoreMode = .merge
        var plan: NyoraRestorePlan?
        var appliedPlan: NyoraRestorePlan?
        var errorDescription: String?

        var requiresReplaceConfirmation: Bool { mode == .replace && plan != nil }
    }

    private let operations: NyoraBackupOperations
    private let observedAt: @Sendable () -> String
    private var generation = 0
    private(set) var state = State()

    init(
        operations: NyoraBackupOperations = .live,
        observedAt: @escaping @Sendable () -> String = { NyoraBackupDate.string(.now) }
    ) {
        self.operations = operations
        self.observedAt = observedAt
    }

    @discardableResult
    func preview(bytes: Data) async throws -> NyoraRestorePlan {
        guard state.phase != .applying else { throw FlowError.operationInProgress }
        generation += 1
        let token = generation
        state = State(phase: .planning, bufferedBytes: bytes, mode: .merge)
        return try await runPlan(bytes: bytes, mode: .merge, token: token)
    }

    @discardableResult
    func select(mode: NyoraRestoreMode) async throws -> NyoraRestorePlan {
        guard state.phase != .applying else { throw FlowError.operationInProgress }
        guard let bytes = state.bufferedBytes else { throw FlowError.previewRequired }
        generation += 1
        let token = generation
        state.phase = .planning
        state.mode = mode
        state.plan = nil
        state.appliedPlan = nil
        state.errorDescription = nil
        return try await runPlan(bytes: bytes, mode: mode, token: token)
    }

    @discardableResult
    func apply(confirmReplace: Bool) async throws -> NyoraRestorePlan {
        guard state.phase != .applying else { throw FlowError.operationInProgress }
        guard let bytes = state.bufferedBytes, let preview = state.plan else {
            throw FlowError.previewRequired
        }
        guard preview.mode == state.mode else { throw FlowError.previewRequired }
        if state.mode == .replace, !confirmReplace { throw FlowError.replaceConfirmationRequired }
        let token = generation
        state.phase = .applying
        state.errorDescription = nil
        do {
            let result = try await operations.apply(bytes, state.mode, observedAt())
            guard token == generation else { throw FlowError.staleOperation }
            state.phase = .applied
            state.appliedPlan = result
            return result
        } catch {
            if token == generation {
                state.phase = .failed
                state.errorDescription = error.localizedDescription
            }
            throw error
        }
    }

    private func runPlan(bytes: Data, mode: NyoraRestoreMode, token: Int) async throws -> NyoraRestorePlan {
        do {
            let result = try await operations.plan(bytes, mode, observedAt())
            guard token == generation else { throw FlowError.staleOperation }
            state.phase = .ready
            state.plan = result
            return result
        } catch {
            if token == generation {
                state.phase = .failed
                state.errorDescription = error.localizedDescription
            }
            throw error
        }
    }
}

struct NyoraBookmarkPortableIdentityMap: Codable, Equatable, Sendable {
    private var localToPortable: [String: String] = [:]

    mutating func bind(portableID: String, localID: String) {
        localToPortable[localID] = portableID
    }

    mutating func identifier(for localID: String) -> String {
        if let existing = localToPortable[localID] { return existing }
        let generated = Self.stableIdentifier(localID)
        localToPortable[localID] = generated
        return generated
    }

    func portableID(for localID: String) -> String? {
        localToPortable[localID]
    }

    mutating func retain(localIDs: Set<String>) {
        localToPortable = localToPortable.filter { localIDs.contains($0.key) }
    }

    private static func stableIdentifier(_ value: String) -> String {
        var bytes = Array(SHA256.hash(data: Data("nyora-bookmark\0\(value)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )).uuidString.lowercased()
    }
}

private final class NyoraApplicationBookmarkSink: NyoraBackupBookmarkSink, @unchecked Sendable {
    static let shared = NyoraApplicationBookmarkSink()

    private static let identityKey = "Nyora.backup.bookmark-identities.v1"
    private let lock = NSLock()
    private var identities: NyoraBookmarkPortableIdentityMap

    private init() {
        identities = UserDefaults.standard.data(forKey: Self.identityKey)
            .flatMap { try? JSONDecoder().decode(NyoraBookmarkPortableIdentityMap.self, from: $0) }
            ?? .init()
    }

    func snapshot() -> [NyoraBackupBookmark] {
        let local = onMain { NyoraBookmarkStore.shared.bookmarks }
        lock.lock()
        defer { lock.unlock() }
        let portable = local.compactMap { bookmark -> NyoraBackupBookmark? in
            guard bookmark.sourceId.hasPrefix("data:") else { return nil }
            guard let mangaID = try? NyoraBackupIdentity.mangaID(
                sourceID: bookmark.sourceId,
                contentKey: bookmark.mangaId
            ), let chapterID = try? NyoraBackupIdentity.chapterID(
                mangaID: mangaID,
                chapterKey: bookmark.chapterId
            ) else { return nil }
            return NyoraBackupBookmark(
                id: identities.identifier(for: bookmark.id),
                mangaID: mangaID,
                chapterID: chapterID,
                page: bookmark.page,
                note: bookmark.note,
                updatedAt: NyoraBackupDate.string(bookmark.createdAt)
            )
        }
        identities.retain(localIDs: Set(local.map(\.id)))
        persistIdentities()
        return portable
    }

    func publish(_ rows: [NyoraBackupBookmark]) {
        let graph = portableBookmarkGraph()
        let restored: [(portableID: String, bookmark: NyoraBookmark)] = rows.compactMap { row in
            guard row.deletedAt == nil,
                  let chapterID = row.chapterID,
                  let page = row.page,
                  let manga = graph.manga[row.mangaID],
                  let chapter = graph.chapter[chapterID],
                  chapter.mangaID == row.mangaID else { return nil }
            return (row.id, NyoraBookmark(
                sourceId: manga.sourceID,
                mangaId: manga.contentKey,
                mangaTitle: manga.title,
                mangaCover: manga.cover,
                chapterId: chapter.chapterKey,
                chapterTitle: chapter.title,
                page: page,
                note: row.note,
                imageUrl: nil,
                createdAt: NyoraBackupDate.parse(row.updatedAt) ?? .now
            ))
        }
        lock.lock()
        for value in restored {
            identities.bind(portableID: value.portableID, localID: value.bookmark.id)
        }
        identities.retain(localIDs: Set(restored.map(\.bookmark.id)))
        persistIdentities()
        lock.unlock()
        onMain {
            let store = NyoraBookmarkStore.shared
            store.removeIDs(Set(store.bookmarks.map(\.id)))
            store.mergeIn(restored.map(\.bookmark))
        }
    }

    private struct MangaValue {
        let sourceID: String
        let contentKey: String
        let title: String
        let cover: String?
    }

    private struct ChapterValue {
        let mangaID: String
        let chapterKey: String
        let title: String?
    }

    private func portableBookmarkGraph() -> (manga: [String: MangaValue], chapter: [String: ChapterValue]) {
        let context = CoreDataManager.shared.container.newBackgroundContext()
        return context.performAndWait {
            var manga: [String: MangaValue] = [:]
            for object in CoreDataManager.shared.getManga(context: context) where object.sourceId.hasPrefix("data:") {
                guard let id = try? NyoraBackupIdentity.mangaID(sourceID: object.sourceId, contentKey: object.id) else {
                    continue
                }
                manga[id] = MangaValue(
                    sourceID: object.sourceId,
                    contentKey: object.id,
                    title: object.title,
                    cover: object.cover
                )
            }
            var chapter: [String: ChapterValue] = [:]
            for object in CoreDataManager.shared.getChapters(context: context) where object.sourceId.hasPrefix("data:") {
                guard let mangaID = try? NyoraBackupIdentity.mangaID(
                    sourceID: object.sourceId,
                    contentKey: object.mangaId
                ), let chapterID = try? NyoraBackupIdentity.chapterID(
                    mangaID: mangaID,
                    chapterKey: object.id
                ) else { continue }
                chapter[chapterID] = ChapterValue(
                    mangaID: mangaID,
                    chapterKey: object.id,
                    title: object.title
                )
            }
            return (manga, chapter)
        }
    }

    private func persistIdentities() {
        UserDefaults.standard.set(try? JSONEncoder().encode(identities), forKey: Self.identityKey)
    }

    private func onMain<T>(_ operation: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(operation) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(operation) }
    }
}

actor BackupManager {
    static let shared = BackupManager()
    static let directory = FileManager.default.documentDirectory.appendingPathComponent("Backups", isDirectory: true)
    // SourceManager uses these only to distinguish source-owned defaults from app defaults.
    // Backup creation does not read or serialize either list.
    static let excludedSettingsPrefixes = ["Flag", "Data"]
    static let allowedSettingsPrefixes = [
        "General", "Library", "Browse", "History", "Reader", "Tracker", "Tracking",
        "AutomaticBackups", "Downloads", "Manga", "Logs", "Search", "Token"
    ]
    static var backupUrls: [URL] {
        directory.contentsByDateModified.filter { $0.pathExtension.lowercased() == "nyorabk" }
    }

    enum FileError: LocalizedError, Equatable {
        case unsupportedExtension
        case invalidArchive

        var errorDescription: String? {
            switch self {
                case .unsupportedExtension: "Only Nyora .nyorabk archives are supported."
                case .invalidArchive: "The selected Nyora backup is invalid or corrupt."
            }
        }
    }

    private static let backupTaskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".backup"
    private static let maxAutoBackups = 4

    private let storageDirectory: URL
    private let operations: NyoraBackupOperations
    private let now: @Sendable () -> Date
    private let archiveID: @Sendable () -> String

    init(
        directory: URL = BackupManager.directory,
        operations: NyoraBackupOperations = .live,
        now: @escaping @Sendable () -> Date = { .now },
        archiveID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        storageDirectory = directory
        self.operations = operations
        self.now = now
        self.archiveID = archiveID
    }

    func loadBackup(at url: URL) throws -> NyoraBackupFile {
        guard url.pathExtension.lowercased() == "nyorabk" else { throw FileError.unsupportedExtension }
        let bytes = try Data(contentsOf: url)
        let snapshot: NyoraBackupSnapshot
        do { snapshot = try NyoraBackupCodec.decode(bytes) } catch { throw FileError.invalidArchive }
        return .init(
            url: url,
            bytes: bytes,
            snapshot: snapshot,
            automatic: url.lastPathComponent.hasPrefix("nyora_auto_")
        )
    }

    func bufferImport(from url: URL) throws -> NyoraBackupFile {
        guard url.pathExtension.lowercased() == "nyorabk" else { throw FileError.unsupportedExtension }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        let bytes = try Data(contentsOf: url)
        let snapshot: NyoraBackupSnapshot
        do { snapshot = try NyoraBackupCodec.decode(bytes) } catch { throw FileError.invalidArchive }
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        var target = storageDirectory.appendingPathComponent(url.lastPathComponent)
        while FileManager.default.fileExists(atPath: target.path) { target = uniqueURL(for: target) }
        try bytes.write(to: target, options: .atomic)
        NotificationCenter.default.post(name: .updateBackupList, object: nil)
        return .init(url: target, bytes: bytes, snapshot: snapshot, automatic: false)
    }

    @discardableResult
    func importBackup(from url: URL) -> Bool {
        do {
            _ = try bufferImport(from: url)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func createBackup(automatic: Bool = false) async throws -> NyoraBackupFile {
        let date = now()
        let result = try await operations.export(archiveID(), NyoraBackupDate.string(date))
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let prefix = automatic ? "nyora_auto_" : "nyora_"
        let url = storageDirectory
            .appendingPathComponent(prefix + formatter.string(from: date))
            .appendingPathExtension("nyorabk")
        try result.bytes.write(to: url, options: .atomic)
        NotificationCenter.default.post(name: .updateBackupList, object: nil)
        return .init(url: url, bytes: result.bytes, snapshot: result.snapshot, automatic: automatic)
    }

    func renameFile(at url: URL, name: String) throws -> URL {
        guard url.pathExtension.lowercased() == "nyorabk" else { throw FileError.unsupportedExtension }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return url }
        let destination = url.deletingLastPathComponent()
            .appendingPathComponent(cleaned)
            .appendingPathExtension("nyorabk")
        try FileManager.default.moveItem(at: url, to: destination)
        NotificationCenter.default.post(name: .updateBackupList, object: nil)
        return destination
    }

    func removeBackup(url: URL) {
        try? FileManager.default.removeItem(at: url)
        NotificationCenter.default.post(name: .updateBackupList, object: nil)
    }

    nonisolated func register() {
#if !os(macOS) && !targetEnvironment(simulator)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.backupTaskIdentifier, using: nil) { [weak self] task in
            guard let self, let task = task as? BGProcessingTask else { return }
            Task {
                let success = await self.createAutoBackup()
                task.setTaskCompleted(success: success)
            }
        }
#endif
    }

    func scheduleAutoBackup() {
        guard UserDefaults.standard.bool(forKey: "AutomaticBackups.enabled") else {
#if !os(macOS) && !targetEnvironment(simulator)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backupTaskIdentifier)
#endif
            return
        }
        let last = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "AutomaticBackups.lastBackup"))
        let interval: Double = switch UserDefaults.standard.string(forKey: "AutomaticBackups.interval") {
            case "6hours": 21_600
            case "12hours": 43_200
            case "daily": 86_400
            case "2days": 172_800
            case "weekly": 604_800
            default: 86_400
        }
        let next = last + interval
        if next <= now() {
            Task { _ = await createAutoBackup() }
        } else {
#if !os(macOS) && !targetEnvironment(simulator)
            let request = BGProcessingTaskRequest(identifier: Self.backupTaskIdentifier)
            request.earliestBeginDate = next
            request.requiresExternalPower = false
            request.requiresNetworkConnectivity = false
            do { try BGTaskScheduler.shared.submit(request) } catch {
                LogManager.logger.error("Could not schedule automatic backup: \(error.localizedDescription)")
            }
#endif
        }
    }

    @discardableResult
    private func createAutoBackup() async -> Bool {
        guard UserDefaults.standard.bool(forKey: "AutomaticBackups.enabled") else { return false }
        do {
            _ = try await createBackup(automatic: true)
            UserDefaults.standard.set(now().timeIntervalSince1970, forKey: "AutomaticBackups.lastBackup")
            cleanUpAutoBackups()
            scheduleAutoBackup()
            return true
        } catch {
            LogManager.logger.error("Could not create automatic backup: \(error.localizedDescription)")
            return false
        }
    }

    private func cleanUpAutoBackups() {
        var urls = Self.backupUrls.filter { $0.lastPathComponent.hasPrefix("nyora_auto_") }
        while urls.count > Self.maxAutoBackups {
            guard let oldest = urls.min(by: { modificationDate($0) < modificationDate($1) }) else { break }
            removeBackup(url: oldest)
            urls.removeAll { $0 == oldest }
        }
    }

    private func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func uniqueURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "_\(UUID().uuidString.lowercased())")
            .appendingPathExtension("nyorabk")
    }
}
