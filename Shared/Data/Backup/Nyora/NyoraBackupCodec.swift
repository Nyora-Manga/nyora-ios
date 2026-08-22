import CryptoKit
import Foundation
import ZIPFoundation

enum NyoraBackupZipEntryValidator {
    static func isRegularFile(versionMadeBy: UInt16, externalAttributes: UInt32) -> Bool {
        let creator = UInt8(truncatingIfNeeded: versionMadeBy >> 8)
        switch creator {
            case 0: // MS-DOS/FAT
                return externalAttributes & 0x10 == 0
            case 3, 19: // Unix and macOS
                return (externalAttributes >> 16) & 0xf000 == 0x8000
            default:
                return false
        }
    }
}

enum NyoraBackupNumericValidator {
    static func requireFinite(_ value: NyoraJSONValue) throws {
        switch value {
            case let .number(number):
                guard number.isFinite else { throw NyoraBackupCodec.Error.invalidArchive }
            case let .object(object):
                try object.values.forEach(requireFinite)
            case let .array(array):
                try array.forEach(requireFinite)
            case .string, .boolean, .null:
                break
        }
    }

    static func requireFinite(_ value: Double?) throws {
        guard value?.isFinite != false else { throw NyoraBackupCodec.Error.invalidArchive }
    }
}

enum NyoraBackupCodec {
    enum Error: Swift.Error, Equatable {
        case invalidArchive
        case unsupportedVersion(Int)
    }

    struct Limits: Equatable, Sendable {
        var maxArchiveBytes: Int = 64 * 1024 * 1024
        var maxSectionBytes: Int = 16 * 1024 * 1024
        var maxTotalUncompressedBytes: Int = 96 * 1024 * 1024
        var maxCompressionRatio: Double = 100
        var maxRecordsPerSection: Int = 100_000
    }

    private static let sectionEntries = [
        "sources.json",
        "categories.json",
        "preferences.json",
        "manga.ndjson",
        "chapters.ndjson",
        "library.ndjson",
        "history.ndjson",
        "bookmarks.ndjson",
        "tracking.ndjson",
    ]
    private static let archiveEntries = ["manifest.json"] + sectionEntries
    private static let timestampPattern = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/
    private static let uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
    private static let tokenPattern = /^[a-z][a-z0-9-]*$/

    private struct Manifest: Codable {
        let format: String
        let schemaVersion: Int
        let archiveId: String
        let createdAt: String
        let appVersion: String
        let platform: String
        let mode: String
        let sections: [ManifestSection]
        let omissions: [String: Int]
    }

    private struct ManifestSection: Codable {
        let entry: String
        let recordCount: Int
        let byteLength: Int
        let sha256: String
        let schemaVersion: Int
        let optional: Bool
    }

    static func encode(_ snapshot: NyoraBackupSnapshot) throws -> Data {
        try validate(snapshot)
        let sections: [(String, Data)] = [
            ("sources.json", registry(snapshot.sources.map(sourceJSON))),
            ("categories.json", registry(snapshot.categories.map(categoryJSON))),
            ("preferences.json", registry(snapshot.preferences.map(preferenceJSON))),
            ("manga.ndjson", ndjson(snapshot.manga.map(mangaJSON))),
            ("chapters.ndjson", ndjson(snapshot.chapters.map(chapterJSON))),
            ("library.ndjson", ndjson(snapshot.library.map(libraryJSON))),
            ("history.ndjson", ndjson(snapshot.history.map(historyJSON))),
            ("bookmarks.ndjson", ndjson(snapshot.bookmarks.map(bookmarkJSON))),
            ("tracking.ndjson", ndjson(snapshot.tracking.map(trackingJSON))),
        ]
        let manifestSections = sections.map { name, data in
            object([
                ("entry", string(name)),
                ("recordCount", String(recordCount(name: name, data: data))),
                ("byteLength", String(data.count)),
                ("sha256", string(sha256(data))),
                ("schemaVersion", String(NyoraBackupSnapshot.currentSchemaVersion)),
                ("optional", "false"),
            ])
        }
        let manifest = object([
            ("format", string(NyoraBackupSnapshot.format)),
            ("schemaVersion", String(snapshot.schemaVersion)),
            ("archiveId", string(snapshot.archiveID)),
            ("createdAt", string(snapshot.createdAt)),
            ("appVersion", string(snapshot.appVersion)),
            ("platform", string(snapshot.platform)),
            ("mode", string(snapshot.mode)),
            ("sections", array(manifestSections)),
            ("omissions", intObject(snapshot.omissions)),
        ])
        return storedZip(entries: [("manifest.json", Data(manifest.utf8))] + sections)
    }

