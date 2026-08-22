import Foundation
import Testing
@testable import Aidoku

@Suite("Nyora backup v1 codec")
struct NyoraBackupCodecTests {
    private let snapshot = NyoraBackupSnapshot(
        archiveID: "123e4567-e89b-12d3-a456-426614174000",
        createdAt: "2026-08-21T12:34:56.789Z",
        appVersion: "2.0.7",
        platform: "desktop",
        sources: [
            .init(id: "data:mangadex", catalogueRevision: "2026.08", updatedAt: "2026-08-21T12:34:56.789Z"),
        ],
        categories: [
            .init(id: "223e4567-e89b-12d3-a456-426614174000", title: "Reading", sortOrder: 0, updatedAt: "2026-08-21T12:34:56.789Z"),
        ],
        preferences: [
            .init(key: "reader.direction", value: .string("vertical"), updatedAt: "2026-08-21T12:34:56.789Z"),
        ],
        manga: [
            .init(
                id: "c5ef7bb1a3fd99addd09ee105f6de9bc2a1e77285a27d2d906597a06ec76bf3a",
                sourceID: "data:mangadex",
                contentKey: "/manga/berserk",
                title: "Berserk",
                updatedAt: "2026-08-21T12:34:56.789Z"
            ),
        ],
        chapters: [
            .init(
                id: "bfabb5a378d533daea8d03f85903f1a9e5553a23dbd4bd201173179da95a6277",
                mangaID: "c5ef7bb1a3fd99addd09ee105f6de9bc2a1e77285a27d2d906597a06ec76bf3a",
                chapterKey: "/chapter/1",
                name: "Chapter 1",
                updatedAt: "2026-08-21T12:34:56.789Z"
            ),
        ],
        library: [
            .init(
                mangaID: "c5ef7bb1a3fd99addd09ee105f6de9bc2a1e77285a27d2d906597a06ec76bf3a",
                addedAt: "2026-08-21T12:34:56.789Z",
                categoryIDs: ["223e4567-e89b-12d3-a456-426614174000"]
            ),
        ],
        history: [
            .init(
                mangaID: "c5ef7bb1a3fd99addd09ee105f6de9bc2a1e77285a27d2d906597a06ec76bf3a",
                chapterID: "bfabb5a378d533daea8d03f85903f1a9e5553a23dbd4bd201173179da95a6277",
                page: 3,
                percent: 0.5,
                updatedAt: "2026-08-21T12:34:56.789Z"
            ),
        ],
        bookmarks: [
            .init(
                id: "323e4567-e89b-12d3-a456-426614174000",
                mangaID: "c5ef7bb1a3fd99addd09ee105f6de9bc2a1e77285a27d2d906597a06ec76bf3a",
                chapterID: "bfabb5a378d533daea8d03f85903f1a9e5553a23dbd4bd201173179da95a6277",
                page: 3,
                note: "panel",
                updatedAt: "2026-08-21T12:34:56.789Z"
            ),
        ],
        tracking: [
            .init(
                id: "anilist:1",
                mangaID: "c5ef7bb1a3fd99addd09ee105f6de9bc2a1e77285a27d2d906597a06ec76bf3a",
                service: "anilist",
                status: "reading",
                updatedAt: "2026-08-21T12:34:56.789Z"
            ),
        ]
    )

    @Test("Decodes and byte-for-byte re-encodes the shared 798da31 golden archive")
    func sharedGoldenRoundTrip() throws {
        let url = try #require(Bundle(for: FixtureToken.self).url(forResource: "golden-minimal", withExtension: "nyorabk"))
        let bytes = try Data(contentsOf: url)

        #expect(try NyoraBackupCodec.decode(bytes) == snapshot)
        #expect(try NyoraBackupCodec.encode(snapshot) == bytes)
    }

    @Test("Produces deterministic bytes for a fixed portable snapshot")
    func deterministicEncoding() throws {
        #expect(try NyoraBackupCodec.encode(snapshot) == NyoraBackupCodec.encode(snapshot))
    }
}

private final class FixtureToken {}
