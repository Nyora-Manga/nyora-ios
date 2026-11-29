//
//  NyoraSyncCursor.swift
//  Aidoku (iOS) — Nyora fork
//
//  Pure, network-free pieces of the incremental cloud sync: the per-account pull
//  watermark, the per-row last-write-wins ledger, timestamp normalisation, and the
//  mapping between the local library-update state and `nyora_update` rows.
//

import Foundation

/// ISO-8601 parsing and the one canonical spelling used for every LWW comparison.
/// `NyoraSyncSchema.supersedes` compares strings, so both sides must share a format.
enum NyoraSyncTimestamp {
    static func parse(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }

    /// `yyyy-MM-ddTHH:mm:ss.SSSZ` in UTC (the spelling JavaScript's toISOString uses).
    static func canonical(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    static func normalized(_ value: String?) -> String? { parse(value).map(canonical) }

    /// The instant an HTTP `Date` header names (RFC 1123), used to measure the server clock.
    static func httpDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}

/// Last-write-wins between a pulled row and local state, on the server's own rule.
enum NyoraSyncLWW {
    /// A remote row's clock: its updated_at, or for a tombstone the later of updated_at/deleted_at.
    static func remoteClock(_ row: [String: Any]) -> Date? {
        [row["updated_at"] as? String, row["deleted_at"] as? String]
            .compactMap { NyoraSyncTimestamp.parse($0) }
            .max()
    }

    /// True when the remote row is strictly newer than the local clock (no local clock: remote wins).
    static func remoteWins(_ row: [String: Any], localUpdatedAt: Date?) -> Bool {
        NyoraSyncSchema.supersedes(
            incomingUpdatedAt: remoteClock(row).map(NyoraSyncTimestamp.canonical),
            existingUpdatedAt: localUpdatedAt.map(NyoraSyncTimestamp.canonical)
        )
    }
}

/// Per-account sync state kept in `UserDefaults`:
/// - the pull watermark (server-clock instant the last successful pull began), and
/// - an applied-version ledger: per table and row key, the newest `updated_at` this device has
///   already pushed or applied. Tables whose local objects carry no timestamp use it so an
///   older (or our own, re-pulled) row never overwrites a local edit made since.
///
/// Everything is dropped when the account changes or the user signs out.
struct NyoraSyncCursor {
    /// Rows written while a pull runs, or by a device whose clock lags a little, are still caught.
    static let overlap: TimeInterval = 5 * 60
    /// A full pull at least this often makes any too-far-forward watermark self-healing.
    static let fullPullEvery: TimeInterval = 24 * 60 * 60
    /// A stored watermark further than this ahead of the server clock is treated as corrupt.
    static let futureSlack: TimeInterval = 60 * 60

    private enum Keys {
        static let account = "nyora.sync.cursor.account"
        static let watermark = "nyora.sync.cursor.watermark"
        static let fullPullAt = "nyora.sync.cursor.fullPullAt"
        static let sources = "nyora.sync.cursor.sources"
        static let ledgerPrefix = "nyora.sync.ledger."
    }

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The account a watermark belongs to: the sign-in email, normalised.
    static func accountKey(email: String?) -> String? {
        guard let email else { return nil }
        let key = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return key.isEmpty ? nil : key
    }

    var account: String? { defaults.string(forKey: Keys.account) }
    var watermark: Date? { NyoraSyncTimestamp.parse(defaults.string(forKey: Keys.watermark)) }

    /// Binds the cursor to `account`, discarding every watermark and ledger entry if it differs.
    func bind(account: String?) {
        guard let account else { reset(); return }
        if self.account != account {
            reset()
            defaults.set(account, forKey: Keys.account)
        }
    }

    func reset() {
        for key in [Keys.account, Keys.watermark, Keys.fullPullAt, Keys.sources] {
            defaults.removeObject(forKey: key)
        }
        for table in NyoraSyncSchema.tables {
            defaults.removeObject(forKey: Keys.ledgerPrefix + table.name)
        }
    }

    /// Order-independent fingerprint of the installed sources. Rows for a source that was not
    /// installed are skipped (not applied, not recorded), so installing one forces a full pull.
    static func sourcesFingerprint(_ sources: Set<String>) -> String {
        sources.sorted().joined(separator: "\n")
    }

    /// The `since` to pull with, or nil for a full pull: first sync, another account's or a
    /// missing/corrupt watermark, changed installed sources, or a full pull due.
    func since(account: String?, serverNow: Date, sources: Set<String>) -> String? {
        guard let account, self.account == account,
              defaults.string(forKey: Keys.sources) == Self.sourcesFingerprint(sources),
              let watermark,
              watermark <= serverNow.addingTimeInterval(Self.futureSlack),
              let fullPullAt = NyoraSyncTimestamp.parse(defaults.string(forKey: Keys.fullPullAt))
        else { return nil }
        let age = serverNow.timeIntervalSince(fullPullAt)
        guard age >= 0, age < Self.fullPullEvery else { return nil }
        return NyoraSyncTimestamp.canonical(watermark.addingTimeInterval(-Self.overlap))
    }

    /// Records a pull that fully succeeded. `pullStartedAt` is on the server clock.
    func commit(account: String?, pullStartedAt: Date, wasFullPull: Bool, sources: Set<String>) {
        guard let account else { return }
        bind(account: account)
        let stamp = NyoraSyncTimestamp.canonical(pullStartedAt)
        defaults.set(stamp, forKey: Keys.watermark)
        defaults.set(Self.sourcesFingerprint(sources), forKey: Keys.sources)
        if wasFullPull { defaults.set(stamp, forKey: Keys.fullPullAt) }
    }