    static func decode(_ bytes: Data, limits: Limits = .init()) throws -> NyoraBackupSnapshot {
        guard limits.maxArchiveBytes > 0,
              limits.maxSectionBytes > 0,
              limits.maxTotalUncompressedBytes > 0,
              limits.maxCompressionRatio > 0,
              limits.maxRecordsPerSection >= 0,
              bytes.count <= limits.maxArchiveBytes else {
            throw Error.invalidArchive
        }
        let centralEntries = try validateCentralDirectory(bytes, limits: limits)
        let archive: Archive
        do {
            archive = try Archive(data: bytes, accessMode: .read)
        } catch {
            throw Error.invalidArchive
        }
        var entries: [String: Data] = [:]
        var extractedPaths: [String] = []
        do {
            for entry in archive {
                guard entry.type == .file, entries[entry.path] == nil else { throw Error.invalidArchive }
                var data = Data()
                var exceededLimit = false
                _ = try archive.extract(entry) { chunk in
                    if data.count + chunk.count > limits.maxSectionBytes {
                        exceededLimit = true
                    } else if !exceededLimit {
                        data.append(chunk)
                    }
                }
                guard !exceededLimit else { throw Error.invalidArchive }
                entries[entry.path] = data
                extractedPaths.append(entry.path)
            }
        } catch {
            throw Error.invalidArchive
        }
        guard extractedPaths == archiveEntries,
              extractedPaths == centralEntries.map(\.name),
              entries.count == sectionEntries.count + 1,
              let manifestData = entries["manifest.json"] else {
            throw Error.invalidArchive
        }
        let decoder = JSONDecoder()
        let manifest: Manifest
        do {
            manifest = try decoder.decode(Manifest.self, from: manifestData)
        } catch {
            throw Error.invalidArchive
        }
        guard manifest.format == NyoraBackupSnapshot.format else { throw Error.invalidArchive }
        guard manifest.schemaVersion == NyoraBackupSnapshot.currentSchemaVersion else {
            throw Error.unsupportedVersion(manifest.schemaVersion)
        }
        do {
            try validateManifestShape(manifestData)
            try validateManifest(manifest, entries: entries, limits: limits)
            try validateSectionShapes(entries)
            let snapshot = NyoraBackupSnapshot(
                schemaVersion: manifest.schemaVersion,
                archiveID: manifest.archiveId,
                createdAt: manifest.createdAt,
                appVersion: manifest.appVersion,
                platform: manifest.platform,
                mode: manifest.mode,
                sources: try decoder.decode([NyoraBackupSource].self, from: value("sources.json", entries)),
                categories: try decoder.decode([NyoraBackupCategory].self, from: value("categories.json", entries)),
                preferences: try decoder.decode([NyoraBackupPreference].self, from: value("preferences.json", entries)),
                manga: try decodeNDJSON(NyoraBackupManga.self, data: value("manga.ndjson", entries), decoder: decoder),
                chapters: try decodeNDJSON(NyoraBackupChapter.self, data: value("chapters.ndjson", entries), decoder: decoder),
                library: try decodeNDJSON(NyoraBackupLibrary.self, data: value("library.ndjson", entries), decoder: decoder),
                history: try decodeNDJSON(NyoraBackupHistory.self, data: value("history.ndjson", entries), decoder: decoder),
                bookmarks: try decodeNDJSON(NyoraBackupBookmark.self, data: value("bookmarks.ndjson", entries), decoder: decoder),
                tracking: try decodeNDJSON(NyoraBackupTracking.self, data: value("tracking.ndjson", entries), decoder: decoder),
                omissions: manifest.omissions
            )
            try validate(snapshot)
            return snapshot
        } catch let error as Error {
            throw error
        } catch {
            throw Error.invalidArchive
        }
    }

    private static func value(_ name: String, _ entries: [String: Data]) throws -> Data {
        guard let value = entries[name] else { throw Error.invalidArchive }
        return value
    }

    private static func decodeNDJSON<T: Decodable>(
        _ type: T.Type,
        data: Data,
        decoder: JSONDecoder
    ) throws -> [T] {
        guard data.isEmpty || (data.last == 0x0a && (data.count == 1 || data[data.count - 2] != 0x0a)),
              !data.contains(0x0d),
              let text = String(data: data, encoding: .utf8) else {
            throw Error.invalidArchive
        }
        if data.isEmpty { return [] }
        let lines = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        guard !lines.contains(where: \.isEmpty) else { throw Error.invalidArchive }
        return try lines.map { try decoder.decode(type, from: Data($0.utf8)) }
    }

