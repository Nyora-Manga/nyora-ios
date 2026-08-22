import CryptoKit
import Foundation

enum NyoraBackupIdentity {
    enum Error: Swift.Error, Equatable {
        case invalidRemoteSourceID
        case emptyContentKey
        case invalidMangaID
        case invalidChapterID
        case emptyChapterKey
    }

    private static let sourcePattern = /^data:[a-z0-9][a-z0-9._-]*$/
    private static let digestPattern = /^[0-9a-f]{64}$/

    @discardableResult
    static func requireRemoteSourceID(_ sourceID: String) throws -> String {
        guard sourceID.wholeMatch(of: sourcePattern) != nil else {
            throw Error.invalidRemoteSourceID
        }
        return sourceID
    }

    static func mangaID(sourceID: String, contentKey: String) throws -> String {
        try requireRemoteSourceID(sourceID)
        guard !contentKey.isEmpty else { throw Error.emptyContentKey }
        return digest("\(sourceID)\0\(contentKey)")
    }

    static func chapterID(mangaID: String, chapterKey: String) throws -> String {
        guard mangaID.wholeMatch(of: digestPattern) != nil else { throw Error.invalidMangaID }
        guard !chapterKey.isEmpty else { throw Error.emptyChapterKey }
        return digest("\(mangaID)\0\(chapterKey)")
    }

    static func historyID(mangaID: String, chapterID: String) throws -> String {
        guard mangaID.wholeMatch(of: digestPattern) != nil else { throw Error.invalidMangaID }
        guard chapterID.wholeMatch(of: digestPattern) != nil else { throw Error.invalidChapterID }
        return digest("\(mangaID)\0\(chapterID)")
    }

    static func isCanonicalEntityID(_ value: String) -> Bool {
        value.wholeMatch(of: digestPattern) != nil
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
