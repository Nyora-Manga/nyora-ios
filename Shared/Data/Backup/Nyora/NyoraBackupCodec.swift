import CryptoKit
import Foundation
import ZIPFoundation

enum NyoraBackupCodec {
    enum Error: Swift.Error, Equatable {
        case invalidArchive
        case unsupportedVersion(Int)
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

    static func decode(_ bytes: Data) throws -> NyoraBackupSnapshot {
        let archive: Archive
        do {
            archive = try Archive(data: bytes, accessMode: .read)
        } catch {
            throw Error.invalidArchive
        }
        var entries: [String: Data] = [:]
        do {
            for entry in archive {
                var data = Data()
                try archive.extract(entry) { data.append($0) }
                entries[entry.path] = data
            }
        } catch {
            throw Error.invalidArchive
        }
        guard entries.count == sectionEntries.count + 1,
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
            return NyoraBackupSnapshot(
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
        guard let text = String(data: data, encoding: .utf8) else { throw Error.invalidArchive }
        return try text.split(separator: "\n", omittingEmptySubsequences: true).map {
            try decoder.decode(type, from: Data($0.utf8))
        }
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
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
