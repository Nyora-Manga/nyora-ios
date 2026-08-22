import CoreData
import Foundation

enum NyoraPortableHistoryProgress {
    static func totalPages(page: Int, percent: Double?) -> Int {
        let page = max(0, min(page, Int(Int16.max)))
        guard let percent, percent.isFinite, percent > 0 else { return page }
        let quotient = Double(page) / percent
        guard quotient.isFinite, quotient < Double(Int16.max) else { return Int(Int16.max) }
        return max(page, Int(quotient.rounded()))
    }
}

struct NyoraCoreDataMaterializer {
    struct Result {
        let bookmarks: [NyoraBackupBookmark]
        let portableState: NyoraPortableApplicationState
    }

    func materialize(
        _ snapshot: NyoraBackupSnapshot,
        in context: NSManagedObjectContext,
        categoryMap: inout [String: String],
        bookmarkMap: inout [String: String]
    ) throws -> Result {
        let portableManga = snapshot.manga.filter { isPortableSource($0.sourceID) }
        let activeManga = portableManga.filter { $0.deletedAt == nil }
        let mangaRows = Dictionary(uniqueKeysWithValues: activeManga.map { ($0.id, $0) })
        let activeChapters = snapshot.chapters.filter { $0.deletedAt == nil && mangaRows[$0.mangaID] != nil }
        let chapterRows = Dictionary(uniqueKeysWithValues: activeChapters.map { ($0.id, $0) })

        try materializePortableState(snapshot, in: context)
        let categories = try materializeCategories(snapshot.categories, in: context, categoryMap: &categoryMap)
        let manga = try materializeManga(portableManga, in: context)
        let chapters = try materializeChapters(
            snapshot.chapters.filter { mangaRows[$0.mangaID] != nil || $0.deletedAt != nil },
            activeRows: activeChapters,
            manga: manga,
            in: context
        )
        try materializeLibrary(snapshot.library, manga: manga, categories: categories, in: context)
        try materializeHistory(snapshot.history, mangaRows: mangaRows, chapters: chapters, in: context)
        try materializeTracking(snapshot.tracking, mangaRows: mangaRows, in: context)

        // Category object IDs may be temporary until all graph insertions have finished.
        let temporaryCategories = categories.values.filter(\.objectID.isTemporaryID)
        if !temporaryCategories.isEmpty {
            try context.obtainPermanentIDs(for: temporaryCategories)
        }
        categoryMap = Dictionary(uniqueKeysWithValues: categories.map {
            ($0.key, $0.value.objectID.uriRepresentation().absoluteString)
        })

        let bookmarks = snapshot.bookmarks
            .filter {
                $0.deletedAt == nil && mangaRows[$0.mangaID] != nil &&
                    $0.page != nil && ($0.chapterID.map { chapterRows[$0] != nil } ?? false)
            }
            .sorted { $0.id < $1.id }
        for bookmark in bookmarks {
            guard let manga = mangaRows[bookmark.mangaID],
                  let chapterID = bookmark.chapterID,
                  let chapter = chapterRows[chapterID],
                  let page = bookmark.page else { continue }
            bookmarkMap[bookmark.id] = [manga.sourceID, manga.contentKey, chapter.chapterKey, String(page)]
                .joined(separator: "\u{1}")
        }
        return Result(
            bookmarks: bookmarks,
            portableState: .init(
                sources: snapshot.sources.filter { $0.deletedAt == nil },
                preferences: snapshot.preferences.filter { $0.deletedAt == nil }
            )
        )
    }