    private struct CentralEntry {
        let name: String
        let flags: UInt16
        let method: UInt16
        let checksum: UInt32
        let compressedSize: UInt32
        let uncompressedSize: UInt32
        let localOffset: UInt32
    }

    private static func validateCentralDirectory(_ bytes: Data, limits: Limits) throws -> [CentralEntry] {
        guard bytes.count >= 22 else { throw Error.invalidArchive }
        let endOffset = bytes.count - 22
        guard try bytes.integer(UInt32.self, at: endOffset) == 0x06054b50,
              try bytes.integer(UInt16.self, at: endOffset + 4) == 0,
              try bytes.integer(UInt16.self, at: endOffset + 6) == 0 else {
            throw Error.invalidArchive
        }
        let entriesOnDisk = try bytes.integer(UInt16.self, at: endOffset + 8)
        let totalEntries = try bytes.integer(UInt16.self, at: endOffset + 10)
        let centralSize = try bytes.integer(UInt32.self, at: endOffset + 12)
        let centralOffset = try bytes.integer(UInt32.self, at: endOffset + 16)
        let commentLength = try bytes.integer(UInt16.self, at: endOffset + 20)
        guard entriesOnDisk != .max,
              totalEntries != .max,
              centralSize != .max,
              centralOffset != .max,
              entriesOnDisk == totalEntries,
              Int(totalEntries) == archiveEntries.count,
              commentLength == 0,
              Int(centralOffset) + Int(centralSize) == endOffset else {
            throw Error.invalidArchive
        }

        var result: [CentralEntry] = []
        var cursor = Int(centralOffset)
        var totalUncompressed = 0
        for expectedName in archiveEntries {
            guard try bytes.integer(UInt32.self, at: cursor) == 0x02014b50 else {
                throw Error.invalidArchive
            }
            let versionMadeBy = try bytes.integer(UInt16.self, at: cursor + 4)
            let versionNeeded = try bytes.integer(UInt16.self, at: cursor + 6)
            let flags = try bytes.integer(UInt16.self, at: cursor + 8)
            let method = try bytes.integer(UInt16.self, at: cursor + 10)
            let checksum = try bytes.integer(UInt32.self, at: cursor + 16)
            let compressedSize = try bytes.integer(UInt32.self, at: cursor + 20)
            let uncompressedSize = try bytes.integer(UInt32.self, at: cursor + 24)
            let nameLength = Int(try bytes.integer(UInt16.self, at: cursor + 28))
            let extraLength = Int(try bytes.integer(UInt16.self, at: cursor + 30))
            let entryCommentLength = Int(try bytes.integer(UInt16.self, at: cursor + 32))
            let startingDisk = try bytes.integer(UInt16.self, at: cursor + 34)
            let externalAttributes = try bytes.integer(UInt32.self, at: cursor + 38)
            let localOffset = try bytes.integer(UInt32.self, at: cursor + 42)
            let variableStart = cursor + 46
            let nameData = try bytes.slice(variableStart, count: nameLength)
            let extra = try bytes.slice(variableStart + nameLength, count: extraLength)
            guard let name = String(data: nameData, encoding: .utf8),
                  name == expectedName,
                  isSafeName(name),
                  versionNeeded <= 20,
                  flags & ~UInt16(0x0800) == 0,
                  method == 0 || method == 8,
                  compressedSize != .max,
                  uncompressedSize != .max,
                  localOffset != .max,
                  startingDisk == 0,
                  entryCommentLength == 0,
                  NyoraBackupZipEntryValidator.isRegularFile(
                      versionMadeBy: versionMadeBy,
                      externalAttributes: externalAttributes
                  ),
                  try validExtraFields(extra) else {
                throw Error.invalidArchive
            }
            let compressed = Int(compressedSize)
            let uncompressed = Int(uncompressedSize)
            guard uncompressed <= limits.maxSectionBytes,
                  uncompressed == 0 || compressed > 0,
                  uncompressed == 0 || Double(uncompressed) / Double(compressed) <= limits.maxCompressionRatio else {
                throw Error.invalidArchive
            }
            totalUncompressed += uncompressed
            guard totalUncompressed <= limits.maxTotalUncompressedBytes else { throw Error.invalidArchive }
            result.append(.init(
                name: name,
                flags: flags,
                method: method,
                checksum: checksum,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localOffset: localOffset
            ))
            cursor = variableStart + nameLength + extraLength + entryCommentLength
        }
        guard cursor == endOffset else { throw Error.invalidArchive }
        try validateLocalEntries(bytes, centralOffset: Int(centralOffset), entries: result)
        return result
    }

