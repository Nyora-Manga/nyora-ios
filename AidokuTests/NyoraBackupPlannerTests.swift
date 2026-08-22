import Testing
@testable import Aidoku

@Suite("Nyora backup pure restore planner")
struct NyoraBackupPlannerTests {
    @Test("Merge uses LWW including tombstones, reports counts, and remains pure")
    func mergeLWWAndPurity() throws {
        var current = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        current.categories[0].title = "Local"
        current.categories[0].updatedAt = "2026-08-20T10:00:00.000Z"
        current.history[0].page = 91
        current.history[0].percent = 0.95
        current.history[0].updatedAt = "2026-08-20T10:00:00.000Z"
        current.bookmarks[0].note = "keep"
        current.bookmarks[0].updatedAt = "2026-08-22T10:00:00.000Z"

        var incoming = try snapshot(archiveID: "22222222-2222-2222-2222-222222222222")
        incoming.categories[0].title = "Archive"
        incoming.categories[0].updatedAt = "2026-08-21T10:00:00.000Z"
        incoming.history[0].page = 0
        incoming.history[0].percent = 0
        incoming.history[0].updatedAt = "2026-08-21T10:00:00.000Z"
        incoming.bookmarks[0].note = "deleted"
        incoming.bookmarks[0].updatedAt = "2026-08-19T10:00:00.000Z"
        incoming.bookmarks[0].deletedAt = "2026-08-23T10:00:00.000Z"
        let currentBefore = current
        let incomingBefore = incoming

        let plan = try NyoraBackupPlanner.plan(
            current: current,
            incoming: incoming,
            mode: .merge,
            availableSourceIDs: []
        )

        #expect(current == currentBefore)
        #expect(incoming == incomingBefore)
        #expect(plan.preview.categories[0].title == "Archive")
        #expect(plan.preview.history[0].page == 0)
        #expect(plan.preview.history[0].percent == 0)
        #expect(plan.preview.bookmarks[0].deletedAt == "2026-08-23T10:00:00.000Z")
        #expect(plan.unresolvedSources == [sourceID])
        #expect(plan.sections["categories"]?.updates == 1)
        #expect(plan.sections["bookmarks"]?.deletions == 1)
        #expect(plan.warnings.count == 1)
    }

    @Test("Equal clocks use archive ID tie-break and output stable ID ordering")
    func archiveTieBreak() throws {
        var current = try snapshot(archiveID: "ffffffff-ffff-ffff-ffff-ffffffffffff")
        current.categories[0].title = "Current wins"
        var incoming = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        incoming.categories[0].title = "Incoming loses"
        incoming.categories.append(.init(
            id: secondCategoryID,
            title: "Second",
            sortOrder: 1,
            updatedAt: timestamp
        ))

        let localWins = try NyoraBackupPlanner.plan(
            current: current,
            incoming: incoming,
            mode: .merge,
            availableSourceIDs: [sourceID]
        )
        #expect(localWins.preview.categories.first { $0.id == categoryID }?.title == "Current wins")
        #expect(localWins.preview.categories.map(\.id) == [categoryID, secondCategoryID].sorted())

        incoming.archiveID = "ffffffff-ffff-ffff-ffff-ffffffffffff"
        current.archiveID = "11111111-1111-1111-1111-111111111111"
        let incomingWins = try NyoraBackupPlanner.plan(
            current: current,
            incoming: incoming,
            mode: .merge,
            availableSourceIDs: [sourceID]
        )
        #expect(incomingWins.preview.categories.first { $0.id == categoryID }?.title == "Incoming loses")
    }

    @Test("Replace exactly targets incoming portable state and reports removals")
    func replace() throws {
        var current = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        current.bookmarks.append(.init(
            id: secondBookmarkID,
            mangaID: mangaID,
            updatedAt: timestamp
        ))
        var incoming = try snapshot(archiveID: "22222222-2222-2222-2222-222222222222")
        incoming.bookmarks = []

        let plan = try NyoraBackupPlanner.plan(
            current: current,
            incoming: incoming,
            mode: .replace,
            availableSourceIDs: [sourceID]
        )

        #expect(plan.mode == .replace)
        #expect(plan.preview == incoming)
        #expect(plan.sections["bookmarks"]?.deletions == 2)
        #expect(plan.unresolvedSources.isEmpty)
    }

