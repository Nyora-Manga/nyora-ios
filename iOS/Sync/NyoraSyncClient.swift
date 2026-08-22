//
//  NyoraSyncClient.swift
//  Aidoku (iOS) — Nyora fork
//
//  Account + library sync against the self-hosted Nyora sync server
//  (https://sync.nyora.xyz): OAuth2 password flow + JWT, then a generic
//  last-write-wins upsert/select over the per-user library tables. Pushes the
//  local library to nyora_manga + nyora_favourite and pulls them back.
//

import AidokuRunner
import CoreData
import Foundation

#if canImport(UIKit)
import UIKit
#endif

enum NyoraSyncIdentity {
    enum Error: Swift.Error { case invalidSourceID }

    static func sourceID(_ value: String) throws -> String {
        let canonical = value.lowercased()
        guard (try? NyoraBackupIdentity.requireRemoteSourceID(canonical)) != nil else {
            throw Error.invalidSourceID
        }
        return canonical
    }

    static func mangaID(sourceID: String, contentKey: String) throws -> String {
        _ = try self.sourceID(sourceID)
        return try NyoraBackupIdentity.mangaID(sourceID: sourceID, contentKey: contentKey)
    }
}

enum NyoraSyncPortableIdentity {
    enum Error: Swift.Error { case invalidUUID }

    static func categoryID(_ value: String) throws -> String { try canonicalUUID(value) }
    static func bookmarkID(_ value: String) throws -> String { try canonicalUUID(value) }

    static func historyID(mangaID: String, chapterID: String) throws -> String {
        try NyoraBackupIdentity.historyID(mangaID: mangaID, chapterID: chapterID)
    }

    private static func canonicalUUID(_ value: String) throws -> String {
        guard let uuid = UUID(uuidString: value) else { throw Error.invalidUUID }
        return uuid.uuidString.lowercased()
    }
}

private enum NyoraTransitionalChapterWire {
    struct Metadata: Codable, Equatable, Sendable {
        let contentKey: String
        let title: String
    }

    private static let prefix = "nyora-chapter-v1:"

    static func decode(_ value: String) -> Metadata? {
        guard value.hasPrefix(prefix),
              let data = Data(base64Encoded: String(value.dropFirst(prefix.count))) else { return nil }
        return try? JSONDecoder().decode(Metadata.self, from: data)
    }
}

enum NyoraSyncMangaMetadata {
    private static let namespace = "nyora"
    private static let chapterKeys = "chapterKeys"

    static func mergingChapterKeys(
        _ additions: [String: String],
        into metadata: [String: Any] = [:]
    ) -> [String: Any] {
        var result = metadata
        var nyora = result[namespace] as? [String: Any] ?? [:]
        var keys = nyora[chapterKeys] as? [String: String] ?? [:]
        for (chapterID, contentKey) in additions where !chapterID.isEmpty && !contentKey.isEmpty {
            keys[chapterID] = contentKey
        }
        nyora[chapterKeys] = keys
        result[namespace] = nyora
        return result
    }

    static func chapterKey(chapterID: String, metadata: Any?) -> String? {
        guard let object = object(from: metadata),
              let nyora = object[namespace] as? [String: Any] else { return nil }
        let contentKey = (nyora[chapterKeys] as? [String: String])?[chapterID]
            ?? (nyora[chapterKeys] as? [String: Any])?[chapterID] as? String
        guard let contentKey,
              !contentKey.isEmpty else { return nil }
        return contentKey
    }

