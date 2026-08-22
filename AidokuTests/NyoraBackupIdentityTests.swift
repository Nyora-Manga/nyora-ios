import Testing
@testable import Aidoku

@Suite("Nyora backup canonical identity")
struct NyoraBackupIdentityTests {
    @Test("Derives portable manga IDs from the shared literal vectors", arguments: [
        ("data:mangadex", "/manga/berserk", "c5ef7bb1a3fd99addd09ee105f6de9bc2a1e77285a27d2d906597a06ec76bf3a"),
        ("data:mangadex", "abc-123", "b6d7f2efedd81cfcf60e21085d7dad6765d7f7d9ffdc6a7f9032e702d896274f"),
    ])
    func mangaIdentity(sourceID: String, contentKey: String, expected: String) throws {
        #expect(try NyoraBackupIdentity.mangaID(sourceID: sourceID, contentKey: contentKey) == expected)
    }

    @Test("Derives portable chapter IDs from the shared literal vectors", arguments: [
        ("3d62425a9e52ec5af145d5bd63dc316e7c83d2025b1036401a880f81a5a4a22d", "/chapter/1", "776119ba1151ae2adc67bb076566ccda8cfd7ccce4679da45a50a4faf25960d8"),
        ("c248b3455c0b2cb592187e6c9ed0fed19c20f00401445db9bcd552b799d69571", "chapter-42", "2e38ef397818b36bd42cb545fe5c4a709a7c367b84a47c4dd461eaea59205628"),
    ])
    func chapterIdentity(mangaID: String, chapterKey: String, expected: String) throws {
        #expect(try NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: chapterKey) == expected)
    }

    @Test("Rejects every retired or local source identity", arguments: [
        "local", "unknown", "parser:MANGADEX", "script:mangadex", "JS_MANGADEX",
        "DD_MANGADEX", "MIHON_1", "mihon:123", "42", "data:",
    ])
    func rejectsNonportableSourceIdentity(sourceID: String) {
        #expect(throws: NyoraBackupIdentity.Error.self) {
            try NyoraBackupIdentity.requireRemoteSourceID(sourceID)
        }
    }

    @Test("Active sync uses canonical data source and SHA manga identity")
    func syncIdentity() throws {
        #expect(try NyoraSyncIdentity.sourceID("data:mangadex") == "data:mangadex")
        #expect(try NyoraSyncIdentity.sourceID("data:MangaDex") == "data:mangadex")
        #expect(throws: NyoraSyncIdentity.Error.self) {
            try NyoraSyncIdentity.sourceID("parser:MANGADEX")
        }
        #expect(
            try NyoraSyncIdentity.mangaID(sourceID: "data:mangadex", contentKey: "/manga")
                == NyoraBackupIdentity.mangaID(sourceID: "data:mangadex", contentKey: "/manga")
        )
    }

    @Test("Cloud sync uses backup-compatible category, history, and bookmark identities")
    func portableSyncIdentities() throws {
        let category = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"
        let bookmark = "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"
        #expect(try NyoraSyncPortableIdentity.categoryID(category) == category.lowercased())
        #expect(try NyoraSyncPortableIdentity.bookmarkID(bookmark) == bookmark.lowercased())
        #expect(
            try NyoraSyncPortableIdentity.historyID(mangaID: String(repeating: "a", count: 64), chapterID: String(repeating: "b", count: 64))
                == NyoraBackupIdentity.historyID(
                    mangaID: String(repeating: "a", count: 64),
                    chapterID: String(repeating: "b", count: 64)
                )
        )
    }

    @Test("Chapter sync transport remains reversible after a foreign full-row manga upsert")
    func reversibleNativeChapterTransport() {
        let foreignMangaRow: [String: Any] = [
            "id": String(repeating: "a", count: 64),
            "title": "Foreign client row",
            "source_ref": "{\"name\":\"data:mangadex\"}",
        ]

        let fields = NyoraSyncChapterTransport.fields(
            contentKey: "/chapter/native-key",
            title: "Chapter 1"
        )

        #expect(foreignMangaRow["metadata_json"] == nil)
        #expect(fields["chapter_id"] as? String == "/chapter/native-key")
        #expect(fields["chapter_title"] as? String == "Chapter 1")
        #expect(fields["metadata_json"] == nil)
        #expect(NyoraSyncChapterTransport.nativeContentKey(
            wireID: "/chapter/native-key",
            mangaID: String(repeating: "a", count: 64),
            localChapterKeys: [:]
        ) == "/chapter/native-key")
    }

    @Test("Legacy and canonical sync rows reconcile by logical identity and effective LWW time")
    func syncLogicalLWW() {
        let rows: [[String: Any]] = [
            ["id": "Shelf", "title": "Shelf", "updated_at": "2026-01-01T00:00:00Z", "deleted_at": "2026-01-02T00:00:00Z"],
            ["id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "title": "Shelf", "updated_at": "2026-01-03T00:00:00Z"],
        ]
        let newest = NyoraSyncRowReconciler.newestRows(rows) { row in
            (row["title"] as? String)?.lowercased()
        }
        #expect(newest.count == 1)
        #expect(newest[0]["id"] as? String == "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")
    }

    @Test("History aliases coalesce by resolved native chapter before tombstones mutate local state")
    func historyLogicalLWW() {
        let chapterID = "5f01261015c504cd608c011ca12ad1b01d5fcaaffa04cd200d5b83715aeca2eb"
        let rows: [[String: Any]] = [
            [
                "manga_id": String(repeating: "a", count: 64),
                "chapter_id": "/chapter/native",
                "chapter_title": "Readable legacy title",
                "updated_at": "2026-01-01T00:00:00Z",
            ],
            [
                "manga_id": String(repeating: "a", count: 64),
                "chapter_id": chapterID,
                "chapter_title": "Readable canonical title",
                "updated_at": "2026-01-02T00:00:00Z",
                "deleted_at": "2026-01-03T00:00:00Z",
            ],
        ]

        let newest = NyoraSyncRowReconciler.newestChapterRows(rows, pageScoped: false)

        #expect(newest.count == 1)
        #expect(newest.first?["chapter_id"] as? String == "/chapter/native")
        #expect(newest.first?["deleted_at"] as? String == "2026-01-03T00:00:00Z")
    }

    @Test("Canonical categories with the same title remain distinct while a legacy title row bridges once")
    func categoryLogicalIdentity() {
        let rows: [[String: Any]] = [
            ["id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "title": "Shelf", "updated_at": "2026-01-03T00:00:00Z"],
            ["id": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", "title": "Shelf", "updated_at": "2026-01-02T00:00:00Z"],
            [
                "id": "Shelf",
                "title": "Shelf",
                "updated_at": "2026-01-04T00:00:00Z",
                "deleted_at": "2026-01-05T00:00:00Z",
            ],
        ]

        let newest = NyoraSyncRowReconciler.newestCategoryRows(rows)

        #expect(Set(newest.compactMap { $0["id"] as? String }) == [
            "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
        ])
        #expect(newest.filter { $0["deleted_at"] is String }.count == 1)
    }
}