    @Test("Section summaries distinguish additions, updates, deletions, and unchanged")
    func sectionCounts() throws {
        var current = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        current.categories.append(.init(id: secondCategoryID, title: "Remove", sortOrder: 1, updatedAt: timestamp))
        current.preferences = [
            .init(key: "unchanged", value: .boolean(true), updatedAt: timestamp),
            .init(key: "updated", value: .string("old"), updatedAt: timestamp),
        ]
        var incoming = try snapshot(archiveID: "22222222-2222-2222-2222-222222222222")
        incoming.preferences = [
            .init(key: "unchanged", value: .boolean(true), updatedAt: timestamp),
            .init(key: "updated", value: .string("new"), updatedAt: newerTimestamp),
            .init(key: "added", value: .number(1), updatedAt: timestamp),
        ]

        let plan = try NyoraBackupPlanner.plan(
            current: current,
            incoming: incoming,
            mode: .replace,
            availableSourceIDs: [sourceID]
        )
        #expect(plan.sections["categories"] == .init(additions: 0, updates: 0, deletions: 1, unchanged: 1))
        #expect(plan.sections["preferences"] == .init(additions: 1, updates: 1, deletions: 0, unchanged: 1))
    }
}

@Suite("Nyora backup pure live reconciliation")
struct NyoraBackupReconcilerTests {
    @Test("Unchanged materialized rows retain exact durable DTO fields and clocks")
    func unchangedPreservesDurableDTO() throws {
        var durable = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        durable.manga[0].description = "Portable description"
        durable.manga[0].author = "Portable author"
        durable.manga[0].genres = ["Drama", "Art"]
        let baseline = structuralProjection(durable)

        let result = try NyoraBackupReconciler.reconcile(
            durable: durable,
            live: baseline,
            baseline: baseline,
            observedAt: newerTimestamp
        )

        #expect(result == durable)
    }

    @Test("Structural live edits get observation clock without dropping archive-only fields")
    func liveOverlayPreservesDurableFields() throws {
        var durable = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        durable.sources[0].preferences = ["quality": .string("high")]
        durable.manga[0].description = "Portable description"
        durable.manga[0].author = "Portable author"
        durable.manga[0].artist = "Portable artist"
        durable.manga[0].genres = ["Drama", "Art"]
        durable.manga[0].coverURL = "https://example.test/cover.jpg"
        durable.chapters[0].uploadedAt = "2020-01-01T00:00:00.000Z"
        durable.library[0].updatePolicy = "always"
        durable.history[0].readDurationSeconds = 42
        let baseline = structuralProjection(durable)
        var live = baseline
        live.sources[0].pinned = true
        live.manga[0].title = "Locally renamed"
        live.chapters[0].name = "Locally renamed chapter"
        live.library[0].categoryIDs = []
        live.history[0].page = 9

        let result = try NyoraBackupReconciler.reconcile(
            durable: durable,
            live: live,
            baseline: baseline,
            observedAt: newerTimestamp
        )

        #expect(result.sources[0].preferences == durable.sources[0].preferences)
        #expect(result.sources[0].updatedAt == newerTimestamp)
        #expect(result.manga[0].title == "Locally renamed")
        #expect(result.manga[0].description == "Portable description")
        #expect(result.manga[0].author == "Portable author")
        #expect(result.manga[0].artist == "Portable artist")
        #expect(result.manga[0].genres == ["Drama", "Art"])
        #expect(result.manga[0].coverURL == "https://example.test/cover.jpg")
        #expect(result.chapters[0].uploadedAt == "2020-01-01T00:00:00.000Z")
        #expect(result.library[0].updatePolicy == "always")
        #expect(result.history[0].readDurationSeconds == 42)
        #expect(result.manga[0].updatedAt == newerTimestamp)
    }

    @Test("Fresh live source preference edits replace the durable value")
    func liveSourcePreferenceEditWins() throws {
        var durable = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        durable.sources[0].preferences = ["language": .string("en")]
        let baseline = structuralProjection(durable)
        var live = baseline
        live.sources[0].preferences = ["language": .string("ja")]

        let result = try NyoraBackupReconciler.reconcile(
            durable: durable,
            live: live,
            baseline: baseline,
            observedAt: newerTimestamp
        )

        #expect(result.sources[0].preferences == ["language": .string("ja")])
        #expect(result.sources[0].updatedAt == newerTimestamp)
    }