    private static func validateLocalEntries(
        _ bytes: Data,
        centralOffset: Int,
        entries: [CentralEntry]
    ) throws {
        var expectedOffset = 0
        for entry in entries {
            let offset = Int(entry.localOffset)
            guard offset == expectedOffset,
                  try bytes.integer(UInt32.self, at: offset) == 0x04034b50,
                  try bytes.integer(UInt16.self, at: offset + 6) == entry.flags,
                  try bytes.integer(UInt16.self, at: offset + 8) == entry.method,
                  try bytes.integer(UInt32.self, at: offset + 14) == entry.checksum,
                  try bytes.integer(UInt32.self, at: offset + 18) == entry.compressedSize,
                  try bytes.integer(UInt32.self, at: offset + 22) == entry.uncompressedSize else {
                throw Error.invalidArchive
            }
            let nameLength = Int(try bytes.integer(UInt16.self, at: offset + 26))
            let extraLength = Int(try bytes.integer(UInt16.self, at: offset + 28))
            let nameData = try bytes.slice(offset + 30, count: nameLength)
            let extra = try bytes.slice(offset + 30 + nameLength, count: extraLength)
            guard String(data: nameData, encoding: .utf8) == entry.name,
                  try validExtraFields(extra) else {
                throw Error.invalidArchive
            }
            expectedOffset = offset + 30 + nameLength + extraLength + Int(entry.compressedSize)
            guard expectedOffset <= centralOffset else { throw Error.invalidArchive }
        }
        guard expectedOffset == centralOffset else { throw Error.invalidArchive }
    }

    private static func validExtraFields(_ data: Data) throws -> Bool {
        var cursor = 0
        while cursor < data.count {
            guard cursor + 4 <= data.count else { return false }
            let identifier = try data.integer(UInt16.self, at: cursor)
            let length = Int(try data.integer(UInt16.self, at: cursor + 2))
            guard identifier != 0x0001, cursor + 4 + length <= data.count else { return false }
            cursor += 4 + length
        }
        return cursor == data.count
    }

    private static func validateManifestShape(_ data: Data) throws {
        let manifest = try jsonObject(data)
        guard Set(manifest.keys) == [
            "format", "schemaVersion", "archiveId", "createdAt", "appVersion", "platform", "mode", "sections", "omissions",
        ], let sections = manifest["sections"] as? [Any], sections.count == sectionEntries.count else {
            throw Error.invalidArchive
        }
        let expectedFields: Set<String> = ["entry", "recordCount", "byteLength", "sha256", "schemaVersion", "optional"]
        for section in sections {
            guard let object = section as? [String: Any], Set(object.keys) == expectedFields else {
                throw Error.invalidArchive
            }
        }
    }

    private static func validateManifest(
        _ manifest: Manifest,
        entries: [String: Data],
        limits: Limits
    ) throws {
        try validateHeader(
            archiveID: manifest.archiveId,
            createdAt: manifest.createdAt,
            appVersion: manifest.appVersion,
            platform: manifest.platform,
            mode: manifest.mode
        )
        guard manifest.sections.map(\.entry) == sectionEntries,
              manifest.omissions.allSatisfy({ !$0.key.isEmpty && $0.value >= 0 }) else {
            throw Error.invalidArchive
        }
        for section in manifest.sections {
            guard section.schemaVersion == NyoraBackupSnapshot.currentSchemaVersion,
                  !section.optional,
                  section.recordCount >= 0,
                  section.recordCount <= limits.maxRecordsPerSection,
                  let bytes = entries[section.entry],
                  section.byteLength == bytes.count,
                  section.sha256 == sha256(bytes),
                  section.recordCount == recordCount(name: section.entry, data: bytes) else {
                throw Error.invalidArchive
            }
        }
    }

