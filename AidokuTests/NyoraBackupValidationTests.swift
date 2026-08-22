import CryptoKit
import Foundation
import Testing
@testable import Aidoku

@Suite("Nyora backup strict validation")
struct NyoraBackupValidationTests {
    @Test("Rejects archive, section, total, ratio, and row limit breaches")
    func boundedLimits() throws {
        let bytes = try fixtureBytes()

        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(bytes, limits: .init(maxArchiveBytes: bytes.count - 1))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(bytes, limits: .init(maxSectionBytes: 1))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(bytes, limits: .init(maxTotalUncompressedBytes: 1))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(bytes, limits: .init(maxCompressionRatio: 0.5))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(bytes, limits: .init(maxRecordsPerSection: 0))
        }
    }

    @Test("Rejects trailing garbage, multidisk, ZIP64, encryption, and data descriptors")
    func unsupportedZipConstructs() throws {
        let bytes = try fixtureBytes()
        var trailing = bytes
        trailing.append(0)
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.decode(trailing) }

        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(mutatingEOCD(bytes, fieldOffset: 4, value: UInt16(1)))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(mutatingEOCD(bytes, fieldOffset: 10, value: UInt16.max))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(mutatingFirstCentralFlags(bytes, value: 0x0001))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(mutatingFirstCentralFlags(bytes, value: 0x0008))
        }
    }

    @Test("Rejects Unix symbolic-link entries before extraction")
    func symbolicLinkEntry() throws {
        let bytes = try fixtureBytes()
        var result = bytes
        let eocd = result.count - 22
        let centralOffset = Int(result.readLittleEndian(UInt32.self, at: eocd + 16))
        result.writeLittleEndian(UInt16(3 << 8 | 20), at: centralOffset + 4)
        result.writeLittleEndian(UInt32(0xa1ff << 16), at: centralOffset + 38)

        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(result)
        }
        #expect(!NyoraBackupZipEntryValidator.isRegularFile(versionMadeBy: 3 << 8 | 20, externalAttributes: 0xa1ff << 16))
    }

    @Test("Rejects unsafe, duplicate, unknown, and out-of-order entry names")
    func entryNamesAndOrder() throws {
        let bytes = try fixtureBytes()
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingASCII(bytes, "sources.json", "/ources.json"))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingASCII(bytes, "sources.json", "\\ources.json"))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingASCII(bytes, "manga.ndjson", "sources.json"))
        }
        let swapped = replacingASCII(
            replacingASCII(bytes, "sources.json", "_______.json"),
            "manga.ndjson",
            "sources.json"
        )
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingASCII(swapped, "_______.json", "manga.ndjson"))
        }
    }

    @Test("Rejects manifest checksum, count, length, and required-field corruption")
    func manifestIntegrity() throws {
        let bytes = try fixtureBytes()
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingStoredEntryText(bytes, "\"recordCount\":1", "\"recordCount\":2"))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingStoredEntryText(bytes, "\"byteLength\":200", "\"byteLength\":201"))
        }
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingStoredEntryText(bytes, "\"omissions\"", "\"omissionx\""))
        }
        let checksum = "6d2e1dbbcc4e29b7224aeb5037ba4a8cd326ae421cd08b727890cfb64bcdf5c1"
        let corruptChecksum = "0" + checksum.dropFirst()
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingStoredEntryText(bytes, checksum, String(corruptChecksum)))
        }
    }

    @Test("Rejects malformed UTF-8 and invalid NDJSON framing")
    func textFraming() throws {
        let bytes = try fixtureBytes()
        let oldHash = sha256(storedEntryData(bytes, entry: "manga.ndjson"))
        let malformed = replacingStoredEntry(
            bytes,
            entry: "manga.ndjson",
            old: Data("Berserk".utf8),
            new: Data([0x42, 0x65, 0x72, 0x73, 0x65, 0x72, 0xc3])
        )
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingStoredEntryText(malformed, oldHash, sha256(storedEntryData(malformed, entry: "manga.ndjson"))))
        }
        let badFraming = replacingStoredEntryText(
            bytes,
            entry: "manga.ndjson",
            "Berserk",
            "Berser\n"
        )
        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupCodec.decode(replacingStoredEntryText(badFraming, oldHash, sha256(storedEntryData(badFraming, entry: "manga.ndjson"))))
        }
    }

    @Test("Rejects duplicate IDs in every portable section")
    func duplicateEntityIDs() throws {
        let base = try snapshot()
        var duplicates: [NyoraBackupSnapshot] = []
        var value = base; value.sources.append(value.sources[0]); duplicates.append(value)
        value = base; value.categories.append(value.categories[0]); duplicates.append(value)
        value = base; value.preferences.append(value.preferences[0]); duplicates.append(value)
        value = base; value.manga.append(value.manga[0]); duplicates.append(value)
        value = base; value.chapters.append(value.chapters[0]); duplicates.append(value)
        value = base; value.library.append(value.library[0]); duplicates.append(value)
        value = base; value.history.append(value.history[0]); duplicates.append(value)
        value = base; value.bookmarks.append(value.bookmarks[0]); duplicates.append(value)
        value = base; value.tracking.append(value.tracking[0]); duplicates.append(value)

        for duplicate in duplicates {
            #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(duplicate) }
        }
    }

    @Test("Rejects invalid headers, timestamps, canonical identities, and graph references")
    func graphValidation() throws {
        let base = try snapshot()
        var invalid = base
        invalid.archiveID = "not-a-uuid"
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.createdAt = "2026-08-21T12:34:56Z"
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.sources[0].id = "parser:MANGADEX"
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.manga[0].id = String(repeating: "a", count: 64)
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.chapters[0].mangaID = String(repeating: "a", count: 64)
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.library[0].categoryIDs = ["missing-category"]
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.history[0].mangaID = String(repeating: "a", count: 64)
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.tracking[0].service = "AniList"
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }
    }

    @Test("Rejects non-finite portable numeric values")
    func nonFiniteNumbers() throws {
        let base = try snapshot()

        var invalid = base
        invalid.chapters[0].number = .nan
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.history[0].percent = .infinity
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        invalid = base
        invalid.tracking[0].progress = -.infinity
        #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }

        #expect(throws: NyoraBackupCodec.Error.self) {
            try NyoraBackupNumericValidator.requireFinite(.number(.nan))
        }
    }

    @Test("History percentages are bounded and tiny finite values cannot overflow materialization")
    func historyPercentageBounds() throws {
        let base = try snapshot()
        for percent in [-0.0001, 1.0001] {
            var invalid = base
            invalid.history[0].percent = percent
            #expect(throws: NyoraBackupCodec.Error.self) { try NyoraBackupCodec.encode(invalid) }
        }

        #expect(
            NyoraPortableHistoryProgress.totalPages(
                page: 1,
                percent: Double.leastNonzeroMagnitude
            ) == Int(Int16.max)
        )
    }

    private func fixtureBytes() throws -> Data {
        let url = try #require(Bundle(for: ValidationFixtureToken.self).url(forResource: "golden-minimal", withExtension: "nyorabk"))
        return try Data(contentsOf: url)
    }

    private func snapshot() throws -> NyoraBackupSnapshot {
        try NyoraBackupCodec.decode(fixtureBytes())
    }

    private func mutatingEOCD(_ data: Data, fieldOffset: Int, value: UInt16) -> Data {
        var result = data
        let offset = result.count - 22 + fieldOffset
        result.writeLittleEndian(value, at: offset)
        return result
    }

    private func mutatingFirstCentralFlags(_ data: Data, value: UInt16) -> Data {
        var result = data
        let eocd = result.count - 22
        let centralOffset = Int(result.readLittleEndian(UInt32.self, at: eocd + 16))
        result.writeLittleEndian(value, at: centralOffset + 8)
        return result
    }

    private func replacingASCII(_ data: Data, _ old: String, _ new: String) -> Data {
        precondition(old.utf8.count == new.utf8.count)
        var result = data
        let needle = Data(old.utf8)
        let replacement = Data(new.utf8)
        var searchStart = result.startIndex
        while searchStart < result.endIndex,
              let range = result.range(of: needle, in: searchStart..<result.endIndex) {
            result.replaceSubrange(range, with: replacement)
            searchStart = range.lowerBound + replacement.count
        }
        return result
    }

    private func replacingStoredEntryText(
        _ data: Data,
        entry: String = "manifest.json",
        _ old: String,
        _ new: String
    ) -> Data {
        replacingStoredEntry(data, entry: entry, old: Data(old.utf8), new: Data(new.utf8))
    }

    private func replacingStoredEntry(_ data: Data, entry: String, old: Data, new: Data) -> Data {
        precondition(old.count == new.count)
        var result = data
        let name = Data(entry.utf8)
        let localNameRange = try! #require(result.range(of: name))
        let localOffset = localNameRange.lowerBound - 30
        let nameLength = Int(result.readLittleEndian(UInt16.self, at: localOffset + 26))
        let extraLength = Int(result.readLittleEndian(UInt16.self, at: localOffset + 28))
        let contentLength = Int(result.readLittleEndian(UInt32.self, at: localOffset + 22))
        let contentStart = localOffset + 30 + nameLength + extraLength
        let contentRange = contentStart..<(contentStart + contentLength)
        let replacementRange = try! #require(result.range(of: old, in: contentRange))
        result.replaceSubrange(replacementRange, with: new)

        let checksum = crc32(result[contentRange])
        result.writeLittleEndian(checksum, at: localOffset + 14)
        let eocd = result.count - 22
        var centralOffset = Int(result.readLittleEndian(UInt32.self, at: eocd + 16))
        while result.readLittleEndian(UInt32.self, at: centralOffset) == 0x02014b50 {
            let centralNameLength = Int(result.readLittleEndian(UInt16.self, at: centralOffset + 28))
            let centralExtraLength = Int(result.readLittleEndian(UInt16.self, at: centralOffset + 30))
            let centralCommentLength = Int(result.readLittleEndian(UInt16.self, at: centralOffset + 32))
            let centralName = result[(centralOffset + 46)..<(centralOffset + 46 + centralNameLength)]
            if centralName.elementsEqual(name) {
                result.writeLittleEndian(checksum, at: centralOffset + 16)
                break
            }
            centralOffset += 46 + centralNameLength + centralExtraLength + centralCommentLength
        }
        return result
    }

    private func storedEntryData(_ data: Data, entry: String) -> Data {
        let name = Data(entry.utf8)
        let localNameRange = try! #require(data.range(of: name))
        let localOffset = localNameRange.lowerBound - 30
        let nameLength = Int(data.readLittleEndian(UInt16.self, at: localOffset + 26))
        let extraLength = Int(data.readLittleEndian(UInt16.self, at: localOffset + 28))
        let contentLength = Int(data.readLittleEndian(UInt32.self, at: localOffset + 22))
        let contentStart = localOffset + 30 + nameLength + extraLength
        return data[contentStart..<(contentStart + contentLength)]
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func crc32(_ bytes: Data.SubSequence) -> UInt32 {
        var checksum = UInt32.max
        for byte in bytes {
            checksum ^= UInt32(byte)
            for _ in 0..<8 {
                checksum = (checksum >> 1) ^ ((checksum & 1) == 1 ? 0xedb88320 : 0)
            }
        }
        return checksum ^ UInt32.max
    }
}

private final class ValidationFixtureToken {}

private extension Data {
    func readLittleEndian<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        self[offset..<(offset + MemoryLayout<T>.size)].enumerated().reduce(0) { value, pair in
            value | T(pair.element) << T(pair.offset * 8)
        }
    }

    mutating func writeLittleEndian<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        for byte in 0..<MemoryLayout<T>.size {
            self[offset + byte] = UInt8(truncatingIfNeeded: value >> T(byte * 8))
        }
    }
}