    static func chapterKeys(metadata: Any?) -> [String: String] {
        guard let object = object(from: metadata),
              let nyora = object[namespace] as? [String: Any] else { return [:] }
        if let keys = nyora[chapterKeys] as? [String: String] { return keys }
        return (nyora[chapterKeys] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    }

    static func object(from metadata: Any?) -> [String: Any]? {
        if let object = metadata as? [String: Any] { return object }
        guard let string = metadata as? String,
              let data = string.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

}

enum NyoraSyncRowReconciler {
    static func newestRows(
        _ rows: [[String: Any]],
        logicalKey: ([String: Any]) -> String?
    ) -> [[String: Any]] {
        var newest: [String: [String: Any]] = [:]
        for row in rows {
            guard let key = logicalKey(row), !key.isEmpty else { continue }
            guard let current = newest[key] else {
                newest[key] = row
                continue
            }
            if isNewer(row, than: current) { newest[key] = row }
        }
        return newest.keys.sorted().compactMap { newest[$0] }
    }

    static func newestHistoryRows(
        _ rows: [[String: Any]],
        resolveChapterKey: (_ mangaID: String, _ wireChapterID: String) -> String?
    ) -> [[String: Any]] {
        newestRows(rows) { row in
            guard let mangaID = row["manga_id"] as? String,
                  let chapterID = row["chapter_id"] as? String else { return nil }
            return "\(mangaID)\0\(resolveChapterKey(mangaID, chapterID) ?? chapterID)"
        }
    }

    static func newestCategoryRows(_ rows: [[String: Any]]) -> [[String: Any]] {
        let canonical = rows.filter { row in
            (row["id"] as? String).flatMap(UUID.init(uuidString:)) != nil
        }
        var legacyByTitle: [String: [[String: Any]]] = [:]
        for row in rows where (row["id"] as? String).flatMap(UUID.init(uuidString:)) == nil {
            guard let title = normalizedTitle(row) else { continue }
            legacyByTitle[title, default: []].append(row)
        }

        var result = canonical
        for (title, legacyRows) in legacyByTitle {
            let matchingIndexes = result.indices.filter { normalizedTitle(result[$0]) == title }
            guard let bridgeIndex = matchingIndexes.min(by: {
                ((result[$0]["id"] as? String) ?? "") < ((result[$1]["id"] as? String) ?? "")
            }) else {
                if let legacy = newestRows(legacyRows, logicalKey: { _ in title }).first { result.append(legacy) }
                continue
            }
            if let winner = newestRows([result[bridgeIndex]] + legacyRows, logicalKey: { _ in title }).first {
                if (winner["id"] as? String).flatMap(UUID.init(uuidString:)) != nil {
                    result[bridgeIndex] = winner
                } else {
                    var bridged = winner
                    bridged["id"] = result[bridgeIndex]["id"]
                    bridged["title"] = result[bridgeIndex]["title"]
                    result[bridgeIndex] = bridged
                }
            }
        }
        return result.sorted { (($0["id"] as? String) ?? "") < (($1["id"] as? String) ?? "") }
    }

    private static func normalizedTitle(_ row: [String: Any]) -> String? {
        guard let title = row["title"] as? String else { return nil }
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    private static func isNewer(_ candidate: [String: Any], than current: [String: Any]) -> Bool {
        let candidateTime = effectiveTimestamp(candidate)
        let currentTime = effectiveTimestamp(current)
        if candidateTime != currentTime { return candidateTime > currentTime }
        let candidateCanonical = ((candidate["id"] as? String).flatMap(UUID.init(uuidString:)) != nil)
        let currentCanonical = ((current["id"] as? String).flatMap(UUID.init(uuidString:)) != nil)
        if candidateCanonical != currentCanonical { return candidateCanonical }
        return String(describing: candidate) > String(describing: current)
    }

    private static func effectiveTimestamp(_ row: [String: Any]) -> Date {
        [row["updated_at"] as? String, row["deleted_at"] as? String]
            .compactMap { $0 }
            .compactMap(parseTimestamp)
            .max() ?? .distantPast
    }

    private static func parseTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}

enum NyoraSyncGraphMaterializer {
    struct Reference: Sendable {
        let sourceID: String
        let mangaKey: String
        let mangaTitle: String
        let mangaCover: String?
        let chapterKey: String
        let chapterTitle: String?
    }

    @discardableResult
    static func ensureMangaAndChapter(
        _ reference: Reference,
        context: NSManagedObjectContext
    ) -> ChapterObject? {
        ensureMangaAndChapter(
            sourceID: reference.sourceID,
            mangaKey: reference.mangaKey,
            mangaTitle: reference.mangaTitle,
            mangaCover: reference.mangaCover,
            chapterKey: reference.chapterKey,
            chapterTitle: reference.chapterTitle,
            context: context
        )
    }

    @discardableResult
    static func ensureMangaAndChapter(
        sourceID: String,
        mangaKey: String,
        mangaTitle: String,
        mangaCover: String?,
        chapterKey: String,
        chapterTitle: String?,
        context: NSManagedObjectContext
    ) -> ChapterObject? {
        let manga = CoreDataManager.shared.getOrCreateManga(
            .init(
                sourceKey: sourceID,
                key: mangaKey,
                title: mangaTitle,
                cover: mangaCover
            ),
            context: context
        )
        if let existing = CoreDataManager.shared.getChapter(
            sourceId: sourceID,
            mangaId: mangaKey,
            chapterId: chapterKey,
            context: context
        ) {
            return existing
        }
        return CoreDataManager.shared.createChapter(
            .init(key: chapterKey, title: chapterTitle),
            sourceId: sourceID,
            mangaId: mangaKey,
            sourceOrder: 0,
            mangaObject: manga,
            context: context
        )
    }
}

/// Fair process-wide read/write gate shared by cloud sync and backup restore.
/// Sync cycles are readers; a restore is the single writer. A waiting restore
/// prevents new sync readers from starving it.
final class NyoraIOSSyncBarrier: NyoraBackupSyncBarrier, @unchecked Sendable {
    static let shared = NyoraIOSSyncBarrier {
        Task { @MainActor in
            await SourceManager.shared.reloadSources()
            _ = try? await NyoraSyncClient.shared.syncNow()
        }
    }

    private let lock = NSLock()
    private let schedule: () -> Void
    private var readers = 0
    private var writerActive = false
    private var waitingWriters: [CheckedContinuation<Void, Never>] = []
    private var waitingReaders: [CheckedContinuation<Void, Never>] = []

    init(schedule: @escaping () -> Void) {
        self.schedule = schedule
    }

    func acquireSync() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if writerActive || !waitingWriters.isEmpty {
                waitingReaders.append(continuation)
                lock.unlock()
            } else {
                readers += 1
                lock.unlock()
                continuation.resume()
            }
        }
    }

    func endSync() {
        var writer: CheckedContinuation<Void, Never>?
        lock.lock()
        readers -= 1
        if readers == 0, !waitingWriters.isEmpty {
            writerActive = true
            writer = waitingWriters.removeFirst()
        }
        lock.unlock()
        writer?.resume()
    }

    func acquireRestore() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if writerActive || readers > 0 {
                waitingWriters.append(continuation)
                lock.unlock()
            } else {
                writerActive = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    func observeMutation(in context: NSManagedObjectContext) {
        context.processPendingChanges()
    }

    func exitAndScheduleReconciliation(committed: Bool) {
        var writer: CheckedContinuation<Void, Never>?
        var readersToResume: [CheckedContinuation<Void, Never>] = []
        lock.lock()
        writerActive = false
        if !waitingWriters.isEmpty {
            writerActive = true
            writer = waitingWriters.removeFirst()
        } else if !waitingReaders.isEmpty {
            readersToResume = waitingReaders
            waitingReaders.removeAll(keepingCapacity: true)
            readers += readersToResume.count
        }
        lock.unlock()
        if committed { schedule() }
        writer?.resume()
        readersToResume.forEach { $0.resume() }
    }
}

@MainActor
final class NyoraSyncClient: ObservableObject {
    static let shared = NyoraSyncClient()

    private let base = URL(string: "https://sync.nyora.xyz")!

    private var autoSyncStarted = false
    private var debounceTask: Task<Void, Never>?

    /// Serializes `syncNow()` the way android's `SupabaseSync.syncMutex` does: onboarding's
    /// fire-and-forget kickoff, the debounced auto-sync, and a manual "Sync now" tap can all
    /// land within the same few seconds. Without this, concurrent runs could both hit a 401
    /// and race to refresh the token — the loser's `store(tokens:)` can stomp the winner's
    /// freshly-rotated refresh token and sign the user back out. Overlapping callers instead
    /// join the in-flight sync's result rather than starting a second one.
    private var inFlightSync: Task<(pushed: Int, pulled: Int), Error>?

    private enum Keys {
        static let access = "nyora.sync.access"
        static let refresh = "nyora.sync.refresh"
        static let email = "nyora.sync.email"
        static let lastPull = "nyora.sync.lastPull"
    }

    @Published private(set) var email: String?

    private init() {
        email = UserDefaults.standard.string(forKey: Keys.email)
    }

    var isSignedIn: Bool { UserDefaults.standard.string(forKey: Keys.access) != nil }

    private var access: String? { UserDefaults.standard.string(forKey: Keys.access) }
    private var refresh: String? { UserDefaults.standard.string(forKey: Keys.refresh) }

    // MARK: - Token model

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String
        let user_id: String?
    }

    enum SyncError: LocalizedError {
        case http(Int, String)
        case notSignedIn
        case badResponse

        var errorDescription: String? {
            switch self {
                case let .http(code, msg): "Server error \(code): \(msg)"
                case .notSignedIn: "Not signed in."
                case .badResponse: "Unexpected server response."
            }
        }
    }

    // MARK: - Auth

    func register(email: String, password: String) async throws {
        let url = base.appendingPathComponent("auth/register")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["email": email, "password": password])
        let tokens = try await send(req, decode: TokenResponse.self)
        store(tokens: tokens, email: email)
    }

    func signIn(email: String, password: String) async throws {
        let tokens = try await passwordGrant(email: email, password: password)
        store(tokens: tokens, email: email)
    }

    func signOut() {
        for key in [Keys.access, Keys.refresh, Keys.email, Keys.lastPull] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        email = nil
    }

    private func passwordGrant(email: String, password: String) async throws -> TokenResponse {
        try await tokenForm([
            "grant_type": "password",
            "username": email,
            "password": password
        ])
    }

    private func refreshGrant() async throws -> TokenResponse {
        guard let refresh else { throw SyncError.notSignedIn }
        return try await tokenForm([
            "grant_type": "refresh_token",
            "refresh_token": refresh
        ])
    }