    private static func validateSectionShapes(_ entries: [String: Data]) throws {
        try validateRegistry(entries, name: "sources.json", required: [
            "id", "catalogueRevision", "installed", "pinned", "preferences", "updatedAt",
        ], allowed: ["id", "catalogueRevision", "installed", "pinned", "preferences", "updatedAt", "deletedAt"])
        try validateRegistry(entries, name: "categories.json", required: [
            "id", "title", "sortOrder", "updatedAt",
        ], allowed: ["id", "title", "sortOrder", "updatedAt", "deletedAt"])
        try validateRegistry(entries, name: "preferences.json", required: [
            "key", "value", "updatedAt", "id",
        ], allowed: ["key", "value", "updatedAt", "deletedAt", "id"])
        try validateNDJSON(entries, name: "manga.ndjson", required: [
            "id", "sourceId", "contentKey", "title", "updatedAt", "genres",
        ], allowed: ["id", "sourceId", "contentKey", "title", "updatedAt", "deletedAt", "description", "author", "artist", "genres", "coverUrl"])
        try validateNDJSON(entries, name: "chapters.ndjson", required: [
            "id", "mangaId", "chapterKey", "name", "updatedAt",
        ], allowed: ["id", "mangaId", "chapterKey", "name", "updatedAt", "deletedAt", "number", "uploadedAt"])
        try validateNDJSON(entries, name: "library.ndjson", required: [
            "mangaId", "addedAt", "categoryIds", "updatedAt", "id",
        ], allowed: ["mangaId", "addedAt", "categoryIds", "updatePolicy", "updatedAt", "deletedAt", "id"])
        try validateNDJSON(entries, name: "history.ndjson", required: [
            "mangaId", "updatedAt", "id",
        ], allowed: ["mangaId", "chapterId", "page", "percent", "updatedAt", "readDurationSeconds", "deletedAt", "id"])
        try validateNDJSON(entries, name: "bookmarks.ndjson", required: [
            "id", "mangaId", "updatedAt",
        ], allowed: ["id", "mangaId", "chapterId", "page", "note", "updatedAt", "deletedAt"])
        try validateNDJSON(entries, name: "tracking.ndjson", required: [
            "id", "mangaId", "service", "status", "updatedAt",
        ], allowed: ["id", "mangaId", "service", "status", "updatedAt", "progress", "score", "deletedAt"])
    }

