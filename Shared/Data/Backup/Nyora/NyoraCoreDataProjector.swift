import CoreData
import CryptoKit
import Foundation

enum NyoraPortableTrackingStatus {
    static let fallback = "unknown"

    static func normalized(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return fallback }
        return value
    }
}

enum NyoraPortableCategoryFilter {
    static func includes(isFilterGroup: Bool) -> Bool { !isFilterGroup }
}

struct NyoraCoreDataProjector {
    private let bookmarkSink: NyoraBackupBookmarkSink?
    private let appVersion: String

    init(
        bookmarkSink: NyoraBackupBookmarkSink? = nil,
        appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    ) {
        self.bookmarkSink = bookmarkSink
        self.appVersion = appVersion
    }

    func project(
        container: NSPersistentContainer,
        archiveID: String,
        createdAt: String
    ) async throws -> NyoraBackupSnapshot {
        try await container.performBackgroundTask { context in
            try project(context: context, archiveID: archiveID, createdAt: createdAt)
        }
    }

    func project(
        context: NSManagedObjectContext,
        archiveID: String,
        createdAt: String
    ) throws -> NyoraBackupSnapshot {
        let mangaObjects = try fetch("Manga", in: context)
        let portableMangaObjects = mangaObjects.filter {
            isPortableSource(string("sourceId", on: $0)) && !bool("nyoraBackupExcluded", on: $0)
        }
        let localMangaCount = mangaObjects.count - portableMangaObjects.count

        var mangaIDs: [NSManagedObjectID: String] = [:]
        var mangaIDsByKey: [String: String] = [:]
        var manga: [NyoraBackupManga] = []
        for object in portableMangaObjects {
            let sourceID = string("sourceId", on: object)
            let contentKey = string("id", on: object)
            guard let id = try? NyoraBackupIdentity.mangaID(sourceID: sourceID, contentKey: contentKey) else { continue }
            mangaIDs[object.objectID] = id
            mangaIDsByKey[compoundKey(sourceID, contentKey)] = id
            manga.append(.init(
                id: id,
                sourceID: sourceID,
                contentKey: contentKey,
                title: string("title", on: object),
                updatedAt: timestamp("nyoraUpdatedAt", on: object, fallback: createdAt),
                deletedAt: timestampIfPresent("nyoraDeletedAt", on: object),
                description: optionalString("desc", on: object),
                author: optionalString("author", on: object),
                artist: optionalString("artist", on: object),
                genres: (object.value(forKey: "tags") as? [String] ?? []).sorted(),
                coverURL: optionalString("cover", on: object)
            ))
        }
        manga.sort { $0.id < $1.id }

        var chapterIDs: [NSManagedObjectID: String] = [:]
        var chapterIDsByKey: [String: String] = [:]
        var chapters: [NyoraBackupChapter] = []
        for object in try fetch("Chapter", in: context) where
            isPortableSource(string("sourceId", on: object)) && !bool("nyoraBackupExcluded", on: object) {
            let sourceID = string("sourceId", on: object)
            let contentKey = string("mangaId", on: object)
            guard let mangaID = mangaIDsByKey[compoundKey(sourceID, contentKey)] else { continue }
            let chapterKey = string("id", on: object)
            guard let id = try? NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: chapterKey) else { continue }
            chapterIDs[object.objectID] = id
            chapterIDsByKey[chapterCompoundKey(sourceID, contentKey, chapterKey)] = id
            let chapterNumber = (object.value(forKey: "chapter") as? NSNumber)?.doubleValue
            chapters.append(.init(
                id: id,
                mangaID: mangaID,
                chapterKey: chapterKey,
                name: optionalString("title", on: object) ?? "",
                updatedAt: timestamp("nyoraUpdatedAt", on: object, fallback: createdAt),
                deletedAt: timestampIfPresent("nyoraDeletedAt", on: object),
                number: chapterNumber == -1 ? nil : chapterNumber,
                uploadedAt: date("dateUploaded", on: object).map(NyoraBackupDate.string)
            ))
        }
        chapters.sort { $0.id < $1.id }

