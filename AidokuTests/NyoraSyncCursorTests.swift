import Foundation
import XCTest
@testable import Aidoku

/// Incremental pull watermark, applied-version ledger, LWW apply and the nyora_update mapping
/// (iOS/Sync/NyoraSyncCursor.swift). Pure logic over an isolated UserDefaults suite; no network.
final class NyoraSyncCursorTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var cursor: NyoraSyncCursor!
    private let sources: Set<String> = ["data:mangadex", "data:comick"]

    override func setUp() {
        super.setUp()
        suiteName = "NyoraSyncCursorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        cursor = NyoraSyncCursor(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func date(_ iso: String) -> Date { NyoraSyncTimestamp.parse(iso)! }

    // MARK: Watermark

    func testFirstSyncIsAFullPull() {
        XCTAssertNil(cursor.since(account: "a@x.io", serverNow: Date(), sources: sources))
    }

    func testWatermarkPersistsAndIsRewoundByTheOverlap() {
        let start = date("2026-11-30T10:00:00Z")
        cursor.commit(account: "a@x.io", pullStartedAt: start, wasFullPull: true, sources: sources)

        // A fresh cursor over the same store sees the persisted watermark.
        let reloaded = NyoraSyncCursor(defaults: defaults)
        XCTAssertEqual(reloaded.watermark, start)
        XCTAssertEqual(
            reloaded.since(account: "a@x.io", serverNow: date("2026-11-30T10:10:00Z"), sources: sources),
            "2026-11-30T09:55:00.000Z"
        )
        XCTAssertEqual(NyoraSyncCursor.overlap, 300)
    }

    func testIncrementalCommitAdvancesTheWatermarkButNotTheFullPullClock() {
        cursor.commit(account: "a@x.io", pullStartedAt: date("2026-11-30T10:00:00Z"), wasFullPull: true, sources: sources)
        cursor.commit(account: "a@x.io", pullStartedAt: date("2026-11-30T12:00:00Z"), wasFullPull: false, sources: sources)
        XCTAssertEqual(
            cursor.since(account: "a@x.io", serverNow: date("2026-11-30T12:01:00Z"), sources: sources),
            "2026-11-30T11:55:00.000Z"
        )
        // 24h after the last full pull, the next one is full again.
        XCTAssertNil(cursor.since(account: "a@x.io", serverNow: date("2026-12-01T10:00:01Z"), sources: sources))
    }

    func testMissingOrCorruptWatermarkMeansFullPull() {
        cursor.commit(account: "a@x.io", pullStartedAt: date("2026-11-30T10:00:00Z"), wasFullPull: true, sources: sources)
        defaults.set("not a date", forKey: "nyora.sync.cursor.watermark")
        XCTAssertNil(cursor.since(account: "a@x.io", serverNow: date("2026-11-30T10:05:00Z"), sources: sources))

        defaults.removeObject(forKey: "nyora.sync.cursor.watermark")
        XCTAssertNil(cursor.since(account: "a@x.io", serverNow: date("2026-11-30T10:05:00Z"), sources: sources))

        // A watermark well in the server's future is corrupt, not a reason to skip rows.
        cursor.commit(account: "a@x.io", pullStartedAt: date("2026-12-30T10:00:00Z"), wasFullPull: true, sources: sources)
        XCTAssertNil(cursor.since(account: "a@x.io", serverNow: date("2026-11-30T10:05:00Z"), sources: sources))
    }

    func testNewlyInstalledSourceForcesAFullPull() {
        cursor.commit(account: "a@x.io", pullStartedAt: date("2026-11-30T10:00:00Z"), wasFullPull: true, sources: sources)
        XCTAssertNil(cursor.since(
            account: "a@x.io",
            serverNow: date("2026-11-30T10:05:00Z"),
            sources: sources.union(["data:asura"])
        ))
    }

    // MARK: Reset

    func testAccountChangeResetsWatermarkAndLedger() {
        cursor.bind(account: NyoraSyncCursor.accountKey(email: " A@X.io "))
        cursor.commit(account: "a@x.io", pullStartedAt: date("2026-11-30T10:00:00Z"), wasFullPull: true, sources: sources)
        cursor.record(table: NyoraSyncSchema.sourcePrefs, rows: [["source_id": "data:mangadex", "updated_at": "2026-11-30T10:00:00Z"]])
        XCTAssertNotNil(cursor.since(account: "a@x.io", serverNow: date("2026-11-30T10:05:00Z"), sources: sources))

        // Another account never pulls incrementally from a's watermark...
        XCTAssertNil(cursor.since(account: "b@x.io", serverNow: date("2026-11-30T10:05:00Z"), sources: sources))
        // ...and signing in as it drops both the watermark and the applied versions.
        cursor.bind(account: "b@x.io")
        XCTAssertNil(cursor.watermark)
        XCTAssertNil(cursor.appliedVersion(table: NyoraSyncSchema.sourcePrefs, row: ["source_id": "data:mangadex"]))
        XCTAssertEqual(cursor.account, "b@x.io")

        // Re-binding the same account keeps state.
        cursor.commit(account: "b@x.io", pullStartedAt: date("2026-11-30T10:00:00Z"), wasFullPull: true, sources: sources)
        cursor.bind(account: "b@x.io")
        XCTAssertNotNil(cursor.watermark)
    }

    func testSignOutResetClearsEverything() {
        cursor.commit(account: "a@x.io", pullStartedAt: date("2026-11-30T10:00:00Z"), wasFullPull: true, sources: sources)
        cursor.record(table: NyoraSyncSchema.favourite, rows: [["manga_id": "m1", "updated_at": "2026-11-30T10:00:00Z"]])
        cursor.reset()
        XCTAssertNil(cursor.account)
        XCTAssertNil(cursor.watermark)
        XCTAssertNil(cursor.appliedVersion(table: NyoraSyncSchema.favourite, row: ["manga_id": "m1"]))
        XCTAssertNil(cursor.since(account: "a@x.io", serverNow: date("2026-11-30T10:05:00Z"), sources: sources))
    }

    // MARK: LWW apply

    func testOlderOrEqualRemoteRowDoesNotOverwriteNewerLocalState() {
        let local = date("2026-11-30T10:00:00.500Z")
        XCTAssertFalse(NyoraSyncLWW.remoteWins(["updated_at": "2026-11-30T09:59:00Z"], localUpdatedAt: local))
        XCTAssertFalse(NyoraSyncLWW.remoteWins(["updated_at": "2026-11-30T10:00:00.500Z"], localUpdatedAt: local))
        // Same instant spelled differently is still equal, so it does not win.
        XCTAssertFalse(NyoraSyncLWW.remoteWins(["updated_at": "2026-11-30T10:00:00.5+00:00"], localUpdatedAt: local))
        XCTAssertTrue(NyoraSyncLWW.remoteWins(["updated_at": "2026-11-30T10:00:01Z"], localUpdatedAt: local))
        XCTAssertTrue(NyoraSyncLWW.remoteWins(["updated_at": "2026-11-30T09:00:00Z"], localUpdatedAt: nil))
        // A tombstone is as new as its deleted_at.
        XCTAssertTrue(NyoraSyncLWW.remoteWins(
            ["updated_at": "2026-11-30T09:00:00Z", "deleted_at": "2026-11-30T11:00:00Z"],
            localUpdatedAt: local
        ))
        // An unreadable remote clock never beats a local one.
        XCTAssertFalse(NyoraSyncLWW.remoteWins(["updated_at": "garbage"], localUpdatedAt: local))
    }

    func testLedgerSkipsRowsAlreadyPushedOrApplied() {
        let table = NyoraSyncSchema.sourcePrefs
        cursor.record(table: table, rows: [["source_id": "data:mangadex", "is_pinned": true, "updated_at": "2026-11-30T10:00:00Z"]])

        let ownEcho: [String: Any] = ["source_id": "data:mangadex", "is_pinned": true, "updated_at": "2026-11-30T10:00:00.000Z"]
        let older: [String: Any] = ["source_id": "data:mangadex", "is_pinned": false, "updated_at": "2026-11-30T09:00:00Z"]
        let newer: [String: Any] = ["source_id": "data:mangadex", "is_pinned": false, "updated_at": "2026-11-30T11:00:00Z"]
        let unseen: [String: Any] = ["source_id": "data:comick", "is_pinned": true, "updated_at": "2026-11-30T08:00:00Z"]

        let fresh = cursor.newerRows(table: table, rows: [ownEcho, older, newer, unseen])
        XCTAssertEqual(fresh.map { $0["updated_at"] as? String }, ["2026-11-30T11:00:00Z", "2026-11-30T08:00:00Z"])

        // Recording never lowers a version.
        cursor.record(table: table, rows: [newer])
        cursor.record(table: table, rows: [older])
        XCTAssertEqual(cursor.appliedVersion(table: table, row: newer), "2026-11-30T11:00:00.000Z")
    }

    func testLedgerKeysUseTheSchemaKeyColumns() {
        XCTAssertEqual(
            NyoraSyncCursor.rowKey(table: NyoraSyncSchema.mangaCategory, row: ["manga_id": "m", "category_id": "c"]),
            "m\u{1}c"
        )
        XCTAssertNil(NyoraSyncCursor.rowKey(table: NyoraSyncSchema.mangaCategory, row: ["manga_id": "m"]))
        XCTAssertEqual(NyoraSyncCursor.rowKey(table: NyoraSyncSchema.update, row: ["manga_id": "m"]), "m")
    }

    // MARK: nyora_update mapping

    private func state(
        unviewed: Int = 2,
        lastUpdated: Date? = nil,
        newestUpdateAt: Date? = nil
    ) -> NyoraUpdateLocalState {
        NyoraUpdateLocalState(
            mangaID: "m1",
            sourceID: "data:mangadex",
            chapterCount: 120,
            unviewedCount: unviewed,
            latestChapterTitle: "Chapter 120",
            lastUpdated: lastUpdated,
            newestUpdateAt: newestUpdateAt
        )
    }

    func testLocalUpdateStateMapsToAnUpdateRow() throws {
        let row = try XCTUnwrap(NyoraUpdateSync.row(state(
            lastUpdated: date("2026-11-30T08:00:00Z"),
            newestUpdateAt: date("2026-11-30T08:00:05Z")
        )))
        XCTAssertEqual(row["manga_id"] as? String, "m1")
        XCTAssertEqual(row["source_id"] as? String, "data:mangadex")
        XCTAssertEqual(row["last_chapter_count"] as? Int, 120)
        XCTAssertEqual(row["new_chapters_count"] as? Int, 2)
        XCTAssertEqual(row["latest_chapter_title"] as? String, "Chapter 120")
        XCTAssertEqual(row["last_synced_at"] as? String, "2026-11-30T08:00:00.000Z")
        XCTAssertEqual(row["updated_at"] as? String, "2026-11-30T08:00:05.000Z")
        // Every emitted column is a nyora_update column.
        let columns = try XCTUnwrap(NyoraSyncSchema.table(NyoraSyncSchema.update)).columns
        XCTAssertEqual(Set(row.keys), Set(columns))
    }

    func testNeverRefreshedMangaHasNoUpdateRow() {
        // Core Data's default "never" date (1970-01-01T06:00Z) does not count as a refresh.
        let coreDataDefault = Date(timeIntervalSinceReferenceDate: -978_285_600)
        XCTAssertNil(NyoraUpdateSync.row(state(lastUpdated: coreDataDefault)))
        XCTAssertNil(NyoraUpdateSync.row(state()))
        let noTitle = NyoraUpdateSync.row(NyoraUpdateLocalState(
            mangaID: "m1",
            sourceID: "data:mangadex",
            chapterCount: 0,
            unviewedCount: 0,
            latestChapterTitle: nil,
            lastUpdated: date("2026-11-30T08:00:00Z"),
            newestUpdateAt: nil
        ))
        XCTAssertEqual(noTitle?["latest_chapter_title"] as? String, "")
        XCTAssertEqual(noTitle?["new_chapters_count"] as? Int, 0)
    }

    func testNewerRemoteRowWithNothingNewMarksLocalUpdatesViewed() {
        let local = state(lastUpdated: date("2026-11-30T08:00:00Z"), newestUpdateAt: date("2026-11-30T08:00:00Z"))
        let seenLater: [String: Any] = ["manga_id": "m1", "new_chapters_count": 0, "updated_at": "2026-11-30T09:00:00Z"]
        XCTAssertEqual(NyoraUpdateSync.action(remote: seenLater, local: local), .markViewed)
    }

    func testRemoteUpdateRowNeverOverridesNewerOrUnrepresentableLocalState() {
        let local = state(lastUpdated: date("2026-11-30T08:00:00Z"), newestUpdateAt: date("2026-11-30T10:00:00Z"))
        // Older than the newest local update: those chapters were not seen elsewhere.
        XCTAssertEqual(NyoraUpdateSync.action(
            remote: ["manga_id": "m1", "new_chapters_count": 0, "updated_at": "2026-11-30T09:00:00Z"],
            local: local
        ), .none)
        // Equal (our own row echoed back) does not win either.
        XCTAssertEqual(NyoraUpdateSync.action(
            remote: ["manga_id": "m1", "new_chapters_count": 0, "updated_at": "2026-11-30T10:00:00.000Z"],
            local: local
        ), .none)
        // A non-zero remote count cannot be materialised into chapters, so it is not applied.
        XCTAssertEqual(NyoraUpdateSync.action(
            remote: ["manga_id": "m1", "new_chapters_count": 3, "updated_at": "2026-11-30T11:00:00Z"],
            local: local
        ), .none)
        // Nothing unviewed locally, or no local manga: nothing to do.
        XCTAssertEqual(NyoraUpdateSync.action(
            remote: ["manga_id": "m1", "new_chapters_count": 0, "updated_at": "2026-11-30T11:00:00Z"],
            local: state(unviewed: 0, lastUpdated: date("2026-11-30T08:00:00Z"))
        ), .none)
        XCTAssertEqual(NyoraUpdateSync.action(
            remote: ["manga_id": "m1", "new_chapters_count": 0, "updated_at": "2026-11-30T11:00:00Z"],
            local: nil
        ), .none)
    }

    func testHttpDateParsesTheServerClock() {
        XCTAssertEqual(
            NyoraSyncTimestamp.httpDate("Mon, 30 Nov 2026 10:00:00 GMT"),
            date("2026-11-30T10:00:00Z")
        )
        XCTAssertNil(NyoraSyncTimestamp.httpDate("yesterday"))
    }
}