    private static func validateRegistry(
        _ entries: [String: Data],
        name: String,
        required: Set<String>,
        allowed: Set<String>
    ) throws {
        guard let data = entries[name],
              let rows = try JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw Error.invalidArchive
        }
        try rows.forEach { try validateFields($0, required: required, allowed: allowed) }
    }

    private static func validateNDJSON(
        _ entries: [String: Data],
        name: String,
        required: Set<String>,
        allowed: Set<String>
    ) throws {
        guard let data = entries[name] else { throw Error.invalidArchive }
        if data.isEmpty { return }
        guard data.last == 0x0a,
              data.count == 1 || data[data.count - 2] != 0x0a,
              !data.contains(0x0d),
              let text = String(data: data, encoding: .utf8) else {
            throw Error.invalidArchive
        }
        let lines = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        guard !lines.contains(where: \.isEmpty) else { throw Error.invalidArchive }
        for line in lines {
            try validateFields(JSONSerialization.jsonObject(with: Data(line.utf8)), required: required, allowed: allowed)
        }
    }

    private static func validateFields(_ row: Any, required: Set<String>, allowed: Set<String>) throws {
        guard let object = row as? [String: Any],
              Set(object.keys).isSuperset(of: required),
              Set(object.keys).isSubset(of: allowed) else {
            throw Error.invalidArchive
        }
    }

    private static func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Error.invalidArchive
        }
        return object
    }

    private static func validate(_ snapshot: NyoraBackupSnapshot) throws {
        guard snapshot.schemaVersion == NyoraBackupSnapshot.currentSchemaVersion else {
            throw Error.unsupportedVersion(snapshot.schemaVersion)
        }
        try validateHeader(
            archiveID: snapshot.archiveID,
            createdAt: snapshot.createdAt,
            appVersion: snapshot.appVersion,
            platform: snapshot.platform,
            mode: snapshot.mode
        )
        try unique(snapshot.sources.map(\.id))
        try unique(snapshot.categories.map(\.id))
        try unique(snapshot.preferences.map(\.id))
        try unique(snapshot.manga.map(\.id))
        try unique(snapshot.chapters.map(\.id))
        try unique(snapshot.library.map(\.id))
        try unique(snapshot.history.map(\.id))
        try unique(snapshot.bookmarks.map(\.id))
        try unique(snapshot.tracking.map(\.id))

        for source in snapshot.sources {
            do { try NyoraBackupIdentity.requireRemoteSourceID(source.id) } catch { throw Error.invalidArchive }
            try validateRow(id: source.id, updatedAt: source.updatedAt, deletedAt: source.deletedAt)
            try source.preferences.values.forEach(NyoraBackupNumericValidator.requireFinite)
        }
        for category in snapshot.categories {
            try validateUUID(category.id)
            try validateRow(id: category.id, updatedAt: category.updatedAt, deletedAt: category.deletedAt)
        }
        for preference in snapshot.preferences {
            guard !preference.key.isEmpty, preference.id == preference.key else { throw Error.invalidArchive }
            try validateRow(id: preference.id, updatedAt: preference.updatedAt, deletedAt: preference.deletedAt)
            try NyoraBackupNumericValidator.requireFinite(preference.value)
        }

        let sourceIDs = Set(snapshot.sources.map(\.id))
        let mangaIDs = Set(snapshot.manga.map(\.id))
        let chapterByID = Dictionary(uniqueKeysWithValues: snapshot.chapters.map { ($0.id, $0) })
        let categoryIDs = Set(snapshot.categories.map(\.id))
        for manga in snapshot.manga {
            try validateRow(id: manga.id, updatedAt: manga.updatedAt, deletedAt: manga.deletedAt)
            guard sourceIDs.contains(manga.sourceID),
                  manga.id == (try? NyoraBackupIdentity.mangaID(sourceID: manga.sourceID, contentKey: manga.contentKey)) else {
                throw Error.invalidArchive
            }
        }
        for chapter in snapshot.chapters {
            try validateRow(id: chapter.id, updatedAt: chapter.updatedAt, deletedAt: chapter.deletedAt)
            try NyoraBackupNumericValidator.requireFinite(chapter.number)
            guard mangaIDs.contains(chapter.mangaID),
                  chapter.id == (try? NyoraBackupIdentity.chapterID(mangaID: chapter.mangaID, chapterKey: chapter.chapterKey)) else {
                throw Error.invalidArchive
            }
        }
        for library in snapshot.library {
            try validateRow(id: library.id, updatedAt: library.updatedAt, deletedAt: library.deletedAt)
            guard library.id == library.mangaID,
                  mangaIDs.contains(library.mangaID),
                  library.categoryIDs.allSatisfy(categoryIDs.contains) else {
                throw Error.invalidArchive
            }
            try validateTimestamp(library.addedAt)
        }
        for history in snapshot.history {
            try validateRow(id: history.id, updatedAt: history.updatedAt, deletedAt: history.deletedAt)
            try NyoraBackupNumericValidator.requireFinite(history.percent)
            guard history.percent.map({ (0...1).contains($0) }) ?? true else {
                throw Error.invalidArchive
            }
            guard mangaIDs.contains(history.mangaID),
                  history.chapterID.map({ chapterByID[$0]?.mangaID == history.mangaID }) ?? true else {
                throw Error.invalidArchive
            }
        }
        for bookmark in snapshot.bookmarks {
            try validateUUID(bookmark.id)
            try validateRow(id: bookmark.id, updatedAt: bookmark.updatedAt, deletedAt: bookmark.deletedAt)
            guard mangaIDs.contains(bookmark.mangaID),
                  bookmark.chapterID.map({ chapterByID[$0]?.mangaID == bookmark.mangaID }) ?? true else {
                throw Error.invalidArchive
            }
        }
        for tracking in snapshot.tracking {
            try validateRow(id: tracking.id, updatedAt: tracking.updatedAt, deletedAt: tracking.deletedAt)
            try NyoraBackupNumericValidator.requireFinite(tracking.progress)
            try NyoraBackupNumericValidator.requireFinite(tracking.score)
            guard mangaIDs.contains(tracking.mangaID),
                  tracking.service.wholeMatch(of: tokenPattern) != nil,
                  tracking.status.wholeMatch(of: tokenPattern) != nil else {
                throw Error.invalidArchive
            }
        }
    }

    private static func validateHeader(
        archiveID: String,
        createdAt: String,
        appVersion: String,
        platform: String,
        mode: String
    ) throws {
        try validateUUID(archiveID)
        try validateTimestamp(createdAt)
        guard !appVersion.isEmpty, !platform.isEmpty, mode == NyoraBackupSnapshot.portableDataMode else {
            throw Error.invalidArchive
        }
    }

    private static func validateRow(id: String, updatedAt: String, deletedAt: String?) throws {
        guard !id.isEmpty else { throw Error.invalidArchive }
        try validateTimestamp(updatedAt)
        if let deletedAt { try validateTimestamp(deletedAt) }
    }

    private static func validateTimestamp(_ value: String) throws {
        guard value.wholeMatch(of: timestampPattern) != nil else { throw Error.invalidArchive }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else {
            throw Error.invalidArchive
        }
    }

    private static func validateUUID(_ value: String) throws {
        guard value.wholeMatch(of: uuidPattern) != nil, UUID(uuidString: value) != nil else {
            throw Error.invalidArchive
        }
    }

    private static func unique(_ values: [String]) throws {
        guard Set(values).count == values.count else { throw Error.invalidArchive }
    }

    private static func isSafeName(_ value: String) -> Bool {
        archiveEntries.contains(value)
            && !value.hasPrefix("/")
            && !value.contains("..")
            && !value.contains("\\")
            && !value.hasSuffix("/")
    }

    private static func sourceJSON(_ value: NyoraBackupSource) -> String {
        object([
            ("id", string(value.id)),
            ("catalogueRevision", string(value.catalogueRevision)),
            ("installed", boolean(value.installed)),
            ("pinned", boolean(value.pinned)),
            ("preferences", jsonObject(value.preferences)),
            ("updatedAt", string(value.updatedAt)),
            optional("deletedAt", value.deletedAt.map(string)),
        ])
    }

    private static func categoryJSON(_ value: NyoraBackupCategory) -> String {
        object([
            ("id", string(value.id)),
            ("title", string(value.title)),
            ("sortOrder", String(value.sortOrder)),
            ("updatedAt", string(value.updatedAt)),
            optional("deletedAt", value.deletedAt.map(string)),
        ])
    }

    private static func preferenceJSON(_ value: NyoraBackupPreference) -> String {
        object([
            ("key", string(value.key)),
            ("value", json(value.value)),
            ("updatedAt", string(value.updatedAt)),
            optional("deletedAt", value.deletedAt.map(string)),
            ("id", string(value.id)),
        ])
    }

    private static func mangaJSON(_ value: NyoraBackupManga) -> String {
        object([
            ("id", string(value.id)),
            ("sourceId", string(value.sourceID)),
            ("contentKey", string(value.contentKey)),
            ("title", string(value.title)),
            ("updatedAt", string(value.updatedAt)),
            optional("deletedAt", value.deletedAt.map(string)),
            optional("description", value.description.map(string)),
            optional("author", value.author.map(string)),
            optional("artist", value.artist.map(string)),
            ("genres", array(value.genres.map(string))),
            optional("coverUrl", value.coverURL.map(string)),
        ])
    }

    private static func chapterJSON(_ value: NyoraBackupChapter) -> String {
        object([
            ("id", string(value.id)),
            ("mangaId", string(value.mangaID)),
            ("chapterKey", string(value.chapterKey)),
            ("name", string(value.name)),
            ("updatedAt", string(value.updatedAt)),
            optional("deletedAt", value.deletedAt.map(string)),
            optional("number", value.number.map { String($0) }),
            optional("uploadedAt", value.uploadedAt.map(string)),
        ])
    }

    private static func libraryJSON(_ value: NyoraBackupLibrary) -> String {
        object([
            ("mangaId", string(value.mangaID)),
            ("addedAt", string(value.addedAt)),
            ("categoryIds", array(value.categoryIDs.map(string))),
            optional("updatePolicy", value.updatePolicy.map(string)),
            ("updatedAt", string(value.updatedAt)),
            optional("deletedAt", value.deletedAt.map(string)),
            ("id", string(value.id)),
        ])
    }

    private static func historyJSON(_ value: NyoraBackupHistory) -> String {
        object([
            ("mangaId", string(value.mangaID)),
            optional("chapterId", value.chapterID.map(string)),
            optional("page", value.page.map { String($0) }),
            optional("percent", value.percent.map { String($0) }),
            ("updatedAt", string(value.updatedAt)),
            optional("readDurationSeconds", value.readDurationSeconds.map { String($0) }),
            optional("deletedAt", value.deletedAt.map(string)),
            ("id", string(value.id)),
        ])
    }

    private static func bookmarkJSON(_ value: NyoraBackupBookmark) -> String {
        object([
            ("id", string(value.id)),
            ("mangaId", string(value.mangaID)),
            optional("chapterId", value.chapterID.map(string)),
            optional("page", value.page.map { String($0) }),
            optional("note", value.note.map(string)),
            ("updatedAt", string(value.updatedAt)),
            optional("deletedAt", value.deletedAt.map(string)),
        ])
    }

    private static func trackingJSON(_ value: NyoraBackupTracking) -> String {
        object([
            ("id", string(value.id)),
            ("mangaId", string(value.mangaID)),
            ("service", string(value.service)),
            ("status", string(value.status)),
            ("updatedAt", string(value.updatedAt)),
            optional("progress", value.progress.map { String($0) }),
            optional("score", value.score.map { String($0) }),
            optional("deletedAt", value.deletedAt.map(string)),
        ])
    }

    private static func object(_ fields: [(String, String?)]) -> String {
        "{" + fields.compactMap { key, value in value.map { "\(string(key)):\($0)" } }.joined(separator: ",") + "}"
    }

    private static func optional(_ key: String, _ value: String?) -> (String, String?) { (key, value) }
    private static func array(_ values: [String]) -> String { "[" + values.joined(separator: ",") + "]" }
    private static func registry(_ values: [String]) -> Data { Data(array(values).utf8) }
    private static func ndjson(_ values: [String]) -> Data {
        values.isEmpty ? Data() : Data((values.joined(separator: "\n") + "\n").utf8)
    }
    private static func boolean(_ value: Bool) -> String { value ? "true" : "false" }

    private static func string(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
                case 0x22: result += "\\\""
                case 0x5c: result += "\\\\"
                case 0x08: result += "\\b"
                case 0x0c: result += "\\f"
                case 0x0a: result += "\\n"
                case 0x0d: result += "\\r"
                case 0x09: result += "\\t"
                case 0x00...0x1f: result += String(format: "\\u%04x", scalar.value)
                default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    private static func json(_ value: NyoraJSONValue) -> String {
        switch value {
            case let .string(value): string(value)
            case let .number(value): String(value)
            case let .boolean(value): boolean(value)
            case let .object(value): jsonObject(value)
            case let .array(value): array(value.map(json))
            case .null: "null"
        }
    }

    private static func jsonObject(_ values: [String: NyoraJSONValue]) -> String {
        object(values.keys.sorted().map { ($0, json(values[$0]!)) })
    }

    private static func intObject(_ values: [String: Int]) -> String {
        object(values.keys.sorted().map { ($0, String(values[$0]!)) })
    }

    private static func recordCount(name: String, data: Data) -> Int {
        if name.hasSuffix(".json") {
            return ((try? JSONSerialization.jsonObject(with: data)) as? [Any])?.count ?? 0
        }
        return data.split(separator: 0x0a, omittingEmptySubsequences: true).count
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct StoredEntry {
        let name: Data
        let value: Data
        let checksum: UInt32
        let offset: UInt32
    }

    private static func storedZip(entries: [(String, Data)]) -> Data {
        let extra = Data([0x55, 0x54, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        var output = Data()
        var stored: [StoredEntry] = []
        for (name, value) in entries {
            let nameData = Data(name.utf8)
            let checksum = crc32(value)
            let offset = UInt32(output.count)
            output.appendLittleEndian(UInt32(0x04034b50))
            output.appendLittleEndian(UInt16(10))
            output.appendLittleEndian(UInt16(0x0800))
            output.appendLittleEndian(UInt16(0))
            output.appendLittleEndian(UInt16(0))
            output.appendLittleEndian(UInt16(0x0021))
            output.appendLittleEndian(checksum)
            output.appendLittleEndian(UInt32(value.count))
            output.appendLittleEndian(UInt32(value.count))
            output.appendLittleEndian(UInt16(nameData.count))
            output.appendLittleEndian(UInt16(extra.count))
            output.append(nameData)
            output.append(extra)
            output.append(value)
            stored.append(.init(name: nameData, value: value, checksum: checksum, offset: offset))
        }
        let centralOffset = UInt32(output.count)
        for entry in stored {
            output.appendLittleEndian(UInt32(0x02014b50))
            output.appendLittleEndian(UInt16(10))
            output.appendLittleEndian(UInt16(10))
            output.appendLittleEndian(UInt16(0x0800))
            output.appendLittleEndian(UInt16(0))
            output.appendLittleEndian(UInt16(0))
            output.appendLittleEndian(UInt16(0x0021))
            output.appendLittleEndian(entry.checksum)
            output.appendLittleEndian(UInt32(entry.value.count))
            output.appendLittleEndian(UInt32(entry.value.count))
            output.appendLittleEndian(UInt16(entry.name.count))
            output.appendLittleEndian(UInt16(extra.count))
            output.appendLittleEndian(UInt16(0))
            output.appendLittleEndian(UInt16(0))
            output.appendLittleEndian(UInt16(0))
            output.appendLittleEndian(UInt32(0))
            output.appendLittleEndian(entry.offset)
            output.append(entry.name)
            output.append(extra)
        }
        let centralSize = UInt32(output.count) - centralOffset
        output.appendLittleEndian(UInt32(0x06054b50))
        output.appendLittleEndian(UInt16(0))
        output.appendLittleEndian(UInt16(0))
        output.appendLittleEndian(UInt16(stored.count))
        output.appendLittleEndian(UInt16(stored.count))
        output.appendLittleEndian(centralSize)
        output.appendLittleEndian(centralOffset)
        output.appendLittleEndian(UInt16(0))
        return output
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc = UInt32.max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0)
            }
        }
        return crc ^ UInt32.max
    }
}

private extension Data {
    func integer<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) throws -> T {
        guard offset >= 0, offset <= count - MemoryLayout<T>.size else {
            throw NyoraBackupCodec.Error.invalidArchive
        }
        return self[offset..<(offset + MemoryLayout<T>.size)].enumerated().reduce(0) { value, pair in
            value | T(pair.element) << T(pair.offset * 8)
        }
    }

    func slice(_ offset: Int, count length: Int) throws -> Data {
        guard offset >= 0, length >= 0, offset <= count - length else {
            throw NyoraBackupCodec.Error.invalidArchive
        }
        return self[offset..<(offset + length)]
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