    // MARK: Applied-version ledger

    /// The row's key under the generated contract (`NyoraSyncSchema` key columns), or nil.
    static func rowKey(table: String, row: [String: Any]) -> String? {
        guard let columns = NyoraSyncSchema.table(table)?.key else { return nil }
        var parts: [String] = []
        for column in columns {
            switch row[column] {
                case let value as String where !value.isEmpty: parts.append(value)
                case let value as NSNumber: parts.append(value.stringValue)
                default: return nil
            }
        }
        return parts.joined(separator: "\u{1}")
    }

    private func ledger(_ table: String) -> [String: String] {
        defaults.dictionary(forKey: Keys.ledgerPrefix + table) as? [String: String] ?? [:]
    }

    /// The newest version of this row already pushed or applied here.
    func appliedVersion(table: String, row: [String: Any]) -> String? {
        Self.rowKey(table: table, row: row).flatMap { ledger(table)[$0] }
    }

    /// True when the pulled row is newer than anything this device has already pushed or applied.
    func isNewer(table: String, row: [String: Any]) -> Bool {
        NyoraSyncSchema.supersedes(
            incomingUpdatedAt: NyoraSyncLWW.remoteClock(row).map(NyoraSyncTimestamp.canonical),
            existingUpdatedAt: appliedVersion(table: table, row: row)
        )
    }

    func newerRows(table: String, rows: [[String: Any]]) -> [[String: Any]] {
        rows.filter { isNewer(table: table, row: $0) }
    }

    /// Raises each row's ledger entry to its clock (never lowers it).
    func record(table: String, rows: [[String: Any]]) {
        guard !rows.isEmpty else { return }
        var entries = ledger(table)
        for row in rows {
            guard let key = Self.rowKey(table: table, row: row),
                  let clock = NyoraSyncLWW.remoteClock(row).map(NyoraSyncTimestamp.canonical) else { continue }
            if NyoraSyncSchema.supersedes(incomingUpdatedAt: clock, existingUpdatedAt: entries[key]) {
                entries[key] = clock
            }
        }
        defaults.set(entries, forKey: Keys.ledgerPrefix + table)
    }
}

/// Library-update state for one library manga, as iOS keeps it in Core Data.
///
/// Mapping to `nyora_update`:
/// - `last_chapter_count`  = chapters stored for the manga (`Chapter` rows).
/// - `new_chapters_count`  = unviewed `MangaUpdate` rows for the manga.
/// - `latest_chapter_title` = title of the chapter the source lists first (lowest `sourceOrder`).
/// - `last_synced_at`      = `LibraryManga.lastUpdated`, the last refresh that changed the entry.
///   iOS keeps no "checked, nothing new" time, so that is the closest local concept.
/// - `updated_at`          = the later of `lastUpdated` and the newest `MangaUpdate.date`.
///   Marking updates viewed has no timestamp on iOS, so a view alone does not advance it.
struct NyoraUpdateLocalState: Equatable {
    let mangaID: String
    let sourceID: String
    let chapterCount: Int
    let unviewedCount: Int
    let latestChapterTitle: String?
    let lastUpdated: Date?
    let newestUpdateAt: Date?

    /// Core Data's default for the never-set dates is 1970-01-01T06:00Z; treat anything that
    /// early as "never".
    static func meaningful(_ date: Date?) -> Date? {
        guard let date, date.timeIntervalSince1970 > 86_400 else { return nil }
        return date
    }

    var clock: Date? {
        [Self.meaningful(lastUpdated), Self.meaningful(newestUpdateAt)].compactMap { $0 }.max()
    }
}

enum NyoraUpdateSync {
    /// The `nyora_update` row for a local state, or nil when the manga has never been refreshed.
    static func row(_ state: NyoraUpdateLocalState) -> [String: Any]? {
        guard let clock = state.clock, !state.mangaID.isEmpty, !state.sourceID.isEmpty else { return nil }
        let lastSynced = NyoraUpdateLocalState.meaningful(state.lastUpdated) ?? clock
        return [
            "manga_id": state.mangaID,
            "source_id": state.sourceID,
            "last_chapter_count": state.chapterCount,
            "new_chapters_count": state.unviewedCount,
            "latest_chapter_title": state.latestChapterTitle ?? "",
            "last_synced_at": NyoraSyncTimestamp.canonical(lastSynced),
            "updated_at": NyoraSyncTimestamp.canonical(clock)
        ]
    }

    enum Action: Equatable {
        /// Leave local state alone.
        case none
        /// Another device saw every new chapter after the newest local update: mark ours viewed.
        case markViewed
    }

    /// What a pulled row means for local state. Only "seen elsewhere" has a local equivalent:
    /// iOS cannot create chapter or update rows from a count or a title, so a remote
    /// `last_chapter_count`, `latest_chapter_title` or non-zero `new_chapters_count` is not applied.
    static func action(remote row: [String: Any], local: NyoraUpdateLocalState?) -> Action {
        guard let local, local.unviewedCount > 0,
              NyoraSyncLWW.remoteWins(row, localUpdatedAt: local.clock),
              (row["new_chapters_count"] as? NSNumber)?.intValue == 0 else { return .none }
        return .markViewed
    }
}