    @Test("Hard deletes become one stable tombstone carrying durable fields")
    func hardDeleteTombstoneIsStable() throws {
        var durable = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        durable.manga[0].description = "Retained"
        let baseline = structuralProjection(durable)
        var live = baseline
        live.manga = []

        let first = try NyoraBackupReconciler.reconcile(
            durable: durable,
            live: live,
            baseline: baseline,
            observedAt: newerTimestamp
        )
        #expect(first.manga[0].deletedAt == newerTimestamp)
        #expect(first.manga[0].description == "Retained")

        let stable = try NyoraBackupReconciler.reconcile(
            durable: first,
            live: live,
            baseline: live,
            observedAt: latestTimestamp
        )
        #expect(stable.manga[0] == first.manga[0])
    }

    @Test("New rows and soft deletes use the injected observation clock")
    func newAndSoftDeletedRows() throws {
        let durable = try snapshot(archiveID: "11111111-1111-1111-1111-111111111111")
        let baseline = structuralProjection(durable)
        var live = baseline
        live.categories.append(.init(id: secondCategoryID, title: "New", sortOrder: 1, updatedAt: timestamp))
        live.bookmarks[0].deletedAt = newerTimestamp

        let result = try NyoraBackupReconciler.reconcile(
            durable: durable,
            live: live,
            baseline: baseline,
            observedAt: latestTimestamp
        )
        #expect(result.categories.first { $0.id == secondCategoryID }?.updatedAt == latestTimestamp)
        #expect(result.bookmarks[0].deletedAt == newerTimestamp)
        #expect(result.bookmarks[0].updatedAt == latestTimestamp)
    }
}

private let sourceID = "data:source"
private let mangaID = "ff767544cc03b5b9d6fb245cea2646bf115e7ffaa10143fefa03703a9b8f5d5c"
private let chapterID = "7d33ab72ea7e112f1eb2e8e049141d0cde8eadee0a52fdb7131012711fab7c44"
private let categoryID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
private let secondCategoryID = "cccccccc-cccc-cccc-cccc-cccccccccccc"
private let bookmarkID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
private let secondBookmarkID = "dddddddd-dddd-dddd-dddd-dddddddddddd"
private let timestamp = "2026-08-20T00:00:00.000Z"
private let newerTimestamp = "2026-08-21T00:00:00.000Z"
private let latestTimestamp = "2026-08-22T00:00:00.000Z"

private func snapshot(archiveID: String) throws -> NyoraBackupSnapshot {
    #expect(try NyoraBackupIdentity.mangaID(sourceID: sourceID, contentKey: "/manga") == mangaID)
    #expect(try NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: "/chapter") == chapterID)
    return NyoraBackupSnapshot(
        archiveID: archiveID,
        createdAt: timestamp,
        appVersion: "test",
        platform: "test",
        sources: [.init(id: sourceID, catalogueRevision: "r1", updatedAt: timestamp)],
        categories: [.init(id: categoryID, title: "Category", sortOrder: 0, updatedAt: timestamp)],
        manga: [.init(id: mangaID, sourceID: sourceID, contentKey: "/manga", title: "Manga", updatedAt: timestamp)],
        chapters: [.init(id: chapterID, mangaID: mangaID, chapterKey: "/chapter", name: "Chapter", updatedAt: timestamp)],
        library: [.init(mangaID: mangaID, addedAt: timestamp, categoryIDs: [categoryID])],
        history: [.init(mangaID: mangaID, chapterID: chapterID, page: 1, percent: 0.1, updatedAt: timestamp)],
        bookmarks: [.init(id: bookmarkID, mangaID: mangaID, chapterID: chapterID, page: 1, note: "note", updatedAt: timestamp)],
        tracking: [.init(id: "anilist:1", mangaID: mangaID, service: "anilist", status: "reading", updatedAt: timestamp)]
    )
}

private func structuralProjection(_ snapshot: NyoraBackupSnapshot) -> NyoraBackupSnapshot {
    var result = snapshot
    result.manga = result.manga.map {
        var row = $0
        row.description = nil
        row.author = nil
        row.artist = nil
        row.genres = []
        row.coverURL = nil
        return row
    }
    result.chapters = result.chapters.map {
        var row = $0; row.uploadedAt = nil; return row
    }
    result.library = result.library.map {
        var row = $0; row.updatePolicy = nil; return row
    }
    result.history = result.history.map {
        var row = $0; row.readDurationSeconds = nil; return row
    }
    return result
}