        let categoryObjects = try fetch("Category", in: context).filter {
            !bool("nyoraBackupExcluded", on: $0)
                && NyoraPortableCategoryFilter.includes(isFilterGroup: bool("group", on: $0))
        }
        var categoryIDs: [NSManagedObjectID: String] = [:]
        for object in categoryObjects {
            categoryIDs[object.objectID] = portableCategoryID(object)
        }

        var library: [NyoraBackupLibrary] = []
        var usedCategoryIDs = Set<String>()
        for object in try fetch("LibraryManga", in: context) {
            guard
                let mangaObject = object.value(forKey: "manga") as? NSManagedObject,
                let mangaID = mangaIDs[mangaObject.objectID]
            else { continue }
            let membership = ((object.value(forKey: "categories") as? NSSet)?.allObjects as? [NSManagedObject] ?? [])
                .compactMap { categoryIDs[$0.objectID] }
                .sorted()
            usedCategoryIDs.formUnion(membership)
            let addedAt = date("dateAdded", on: object).map(NyoraBackupDate.string) ?? createdAt
            library.append(.init(
                mangaID: mangaID,
                addedAt: addedAt,
                categoryIDs: membership,
                updatedAt: timestamp("nyoraUpdatedAt", on: object, fallback: addedAt),
                deletedAt: timestampIfPresent("nyoraDeletedAt", on: object)
            ))
        }
        library.sort { $0.id < $1.id }

        let categories = categoryObjects.compactMap { object -> NyoraBackupCategory? in
            guard let id = categoryIDs[object.objectID] else { return nil }
            let members = (object.value(forKey: "libraryObjects") as? NSSet)?.allObjects as? [NSManagedObject] ?? []
            guard usedCategoryIDs.contains(id) || members.isEmpty else { return nil }
            return .init(
                id: id,
                title: string("title", on: object),
                sortOrder: Int((object.value(forKey: "sort") as? NSNumber)?.int16Value ?? 0),
                updatedAt: timestamp("nyoraUpdatedAt", on: object, fallback: createdAt),
                deletedAt: timestampIfPresent("nyoraDeletedAt", on: object)
            )
        }.sorted { $0.id < $1.id }

        var history: [NyoraBackupHistory] = []
        for object in try fetch("History", in: context) where
            isPortableSource(string("sourceId", on: object)) && !bool("nyoraBackupExcluded", on: object) {
            let sourceID = string("sourceId", on: object)
            let contentKey = string("mangaId", on: object)
            guard let mangaID = mangaIDsByKey[compoundKey(sourceID, contentKey)] else { continue }
            let chapterKey = string("chapterId", on: object)
            let chapterID = chapterIDsByKey[chapterCompoundKey(sourceID, contentKey, chapterKey)]
            let page = Int((object.value(forKey: "progress") as? NSNumber)?.int16Value ?? 0)
            let total = Int((object.value(forKey: "total") as? NSNumber)?.int16Value ?? 0)
            history.append(.init(
                mangaID: mangaID,
                chapterID: chapterID,
                page: page,
                percent: total > 0 ? Double(page) / Double(total) : nil,
                updatedAt: timestamp(
                    "nyoraUpdatedAt",
                    on: object,
                    fallback: date("dateRead", on: object).map(NyoraBackupDate.string) ?? createdAt
                ),
                deletedAt: timestampIfPresent("nyoraDeletedAt", on: object)
            ))
        }
        history.sort { $0.id < $1.id }

        var tracking: [NyoraBackupTracking] = []
        for object in try fetch("Track", in: context) where isPortableSource(string("sourceId", on: object)) {
            let sourceID = string("sourceId", on: object)
            guard let mangaID = mangaIDsByKey[compoundKey(sourceID, string("mangaId", on: object))] else { continue }
            let service = string("trackerId", on: object)
            let remoteID = string("id", on: object)
            tracking.append(.init(
                id: "\(service):\(remoteID)",
                mangaID: mangaID,
                service: service,
                status: NyoraPortableTrackingStatus.normalized(optionalString("nyoraStatus", on: object)),
                updatedAt: timestamp("nyoraUpdatedAt", on: object, fallback: createdAt),
                progress: (object.value(forKey: "nyoraProgress") as? NSNumber)?.doubleValue,
                score: (object.value(forKey: "nyoraScore") as? NSNumber)?.doubleValue,
                deletedAt: timestampIfPresent("nyoraDeletedAt", on: object)
            ))
        }
        tracking.sort { $0.id < $1.id }

