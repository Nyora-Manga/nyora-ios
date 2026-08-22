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

    init(
        preparing: @escaping @Sendable () async -> Void = {},
        export: @escaping @Sendable (_ archiveID: String, _ observedAt: String) async throws -> NyoraBackupExportResult,
        plan: @escaping @Sendable (_ bytes: Data, _ mode: NyoraRestoreMode, _ observedAt: String) async throws -> NyoraRestorePlan,
        apply: @escaping @Sendable (_ bytes: Data, _ mode: NyoraRestoreMode, _ observedAt: String) async throws -> NyoraRestorePlan
    ) {
        self.export = { archiveID, observedAt in
            await preparing()
            return try await export(archiveID, observedAt)
        }
        self.plan = { bytes, mode, observedAt in
            await preparing()
            return try await plan(bytes, mode, observedAt)
        }
        self.apply = { bytes, mode, observedAt in
            await preparing()
            return try await apply(bytes, mode, observedAt)
        }
    }

    static let live: NyoraBackupOperations = {
        let repository = NyoraCoreDataBackupRepository(
            container: CoreDataManager.shared.container,
            bookmarkSink: NyoraApplicationBookmarkSink.shared,
            portableStateSink: NyoraApplicationPortableStateSink.shared,
            syncBarrier: NyoraIOSSyncBarrier.shared
        )
        let readiness = NyoraPortablePreferenceRegistryReadiness.live
        let recovery = Task {
            await readiness.waitUntilReady()
            try? await repository.recoverExternalState()
        }
        return NyoraBackupOperations(
            preparing: {
                await readiness.waitUntilReady()
                _ = await recovery.result
            },
            export: { archiveID, observedAt in
                let result = try await repository.export(archiveID: archiveID, observedAt: observedAt)
                return .init(bytes: result.bytes, snapshot: result.snapshot)
            },
            plan: { bytes, mode, observedAt in
                return try await repository.plan(bytes: bytes, mode: mode, observedAt: observedAt)
            },
            apply: { bytes, mode, observedAt in
                return try await repository.apply(bytes: bytes, mode: mode, observedAt: observedAt)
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

    func cancel() {
        generation += 1
        state.phase = .empty
        state.plan = nil
        state.appliedPlan = nil
        state.errorDescription = nil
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

struct NyoraPortableSourcePreferenceRegistry: Sendable {
    // Current data-driven source manifests expose only these standard keys. A catalogue entry's
    // optional portablePreferenceKeys is the explicit, fail-closed extension point.
    static let standard = Self(globalKeys: ["language", "languages", "quality"])

    private static let sensitiveFragments = [
        "accesskey", "api", "auth", "bearer", "cookie", "credential", "csrf", "jwt", "login",
        "password", "privatekey", "session", "secret", "token",
    ]
    private let globalKeys: Set<String>
    private var sourceKeys: [String: Set<String>]

    private init(globalKeys: Set<String>, sourceKeys: [String: Set<String>] = [:]) {
        self.globalKeys = Set(globalKeys.filter { !Self.isSensitive($0) })
        self.sourceKeys = sourceKeys
    }

    func registering<S: Sequence>(_ keys: S, for sourceID: String) -> Self where S.Element == String {
        guard (try? NyoraBackupIdentity.requireRemoteSourceID(sourceID)) != nil else { return self }
        var copy = self
        copy.sourceKeys[sourceID, default: []].formUnion(Self.validatedKeys(keys))
        return copy
    }

    func replacing<S: Sequence>(_ keys: S, for sourceID: String) -> Self where S.Element == String {
        guard (try? NyoraBackupIdentity.requireRemoteSourceID(sourceID)) != nil else { return self }
        var copy = self
        let validated = Set(Self.validatedKeys(keys))
        if validated.isEmpty {
            copy.sourceKeys.removeValue(forKey: sourceID)
        } else {
            copy.sourceKeys[sourceID] = validated
        }
        return copy
    }

    static func validatedKeys<S: Sequence>(_ keys: S) -> [String] where S.Element == String {
        Array(Set(keys.filter { !isSensitive($0) })).sorted()
    }

    func isPortable(_ key: String, for sourceID: String) -> Bool {
        !Self.isSensitive(key) && (globalKeys.contains(key) || sourceKeys[sourceID]?.contains(key) == true)
    }

    func sourceID(from defaultsKey: String) -> String? {
        for sourceID in sourceKeys.keys.sorted(by: { $0.count > $1.count }) {
            let prefix = sourceID + "."
            guard defaultsKey.hasPrefix(prefix) else { continue }
            let key = String(defaultsKey.dropFirst(prefix.count))
            if isPortable(key, for: sourceID) { return sourceID }
        }
        for key in globalKeys.sorted(by: { $0.count > $1.count }) {
            let suffix = "." + key
            guard defaultsKey.hasSuffix(suffix) else { continue }
            let sourceID = String(defaultsKey.dropLast(suffix.count))
            if (try? NyoraBackupIdentity.requireRemoteSourceID(sourceID)) != nil { return sourceID }
        }
        return nil
    }

    private static func isSensitive(_ key: String) -> Bool {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty
            || normalized == "parsersource"
            || sensitiveFragments.contains(where: normalized.contains)
    }
}

final class NyoraPortableSourcePreferenceRegistryStore: @unchecked Sendable {
    static let live = NyoraPortableSourcePreferenceRegistryStore()

    private let lock = NSLock()
    private var registry: NyoraPortableSourcePreferenceRegistry
    private var catalogueResolutionCompleted = false

    init(registry: NyoraPortableSourcePreferenceRegistry = .standard) {
        self.registry = registry
    }

    func snapshot() -> NyoraPortableSourcePreferenceRegistry {
        lock.lock()
        defer { lock.unlock() }
        return registry
    }

    func replaceAuthoritativeSchemas(_ schemas: [String: [String]]) {
        let replacement = Self.registry(schemas: schemas)
        lock.lock()
        registry = replacement
        catalogueResolutionCompleted = true
        lock.unlock()
    }

    func completeInitialCatalogueResolutionIfNeeded(_ schemas: [String: [String]]?) {
        lock.lock()
        defer { lock.unlock() }
        guard !catalogueResolutionCompleted else { return }
        registry = Self.registry(schemas: schemas ?? [:])
        catalogueResolutionCompleted = true
    }

    func hasCompletedCatalogueResolution() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return catalogueResolutionCompleted
    }

    func replaceSchema(_ keys: [String], for sourceID: String) {
        lock.lock()
        registry = registry.replacing(keys, for: sourceID)
        lock.unlock()
    }

    private static func registry(schemas: [String: [String]]) -> NyoraPortableSourcePreferenceRegistry {
        var replacement = NyoraPortableSourcePreferenceRegistry.standard
        for sourceID in schemas.keys.sorted() {
            replacement = replacement.registering(schemas[sourceID] ?? [], for: sourceID)
        }
        return replacement
    }
}

actor NyoraPortablePreferenceRegistryReadiness {
    typealias CatalogueResolver = @Sendable () async -> NyoraCatalog.Resolution

    static let live = NyoraPortablePreferenceRegistryReadiness(
        registryStore: .live,
        resolveCatalogue: { await NyoraCatalog.resolveAll() }
    )

    private let registryStore: NyoraPortableSourcePreferenceRegistryStore
    private let resolveCatalogue: CatalogueResolver
    private var resolutionTask: Task<Void, Never>?

    init(
        registryStore: NyoraPortableSourcePreferenceRegistryStore,
        resolveCatalogue: @escaping CatalogueResolver
    ) {
        self.registryStore = registryStore
        self.resolveCatalogue = resolveCatalogue
    }

    func waitUntilReady() async {
        if registryStore.hasCompletedCatalogueResolution() { return }
        if let resolutionTask {
            await resolutionTask.value
            return
        }
        let registryStore = registryStore
        let resolveCatalogue = resolveCatalogue
        let task = Task {
            switch await resolveCatalogue() {
                case let .authoritative(entries):
                    let schemas = Dictionary(
                        entries.map { ($0.id, $0.portablePreferenceKeys) },
                        uniquingKeysWith: { _, latest in latest }
                    )
                    registryStore.completeInitialCatalogueResolutionIfNeeded(schemas)
                case .unavailable:
                    registryStore.completeInitialCatalogueResolutionIfNeeded(nil)
            }
        }
        resolutionTask = task
        await task.value
    }
}

final class NyoraApplicationPortableStateSink: NyoraBackupPortableStateSink, @unchecked Sendable {
    static let shared = NyoraApplicationPortableStateSink(
        defaults: .standard,
        preferenceRegistryStore: .live
    )

    private static let portablePreferences: [(portable: String, defaults: String)] = [
        ("browse.languages", "Browse.languages"),
        ("browse.content-ratings", "Browse.contentRatings"),
        ("sources.disable-nsfw", "Sources.disableNsfw"),
    ]
    private let defaults: UserDefaults
    private let staticPreferenceRegistry: NyoraPortableSourcePreferenceRegistry
    private let preferenceRegistryStore: NyoraPortableSourcePreferenceRegistryStore?

    init(
        defaults: UserDefaults,
        preferenceRegistry: NyoraPortableSourcePreferenceRegistry = .standard
    ) {
        self.defaults = defaults
        staticPreferenceRegistry = preferenceRegistry
        preferenceRegistryStore = nil
    }

    init(
        defaults: UserDefaults,
        preferenceRegistryStore: NyoraPortableSourcePreferenceRegistryStore
    ) {
        self.defaults = defaults
        staticPreferenceRegistry = .standard
        self.preferenceRegistryStore = preferenceRegistryStore
    }

    func snapshot(observedAt: String) -> NyoraPortableApplicationState {
        let preferenceRegistry = preferenceRegistryStore?.snapshot() ?? staticPreferenceRegistry
        let dictionary = defaults.dictionaryRepresentation()
        let installed = Set(dictionary.compactMap { key, value -> String? in
            guard key.hasSuffix(".parserSource"), let sourceID = value as? String,
                  sourceID.hasPrefix("data:") else { return nil }
            return NyoraSourceIdentity.canonicalDataId(sourceID)
        })
        let pinned = Set((defaults.stringArray(forKey: "Browse.pinnedList") ?? [])
            .filter { $0.hasPrefix("data:") }
            .map(NyoraSourceIdentity.canonicalDataId))
        let preferenceOnlySources = Set(dictionary.keys.compactMap(preferenceRegistry.sourceID))
        let sourceIDs = installed.union(pinned).union(preferenceOnlySources)
        let sources = sourceIDs.sorted().map { sourceID in
            let prefix = sourceID + "."
            var preferences: [String: NyoraJSONValue] = [:]
            for (key, value) in dictionary where key.hasPrefix(prefix) && key != "\(sourceID).parserSource" {
                let portableKey = String(key.dropFirst(prefix.count))
                guard preferenceRegistry.isPortable(portableKey, for: sourceID),
                      let portableValue = Self.jsonValue(value) else { continue }
                preferences[portableKey] = portableValue
            }
            return NyoraBackupSource(
                id: sourceID,
                catalogueRevision: "",
                installed: installed.contains(sourceID),
                pinned: pinned.contains(sourceID),
                preferences: preferences,
                updatedAt: observedAt
            )
        }
        let preferences = Self.portablePreferences.compactMap { mapping -> NyoraBackupPreference? in
            guard let value = dictionary[mapping.defaults], let portableValue = Self.jsonValue(value) else { return nil }
            return .init(key: mapping.portable, value: portableValue, updatedAt: observedAt)
        }
        return .init(sources: sources, preferences: preferences)
    }

    func publish(_ state: NyoraPortableApplicationState) {
        let preferenceRegistry = preferenceRegistryStore?.snapshot() ?? staticPreferenceRegistry
        let dictionary = defaults.dictionaryRepresentation()
        let managedSourceIDs = Set(state.sources.map { NyoraSourceIdentity.canonicalDataId($0.id) })
        let registeredSourceIDs = Set(dictionary.compactMap { key, value -> String? in
            if key.hasSuffix(".parserSource"), let value = value as? String, value.hasPrefix("data:") {
                return NyoraSourceIdentity.canonicalDataId(value)
            }
            return nil
        })
        let preferenceSourceIDs = Set(dictionary.keys.compactMap(preferenceRegistry.sourceID))
        let existingSourceIDs = registeredSourceIDs.union(managedSourceIDs).union(preferenceSourceIDs)
        let sourcePrefixes = existingSourceIDs.sorted { $0.count > $1.count }
        for key in dictionary.keys {
            guard let sourceID = sourcePrefixes
                .first(where: { key.hasPrefix($0 + ".") }) else { continue }
            let portableKey = String(key.dropFirst(sourceID.count + 1))
            if !managedSourceIDs.contains(sourceID) {
                if portableKey.lowercased() == "parsersource" || preferenceRegistry.isPortable(portableKey, for: sourceID) {
                    defaults.removeObject(forKey: key)
                }
                continue
            }
            guard key != "\(sourceID).parserSource" else { continue }
            if preferenceRegistry.isPortable(portableKey, for: sourceID) { defaults.removeObject(forKey: key) }
        }
        for source in state.sources where source.deletedAt == nil {
            let sourceID = NyoraSourceIdentity.canonicalDataId(source.id)
            if source.installed {
                defaults.set(sourceID, forKey: "\(sourceID).parserSource")
            } else {
                defaults.removeObject(forKey: "\(sourceID).parserSource")
            }
            for (key, value) in source.preferences {
                guard preferenceRegistry.isPortable(key, for: sourceID) else { continue }
                defaults.set(Self.propertyListValue(value), forKey: "\(sourceID).\(key)")
            }
        }
        let localPinned = (defaults.stringArray(forKey: "Browse.pinnedList") ?? []).filter { !$0.hasPrefix("data:") }
        let portablePinned = state.sources.filter { $0.deletedAt == nil && $0.pinned }.map(\.id).sorted()
        defaults.set(localPinned + portablePinned, forKey: "Browse.pinnedList")

        let byKey = Dictionary(uniqueKeysWithValues: state.preferences.filter { $0.deletedAt == nil }.map { ($0.key, $0.value) })
        for mapping in Self.portablePreferences {
            if let value = byKey[mapping.portable] {
                defaults.set(Self.propertyListValue(value), forKey: mapping.defaults)
            } else {
                defaults.removeObject(forKey: mapping.defaults)
            }
        }
    }

    private static func jsonValue(_ value: Any) -> NyoraJSONValue? {
        switch value {
            case let value as String: .string(value)
            case let value as Bool: .boolean(value)
            case let value as NSNumber: .number(value.doubleValue)
            case let value as [Any]: .array(value.compactMap(jsonValue))
            case let value as [String: Any]: .object(value.compactMapValues(jsonValue))
            default: nil
        }
    }

    private static func propertyListValue(_ value: NyoraJSONValue) -> Any? {
        switch value {
            case let .string(value): value
            case let .number(value): value
            case let .boolean(value): value
            case let .array(value): value.compactMap(propertyListValue)
            case let .object(value): value.compactMapValues(propertyListValue)
            case .null: nil
        }
    }
}

enum NyoraBookmarkIdentity {
    static func stableIdentifier(_ value: String, discriminator: Int = 0) -> String {
        var bytes = Array(SHA256.hash(data: Data("nyora-bookmark\0\(value)".utf8)).prefix(16))
        if discriminator != 0 {
            bytes = Array(SHA256.hash(data: Data("nyora-bookmark\0\(value)\0\(discriminator)".utf8)).prefix(16))
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )).uuidString.lowercased()
    }
}

final class NyoraApplicationBookmarkSink: NyoraBackupBookmarkSink, @unchecked Sendable {
    static let shared = NyoraApplicationBookmarkSink()

    private init() {}

    func snapshot(identityMap: [String: String]) -> NyoraBookmarkProjection {
        let local = onMain { NyoraBookmarkStore.shared.bookmarks }
        let localToPortable = Dictionary(uniqueKeysWithValues: identityMap.map { ($0.value, $0.key) })
        var bindings: [String: String] = [:]
        let portable = local.compactMap { bookmark -> NyoraBackupBookmark? in
            guard (try? NyoraBackupIdentity.requireRemoteSourceID(bookmark.sourceId)) != nil else { return nil }
            guard let mangaID = try? NyoraBackupIdentity.mangaID(
                sourceID: bookmark.sourceId,
                contentKey: bookmark.mangaId
            ), let chapterID = try? NyoraBackupIdentity.chapterID(
                mangaID: mangaID,
                chapterKey: bookmark.chapterId
            ) else { return nil }
            var portableID = localToPortable[bookmark.id]
            var discriminator = 0
            while portableID == nil {
                let candidate = NyoraBookmarkIdentity.stableIdentifier(bookmark.id, discriminator: discriminator)
                if identityMap[candidate] == nil || identityMap[candidate] == bookmark.id {
                    portableID = candidate
                } else {
                    discriminator += 1
                }
            }
            guard let portableID else { return nil }
            bindings[portableID] = bookmark.id
            return NyoraBackupBookmark(
                id: portableID,
                mangaID: mangaID,
                chapterID: chapterID,
                page: bookmark.page,
                note: bookmark.note,
                updatedAt: NyoraBackupDate.string(bookmark.createdAt)
            )
        }
        return .init(
            rows: portable,
            bindings: bindings,
            localIDs: Set(portable.compactMap { bindings[$0.id] })
        )
    }

    func publish(_ publication: NyoraBookmarkPublication) {
        UserDefaults.standard.removeObject(forKey: "Nyora.backup.bookmark-identities.v1")
        let graph = portableBookmarkGraph()
        let restored: [NyoraBookmark] = publication.rows.compactMap { row in
            guard row.deletedAt == nil,
                  let chapterID = row.chapterID,
                  let page = row.page,
                  let manga = graph.manga[row.mangaID],
                  let chapter = graph.chapter[chapterID],
                  chapter.mangaID == row.mangaID else { return nil }
            return NyoraBookmark(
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
            )
        }
        onMain {
            let store = NyoraBookmarkStore.shared
            store.removeIDs(publication.replacingLocalIDs)
            store.mergeIn(restored)
        }
    }

    static func portableIDsToReplace(in bookmarks: [NyoraBookmark]) -> Set<String> {
        Set(bookmarks.lazy.filter {
            (try? NyoraBackupIdentity.requireRemoteSourceID($0.sourceId)) != nil
        }.map(\.id))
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
            for object in CoreDataManager.shared.getManga(context: context) where
                (try? NyoraBackupIdentity.requireRemoteSourceID(object.sourceId)) != nil {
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
            for object in CoreDataManager.shared.getChapters(context: context) where
                (try? NyoraBackupIdentity.requireRemoteSourceID(object.sourceId)) != nil {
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

    private func onMain<T>(_ operation: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(operation) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(operation) }
    }
}

actor BackupManager {
    static let shared = BackupManager()
    static let directory = FileManager.default.documentDirectory.appendingPathComponent("Backups", isDirectory: true)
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