    private func materializeCategories(
        _ rows: [NyoraBackupCategory],
        in context: NSManagedObjectContext,
        categoryMap: inout [String: String]
    ) throws -> [String: NSManagedObject] {
        let existing = try fetch("Category", in: context)
        var existingByPortableID: [String: NSManagedObject] = [:]
        for object in existing {
            guard let id = string("nyoraPortableID", on: object), !id.isEmpty else { continue }
            existingByPortableID[id] = existingByPortableID[id] ?? object
        }
        let activeRows = rows.filter { $0.deletedAt == nil }
        let rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

        for object in existing {
            guard let portableID = string("nyoraPortableID", on: object), !portableID.isEmpty else { continue }
            let row = rowsByID[portableID]
            set(row == nil, for: "nyoraBackupExcluded", on: object)
            set(row?.deletedAt.flatMap(date), for: "nyoraDeletedAt", on: object)
        }

        var result: [String: NSManagedObject] = [:]
        for row in activeRows {
            let object = object(from: categoryMap[row.id], in: context, entityName: "Category")
                ?? existingByPortableID[row.id]
                ?? insert("Category", in: context)
            set(row.id, for: "nyoraPortableID", on: object)
            set(false, for: "nyoraBackupExcluded", on: object)
            set(nil, for: "nyoraDeletedAt", on: object)
            set(row.title, for: "title", on: object)
            set(Int16(clamping: row.sortOrder), for: "sort", on: object)
            set(date(row.updatedAt), for: "nyoraUpdatedAt", on: object)
            result[row.id] = object
        }
        return result
    }

    private func materializeManga(
        _ rows: [NyoraBackupManga],
        in context: NSManagedObjectContext
    ) throws -> [String: NSManagedObject] {
        let existing = try fetch("Manga", in: context)
        let portable = existing.filter { isPortableSource(string("sourceId", on: $0) ?? "") }
        let activeRows = rows.filter { $0.deletedAt == nil }
        let allRowsByKey = Dictionary(uniqueKeysWithValues: rows.map {
            (compoundKey($0.sourceID, $0.contentKey), $0)
        })
        let byKey = index(portable) {
            compoundKey(string("sourceId", on: $0) ?? "", string("id", on: $0) ?? "")
        }
        for object in portable {
            let key = compoundKey(string("sourceId", on: object) ?? "", string("id", on: object) ?? "")
            let row = allRowsByKey[key]
            set(row == nil, for: "nyoraBackupExcluded", on: object)
            set(row?.deletedAt.flatMap(date), for: "nyoraDeletedAt", on: object)
        }

        var result: [String: NSManagedObject] = [:]
        for row in activeRows {
            let object = byKey[compoundKey(row.sourceID, row.contentKey)] ?? insert("Manga", in: context)
            set(false, for: "nyoraBackupExcluded", on: object)
            set(nil, for: "nyoraDeletedAt", on: object)
            set(row.sourceID, for: "sourceId", on: object)
            set(row.contentKey, for: "id", on: object)
            set(row.title, for: "title", on: object)
            set(row.description, for: "desc", on: object)
            set(row.author, for: "author", on: object)
            set(row.artist, for: "artist", on: object)
            set(row.genres, for: "tags", on: object)
            set(row.coverURL, for: "cover", on: object)
            set(date(row.updatedAt), for: "nyoraUpdatedAt", on: object)
            result[row.id] = object
        }
        return result
    }