    private func tokenForm(_ fields: [String: String]) async throws -> TokenResponse {
        let url = base.appendingPathComponent("auth/token")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = fields
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")" }
            .joined(separator: "&")
            .data(using: .utf8)
        return try await send(req, decode: TokenResponse.self)
    }

    private func store(tokens: TokenResponse, email: String) {
        UserDefaults.standard.set(tokens.access_token, forKey: Keys.access)
        UserDefaults.standard.set(tokens.refresh_token, forKey: Keys.refresh)
        UserDefaults.standard.set(email, forKey: Keys.email)
        self.email = email
    }

    // MARK: - Generic sync wire

    /// POST /functions/v1/nyora-sync with the bearer token; refreshes once on 401.
    private func syncRequest(_ payload: [String: Any], retry: Bool = true) async throws -> [String: Any] {
        guard let access else { throw SyncError.notSignedIn }
        let url = base.appendingPathComponent("functions/v1/nyora-sync")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        if code == 401, retry {
            let tokens = try await refreshGrant()
            store(tokens: tokens, email: email ?? "")
            return try await syncRequest(payload, retry: false)
        }
        guard (200..<300).contains(code) else {
            throw SyncError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    @discardableResult
    func upsert(table: String, rows: [[String: Any]]) async throws -> Int {
        guard !rows.isEmpty else { return 0 }
        let res = try await syncRequest(["action": "upsert", "table": table, "rows": rows])
        return res["count"] as? Int ?? 0
    }

    func select(table: String, since: String?) async throws -> [[String: Any]] {
        var payload: [String: Any] = ["action": "select", "table": table]
        if let since { payload["since"] = since }
        let res = try await syncRequest(payload)
        return res["data"] as? [[String: Any]] ?? []
    }

    // MARK: - Library push / pull

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// Current openable source identity written to source_ref/source_id fields.
    private nonisolated static func sourceRefName(for sourceId: String) -> String {
        (try? NyoraSyncIdentity.sourceID(sourceId)) ?? ""
    }

    /// Canonical cross-platform SHA-256 manga identity.
    private nonisolated static func mangaId(sourceId: String, mangaKey: String) -> String {
        (try? NyoraSyncIdentity.mangaID(sourceID: sourceId, contentKey: mangaKey)) ?? ""
    }

    private nonisolated static func chapterId(
        sourceId: String,
        mangaKey: String,
        chapterKey: String
    ) -> String {
        guard let mangaID = try? NyoraSyncIdentity.mangaID(sourceID: sourceId, contentKey: mangaKey) else {
            return ""
        }
        return (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: chapterKey)) ?? ""
    }

    private nonisolated static func nativeChapterKey(
        wireID: String,
        wireTitle: String?,
        mangaMetadata: Any?,
        mangaID: String,
        chapters: [ChapterObject]
    ) -> String? {
        guard NyoraBackupIdentity.isCanonicalEntityID(wireID) else { return wireID }
        if let contentKey = NyoraSyncMangaMetadata.chapterKey(chapterID: wireID, metadata: mangaMetadata),
           (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: contentKey)) == wireID {
            return contentKey
        }
        if let wireTitle,
           let metadata = NyoraTransitionalChapterWire.decode(wireTitle),
           (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: metadata.contentKey)) == wireID {
            return metadata.contentKey
        }
        return chapters.first { chapter in
            (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: chapter.id)) == wireID
        }?.id
    }

    private nonisolated static func sourceID(from row: [String: Any]) -> String? {
        if let direct = row["source_id"] as? String,
           let canonical = try? NyoraSyncIdentity.sourceID(direct) {
            return canonical
        }
        guard let raw = row["source_ref"] as? String,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["name"] as? String,
              let canonical = try? NyoraSyncIdentity.sourceID(value) else { return nil }
        return canonical
    }

    private nonisolated static func mangaLocation(
        id: String,
        row: [String: Any]?,
        installedSources: Set<String>
    ) -> (sourceID: String, contentKey: String)? {
        guard let row,
              let sourceID = sourceID(from: row),
              installedSources.contains(sourceID),
              let contentKey = row["url"] as? String,
              !contentKey.isEmpty,
              mangaId(sourceId: sourceID, mangaKey: contentKey) == id else { return nil }
        return (sourceID, contentKey)
    }

    /// Installed canonical sources available for resolving pulled rows.
    private func installedSourceIDs() -> Set<String> {
        Set(SourceManager.shared.sources.compactMap { try? NyoraSyncIdentity.sourceID($0.id) })
    }

    private nonisolated static func resolveBookmarkIDs(
        localIDs: [String],
        in context: NSManagedObjectContext
    ) -> [String: String] {
        let request = NSFetchRequest<NSManagedObject>(entityName: "NyoraBackupIdentity")
        request.predicate = NSPredicate(format: "kind == %@", "bookmark")
        let existing = (try? context.fetch(request)) ?? []
        var byLocal: [String: String] = [:]
        for object in existing {
            guard let local = object.value(forKey: "localID") as? String,
                  let portable = object.value(forKey: "portableID") as? String,
                  (try? NyoraSyncPortableIdentity.bookmarkID(portable)) != nil else { continue }
            byLocal[local] = byLocal[local] ?? portable.lowercased()
        }
        let durableByLocal = byLocal
        var used = Set(existing.compactMap { $0.value(forKey: "portableID") as? String })
        for localID in localIDs.sorted() where byLocal[localID] == nil {
            var discriminator = 0
            var portableID = NyoraBookmarkIdentity.stableIdentifier(localID)
            while used.contains(portableID) {
                discriminator += 1
                portableID = NyoraBookmarkIdentity.stableIdentifier(localID, discriminator: discriminator)
            }
            let object = NSEntityDescription.insertNewObject(forEntityName: "NyoraBackupIdentity", into: context)
            object.setValue("bookmark", forKey: "kind")
            object.setValue(localID, forKey: "localID")
            object.setValue(portableID, forKey: "portableID")
            byLocal[localID] = portableID
            used.insert(portableID)
        }
        do {
            try context.save()
            return byLocal
        } catch {
            context.rollback()
            return durableByLocal
        }
    }

    private nonisolated static func persistBookmarkBindings(
        _ bindings: [String: String],
        in context: NSManagedObjectContext
    ) -> Bool {
        let request = NSFetchRequest<NSManagedObject>(entityName: "NyoraBackupIdentity")
        request.predicate = NSPredicate(format: "kind == %@", "bookmark")
        let existing = (try? context.fetch(request)) ?? []
        var byLocal: [String: NSManagedObject] = [:]
        var portableOwners: [String: String] = [:]
        for object in existing {
            if let local = object.value(forKey: "localID") as? String {
                byLocal[local] = byLocal[local] ?? object
            }
            guard let portable = object.value(forKey: "portableID") as? String,
                  let local = object.value(forKey: "localID") as? String else { continue }
            portableOwners[portable] = portableOwners[portable] ?? local
        }
        for (portableID, localID) in bindings where portableOwners[portableID].map({ $0 == localID }) ?? true {
            if byLocal[localID] != nil { continue }
            let object = byLocal[localID]
                ?? NSEntityDescription.insertNewObject(forEntityName: "NyoraBackupIdentity", into: context)
            object.setValue("bookmark", forKey: "kind")
            object.setValue(localID, forKey: "localID")
            object.setValue(portableID, forKey: "portableID")
            byLocal[localID] = object
        }
        do {
            try context.save()
            return true
        } catch {
            context.rollback()
            return false
        }
    }

    /// Build a `nyora_manga` metadata row (android/web schema) from a local MangaObject, so history
    /// and favourites carry title/cover/source and render on any device — even before the source is
    /// installed. `source_ref` carries the current `data:*` source identity.
    private nonisolated static func mangaRow(
        _ m: MangaObject,
        now: String,
        chapterKeys: [String: String] = [:],
        existingMetadata: [String: Any] = [:]
    ) -> [String: Any] {
        let name = sourceRefName(for: m.sourceId)
        let people = [m.author, m.artist]
            .compactMap { $0 }
            .flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { !$0.isEmpty }
        let sourceRef = (try? String(
            data: JSONSerialization.data(withJSONObject: ["name": name]),
            encoding: .utf8
        )) ?? "{\"name\":\"\"}"
        var row: [String: Any] = [
            "id": mangaId(sourceId: m.sourceId, mangaKey: m.id),
            "title": m.title,
            "url": m.id,
            "public_url": m.url ?? "",
            "cover_url": m.cover ?? "",
            "large_cover_url": m.cover ?? "",
            "authors": jsonArrayString(people),
            "tags": jsonArrayString(m.tags ?? []),
            "description": m.desc ?? "",
            "is_nsfw": m.nsfw != 0,
            "content_rating": (m.nsfw != 0 ? "ADULT" : NSNull()) as Any,
            "source_ref": sourceRef,
            "updated_at": now
        ]
        if !chapterKeys.isEmpty {
            row["metadata_json"] = NyoraSyncMangaMetadata.mergingChapterKeys(
                chapterKeys,
                into: existingMetadata
            )
        }
        return row
    }

    private nonisolated static func jsonArrayString(_ arr: [String]) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: arr), encoding: .utf8)) ?? "[]"
    }

    @discardableResult
    func pushLibrary() async throws -> Int {
        let now = Self.iso.string(from: Date())
        var mangaRows: [[String: Any]] = []
        var favRows: [[String: Any]] = []

        let library = CoreDataManager.shared.getLibraryManga()
        for entry in library {
            guard let m = entry.manga,
                  !Self.mangaId(sourceId: m.sourceId, mangaKey: m.id).isEmpty else { continue }
            mangaRows.append(Self.mangaRow(m, now: now))
            favRows.append([
                "manga_id": Self.mangaId(sourceId: m.sourceId, mangaKey: m.id),
                "sort_key": 0,
                "updated_at": Self.iso.string(from: entry.dateAdded),
                "added_at": Self.iso.string(from: entry.dateAdded)
            ])
        }

        let a = try await upsert(table: "nyora_manga", rows: mangaRows)
        let b = try await upsert(table: "nyora_favourite", rows: favRows)
        return max(a, b)
    }

    @discardableResult
    func pullLibrary() async throws -> Int {
        // Pull manga details first so we can reconstruct entries.
        let mangaRows = try await select(table: "nyora_manga", since: nil)
        var mangaById: [String: [String: Any]] = [:]
        for row in mangaRows {
            if let id = row["id"] as? String { mangaById[id] = row }
        }
        let favRows = try await select(table: "nyora_favourite", since: nil)
        let installedSources = installedSourceIDs()

        var added = 0
        await CoreDataManager.shared.container.performBackgroundTask { context in
            for fav in favRows {
                guard
                    let mid = fav["manga_id"] as? String,
                    (fav["deleted_at"] as? String) == nil
                else { continue }
                let row = mangaById[mid]
                guard let location = Self.mangaLocation(id: mid, row: row, installedSources: installedSources) else { continue }
                let sourceId = location.sourceID
                let key = location.contentKey
                if CoreDataManager.shared.hasLibraryManga(sourceId: sourceId, mangaId: key, context: context) {
                    continue
                }
                let manga = AidokuRunner.Manga(
                    sourceKey: sourceId,
                    key: key,
                    title: (row?["title"] as? String) ?? "",
                    cover: (row?["cover_url"] as? String) ?? (row?["large_cover_url"] as? String),
                    url: (row?["public_url"] as? String).flatMap { URL(string: $0) }
                )
                CoreDataManager.shared.addToLibrary(manga: manga, chapters: [], context: context)
                added += 1
            }
            try? context.save()
        }
        UserDefaults.standard.set(Self.iso.string(from: Date()), forKey: Keys.lastPull)
        return added
    }

    // MARK: - Tracking push / pull

    /// iOS TrackStatus.rawValue -> canonical status string (see NYORA_TRACKING_SCHEMA.md §2).
    private nonisolated static func canonicalStatus(_ rawValue: Int) -> String {
        switch rawValue {
            case 1: "reading"
            case 2: "planning"
            case 3: "completed"
            case 4: "paused"
            case 5: "dropped"
            case 6: "rereading"
            default: "" // .none (7) / unknown -> no status
        }
    }

    /// Pushes linked trackers (CoreData `TrackObject`) plus their live `TrackState`
    /// to `nyora_tracking` using the canonical snake_case schema + LWW `updated_at`.
    ///
    /// The server upserts the full row (missing keys become column defaults), so every
    /// canonical column is emitted. When a tracker is logged in but its live state can't
    /// be fetched (transient/network error), that row is skipped this cycle rather than
    /// clobbering richer remote state with zero defaults.
    @discardableResult
    func pushTracking() async throws -> Int {
        let now = Self.iso.string(from: Date())

        let items: [TrackItem] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTracks(context: context).map { $0.toItem() }
        }
        guard !items.isEmpty else { return 0 }

        var rows: [[String: Any]] = []
        for item in items {
            guard let canonicalSource = try? NyoraSyncIdentity.sourceID(item.sourceId),
                  let canonicalManga = try? NyoraSyncIdentity.mangaID(
                      sourceID: canonicalSource,
                      contentKey: item.mangaId
                  ) else { continue }
            // Base link fields — always present.
            var row: [String: Any] = [
                "tracker_id": item.trackerId,
                "remote_id": item.id,
                "source_id": canonicalSource,
                "manga_id": canonicalManga,
                "title": item.title ?? "",
                "chapter_offset": item.chapterOffset,
                "comment": "",
                // canonical state defaults (overwritten below if we have live state)
                "status": "",
                "score": 0.0,
                "last_read_chapter": 0.0,
                "last_read_volume": 0,
                "total_chapters": 0,
                "total_volumes": 0,
                "started_at": "",
                "finished_at": "",
                "updated_at": now
            ]

            // Fetch live state from the tracker service, if reachable.
            if let tracker = TrackerManager.getTracker(id: item.trackerId), tracker.isLoggedIn {
                let state: TrackState
                do {
                    state = try await tracker.getState(trackId: item.id)
                } catch {
                    // Don't overwrite good remote state with empty defaults on a transient failure.
                    continue
                }
                if let status = state.status {
                    row["status"] = Self.canonicalStatus(status.rawValue)
                }
                row["score"] = Double(state.score ?? 0)
                row["last_read_chapter"] = Double(state.lastReadChapter ?? 0)
                row["last_read_volume"] = state.lastReadVolume ?? 0
                row["total_chapters"] = state.totalChapters ?? 0
                row["total_volumes"] = state.totalVolumes ?? 0
                if let d = state.startReadDate { row["started_at"] = Self.iso.string(from: d) }
                if let d = state.finishReadDate { row["finished_at"] = Self.iso.string(from: d) }
            }

            rows.append(row)
        }

        return try await upsert(table: "nyora_tracking", rows: rows)
    }

    /// Pulls `nyora_tracking` rows and reconstructs the local tracker links
    /// (`TrackObject`). Restores missing links for trackers this platform recognizes,
    /// and honors soft-delete tombstones by removing the local link. The live state
    /// itself lives on the tracker service and is refreshed separately.
    @discardableResult
    func pullTracking() async throws -> Int {
        let rows = try await select(table: "nyora_tracking", since: nil)
        guard !rows.isEmpty else { return 0 }

        var changed = 0
        await CoreDataManager.shared.container.performBackgroundTask { context in
            let mangaLocations = Dictionary(uniqueKeysWithValues: CoreDataManager.shared.getManga(context: context).compactMap { manga -> (String, (String, String))? in
                guard let id = try? NyoraSyncIdentity.mangaID(sourceID: manga.sourceId, contentKey: manga.id) else { return nil }
                return (id, (manga.sourceId, manga.id))
            })
            for row in rows {
                guard
                    let trackerId = row["tracker_id"] as? String, !trackerId.isEmpty,
                    let sourceId = row["source_id"] as? String,
                    let canonicalMangaID = row["manga_id"] as? String,
                    let location = mangaLocations[canonicalMangaID],
                    location.0 == sourceId
                else { continue }
                let mangaId = location.1

                let deleted = (row["deleted_at"] as? String).map { !$0.isEmpty } ?? false
                let exists = CoreDataManager.shared.hasTrack(
                    trackerId: trackerId,
                    sourceId: sourceId,
                    mangaId: mangaId,
                    context: context
                )

                if deleted {
                    if exists {
                        CoreDataManager.shared.removeTrack(
                            trackerId: trackerId,
                            sourceId: sourceId,
                            mangaId: mangaId,
                            context: context
                        )
                        changed += 1
                    }
                    continue
                }

                if exists { continue }
                // Only restore links for trackers available on this platform.
                guard TrackerManager.getTracker(id: trackerId) != nil else { continue }
                let remoteId = (row["remote_id"] as? String) ?? ""
                guard !remoteId.isEmpty else { continue }

                CoreDataManager.shared.createTrack(
                    id: remoteId,
                    trackerId: trackerId,
                    sourceId: sourceId,
                    mangaId: mangaId,
                    title: row["title"] as? String,
                    chapterOffset: (row["chapter_offset"] as? Int) ?? 0,
                    context: context
                )
                changed += 1
            }
            try? context.save()
        }

        if changed > 0 {
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
        return changed
    }

    // MARK: - History push / pull

    /// Pushes local reading history (`HistoryObject`) to `nyora_history`.
    /// `manga_id` is the same globally-unique composite used by the library sync,
    /// and `source_id` is stored alongside so pulls can resolve the source directly.
    @discardableResult
    func pushHistory() async throws -> Int {
        let now = Self.iso.string(from: Date())
        let remoteMangaRows = try await select(table: "nyora_manga", since: nil)
        let existingMetadataByManga: [String: String] = Dictionary(uniqueKeysWithValues: remoteMangaRows.compactMap { row in
            guard let id = row["id"] as? String,
                  let metadata = NyoraSyncMangaMetadata.object(from: row["metadata_json"]),
                  let data = try? JSONSerialization.data(withJSONObject: metadata),
                  let string = String(data: data, encoding: .utf8) else { return nil }
            return (id, string)
        })
        let (historyRows, mangaRows): ([[String: Any]], [[String: Any]]) =
            await CoreDataManager.shared.container.performBackgroundTask { context in
                var history: [[String: Any]] = []
                var mangaObjects: [String: MangaObject] = [:]
                var chapterKeysByManga: [String: [String: String]] = [:]
                for h in CoreDataManager.shared.getHistory(context: context) {
                    guard (try? NyoraSyncIdentity.sourceID(h.sourceId)) != nil,
                          !h.mangaId.isEmpty, !h.chapterId.isEmpty else { continue }
                    let mid = Self.mangaId(sourceId: h.sourceId, mangaKey: h.mangaId)
                    let chapterID = Self.chapterId(
                        sourceId: h.sourceId,
                        mangaKey: h.mangaId,
                        chapterKey: h.chapterId
                    )
                    guard !mid.isEmpty, !chapterID.isEmpty else { continue }
                    let total = Int(h.total)
                    let page = max(Int(h.progress), 0)
                    let percent: Double = h.completed
                        ? 1.0
                        : (total > 0 && page > 0 ? min(Double(page) / Double(total), 1.0) : 0.0)
                    history.append([
                        "manga_id": mid,
                        "source_id": Self.sourceRefName(for: h.sourceId),
                        "chapter_id": chapterID,
                        "chapter_title": h.chapter?.title ?? "",
                        "page": page,
                        "scroll": h.scrollPosition?.doubleValue ?? 0.0,
                        "percent": percent,
                        "chapters_count": 0,
                        "updated_at": h.dateRead.map { Self.iso.string(from: $0) } ?? now
                    ])
                    chapterKeysByManga[mid, default: [:]][chapterID] = h.chapterId
                    // Carry each history item's manga metadata so it renders (title/cover/source)
                    // on any device — even one where the manga isn't in the library.
                    if mangaObjects[mid] == nil,
                       let m = CoreDataManager.shared.getManga(sourceId: h.sourceId, mangaId: h.mangaId, context: context) {
                        mangaObjects[mid] = m
                    }
                }
                let manga = mangaObjects.keys.sorted().compactMap { mid in
                    mangaObjects[mid].map {
                        Self.mangaRow(
                            $0,
                            now: now,
                            chapterKeys: chapterKeysByManga[mid] ?? [:],
                            existingMetadata: NyoraSyncMangaMetadata.object(from: existingMetadataByManga[mid]) ?? [:]
                        )
                    }
                }
                return (history, manga)
            }
        let a = try await upsert(table: "nyora_manga", rows: mangaRows)
        let b = try await upsert(table: "nyora_history", rows: historyRows)
        return max(a, b)
    }

    /// Pulls `nyora_history` rows into local `HistoryObject`s, honoring soft-delete
    /// tombstones. The source is taken from the `source_id` column, falling back to the
    /// prefix of the composite `manga_id`.
    @discardableResult
    func pullHistory() async throws -> Int {
        let selectedRows = try await select(table: "nyora_history", since: nil)
        guard !selectedRows.isEmpty else { return 0 }
        // Pull manga metadata too, so synced history shows title/cover without re-fetching the source.
        let mangaRows = try await select(table: "nyora_manga", since: nil)
        var mangaById: [String: [String: Any]] = [:]
        for row in mangaRows where row["id"] is String { mangaById[row["id"] as! String] = row }
        let installedSources = installedSourceIDs()
        let localChapterKeys = await CoreDataManager.shared.container.performBackgroundTask { context in
            var result: [String: String] = [:]
            for chapter in CoreDataManager.shared.getChapters(context: context) {
                let mangaID = Self.mangaId(sourceId: chapter.sourceId, mangaKey: chapter.mangaId)
                let chapterID = Self.chapterId(
                    sourceId: chapter.sourceId,
                    mangaKey: chapter.mangaId,
                    chapterKey: chapter.id
                )
                result["\(mangaID)\0\(chapterID)"] = chapter.id
            }
            return result
        }
        let rows = NyoraSyncRowReconciler.newestHistoryRows(selectedRows) { mangaID, wireChapterID in
            guard NyoraBackupIdentity.isCanonicalEntityID(wireChapterID) else { return wireChapterID }
            if let contentKey = NyoraSyncMangaMetadata.chapterKey(
                chapterID: wireChapterID,
                metadata: mangaById[mangaID]?["metadata_json"]
            ), (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: contentKey)) == wireChapterID {
                return contentKey
            }
            if let row = selectedRows.first(where: {
                ($0["manga_id"] as? String) == mangaID && ($0["chapter_id"] as? String) == wireChapterID
            }), let title = row["chapter_title"] as? String,
               let transitional = NyoraTransitionalChapterWire.decode(title),
               (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: transitional.contentKey)) == wireChapterID {
                return transitional.contentKey
            }
            return localChapterKeys["\(mangaID)\0\(wireChapterID)"]
        }

        var changed = 0
        await CoreDataManager.shared.container.performBackgroundTask { context in
            for row in rows {
                guard
                    let mid = row["manga_id"] as? String, !mid.isEmpty,
                    let wireChapterID = row["chapter_id"] as? String, !wireChapterID.isEmpty
                else { continue }
                guard let location = Self.mangaLocation(
                    id: mid,
                    row: mangaById[mid],
                    installedSources: installedSources
                ) else { continue }
                let sourceId = location.sourceID
                let key = location.contentKey
                let chapterCandidates = CoreDataManager.shared.getChapters(
                    sourceId: sourceId,
                    mangaId: key,
                    context: context
                )
                guard let chapterId = Self.nativeChapterKey(
                    wireID: wireChapterID,
                    wireTitle: row["chapter_title"] as? String,
                    mangaMetadata: mangaById[mid]?["metadata_json"],
                    mangaID: mid,
                    chapters: chapterCandidates
                ) else { continue }

                let deleted = (row["deleted_at"] as? String).map { !$0.isEmpty } ?? false
                let existing = CoreDataManager.shared.getHistory(
                    sourceId: sourceId,
                    mangaId: key,
                    chapterId: chapterId,
                    context: context
                )

                if deleted {
                    if let existing {
                        context.delete(existing)
                        changed += 1
                    }
                    continue
                }

                let mrow = mangaById[mid]
                let rawTitle = row["chapter_title"] as? String
                let transitional = rawTitle.flatMap(NyoraTransitionalChapterWire.decode)
                _ = NyoraSyncGraphMaterializer.ensureMangaAndChapter(
                    sourceID: sourceId,
                    mangaKey: key,
                    mangaTitle: (mrow?["title"] as? String) ?? key,
                    mangaCover: (mrow?["cover_url"] as? String) ?? (mrow?["large_cover_url"] as? String),
                    chapterKey: chapterId,
                    chapterTitle: transitional?.title ?? rawTitle,
                    context: context
                )

                let obj = existing ?? CoreDataManager.shared.getOrCreateHistory(
                    sourceId: sourceId,
                    mangaId: key,
                    chapterId: chapterId,
                    context: context
                )
                let percent = (row["percent"] as? Double) ?? 0
                obj.progress = Int16((row["page"] as? Int) ?? 0)
                obj.completed = percent >= 1.0
                if let scroll = row["scroll"] as? Double {
                    obj.scrollPosition = NSNumber(value: scroll)
                }
                if let updated = row["updated_at"] as? String, let d = Self.iso.date(from: updated) {
                    obj.dateRead = d
                }
                changed += 1
            }
            try? context.save()
        }
        if changed > 0 {
            NotificationCenter.default.post(name: .updateHistory, object: nil)
        }
        return changed
    }

    // MARK: - Category push / pull

    /// Pushes user categories using the same durable UUID identity as portable backup.
    @discardableResult
    func pushCategories() async throws -> Int {
        let now = Self.iso.string(from: Date())
        let rows: [[String: Any]] = await CoreDataManager.shared.container.performBackgroundTask { context in
            let rows = CoreDataManager.shared.getCategories(sorted: true, context: context)
                .filter { !$0.group }
                .compactMap { cat -> [String: Any]? in
                    guard let title = cat.title, !title.isEmpty else { return nil }
                    let id: String
                    if let stored = cat.value(forKey: "nyoraPortableID") as? String,
                       let canonical = try? NyoraSyncPortableIdentity.categoryID(stored) {
                        id = canonical
                    } else {
                        id = UUID().uuidString.lowercased()
                        cat.setValue(id, forKey: "nyoraPortableID")
                    }
                    return [
                        "id": id,
                        "title": title,
                        "sort_key": Int(cat.sort),
                        "updated_at": now
                    ]
                }
            do {
                try context.save()
                return rows
            } catch {
                context.rollback()
                return []
            }
        }
        return try await upsert(table: "nyora_category", rows: rows)
    }

    /// Pulls UUID-keyed categories. Legacy title-keyed rows remain readable but are
    /// immediately assigned a local portable UUID rather than propagated as canonical rows.
    @discardableResult
    func pullCategories() async throws -> Int {
        let selectedRows = try await select(table: "nyora_category", since: nil)
        let rows = NyoraSyncRowReconciler.newestCategoryRows(selectedRows)
        guard !rows.isEmpty else { return 0 }

        var changed = 0
        await CoreDataManager.shared.container.performBackgroundTask { context in
            for row in rows {
                let rawID = (row["id"] as? String) ?? ""
                let canonicalID = try? NyoraSyncPortableIdentity.categoryID(rawID)
                let title = (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? rawID
                guard !title.isEmpty else { continue }

                let request = CategoryObject.fetchRequest()
                if let canonicalID {
                    request.predicate = NyoraCoreDataVisibility.combining(
                        NSPredicate(format: "nyoraPortableID == %@", canonicalID)
                    )
                } else {
                    request.predicate = NyoraCoreDataVisibility.combining(
                        NSPredicate(format: "title == %@", title)
                    )
                }
                request.fetchLimit = 1
                let existing = (try? context.fetch(request))?.first

                let deleted = (row["deleted_at"] as? String).map { !$0.isEmpty } ?? false
                if deleted {
                    if let existing {
                        context.delete(existing)
                        changed += 1
                    }
                    continue
                }

                let object = existing ?? CoreDataManager.shared.createCategory(title: title, context: context)
                if let canonicalID {
                    object.setValue(canonicalID, forKey: "nyoraPortableID")
                } else if object.value(forKey: "nyoraPortableID") == nil {
                    object.setValue(UUID().uuidString.lowercased(), forKey: "nyoraPortableID")
                }
                object.title = title
                if let sortKey = row["sort_key"] as? Int {
                    object.sort = Int16(sortKey)
                }
                changed += 1
            }
            try? context.save()
        }
        if changed > 0 {
            NotificationCenter.default.post(name: .updateCategories, object: nil)
        }
        return changed
    }

    // MARK: - Manga↔category links push / pull

    /// Pushes library manga → category assignments using category portable UUIDs.
    @discardableResult
    func pushMangaCategories() async throws -> Int {
        let now = Self.iso.string(from: Date())
        let rows: [[String: Any]] = await CoreDataManager.shared.container.performBackgroundTask { context in
            var rows: [[String: Any]] = []
            for entry in CoreDataManager.shared.getLibraryManga(context: context) {
                guard let m = entry.manga else { continue }
                let mid = Self.mangaId(sourceId: m.sourceId, mangaKey: m.id)
                guard !mid.isEmpty else { continue }
                let categories = (entry.categories?.allObjects as? [CategoryObject]) ?? []
                for cat in categories where !cat.group {
                    guard let rawID = cat.value(forKey: "nyoraPortableID") as? String,
                          let categoryID = try? NyoraSyncPortableIdentity.categoryID(rawID) else { continue }
                    rows.append([
                        "manga_id": mid,
                        "category_id": categoryID,
                        "updated_at": now
                    ])
                }
            }
            return rows
        }
        return try await upsert(table: "nyora_manga_category", rows: rows)
    }

    /// Pulls `nyora_manga_category` rows, adding/removing category links on library manga.
    /// Assignments to manga not yet in the library are skipped (the library pull, which
    /// runs first, materializes those entries).
    @discardableResult
    func pullMangaCategories() async throws -> Int {
        let rows = try await select(table: "nyora_manga_category", since: nil)
        guard !rows.isEmpty else { return 0 }

        let mangaRows = try await select(table: "nyora_manga", since: nil)
        let mangaById = Dictionary(uniqueKeysWithValues: mangaRows.compactMap { row -> (String, [String: Any])? in
            guard let id = row["id"] as? String else { return nil }
            return (id, row)
        })
        let installedSources = installedSourceIDs()
        var changed = 0
        await CoreDataManager.shared.container.performBackgroundTask { context in
            for row in rows {
                guard
                    let mid = row["manga_id"] as? String, !mid.isEmpty,
                    let rawCategoryID = row["category_id"] as? String, !rawCategoryID.isEmpty
                else { continue }
                guard let location = Self.mangaLocation(id: mid, row: mangaById[mid], installedSources: installedSources) else { continue }
                let sourceId = location.sourceID
                let key = location.contentKey
                guard let libraryObject = CoreDataManager.shared.getLibraryManga(
                    sourceId: sourceId,
                    mangaId: key,
                    context: context
                ) else { continue }

                let categoryRequest = CategoryObject.fetchRequest()
                if let categoryID = try? NyoraSyncPortableIdentity.categoryID(rawCategoryID) {
                    categoryRequest.predicate = NyoraCoreDataVisibility.combining(
                        NSPredicate(format: "nyoraPortableID == %@", categoryID)
                    )
                } else {
                    categoryRequest.predicate = NyoraCoreDataVisibility.combining(
                        NSPredicate(format: "title == %@", rawCategoryID)
                    )
                }
                categoryRequest.fetchLimit = 1
                let existingCategory = (try? context.fetch(categoryRequest))?.first
                let deleted = (row["deleted_at"] as? String).map { !$0.isEmpty } ?? false
                if deleted {
                    if let cat = existingCategory {
                        libraryObject.removeFromCategories(cat)
                        changed += 1
                    }
                    continue
                }

                guard let cat = existingCategory else { continue }
                libraryObject.addToCategories(cat)
                changed += 1
            }
            try? context.save()
        }
        return changed
    }

    // MARK: - Source prefs push / pull

    /// Pushes per-source preferences to `nyora_source_prefs`. On iOS the only persisted
    /// source pref is the browse pin state; installed sources are always "enabled".
    @discardableResult
    func pushSourcePrefs() async throws -> Int {
        let now = Self.iso.string(from: Date())
        let pinned = Set(UserDefaults.standard.stringArray(forKey: "Browse.pinnedList") ?? [])
        let rows: [[String: Any]] = SourceManager.shared.sources.compactMap { source in
            guard let sourceID = try? NyoraSyncIdentity.sourceID(source.id) else { return nil }
            return [
                "source_id": sourceID,
                "is_pinned": pinned.contains(source.id),
                "is_enabled": true,
                "updated_at": now
            ]
        }
        return try await upsert(table: "nyora_source_prefs", rows: rows)
    }

    /// Pulls `nyora_source_prefs`, merging remote pin state into the local browse pin list.
    @discardableResult
    func pullSourcePrefs() async throws -> Int {
        let rows = try await select(table: "nyora_source_prefs", since: nil)
        guard !rows.isEmpty else { return 0 }

        var pinned = Set(UserDefaults.standard.stringArray(forKey: "Browse.pinnedList") ?? [])
        var changed = 0
        for row in rows {
            guard let sourceId = row["source_id"] as? String,
                  (try? NyoraSyncIdentity.sourceID(sourceId)) != nil else { continue }
            let isPinned = row["is_pinned"] as? Bool ?? false
            if isPinned, !pinned.contains(sourceId) {
                pinned.insert(sourceId)
                changed += 1
            } else if !isPinned, pinned.contains(sourceId) {
                pinned.remove(sourceId)
                changed += 1
            }
        }
        if changed > 0 {
            UserDefaults.standard.set(Array(pinned), forKey: "Browse.pinnedList")
            NotificationCenter.default.post(name: .updateSourceList, object: nil)
        }
        return changed
    }

    // MARK: - Per-manga reader prefs push / pull

    /// Per-manga reading-mode override key (see `ReaderViewController`).
    private nonisolated static func readingModeKey(sourceId: String, mangaKey: String) -> String {
        "Reader.readingMode.\(sourceId).\(mangaKey)"
    }

    /// Pushes per-manga reader preferences to `nyora_manga_prefs`. iOS persists a per-manga
    /// reading-mode override in `UserDefaults`; the color-adjustment columns are reader-global
    /// on iOS and emitted as canonical defaults.
    @discardableResult
    func pushMangaPrefs() async throws -> Int {
        let now = Self.iso.string(from: Date())
        let pairs: [(source: String, key: String)] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getLibraryManga(context: context).compactMap { entry in
                guard let m = entry.manga else { return nil }
                return (m.sourceId, m.id)
            }
        }
        var rows: [[String: Any]] = []
        for pair in pairs {
            let mangaID = Self.mangaId(sourceId: pair.source, mangaKey: pair.key)
            guard !mangaID.isEmpty else { continue }
            let key = Self.readingModeKey(sourceId: pair.source, mangaKey: pair.key)
            // Only sync explicit overrides (a registered default returns nil for object(forKey:)).
            guard
                let mode = UserDefaults.standard.object(forKey: key) as? String,
                !mode.isEmpty, mode != "default"
            else { continue }
            rows.append([
                "manga_id": mangaID,
                "reader_mode": mode,
                "brightness": 0.0,
                "contrast": 1.0,
                "saturation": 1.0,
                "hue": 0.0,
                "palette": "",
                "updated_at": now
            ])
        }
        return try await upsert(table: "nyora_manga_prefs", rows: rows)
    }

    /// Pulls `nyora_manga_prefs`, applying the per-manga reading-mode override locally.
    @discardableResult
    func pullMangaPrefs() async throws -> Int {
        let rows = try await select(table: "nyora_manga_prefs", since: nil)
        guard !rows.isEmpty else { return 0 }

        let mangaRows = try await select(table: "nyora_manga", since: nil)
        let mangaById = Dictionary(uniqueKeysWithValues: mangaRows.compactMap { row -> (String, [String: Any])? in
            guard let id = row["id"] as? String else { return nil }
            return (id, row)
        })
        let installedSources = installedSourceIDs()
        var changed = 0
        for row in rows {
            guard
                let mid = row["manga_id"] as? String, !mid.isEmpty,
                let mode = row["reader_mode"] as? String, !mode.isEmpty
            else { continue }
            guard let location = Self.mangaLocation(id: mid, row: mangaById[mid], installedSources: installedSources) else { continue }
            let sourceId = location.sourceID
            let key = location.contentKey
            UserDefaults.standard.set(mode, forKey: Self.readingModeKey(sourceId: sourceId, mangaKey: key))
            changed += 1
        }
        return changed
    }

    // MARK: - Bookmarks push / pull

    /// Pushes page bookmarks (`NyoraBookmarkStore`) to `nyora_bookmark`, plus each bookmark's manga
    /// metadata to `nyora_manga`, so a saved page shows title/cover on any device.
    @discardableResult
    func pushBookmarks() async throws -> Int {
        let now = Self.iso.string(from: Date())
        let remoteMangaRows = try await select(table: "nyora_manga", since: nil)
        let existingMetadataByManga: [String: [String: Any]] = Dictionary(uniqueKeysWithValues: remoteMangaRows.compactMap { row in
            guard let id = row["id"] as? String,
                  let metadata = NyoraSyncMangaMetadata.object(from: row["metadata_json"]) else { return nil }
            return (id, metadata)
        })
        let bookmarks = NyoraBookmarkStore.shared.bookmarks
        guard !bookmarks.isEmpty else { return 0 }
        let bookmarkIDs = await CoreDataManager.shared.container.performBackgroundTask { context in
            Self.resolveBookmarkIDs(localIDs: bookmarks.map(\.id), in: context)
        }

        var bookmarkRows: [[String: Any]] = []
        var mangaRowsByID: [String: [String: Any]] = [:]
        var chapterKeysByManga: [String: [String: String]] = [:]
        for bm in bookmarks {
            let mid = Self.mangaId(sourceId: bm.sourceId, mangaKey: bm.mangaId)
            let chapterID = Self.chapterId(
                sourceId: bm.sourceId,
                mangaKey: bm.mangaId,
                chapterKey: bm.chapterId
            )
            guard !mid.isEmpty, !chapterID.isEmpty,
                  let bookmarkID = bookmarkIDs[bm.id] else { continue }
            bookmarkRows.append([
                "id": bookmarkID,
                "manga_id": mid,
                "chapter_id": chapterID,
                "chapter_title": bm.chapterTitle ?? "",
                "page": bm.page,
                "scroll": 0,
                "note": bm.note ?? "",
                "image_url": bm.imageUrl ?? "",
                "percent": 0,
                "created_at": Self.iso.string(from: bm.createdAt),
                "updated_at": now
            ])
            chapterKeysByManga[mid, default: [:]][chapterID] = bm.chapterId
            if mangaRowsByID[mid] == nil {
                let name = Self.sourceRefName(for: bm.sourceId)
                let sourceRef = (try? String(
                    data: JSONSerialization.data(withJSONObject: ["name": name]),
                    encoding: .utf8
                )) ?? "{\"name\":\"\"}"
                mangaRowsByID[mid] = [
                    "id": mid,
                    "title": bm.mangaTitle,
                    "url": bm.mangaId,
                    "public_url": bm.mangaId,
                    "cover_url": bm.mangaCover ?? "",
                    "large_cover_url": bm.mangaCover ?? "",
                    "source_ref": sourceRef,
                    "updated_at": now
                ]
            }
        }
        let mangaRows = mangaRowsByID.keys.sorted().compactMap { mid -> [String: Any]? in
            guard var row = mangaRowsByID[mid] else { return nil }
            row["metadata_json"] = NyoraSyncMangaMetadata.mergingChapterKeys(
                chapterKeysByManga[mid] ?? [:],
                into: existingMetadataByManga[mid] ?? [:]
            )
            return row
        }
        let a = try await upsert(table: "nyora_manga", rows: mangaRows)
        let b = try await upsert(table: "nyora_bookmark", rows: bookmarkRows)
        return max(a, b)
    }

    /// Pulls `nyora_bookmark` into the local store, resolving the source and title/cover, honoring
    /// soft-delete tombstones.
    @discardableResult
    func pullBookmarks() async throws -> Int {
        let selectedRows = try await select(table: "nyora_bookmark", since: nil)
        guard !selectedRows.isEmpty else { return 0 }
        let mangaRows = try await select(table: "nyora_manga", since: nil)
        var mangaById: [String: [String: Any]] = [:]
        for row in mangaRows where row["id"] is String { mangaById[row["id"] as! String] = row }
        let installedSources = installedSourceIDs()
        let chapterKeys = await CoreDataManager.shared.container.performBackgroundTask { context in
            var result: [String: String] = [:]
            for chapter in CoreDataManager.shared.getChapters(context: context) {
                let mangaID = Self.mangaId(sourceId: chapter.sourceId, mangaKey: chapter.mangaId)
                let chapterID = Self.chapterId(
                    sourceId: chapter.sourceId,
                    mangaKey: chapter.mangaId,
                    chapterKey: chapter.id
                )
                guard !mangaID.isEmpty, !chapterID.isEmpty else { continue }
                result["\(mangaID)\0\(chapterID)"] = chapter.id
            }
            return result
        }
        let rows = NyoraSyncRowReconciler.newestRows(selectedRows) { row in
            guard let mangaID = row["manga_id"] as? String,
                  let chapterID = row["chapter_id"] as? String,
                  let page = (row["page"] as? NSNumber)?.intValue else { return nil }
            let logicalChapter: String
            if !NyoraBackupIdentity.isCanonicalEntityID(chapterID) {
                logicalChapter = chapterID
            } else if let contentKey = NyoraSyncMangaMetadata.chapterKey(
                chapterID: chapterID,
                metadata: mangaById[mangaID]?["metadata_json"]
            ), (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: contentKey)) == chapterID {
                logicalChapter = contentKey
            } else if let title = row["chapter_title"] as? String,
                      let transitional = NyoraTransitionalChapterWire.decode(title),
                      (try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: transitional.contentKey)) == chapterID {
                logicalChapter = transitional.contentKey
            } else {
                logicalChapter = chapterKeys["\(mangaID)\0\(chapterID)"] ?? chapterID
            }
            return "\(mangaID)\0\(logicalChapter)\0\(page)"
        }

        var merged: [NyoraBookmark] = []
        var deletedIds = Set<String>()
        var bookmarkBindings: [String: String] = [:]
        var graphReferences: [NyoraSyncGraphMaterializer.Reference] = []
        for row in rows {
            guard
                let mid = row["manga_id"] as? String, !mid.isEmpty,
                let wireChapterID = row["chapter_id"] as? String, !wireChapterID.isEmpty,
                let page = (row["page"] as? NSNumber)?.intValue
            else { continue }
            guard let location = Self.mangaLocation(id: mid, row: mangaById[mid], installedSources: installedSources) else { continue }
            let sourceId = location.sourceID
            let key = location.contentKey
            let rawTitle = row["chapter_title"] as? String
            let transitional = rawTitle.flatMap(NyoraTransitionalChapterWire.decode)
            let chapterId: String
            if NyoraBackupIdentity.isCanonicalEntityID(wireChapterID) {
                if let contentKey = NyoraSyncMangaMetadata.chapterKey(
                    chapterID: wireChapterID,
                    metadata: mangaById[mid]?["metadata_json"]
                ), (try? NyoraBackupIdentity.chapterID(mangaID: mid, chapterKey: contentKey)) == wireChapterID {
                    chapterId = contentKey
                } else if let transitional,
                          (try? NyoraBackupIdentity.chapterID(mangaID: mid, chapterKey: transitional.contentKey)) == wireChapterID {
                    chapterId = transitional.contentKey
                } else if let native = chapterKeys["\(mid)\0\(wireChapterID)"] {
                    chapterId = native
                } else {
                    continue
                }
            } else {
                chapterId = wireChapterID
            }
            let localId = "\(sourceId)\u{1}\(key)\u{1}\(chapterId)\u{1}\(page)"
            let portableID: String
            if let rawID = row["id"] as? String,
               let canonical = try? NyoraSyncPortableIdentity.bookmarkID(rawID) {
                portableID = canonical
            } else {
                portableID = NyoraBookmarkIdentity.stableIdentifier(localId)
            }
            bookmarkBindings[portableID] = localId

            if (row["deleted_at"] as? String).map({ !$0.isEmpty }) ?? false {
                deletedIds.insert(localId)
                continue
            }
            let mrow = mangaById[mid]
            let created = (row["created_at"] as? String).flatMap { Self.iso.date(from: $0) } ?? Date()
            graphReferences.append(.init(
                sourceID: sourceId,
                mangaKey: key,
                mangaTitle: (mrow?["title"] as? String) ?? key,
                mangaCover: (mrow?["cover_url"] as? String) ?? (mrow?["large_cover_url"] as? String),
                chapterKey: chapterId,
                chapterTitle: transitional?.title ?? rawTitle
            ))
            merged.append(NyoraBookmark(
                sourceId: sourceId,
                mangaId: key,
                mangaTitle: (mrow?["title"] as? String) ?? key,
                mangaCover: (mrow?["cover_url"] as? String) ?? (mrow?["large_cover_url"] as? String),
                chapterId: chapterId,
                chapterTitle: (transitional?.title ?? rawTitle).flatMap { $0.isEmpty ? nil : $0 },
                page: page,
                note: (row["note"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                imageUrl: (row["image_url"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                createdAt: created
            ))
        }
        let durableBookmarkBindings = bookmarkBindings
        let durableGraphReferences = graphReferences
        let persistedBindings = await CoreDataManager.shared.container.performBackgroundTask { context in
            for reference in durableGraphReferences {
                _ = NyoraSyncGraphMaterializer.ensureMangaAndChapter(reference, context: context)
            }
            return Self.persistBookmarkBindings(durableBookmarkBindings, in: context)
        }
        guard persistedBindings else { return 0 }
        NyoraBookmarkStore.shared.mergeIn(merged)
        NyoraBookmarkStore.shared.removeIDs(deletedIds)
        return merged.count
    }

    /// Runs a full push/pull cycle, coalescing overlapping callers onto a single in-flight
    /// task (see `inFlightSync`). Safe to call from multiple sites concurrently.
    @discardableResult
    func syncNow() async throws -> (pushed: Int, pulled: Int) {
        if let inFlightSync {
            return try await inFlightSync.value
        }
        let task = Task { try await self.performSync() }
        inFlightSync = task
        defer { inFlightSync = nil }
        return try await task.value
    }

    private func performSync() async throws -> (pushed: Int, pulled: Int) {
        await NyoraIOSSyncBarrier.shared.acquireSync()
        defer { NyoraIOSSyncBarrier.shared.endSync() }
        // Pull first (LWW: remote → local), then push local state back.
        var pulled = 0
        var pushed = 0

        pulled += try await pullLibrary()
        pulled += try await pullCategories()
        pulled += try await pullMangaCategories()
        pulled += try await pullHistory()
        pulled += try await pullBookmarks()
        pulled += try await pullSourcePrefs()
        pulled += try await pullMangaPrefs()
        pulled += try await pullTracking()

        pushed += try await pushLibrary()
        pushed += try await pushCategories()
        pushed += try await pushMangaCategories()
        pushed += try await pushHistory()
        pushed += try await pushBookmarks()
        pushed += try await pushSourcePrefs()
        pushed += try await pushMangaPrefs()
        pushed += try await pushTracking()

        return (pushed, pulled)
    }

    // MARK: - Automatic sync

    /// Start syncing automatically: shortly after the app foregrounds, and (debounced) whenever the
    /// library or history changes. Mirrors android's on-change + periodic worker so reading a chapter
    /// or favouriting a title actually propagates without pressing "Sync now". Idempotent.
    func startAutoSync() {
        guard !autoSyncStarted else { return }
        autoSyncStarted = true
        let center = NotificationCenter.default
        for name in [Notification.Name.updateLibrary, .updateHistory, .historySet, .nyoraBookmarksChanged] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.scheduleAutoSync() }
            }
        }
        #if canImport(UIKit)
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleAutoSync(delay: 3) }
        }
        #endif
    }

    /// Debounce a full `syncNow()` so a burst of changes coalesces into one round-trip.
    private func scheduleAutoSync(delay: TimeInterval = 20) {
        guard isSignedIn else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isSignedIn else { return }
            _ = try? await self.syncNow()
        }
    }

    // MARK: - Helpers

    private func send<T: Decodable>(_ request: URLRequest, decode: T.Type) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) else {
            var msg = String(data: data, encoding: .utf8) ?? ""
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = obj["detail"] as? String {
                msg = detail
            }
            throw SyncError.http(code, msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func jsonArray(_ arr: [String]) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: arr), encoding: .utf8)) ?? "[]"
    }

    private func jsonString(_ s: String) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: [s]), encoding: .utf8))
            .map { String($0.dropFirst().dropLast()) } ?? "\"\""
    }
}
