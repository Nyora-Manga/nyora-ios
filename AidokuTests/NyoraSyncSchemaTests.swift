import XCTest
@testable import Aidoku

/// The generated sync contract (iOS/Sync/NyoraSyncSchema.swift, from nyora-engine's
/// nyora-sync.schema.json). `nyora-engine sync check` lints NyoraSyncClient.swift against the same
/// schema; this pins the parts the app reads at runtime.
final class NyoraSyncSchemaTests: XCTestCase {
    func testEveryTableHasAKeyAndTheLWWClock() {
        XCTAssertEqual(NyoraSyncSchema.tables.first?.name, NyoraSyncSchema.manga, "manga parents are pushed first")
        for table in NyoraSyncSchema.tables {
            XCTAssertFalse(table.key.isEmpty, table.name)
            XCTAssertTrue(table.columns.contains("updated_at"), table.name)
            XCTAssertEqual(table.tombstone, table.columns.contains("deleted_at"), table.name)
        }
    }

    func testMalReReadingIsReadingWithIsRereading() {
        XCTAssertEqual(NyoraTrackingStatus.fromMal("reading"), .reading)
        XCTAssertEqual(NyoraTrackingStatus.fromMal("reading", rereading: true), .reReading)
        XCTAssertEqual(NyoraTrackingStatus.reReading.anilist, "REPEATING")
        XCTAssertEqual(NyoraTrackingStatus.fromSync("paused"), .onHold)
    }

    func testLastWriteWinsMatchesTheServer() {
        XCTAssertTrue(NyoraSyncSchema.supersedes(incomingUpdatedAt: "2026-01-02T00:00:00Z", existingUpdatedAt: "2026-01-01T00:00:00Z"))
        XCTAssertFalse(NyoraSyncSchema.supersedes(incomingUpdatedAt: "2026-01-01T00:00:00Z", existingUpdatedAt: "2026-01-01T00:00:00Z"))
    }
}