        let exportedMangaIDs = Set(manga.map(\.id))
        let exportedChapterIDs = Set(chapters.map(\.id))
        let bookmarks = (bookmarkSink?.snapshot() ?? []).filter {
            exportedMangaIDs.contains($0.mangaID) && ($0.chapterID.map(exportedChapterIDs.contains) ?? true)
        }.sorted { $0.id < $1.id }

        var sourceDates: [String: String] = [:]
        for row in manga {
            sourceDates[row.sourceID] = max(sourceDates[row.sourceID] ?? createdAt, row.updatedAt)
        }
        for object in try fetch("Source", in: context) {
            let id = string("id", on: object)
            guard isPortableSource(id) else { continue }
            sourceDates[id] = max(sourceDates[id] ?? createdAt, timestamp("nyoraUpdatedAt", on: object, fallback: createdAt))
        }
        let sources = sourceDates.keys.sorted().map { id in
            NyoraBackupSource(id: id, catalogueRevision: "", updatedAt: sourceDates[id] ?? createdAt)
        }

        return NyoraBackupSnapshot(
            archiveID: archiveID,
            createdAt: createdAt,
            appVersion: appVersion,
            platform: "ios",
            sources: sources,
            categories: categories,
            manga: manga,
            chapters: chapters,
            library: library,
            history: history,
            bookmarks: bookmarks,
            tracking: tracking,
            omissions: localMangaCount == 0 ? [:] : ["localManga": localMangaCount]
        )
    }

    private func fetch(_ entityName: String, in context: NSManagedObjectContext) throws -> [NSManagedObject] {
        try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entityName))
    }

    private func isPortableSource(_ sourceID: String) -> Bool {
        sourceID.hasPrefix("data:")
    }

    private func compoundKey(_ sourceID: String, _ contentKey: String) -> String {
        "\(sourceID)\u{0}\(contentKey)"
    }

    private func chapterCompoundKey(_ sourceID: String, _ contentKey: String, _ chapterKey: String) -> String {
        "\(sourceID)\u{0}\(contentKey)\u{0}\(chapterKey)"
    }

    private func string(_ key: String, on object: NSManagedObject) -> String {
        optionalString(key, on: object) ?? ""
    }

    private func optionalString(_ key: String, on object: NSManagedObject) -> String? {
        guard object.entity.attributesByName[key] != nil else { return nil }
        return object.value(forKey: key) as? String
    }

    private func date(_ key: String, on object: NSManagedObject) -> Date? {
        guard object.entity.attributesByName[key] != nil else { return nil }
        return object.value(forKey: key) as? Date
    }

    private func bool(_ key: String, on object: NSManagedObject) -> Bool {
        guard object.entity.attributesByName[key] != nil else { return false }
        return (object.value(forKey: key) as? NSNumber)?.boolValue ?? false
    }

    private func timestamp(_ key: String, on object: NSManagedObject, fallback: String) -> String {
        date(key, on: object).map(NyoraBackupDate.string) ?? fallback
    }

    private func timestampIfPresent(_ key: String, on object: NSManagedObject) -> String? {
        date(key, on: object).map(NyoraBackupDate.string)
    }

    private func portableCategoryID(_ object: NSManagedObject) -> String {
        if let id = optionalString("nyoraPortableID", on: object), UUID(uuidString: id) != nil {
            return id.lowercased()
        }
        let digest = Array(SHA256.hash(data: Data(
            ("category\u{0}" + object.objectID.uriRepresentation().absoluteString).utf8
        )).prefix(16))
        var bytes = digest
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )).uuidString.lowercased()
    }
}
