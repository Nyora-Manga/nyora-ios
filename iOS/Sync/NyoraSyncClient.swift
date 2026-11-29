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

enum NyoraSyncChapterTransport {
    static func fields(contentKey: String, title: String) -> [String: Any] {
        ["chapter_id": contentKey, "chapter_title": title]
    }

    static func nativeContentKey(
        wireID: String,
        mangaID: String,
        localChapterKeys: [String: String]
    ) -> String? {
        if !NyoraBackupIdentity.isCanonicalEntityID(wireID) { return wireID }
        return localChapterKeys["\(mangaID)\0\(wireID)"]
    }

    static func logicalChapterID(mangaID: String, wireID: String) -> String? {
        if NyoraBackupIdentity.isCanonicalEntityID(wireID) { return wireID }
        return try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: wireID)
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

    static func newestChapterRows(_ rows: [[String: Any]], pageScoped: Bool) -> [[String: Any]] {
        var groups: [String: [[String: Any]]] = [:]
        for row in rows {
            guard let mangaID = row["manga_id"] as? String,
                  let wireID = row["chapter_id"] as? String,
                  let logicalID = NyoraSyncChapterTransport.logicalChapterID(
                    mangaID: mangaID,
                    wireID: wireID
                  ) else { continue }
            let page = pageScoped ? "\0\((row["page"] as? NSNumber)?.intValue ?? -1)" : ""
            groups["\(mangaID)\0\(logicalID)\(page)", default: []].append(row)
        }
        return groups.keys.sorted().compactMap { key in
            guard let group = groups[key],
                  var winner = group.dropFirst().reduce(group.first, { current, candidate in
                    guard let current else { return candidate }
                    return isNewer(candidate, than: current) ? candidate : current
                  }) else { return nil }
            if NyoraBackupIdentity.isCanonicalEntityID((winner["chapter_id"] as? String) ?? ""),
               let nativeID = group.compactMap({ $0["chapter_id"] as? String })
                .filter({ !NyoraBackupIdentity.isCanonicalEntityID($0) }).sorted().first {
                winner["chapter_id"] = nativeID
            }
            return winner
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
        /// Pre-watermark builds stamped this after every full pull; it is only cleared now.
        static let legacyLastPull = "nyora.sync.lastPull"
    }

    /// Per-account pull watermark + applied-version ledger (see `NyoraSyncCursor`).
    private let cursor = NyoraSyncCursor()

    /// Server clock minus local clock, measured from each sync response's `Date` header. The pull
    /// watermark is compared with server-side timestamps, so it is stamped in server time.
    private var serverClockOffset: TimeInterval = 0
    private var serverNow: Date { Date().addingTimeInterval(serverClockOffset) }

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
        for key in [Keys.access, Keys.refresh, Keys.email, Keys.legacyLastPull] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        cursor.reset()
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
        // A different account must never inherit this one's watermark or applied versions.
        cursor.bind(account: NyoraSyncCursor.accountKey(email: email))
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
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? -1
        if let serverDate = NyoraSyncTimestamp.httpDate(http?.value(forHTTPHeaderField: "Date")) {
            serverClockOffset = serverDate.timeIntervalSinceNow
        }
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

    // MARK: - Incremental pull session

    /// One pull pass. Every table is selected with the same `since` (nil = full pull).
    ///
    /// `nyora_manga` rows are the parents of every other table, and an incremental page of a
    /// child table can name a manga whose parent row did not change in that window. Parents are
    /// resolved in three steps, the last only when needed (the helper always fetches the full
    /// parent set; this does it at most once per sync, and only for a miss):
    ///   1. the incremental `nyora_manga` page, fetched once and shared by every child pull;
    ///   2. a local manga whose canonical id matches (it already knows its source and key);
    ///   3. one full `nyora_manga` select.
    private final class PullSession {
        let since: String?
        var mangaById: [String: [String: Any]] = [:]
        var mangaPageFetched = false
        var mangaComplete = false
        var localMangaById: [String: [String: Any]]?

        init(since: String?) { self.since = since }
    }

    private func pull(_ table: String, _ session: PullSession) async throws -> [[String: Any]] {
        try await select(table: table, since: session.since)
    }

    /// Parent manga rows covering `ids` as far as they can be resolved (see `PullSession`).
    private func parents(for ids: Set<String>, _ session: PullSession) async throws -> [String: [String: Any]] {
        if !session.mangaPageFetched {
            for row in try await select(table: NyoraSyncSchema.manga, since: session.since) {
                if let id = row["id"] as? String { session.mangaById[id] = row }
            }
            session.mangaPageFetched = true
            session.mangaComplete = session.since == nil
        }
        var missing = ids.subtracting(session.mangaById.keys)
        if !missing.isEmpty {
            if session.localMangaById == nil {
                session.localMangaById = await CoreDataManager.shared.container.performBackgroundTask { context in
                    Self.localMangaRows(context: context)
                }
            }
            for id in missing {
                if let row = session.localMangaById?[id] { session.mangaById[id] = row }
            }
            missing = ids.subtracting(session.mangaById.keys)
        }
        if !missing.isEmpty, !session.mangaComplete {
            for row in try await select(table: NyoraSyncSchema.manga, since: nil) {
                if let id = row["id"] as? String { session.mangaById[id] = row }
            }
            session.mangaComplete = true
        }
        return session.mangaById
    }

    /// Parent-shaped rows for every local manga, keyed by canonical id, so `mangaLocation` can
    /// resolve a child row whose remote parent was not in this page.
    private nonisolated static func localMangaRows(context: NSManagedObjectContext) -> [String: [String: Any]] {
        var rows: [String: [String: Any]] = [:]
        for manga in CoreDataManager.shared.getManga(context: context) {
            guard let sourceID = try? NyoraSyncIdentity.sourceID(manga.sourceId) else { continue }
            let id = mangaId(sourceId: manga.sourceId, mangaKey: manga.id)
            guard !id.isEmpty else { continue }
            rows[id] = [
                "id": id,
                "source_id": sourceID,
                "url": manga.id,
                "title": manga.title,
                "cover_url": manga.cover ?? ""
            ]
        }
        return rows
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
    private nonisolated static func mangaRow(_ m: MangaObject, now: String) -> [String: Any] {
        let name = sourceRefName(for: m.sourceId)
        let people = [m.author, m.artist]
            .compactMap { $0 }
            .flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { !$0.isEmpty }
        let sourceRef = (try? String(
            data: JSONSerialization.data(withJSONObject: ["name": name]),
            encoding: .utf8
        )) ?? "{\"name\":\"\"}"
        return [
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
        cursor.record(table: NyoraSyncSchema.favourite, rows: favRows)
        return max(a, b)
    }

    /// Pulls `nyora_favourite` rows newer than this device's applied version and adds the
    /// missing library entries. Tombstones are not applied (iOS keeps no library tombstone).
    @discardableResult
    private func pullLibrary(_ session: PullSession) async throws -> Int {
        let favRows = cursor.newerRows(
            table: NyoraSyncSchema.favourite,
            rows: try await pull(NyoraSyncSchema.favourite, session)
        )
        guard !favRows.isEmpty else { return 0 }
        let mangaById = try await parents(
            for: Set(favRows.compactMap { $0["manga_id"] as? String }),
            session
        )
        let installedSources = installedSourceIDs()

        let (added, decided): (Int, [[String: Any]]) = await CoreDataManager.shared.container.performBackgroundTask { context in
            var added = 0
            var decided: [[String: Any]] = []
            for fav in favRows {
                guard let mid = fav["manga_id"] as? String else { continue }
                let row = mangaById[mid]
                guard let location = Self.mangaLocation(id: mid, row: row, installedSources: installedSources) else { continue }
                decided.append(fav)
                guard (fav["deleted_at"] as? String) == nil else { continue }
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
            do {
                try context.save()
            } catch {
                context.rollback()
                return (0, [])
            }
            return (added, decided)
        }
        cursor.record(table: NyoraSyncSchema.favourite, rows: decided)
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

        let count = try await upsert(table: "nyora_tracking", rows: rows)
        cursor.record(table: NyoraSyncSchema.tracking, rows: rows)
        return count
    }

    /// Pulls `nyora_tracking` rows and reconstructs the local tracker links
    /// (`TrackObject`). Restores missing links for trackers this platform recognizes,
    /// and honors soft-delete tombstones by removing the local link. The live state
    /// itself lives on the tracker service and is refreshed separately.
    @discardableResult
    private func pullTracking(_ session: PullSession) async throws -> Int {
        let rows = cursor.newerRows(
            table: NyoraSyncSchema.tracking,
            rows: try await pull(NyoraSyncSchema.tracking, session)
        )
        guard !rows.isEmpty else { return 0 }

        let (changed, decided): (Int, [[String: Any]]) = await CoreDataManager.shared.container.performBackgroundTask { context in
            var changed = 0
            var decided: [[String: Any]] = []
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
                decided.append(row)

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
            do {
                try context.save()
            } catch {
                context.rollback()
                return (0, [])
            }
            return (changed, decided)
        }
        cursor.record(table: NyoraSyncSchema.tracking, rows: decided)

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
        let (historyRows, mangaRows): ([[String: Any]], [[String: Any]]) =
            await CoreDataManager.shared.container.performBackgroundTask { context in
                var history: [[String: Any]] = []
                var mangaObjects: [String: MangaObject] = [:]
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
                    var row: [String: Any] = [
                        "manga_id": mid,
                        "source_id": Self.sourceRefName(for: h.sourceId),
                        "page": page,
                        "scroll": h.scrollPosition?.doubleValue ?? 0.0,
                        "percent": percent,
                        "chapters_count": 0,
                        "updated_at": h.dateRead.map { Self.iso.string(from: $0) } ?? now
                    ]
                    row.merge(
                        NyoraSyncChapterTransport.fields(
                            contentKey: h.chapterId,
                            title: h.chapter?.title ?? ""
                        ),
                        uniquingKeysWith: { _, portable in portable }
                    )
                    history.append(row)
                    // Carry each history item's manga metadata so it renders (title/cover/source)
                    // on any device — even one where the manga isn't in the library.
                    if mangaObjects[mid] == nil,
                       let m = CoreDataManager.shared.getManga(sourceId: h.sourceId, mangaId: h.mangaId, context: context) {
                        mangaObjects[mid] = m
                    }
                }
                let manga = mangaObjects.keys.sorted().compactMap { mid in
                    mangaObjects[mid].map { Self.mangaRow($0, now: now) }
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
    ///
    /// Last-write-wins against the local `dateRead`: a remote row (or tombstone) that is not
    /// strictly newer than the local read never overwrites or deletes it.
    @discardableResult
    private func pullHistory(_ session: PullSession) async throws -> Int {
        let selectedRows = try await pull(NyoraSyncSchema.history, session)
        guard !selectedRows.isEmpty else { return 0 }
        // Parent manga metadata, so synced history shows title/cover without re-fetching the source.
        let mangaById = try await parents(
            for: Set(selectedRows.compactMap { $0["manga_id"] as? String }),
            session
        )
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
        let rows = NyoraSyncRowReconciler.newestChapterRows(selectedRows, pageScoped: false)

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
                guard let chapterId = NyoraSyncChapterTransport.nativeContentKey(
                    wireID: wireChapterID,
                    mangaID: mid,
                    localChapterKeys: localChapterKeys
                ) else { continue }

                let deleted = (row["deleted_at"] as? String).map { !$0.isEmpty } ?? false
                let existing = CoreDataManager.shared.getHistory(
                    sourceId: sourceId,
                    mangaId: key,
                    chapterId: chapterId,
                    context: context
                )
                if let existing, !NyoraSyncLWW.remoteWins(row, localUpdatedAt: existing.dateRead) {
                    continue
                }

                if deleted {
                    if let existing {
                        context.delete(existing)
                        changed += 1
                    }
                    continue
                }

                let mrow = mangaById[mid]
                let rawTitle = row["chapter_title"] as? String
                _ = NyoraSyncGraphMaterializer.ensureMangaAndChapter(
                    sourceID: sourceId,
                    mangaKey: key,
                    mangaTitle: (mrow?["title"] as? String) ?? key,
                    mangaCover: (mrow?["cover_url"] as? String) ?? (mrow?["large_cover_url"] as? String),
                    chapterKey: chapterId,
                    chapterTitle: rawTitle,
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
                if let d = NyoraSyncTimestamp.parse(row["updated_at"] as? String) {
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
        let count = try await upsert(table: "nyora_category", rows: rows)
        cursor.record(table: NyoraSyncSchema.category, rows: rows)
        return count
    }

    /// Pulls UUID-keyed categories. Legacy title-keyed rows remain readable but are
    /// immediately assigned a local portable UUID rather than propagated as canonical rows.
    /// Rows are reconciled first, then only winners newer than the applied version are applied.
    @discardableResult
    private func pullCategories(_ session: PullSession) async throws -> Int {
        let selectedRows = try await pull(NyoraSyncSchema.category, session)
        let rows = cursor.newerRows(
            table: NyoraSyncSchema.category,
            rows: NyoraSyncRowReconciler.newestCategoryRows(selectedRows)
        )
        guard !rows.isEmpty else { return 0 }

        let changed: Int = await CoreDataManager.shared.container.performBackgroundTask { context in
            var changed = 0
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
            do {
                try context.save()
            } catch {
                context.rollback()
                return -1
            }
            return changed
        }
        guard changed >= 0 else { return 0 }
        cursor.record(table: NyoraSyncSchema.category, rows: rows)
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
        let count = try await upsert(table: "nyora_manga_category", rows: rows)
        cursor.record(table: NyoraSyncSchema.mangaCategory, rows: rows)
        return count
    }

    /// Pulls `nyora_manga_category` rows, adding/removing category links on library manga.
    /// Assignments to manga not yet in the library are skipped (the library pull, which
    /// runs first, materializes those entries).
    @discardableResult
    private func pullMangaCategories(_ session: PullSession) async throws -> Int {
        let rows = cursor.newerRows(
            table: NyoraSyncSchema.mangaCategory,
            rows: try await pull(NyoraSyncSchema.mangaCategory, session)
        )
        guard !rows.isEmpty else { return 0 }

        let mangaById = try await parents(for: Set(rows.compactMap { $0["manga_id"] as? String }), session)
        let installedSources = installedSourceIDs()
        let (changed, decided): (Int, [[String: Any]]) = await CoreDataManager.shared.container.performBackgroundTask { context in
            var changed = 0
            var decided: [[String: Any]] = []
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
                    decided.append(row)
                    if let cat = existingCategory {
                        libraryObject.removeFromCategories(cat)
                        changed += 1
                    }
                    continue
                }

                guard let cat = existingCategory else { continue }
                libraryObject.addToCategories(cat)
                decided.append(row)
                changed += 1
            }
            do {
                try context.save()
            } catch {
                context.rollback()
                return (0, [])
            }
            return (changed, decided)
        }
        cursor.record(table: NyoraSyncSchema.mangaCategory, rows: decided)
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
        let count = try await upsert(table: "nyora_source_prefs", rows: rows)
        cursor.record(table: NyoraSyncSchema.sourcePrefs, rows: rows)
        return count
    }

    /// Pulls `nyora_source_prefs`, merging remote pin state into the local browse pin list.
    @discardableResult
    private func pullSourcePrefs(_ session: PullSession) async throws -> Int {
        let rows = cursor.newerRows(
            table: NyoraSyncSchema.sourcePrefs,
            rows: try await pull(NyoraSyncSchema.sourcePrefs, session)
        )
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
        cursor.record(table: NyoraSyncSchema.sourcePrefs, rows: rows)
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
        let count = try await upsert(table: "nyora_manga_prefs", rows: rows)
        cursor.record(table: NyoraSyncSchema.mangaPrefs, rows: rows)
        return count
    }

    /// Pulls `nyora_manga_prefs`, applying the per-manga reading-mode override locally.
    @discardableResult
    private func pullMangaPrefs(_ session: PullSession) async throws -> Int {
        let rows = cursor.newerRows(
            table: NyoraSyncSchema.mangaPrefs,
            rows: try await pull(NyoraSyncSchema.mangaPrefs, session)
        )
        guard !rows.isEmpty else { return 0 }

        let mangaById = try await parents(for: Set(rows.compactMap { $0["manga_id"] as? String }), session)
        let installedSources = installedSourceIDs()
        var changed = 0
        var decided: [[String: Any]] = []
        for row in rows {
            guard
                let mid = row["manga_id"] as? String, !mid.isEmpty,
                let mode = row["reader_mode"] as? String, !mode.isEmpty
            else { continue }
            guard let location = Self.mangaLocation(id: mid, row: mangaById[mid], installedSources: installedSources) else { continue }
            let sourceId = location.sourceID
            let key = location.contentKey
            UserDefaults.standard.set(mode, forKey: Self.readingModeKey(sourceId: sourceId, mangaKey: key))
            decided.append(row)
            changed += 1
        }
        cursor.record(table: NyoraSyncSchema.mangaPrefs, rows: decided)
        return changed
    }

    // MARK: - Bookmarks push / pull

    /// Pushes page bookmarks (`NyoraBookmarkStore`) to `nyora_bookmark`, plus each bookmark's manga
    /// metadata to `nyora_manga`, so a saved page shows title/cover on any device.
    @discardableResult
    func pushBookmarks() async throws -> Int {
        let now = Self.iso.string(from: Date())
        let bookmarks = NyoraBookmarkStore.shared.bookmarks
        guard !bookmarks.isEmpty else { return 0 }
        let bookmarkIDs = await CoreDataManager.shared.container.performBackgroundTask { context in
            Self.resolveBookmarkIDs(localIDs: bookmarks.map(\.id), in: context)
        }

        var bookmarkRows: [[String: Any]] = []
        var mangaRowsByID: [String: [String: Any]] = [:]
        for bm in bookmarks {
            let mid = Self.mangaId(sourceId: bm.sourceId, mangaKey: bm.mangaId)
            let chapterID = Self.chapterId(
                sourceId: bm.sourceId,
                mangaKey: bm.mangaId,
                chapterKey: bm.chapterId
            )
            guard !mid.isEmpty, !chapterID.isEmpty,
                  let bookmarkID = bookmarkIDs[bm.id] else { continue }
            var row: [String: Any] = [
                "id": bookmarkID,
                "manga_id": mid,
                "page": bm.page,
                "scroll": 0,
                "note": bm.note ?? "",
                "image_url": bm.imageUrl ?? "",
                "percent": 0,
                "created_at": Self.iso.string(from: bm.createdAt),
                "updated_at": now
            ]
            row.merge(
                NyoraSyncChapterTransport.fields(
                    contentKey: bm.chapterId,
                    title: bm.chapterTitle ?? ""
                ),
                uniquingKeysWith: { _, portable in portable }
            )
            bookmarkRows.append(row)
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
        let mangaRows = mangaRowsByID.keys.sorted().compactMap { mangaRowsByID[$0] }
        let a = try await upsert(table: "nyora_manga", rows: mangaRows)
        let b = try await upsert(table: "nyora_bookmark", rows: bookmarkRows)
        cursor.record(table: NyoraSyncSchema.bookmark, rows: bookmarkRows)
        return max(a, b)
    }

    /// Pulls `nyora_bookmark` into the local store, resolving the source and title/cover, honoring
    /// soft-delete tombstones.
    @discardableResult
    private func pullBookmarks(_ session: PullSession) async throws -> Int {
        let selectedRows = try await pull(NyoraSyncSchema.bookmark, session)
        guard !selectedRows.isEmpty else { return 0 }
        let mangaById = try await parents(
            for: Set(selectedRows.compactMap { $0["manga_id"] as? String }),
            session
        )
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
        let rows = cursor.newerRows(
            table: NyoraSyncSchema.bookmark,
            rows: NyoraSyncRowReconciler.newestChapterRows(selectedRows, pageScoped: true)
        )
        guard !rows.isEmpty else { return 0 }

        var merged: [NyoraBookmark] = []
        var decided: [[String: Any]] = []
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
            guard let chapterId = NyoraSyncChapterTransport.nativeContentKey(
                wireID: wireChapterID,
                mangaID: mid,
                localChapterKeys: chapterKeys
            ) else { continue }
            let localId = "\(sourceId)\u{1}\(key)\u{1}\(chapterId)\u{1}\(page)"
            let portableID: String
            if let rawID = row["id"] as? String,
               let canonical = try? NyoraSyncPortableIdentity.bookmarkID(rawID) {
                portableID = canonical
            } else {
                portableID = NyoraBookmarkIdentity.stableIdentifier(localId)
            }
            bookmarkBindings[portableID] = localId
            decided.append(row)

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
                chapterTitle: rawTitle
            ))
            merged.append(NyoraBookmark(
                sourceId: sourceId,
                mangaId: key,
                mangaTitle: (mrow?["title"] as? String) ?? key,
                mangaCover: (mrow?["cover_url"] as? String) ?? (mrow?["large_cover_url"] as? String),
                chapterId: chapterId,
                chapterTitle: rawTitle.flatMap { $0.isEmpty ? nil : $0 },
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
        cursor.record(table: NyoraSyncSchema.bookmark, rows: decided)
        return merged.count
    }

    // MARK: - Library updates push / pull

    /// Local update state for every library manga with a canonical identity, keyed by manga id.
    /// See `NyoraUpdateLocalState` for how each `nyora_update` column maps to Core Data.
    private nonisolated static func localUpdateStates(
        context: NSManagedObjectContext
    ) -> [String: (state: NyoraUpdateLocalState, sourceKey: String, mangaKey: String)] {
        var unviewed: [String: Int] = [:]
        var newest: [String: Date] = [:]
        for update in CoreDataManager.shared.getUpdates(context: context) {
            let key = "\(update.sourceId ?? "")\u{1}\(update.mangaId ?? "")"
            if !update.viewed { unviewed[key, default: 0] += 1 }
            if let date = update.date { newest[key] = max(newest[key] ?? date, date) }
        }
        var states: [String: (state: NyoraUpdateLocalState, sourceKey: String, mangaKey: String)] = [:]
        for entry in CoreDataManager.shared.getLibraryManga(context: context) {
            guard let manga = entry.manga,
                  let sourceID = try? NyoraSyncIdentity.sourceID(manga.sourceId) else { continue }
            let mangaID = mangaId(sourceId: manga.sourceId, mangaKey: manga.id)
            guard !mangaID.isEmpty else { continue }
            // Sorted by sourceOrder: the first is the chapter the source lists first (its newest).
            let chapters = CoreDataManager.shared.getChapters(
                sourceId: manga.sourceId,
                mangaId: manga.id,
                context: context
            )
            let key = "\(manga.sourceId)\u{1}\(manga.id)"
            states[mangaID] = (
                NyoraUpdateLocalState(
                    mangaID: mangaID,
                    sourceID: sourceID,
                    chapterCount: chapters.count,
                    unviewedCount: unviewed[key] ?? 0,
                    latestChapterTitle: chapters.first?.title,
                    lastUpdated: entry.lastUpdated,
                    newestUpdateAt: newest[key]
                ),
                manga.sourceId,
                manga.id
            )
        }
        return states
    }

    /// Pushes each refreshed library manga's update state to `nyora_update`. The row's
    /// `updated_at` is the local state's own clock, not "now", so the server's LWW keeps whichever
    /// device last saw new chapters.
    @discardableResult
    func pushUpdates() async throws -> Int {
        let rows: [[String: Any]] = await CoreDataManager.shared.container.performBackgroundTask { context in
            let states = Self.localUpdateStates(context: context)
            return states.keys.sorted().compactMap { id in states[id].flatMap { NyoraUpdateSync.row($0.state) } }
        }
        return try await upsert(table: NyoraSyncSchema.update, rows: rows)
    }

    /// Pulls `nyora_update` rows and applies the one column iOS can represent: a newer remote row
    /// with no new chapters means they were seen on another device, so the local ones are marked
    /// viewed. Counts and titles are not materialised (see `NyoraUpdateSync.action`).
    @discardableResult
    private func pullUpdates(_ session: PullSession) async throws -> Int {
        let rows = try await pull(NyoraSyncSchema.update, session)
        guard !rows.isEmpty else { return 0 }
        let viewed: [MangaUpdateItem] = await CoreDataManager.shared.container.performBackgroundTask { context in
            let states = Self.localUpdateStates(context: context)
            var viewed: [MangaUpdateItem] = []
            for row in NyoraSyncRowReconciler.newestRows(rows, logicalKey: { $0["manga_id"] as? String }) {
                guard let id = row["manga_id"] as? String, let local = states[id],
                      NyoraUpdateSync.action(remote: row, local: local.state) == .markViewed else { continue }
                viewed += CoreDataManager.shared.setMangaUpdatesViewed(
                    sourceId: local.sourceKey,
                    mangaId: local.mangaKey,
                    context: context
                ).map { $0.toItem() }
            }
            return viewed
        }
        if !viewed.isEmpty {
            NotificationCenter.default.post(name: NSNotification.Name("mangaUpdatesViewed"), object: viewed)
        }
        return viewed.count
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

        // Incremental pull: rows changed since the stored watermark (minus the overlap), or
        // everything on first sync / account change / corrupt watermark / new sources / daily.
        let account = NyoraSyncCursor.accountKey(email: email)
        let sources = installedSourceIDs()
        let pullStartedAt = Date()
        let session = PullSession(since: cursor.since(account: account, serverNow: serverNow, sources: sources))

        pulled += try await pullLibrary(session)
        pulled += try await pullCategories(session)
        pulled += try await pullMangaCategories(session)
        pulled += try await pullHistory(session)
        pulled += try await pullBookmarks(session)
        pulled += try await pullSourcePrefs(session)
        pulled += try await pullMangaPrefs(session)
        pulled += try await pullTracking(session)
        pulled += try await pullUpdates(session)

        // Only a pull that fully succeeded advances the watermark. It is the instant the pull
        // began, on the server clock (offset measured from the responses just received).
        cursor.commit(
            account: account,
            pullStartedAt: pullStartedAt.addingTimeInterval(serverClockOffset),
            wasFullPull: session.since == nil,
            sources: sources
        )

        pushed += try await pushLibrary()
        pushed += try await pushCategories()
        pushed += try await pushMangaCategories()
        pushed += try await pushHistory()
        pushed += try await pushBookmarks()
        pushed += try await pushSourcePrefs()
        pushed += try await pushMangaPrefs()
        pushed += try await pushTracking()
        pushed += try await pushUpdates()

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
