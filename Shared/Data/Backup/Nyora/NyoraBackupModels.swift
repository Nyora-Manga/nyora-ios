import Foundation

enum NyoraJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case boolean(Bool)
    case object([String: NyoraJSONValue])
    case array([NyoraJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .boolean(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: NyoraJSONValue].self) {
            self = .object(value)
        } else {
            self = .array(try container.decode([NyoraJSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
            case let .string(value): try container.encode(value)
            case let .number(value): try container.encode(value)
            case let .boolean(value): try container.encode(value)
            case let .object(value): try container.encode(value)
            case let .array(value): try container.encode(value)
            case .null: try container.encodeNil()
        }
    }
}

struct NyoraBackupSnapshot: Codable, Equatable, Sendable {
    static let format = "app.nyora.backup"
    static let currentSchemaVersion = 1
    static let portableDataMode = "portable-data"

    var schemaVersion: Int
    var archiveID: String
    var createdAt: String
    var appVersion: String
    var platform: String
    var mode: String
    var sources: [NyoraBackupSource]
    var categories: [NyoraBackupCategory]
    var preferences: [NyoraBackupPreference]
    var manga: [NyoraBackupManga]
    var chapters: [NyoraBackupChapter]
    var library: [NyoraBackupLibrary]
    var history: [NyoraBackupHistory]
    var bookmarks: [NyoraBackupBookmark]
    var tracking: [NyoraBackupTracking]
    var omissions: [String: Int]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        archiveID: String,
        createdAt: String,
        appVersion: String,
        platform: String,
        mode: String = Self.portableDataMode,
        sources: [NyoraBackupSource] = [],
        categories: [NyoraBackupCategory] = [],
        preferences: [NyoraBackupPreference] = [],
        manga: [NyoraBackupManga] = [],
        chapters: [NyoraBackupChapter] = [],
        library: [NyoraBackupLibrary] = [],
        history: [NyoraBackupHistory] = [],
        bookmarks: [NyoraBackupBookmark] = [],
        tracking: [NyoraBackupTracking] = [],
        omissions: [String: Int] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.archiveID = archiveID
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.platform = platform
        self.mode = mode
        self.sources = sources
        self.categories = categories
        self.preferences = preferences
        self.manga = manga
        self.chapters = chapters
        self.library = library
        self.history = history
        self.bookmarks = bookmarks
        self.tracking = tracking
        self.omissions = omissions
    }
}

struct NyoraBackupSource: Codable, Equatable, Sendable {
    var id: String
    var catalogueRevision: String
    var installed: Bool
    var pinned: Bool
    var preferences: [String: NyoraJSONValue]
    var updatedAt: String
    var deletedAt: String?

    init(
        id: String,
        catalogueRevision: String,
        installed: Bool = false,
        pinned: Bool = false,
        preferences: [String: NyoraJSONValue] = [:],
        updatedAt: String,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.catalogueRevision = catalogueRevision
        self.installed = installed
        self.pinned = pinned
        self.preferences = preferences
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

struct NyoraBackupCategory: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var sortOrder: Int
    var updatedAt: String
    var deletedAt: String?

    init(id: String, title: String, sortOrder: Int, updatedAt: String, deletedAt: String? = nil) {
        self.id = id
        self.title = title
        self.sortOrder = sortOrder
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

struct NyoraBackupPreference: Codable, Equatable, Sendable {
    var key: String
    var value: NyoraJSONValue
    var updatedAt: String
    var deletedAt: String?
    var id: String

    init(key: String, value: NyoraJSONValue, updatedAt: String, deletedAt: String? = nil, id: String? = nil) {
        self.key = key
        self.value = value
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.id = id ?? key
    }
}

struct NyoraBackupManga: Codable, Equatable, Sendable {
    var id: String
    var sourceID: String
    var contentKey: String
    var title: String
    var updatedAt: String
    var deletedAt: String?
    var description: String?
    var author: String?
    var artist: String?
    var genres: [String]
    var coverURL: String?

    init(
        id: String,
        sourceID: String,
        contentKey: String,
        title: String,
        updatedAt: String,
        deletedAt: String? = nil,
        description: String? = nil,
        author: String? = nil,
        artist: String? = nil,
        genres: [String] = [],
        coverURL: String? = nil
    ) {
        self.id = id
        self.sourceID = sourceID
        self.contentKey = contentKey
        self.title = title
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.description = description
        self.author = author
        self.artist = artist
        self.genres = genres
        self.coverURL = coverURL
    }

    enum CodingKeys: String, CodingKey {
        case id, contentKey, title, updatedAt, deletedAt, description, author, artist, genres
        case sourceID = "sourceId"
        case coverURL = "coverUrl"
    }
}

struct NyoraBackupChapter: Codable, Equatable, Sendable {
    var id: String
    var mangaID: String
    var chapterKey: String
    var name: String
    var updatedAt: String
    var deletedAt: String?
    var number: Double?
    var uploadedAt: String?

    init(
        id: String,
        mangaID: String,
        chapterKey: String,
        name: String,
        updatedAt: String,
        deletedAt: String? = nil,
        number: Double? = nil,
        uploadedAt: String? = nil
    ) {
        self.id = id
        self.mangaID = mangaID
        self.chapterKey = chapterKey
        self.name = name
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.number = number
        self.uploadedAt = uploadedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, chapterKey, name, updatedAt, deletedAt, number, uploadedAt
        case mangaID = "mangaId"
    }
}

struct NyoraBackupLibrary: Codable, Equatable, Sendable {
    var mangaID: String
    var addedAt: String
    var categoryIDs: [String]
    var updatePolicy: String?
    var updatedAt: String
    var deletedAt: String?
    var id: String

    init(
        mangaID: String,
        addedAt: String,
        categoryIDs: [String] = [],
        updatePolicy: String? = nil,
        updatedAt: String? = nil,
        deletedAt: String? = nil,
        id: String? = nil
    ) {
        self.mangaID = mangaID
        self.addedAt = addedAt
        self.categoryIDs = categoryIDs
        self.updatePolicy = updatePolicy
        self.updatedAt = updatedAt ?? addedAt
        self.deletedAt = deletedAt
        self.id = id ?? mangaID
    }

    enum CodingKeys: String, CodingKey {
        case addedAt, updatePolicy, updatedAt, deletedAt, id
        case mangaID = "mangaId"
        case categoryIDs = "categoryIds"
    }
}

struct NyoraBackupHistory: Codable, Equatable, Sendable {
    var mangaID: String
    var chapterID: String?
    var page: Int?
    var percent: Double?
    var updatedAt: String
    var readDurationSeconds: Int64?
    var deletedAt: String?
    var id: String

    init(
        mangaID: String,
        chapterID: String? = nil,
        page: Int? = nil,
        percent: Double? = nil,
        updatedAt: String,
        readDurationSeconds: Int64? = nil,
        deletedAt: String? = nil,
        id: String? = nil
    ) {
        self.mangaID = mangaID
        self.chapterID = chapterID
        self.page = page
        self.percent = percent
        self.updatedAt = updatedAt
        self.readDurationSeconds = readDurationSeconds
        self.deletedAt = deletedAt
        self.id = id ?? "\(mangaID):\(chapterID ?? "")"
    }

    enum CodingKeys: String, CodingKey {
        case page, percent, updatedAt, readDurationSeconds, deletedAt, id
        case mangaID = "mangaId"
        case chapterID = "chapterId"
    }
}

struct NyoraBackupBookmark: Codable, Equatable, Sendable {
    var id: String
    var mangaID: String
    var chapterID: String?
    var page: Int?
    var note: String?
    var updatedAt: String
    var deletedAt: String?

    init(
        id: String,
        mangaID: String,
        chapterID: String? = nil,
        page: Int? = nil,
        note: String? = nil,
        updatedAt: String,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.mangaID = mangaID
        self.chapterID = chapterID
        self.page = page
        self.note = note
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, page, note, updatedAt, deletedAt
        case mangaID = "mangaId"
        case chapterID = "chapterId"
    }
}

struct NyoraBackupTracking: Codable, Equatable, Sendable {
    var id: String
    var mangaID: String
    var service: String
    var status: String
    var updatedAt: String
    var progress: Double?
    var score: Double?
    var deletedAt: String?

    init(
        id: String,
        mangaID: String,
        service: String,
        status: String,
        updatedAt: String,
        progress: Double? = nil,
        score: Double? = nil,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.mangaID = mangaID
        self.service = service
        self.status = status
        self.updatedAt = updatedAt
        self.progress = progress
        self.score = score
        self.deletedAt = deletedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, service, status, updatedAt, progress, score, deletedAt
        case mangaID = "mangaId"
    }
}