    private func materializeChapters(
        _ rows: [NyoraBackupChapter],
        activeRows: [NyoraBackupChapter],
        manga: [String: NSManagedObject],
        in context: NSManagedObjectContext
    ) throws -> [String: NSManagedObject] {
        let existing = try fetch("Chapter", in: context)
        let portable = existing.filter { isPortableSource(string("sourceId", on: $0) ?? "") }
        let mangaDetails = Dictionary(uniqueKeysWithValues: manga.map {
            ($0.key, (string("sourceId", on: $0.value) ?? "", string("id", on: $0.value) ?? ""))
        })
        let allRowsByKey = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, NyoraBackupChapter)? in
            guard let parent = mangaDetails[row.mangaID] else { return nil }
            return (chapterKey(parent.0, parent.1, row.chapterKey), row)
        })
        let byKey = index(portable) {
            chapterKey(
                string("sourceId", on: $0) ?? "",
                string("mangaId", on: $0) ?? "",
                string("id", on: $0) ?? ""
            )
        }
        for object in portable {
            let key = chapterKey(
                string("sourceId", on: object) ?? "",
                string("mangaId", on: object) ?? "",
                string("id", on: object) ?? ""
            )
            let row = allRowsByKey[key]
            set(row == nil, for: "nyoraBackupExcluded", on: object)
            set(row?.deletedAt.flatMap(date), for: "nyoraDeletedAt", on: object)
        }

        var result: [String: NSManagedObject] = [:]
        for row in activeRows {
            guard let parent = manga[row.mangaID], let details = mangaDetails[row.mangaID] else { continue }
            let object = byKey[chapterKey(details.0, details.1, row.chapterKey)] ?? insert("Chapter", in: context)
            set(false, for: "nyoraBackupExcluded", on: object)
            set(nil, for: "nyoraDeletedAt", on: object)
            set(details.0, for: "sourceId", on: object)
            set(details.1, for: "mangaId", on: object)
            set(row.chapterKey, for: "id", on: object)
            set(row.name, for: "title", on: object)
            set(row.number.map(NSNumber.init(value:)), for: "chapter", on: object)
            set(row.uploadedAt.flatMap(date), for: "dateUploaded", on: object)
            set(date(row.updatedAt), for: "nyoraUpdatedAt", on: object)
            set(parent, for: "manga", on: object)
            result[row.id] = object
        }
        return result
    }

    private func materializeLibrary(
        _ rows: [NyoraBackupLibrary],
        manga: [String: NSManagedObject],
        categories: [String: NSManagedObject],
        in context: NSManagedObjectContext
    ) throws {
        let active = Dictionary(uniqueKeysWithValues: rows.filter { $0.deletedAt == nil && manga[$0.mangaID] != nil }.map { ($0.mangaID, $0) })
        let existing = try fetch("LibraryManga", in: context)
        var byMangaID: [NSManagedObjectID: NSManagedObject] = [:]
        for object in existing {
            if let parent = relationship("manga", on: object) { byMangaID[parent.objectID] = object }
        }
        let activeMangaObjectIDs = Set(active.keys.compactMap { manga[$0]?.objectID })
        for object in existing {
            guard let parent = relationship("manga", on: object),
                  isPortableSource(string("sourceId", on: parent) ?? "") else { continue }
            if !activeMangaObjectIDs.contains(parent.objectID) {
                set(true, for: "nyoraBackupExcluded", on: object)
            }
        }
        for (mangaID, row) in active {
            guard let parent = manga[mangaID] else { continue }
            let object = byMangaID[parent.objectID] ?? insert("LibraryManga", in: context)
            set(false, for: "nyoraBackupExcluded", on: object)
            set(nil, for: "nyoraDeletedAt", on: object)
            set(parent, for: "manga", on: object)
            set(date(row.addedAt), for: "dateAdded", on: object)
            set(date(row.updatedAt), for: "nyoraUpdatedAt", on: object)
            set(NSSet(array: row.categoryIDs.compactMap { categories[$0] }), for: "categories", on: object)
        }
    }

    private func materializeHistory(
        _ rows: [NyoraBackupHistory],
        mangaRows: [String: NyoraBackupManga],
        chapters: [String: NSManagedObject],
        in context: NSManagedObjectContext
    ) throws {
        let existing = try fetch("History", in: context)
        let byKey = index(existing) {
            chapterKey(
                string("sourceId", on: $0) ?? "",
                string("mangaId", on: $0) ?? "",
                string("chapterId", on: $0) ?? ""
            )
        }
        var activeKeys = Set<String>()
        for row in rows where row.deletedAt == nil {
            guard let manga = mangaRows[row.mangaID], let chapterID = row.chapterID,
                  let chapter = chapters[chapterID] else { continue }
            let nativeChapterID = string("id", on: chapter) ?? ""
            let key = chapterKey(manga.sourceID, manga.contentKey, nativeChapterID)
            activeKeys.insert(key)
            let object = byKey[key] ?? insert("History", in: context)
            set(false, for: "nyoraBackupExcluded", on: object)
            set(nil, for: "nyoraDeletedAt", on: object)
            let page = max(0, row.page ?? 0)
            let total = NyoraPortableHistoryProgress.totalPages(page: page, percent: row.percent)
            set(manga.sourceID, for: "sourceId", on: object)
            set(manga.contentKey, for: "mangaId", on: object)
            set(nativeChapterID, for: "chapterId", on: object)
            set(Int16(clamping: page), for: "progress", on: object)
            set(Int16(clamping: total), for: "total", on: object)
            set((row.percent ?? 0) >= 1, for: "completed", on: object)
            set(date(row.updatedAt), for: "dateRead", on: object)
            set(date(row.updatedAt), for: "nyoraUpdatedAt", on: object)
            set(chapter, for: "chapter", on: object)
        }
        for object in existing where isPortableSource(string("sourceId", on: object) ?? "") {
            let key = chapterKey(
                string("sourceId", on: object) ?? "",
                string("mangaId", on: object) ?? "",
                string("chapterId", on: object) ?? ""
            )
            if !activeKeys.contains(key) {
                // Keep reading sessions and other device-local details physically intact,
                // while removing this row from the portable materialized view.
                set(true, for: "nyoraBackupExcluded", on: object)
            }
        }
    }

    private func materializeTracking(
        _ rows: [NyoraBackupTracking],
        mangaRows: [String: NyoraBackupManga],
        in context: NSManagedObjectContext
    ) throws {
        let existing = try fetch("Track", in: context)
        let portable = existing.filter { isPortableSource(string("sourceId", on: $0) ?? "") }
        func nativeID(_ row: NyoraBackupTracking) -> String {
            let prefix = row.service + ":"
            return row.id.hasPrefix(prefix) ? String(row.id.dropFirst(prefix.count)) : row.id
        }
        let activeRows = rows.filter { $0.deletedAt == nil && mangaRows[$0.mangaID] != nil }
        let activeKeys = Set(activeRows.compactMap { row -> String? in
            guard let manga = mangaRows[row.mangaID] else { return nil }
            return trackKey(manga.sourceID, manga.contentKey, row.service, nativeID(row))
        })
        let byKey = index(portable) {
            trackKey(
                string("sourceId", on: $0) ?? "",
                string("mangaId", on: $0) ?? "",
                string("trackerId", on: $0) ?? "",
                string("id", on: $0) ?? ""
            )
        }
        for object in portable where !activeKeys.contains(trackKey(
            string("sourceId", on: object) ?? "",
            string("mangaId", on: object) ?? "",
            string("trackerId", on: object) ?? "",
            string("id", on: object) ?? ""
        )) {
            context.delete(object)
        }
        for row in activeRows {
            guard let manga = mangaRows[row.mangaID] else { continue }
            let id = nativeID(row)
            let key = trackKey(manga.sourceID, manga.contentKey, row.service, id)
            let object = byKey[key] ?? insert("Track", in: context)
            set(id, for: "id", on: object)
            set(row.service, for: "trackerId", on: object)
            set(manga.sourceID, for: "sourceId", on: object)
            set(manga.contentKey, for: "mangaId", on: object)
            set(manga.title, for: "title", on: object)
            set(row.status, for: "nyoraStatus", on: object)
            set(row.progress, for: "nyoraProgress", on: object)
            set(row.score, for: "nyoraScore", on: object)
            set(date(row.updatedAt), for: "nyoraUpdatedAt", on: object)
        }
    }

    private func materializePortableState(
        _ snapshot: NyoraBackupSnapshot,
        in context: NSManagedObjectContext
    ) throws {
        let installedSourceIDs = Set(snapshot.sources.compactMap { row -> String? in
            guard row.deletedAt == nil, row.installed,
                  let id = try? NyoraBackupIdentity.requireRemoteSourceID(row.id) else { return nil }
            return id
        })
        let sourceObjects = try fetch("Source", in: context)
        var sourcesByID: [String: NSManagedObject] = [:]
        for object in sourceObjects {
            guard let id = string("id", on: object), isPortableSource(id) else { continue }
            if installedSourceIDs.contains(id) {
                sourcesByID[id] = sourcesByID[id] ?? object
            } else {
                context.delete(object)
            }
        }
        for id in installedSourceIDs.sorted() where sourcesByID[id] == nil {
            let object = insert("Source", in: context)
            let configuration = CustomSourceConfig.nyora(
                key: id,
                name: String(id.dropFirst("data:".count)),
                server: "",
                parserSource: id,
                lang: "multi"
            )
            set(id, for: "id", on: object)
            set("1", for: "apiVersion", on: object)
            set(configuration.encode() as NSObject, for: "customSource", on: object)
            sourcesByID[id] = object
        }

        try replaceRows(
            entity: "NyoraPortableSourceState",
            key: "id",
            retaining: Set(snapshot.sources.map(\.id)),
            in: context
        )
        for row in snapshot.sources where isPortableSource(row.id) {
            let object = try upsert(entity: "NyoraPortableSourceState", key: "id", value: row.id, in: context)
            set(row.id, for: "id", on: object)
            set(row.catalogueRevision, for: "catalogueRevision", on: object)
            set(row.installed, for: "installed", on: object)
            set(row.pinned, for: "pinned", on: object)
            set(try JSONEncoder().encode(row.preferences), for: "preferencesBytes", on: object)
            set(date(row.updatedAt), for: "updatedAt", on: object)
            set(row.deletedAt.map(date), for: "deletedAt", on: object)
        }
        try replaceRows(
            entity: "NyoraPortablePreference",
            key: "key",
            retaining: Set(snapshot.preferences.map(\.id)),
            in: context
        )
        for row in snapshot.preferences {
            let object = try upsert(entity: "NyoraPortablePreference", key: "key", value: row.id, in: context)
            set(row.id, for: "key", on: object)
            set(try JSONEncoder().encode(row.value), for: "valueBytes", on: object)
            set(date(row.updatedAt), for: "updatedAt", on: object)
            set(row.deletedAt.map(date), for: "deletedAt", on: object)
        }
    }

    private func replaceRows(
        entity: String,
        key: String,
        retaining ids: Set<String>,
        in context: NSManagedObjectContext
    ) throws {
        for object in try fetch(entity, in: context) {
            guard let id = string(key, on: object) else { continue }
            if !ids.contains(id) { context.delete(object) }
        }
    }

    private func upsert(
        entity: String,
        key: String,
        value: String,
        in context: NSManagedObjectContext
    ) throws -> NSManagedObject {
        let request = NSFetchRequest<NSManagedObject>(entityName: entity)
        request.predicate = NSPredicate(format: "%K == %@", key, value)
        request.fetchLimit = 1
        return try context.fetch(request).first ?? insert(entity, in: context)
    }

    private func fetch(_ entityName: String, in context: NSManagedObjectContext) throws -> [NSManagedObject] {
        try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entityName))
    }

    private func insert(_ entityName: String, in context: NSManagedObjectContext) -> NSManagedObject {
        NSEntityDescription.insertNewObject(forEntityName: entityName, into: context)
    }

    private func object(from localID: String?, in context: NSManagedObjectContext, entityName: String) -> NSManagedObject? {
        guard let localID, let url = URL(string: localID),
              let coordinator = context.persistentStoreCoordinator,
              let objectID = coordinator.managedObjectID(forURIRepresentation: url),
              let object = try? context.existingObject(with: objectID),
              object.entity.name == entityName else { return nil }
        return object
    }

    private func string(_ key: String, on object: NSManagedObject) -> String? {
        guard object.entity.attributesByName[key] != nil else { return nil }
        return object.value(forKey: key) as? String
    }

    private func relationship(_ key: String, on object: NSManagedObject) -> NSManagedObject? {
        guard object.entity.relationshipsByName[key] != nil else { return nil }
        return object.value(forKey: key) as? NSManagedObject
    }

    private func set(_ value: Any?, for key: String, on object: NSManagedObject) {
        guard object.entity.propertiesByName[key] != nil else { return }
        object.setValue(value, forKey: key)
    }

    private func index(
        _ objects: [NSManagedObject],
        by key: (NSManagedObject) -> String
    ) -> [String: NSManagedObject] {
        var result: [String: NSManagedObject] = [:]
        for object in objects {
            let value = key(object)
            result[value] = result[value] ?? object
        }
        return result
    }

    private func date(_ value: String) -> Date {
        NyoraBackupDate.parse(value) ?? Date(timeIntervalSince1970: 0)
    }

    private func compoundKey(_ sourceID: String, _ mangaID: String) -> String {
        sourceID + "\u{0}" + mangaID
    }

    private func chapterKey(_ sourceID: String, _ mangaID: String, _ chapterID: String) -> String {
        compoundKey(sourceID, mangaID) + "\u{0}" + chapterID
    }

    private func trackKey(_ sourceID: String, _ mangaID: String, _ service: String, _ id: String) -> String {
        chapterKey(sourceID, mangaID, service) + "\u{0}" + id
    }

    private func isPortableSource(_ sourceID: String) -> Bool {
        (try? NyoraBackupIdentity.requireRemoteSourceID(sourceID)) != nil
    }
}
