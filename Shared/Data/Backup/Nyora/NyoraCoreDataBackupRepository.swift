import CoreData
import Foundation

struct NyoraPortableApplicationState: Equatable, Sendable {
    var sources: [NyoraBackupSource]
    var preferences: [NyoraBackupPreference]

    init(sources: [NyoraBackupSource] = [], preferences: [NyoraBackupPreference] = []) {
        self.sources = sources
        self.preferences = preferences
    }
}

protocol NyoraBackupPortableStateSink: AnyObject, Sendable {
    func snapshot(observedAt: String) -> NyoraPortableApplicationState
    func publish(_ state: NyoraPortableApplicationState)
}

final class NyoraNoopPortableStateSink: NyoraBackupPortableStateSink, @unchecked Sendable {
    static let shared = NyoraNoopPortableStateSink()
    func snapshot(observedAt: String) -> NyoraPortableApplicationState { .init() }
    func publish(_ state: NyoraPortableApplicationState) {}
}

enum NyoraCoreDataVisibility {
    static let visiblePredicate = NSPredicate(
        format: "nyoraBackupExcluded == NO AND nyoraDeletedAt == nil"
    )

    static func combining(_ predicate: NSPredicate?) -> NSPredicate {
        guard let predicate else { return visiblePredicate }
        return NSCompoundPredicate(andPredicateWithSubpredicates: [visiblePredicate, predicate])
    }

    static func revive(
        entityName: String,
        matching predicate: NSPredicate,
        in context: NSManagedObjectContext
    ) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
        request.predicate = predicate
        request.fetchLimit = 1
        guard let object = try context.fetch(request).first else { return nil }
        if object.entity.attributesByName["nyoraBackupExcluded"] != nil {
            object.setValue(false, forKey: "nyoraBackupExcluded")
        }
        if object.entity.attributesByName["nyoraDeletedAt"] != nil {
            object.setValue(nil, forKey: "nyoraDeletedAt")
        }
        return object
    }
}

enum NyoraLegacySourceMigration {
    @discardableResult
    static func runIfAuthoritative(
        container: NSPersistentContainer,
        aliases: [String: String],
        sourceConfigurations: [String: Data] = [:],
        catalogueIsAuthoritative: Bool,
        catalogueEntryCount: Int,
        alreadyCompleted: Bool,
        save: @escaping NyoraCoreDataBackupRepository.Save = { try $0.save() },
        markCompleted: @escaping @Sendable () -> Void
    ) async throws -> Bool {
        guard catalogueIsAuthoritative, catalogueEntryCount > 0, !alreadyCompleted else {
            return false
        }
        try await run(
            container: container,
            aliases: aliases,
            sourceConfigurations: sourceConfigurations,
            save: save,
            afterCommit: markCompleted
        )
        return true
    }

    static func run(
        container: NSPersistentContainer,
        aliases: [String: String],
        sourceConfigurations: [String: Data] = [:],
        save: @escaping NyoraCoreDataBackupRepository.Save = { try $0.save() },
        afterCommit: @escaping @Sendable () -> Void = {}
    ) async throws {
        try await container.performBackgroundTask { context in
            do {
                for entity in ["Manga", "Chapter", "History", "Track", "MangaUpdate"] {
                    for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) {
                        guard let sourceID = object.value(forKey: "sourceId") as? String else { continue }
                        if let canonical = aliases[sourceID], canonical.hasPrefix("data:") {
                            object.setValue(canonical, forKey: "sourceId")
                        } else if unresolved(sourceID) {
                            context.delete(object)
                        }
                    }
                }
                let sources = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Source"))
                var canonicalSources: [String: NSManagedObject] = [:]
                for source in sources {
                    guard let id = source.value(forKey: "id") as? String, id.hasPrefix("data:") else { continue }
                    canonicalSources[id] = canonicalSources[id] ?? source
                }
                for source in sources {
                    guard let sourceID = source.value(forKey: "id") as? String else { continue }
                    if let canonical = aliases[sourceID], canonical.hasPrefix("data:") {
                        if let existing = canonicalSources[canonical], existing != source {
                            context.delete(source)
                        } else {
                            source.setValue(canonical, forKey: "id")
                            canonicalSources[canonical] = source
                        }
                    } else if unresolved(sourceID) {
                        context.delete(source)
                    }
                }
                for (id, configuration) in sourceConfigurations {
                    canonicalSources[id]?.setValue(configuration as NSObject, forKey: "customSource")
                }
                try save(context)
            } catch {
                context.rollback()
                throw error
            }
        }
        afterCommit()
    }

    private static func unresolved(_ value: String) -> Bool {
        value.hasPrefix("mihon:") || value.hasPrefix("MIHON_") || Int64(value) != nil
    }
}

struct NyoraCoreDataBackupRepository {
    typealias Save = (NSManagedObjectContext) throws -> Void
    typealias CancellationCheck = @Sendable () throws -> Void

    struct Export {
        let bytes: Data
        let snapshot: NyoraBackupSnapshot
    }

    enum Error: Swift.Error {
        case missingDurableState
        case invalidDurableState
        case unsupported
    }

    private let container: NSPersistentContainer
    private let bookmarkSink: NyoraBackupBookmarkSink
    private let portableStateSink: NyoraBackupPortableStateSink
    private let syncBarrier: NyoraBackupSyncBarrier
    private let save: Save
    private let cancellationCheck: CancellationCheck

    init(
        container: NSPersistentContainer,
        bookmarkSink: NyoraBackupBookmarkSink,
        portableStateSink: NyoraBackupPortableStateSink = NyoraNoopPortableStateSink.shared,
        syncBarrier: NyoraBackupSyncBarrier,
        save: @escaping Save = { try $0.save() },
        cancellationCheck: @escaping CancellationCheck = { try Task.checkCancellation() }
    ) {
        self.container = container
        self.bookmarkSink = bookmarkSink
        self.portableStateSink = portableStateSink
        self.syncBarrier = syncBarrier
        self.save = save
        self.cancellationCheck = cancellationCheck
    }

    func durableState() async throws -> NyoraCoreDataDurableState {
        try await container.performBackgroundTask { context in
            try loadDurableState(in: context)
        }
    }

    func project(archiveID: String, createdAt: String) async throws -> NyoraBackupSnapshot {
        try await container.performBackgroundTask { context in
            let stored = try loadDurableStateIfPresent(in: context)
            let projection = bookmarkSink.snapshot(identityMap: stored?.bookmarkMap ?? [:])
            return try NyoraCoreDataProjector(bookmarks: projection.rows).project(
                context: context,
                archiveID: archiveID,
                createdAt: createdAt
            )
        }
    }

    /// Produces a write-free preview from the exact archive bytes and a fresh
    /// observation of Core Data. This deliberately reconciles the durable ledger
    /// and materialization baseline before LWW planning, so edits made since the
    /// last export cannot be overwritten by a stale incoming archive.
    func plan(
        bytes: Data,
        mode: NyoraRestoreMode = .merge,
        observedAt: String
    ) async throws -> NyoraRestorePlan {
        let incoming = try NyoraBackupCodec.decode(bytes)
        return try await container.performBackgroundTask { context in
            let stored = try loadDurableStateIfPresent(in: context)
            let bookmarkProjection = bookmarkSink.snapshot(identityMap: stored?.bookmarkMap ?? [:])
            let live = try NyoraCoreDataProjector(bookmarks: bookmarkProjection.rows).project(
                context: context,
                archiveID: incoming.archiveID,
                createdAt: observedAt
            )
            let current: NyoraBackupSnapshot
            if let stored {
                current = try NyoraBackupReconciler.reconcile(
                    durable: NyoraBackupCodec.decode(stored.archiveBytes),
                    live: live,
                    baseline: stored.baseline,
                    observedAt: observedAt
                )
            } else {
                current = live
            }
            return try NyoraBackupPlanner.plan(
                current: current,
                incoming: incoming,
                mode: mode,
                availableSourceIDs: Set(live.sources.filter { $0.deletedAt == nil }.map(\.id))
            )
        }
    }

    func apply(
        bytes: Data,
        mode: NyoraRestoreMode,
        observedAt: String
    ) async throws -> NyoraRestorePlan {
        let incoming = try NyoraBackupCodec.decode(bytes)
        await syncBarrier.acquireRestore()
        do {
            try cancellationCheck()
            let result: (NyoraRestorePlan, NyoraBookmarkPublication, NyoraPortableApplicationState) = try await container.performBackgroundTask { context in
                do {
                    let stored = try loadDurableStateIfPresent(in: context)
                    let bookmarkProjection = bookmarkSink.snapshot(identityMap: stored?.bookmarkMap ?? [:])
                    let projector = NyoraCoreDataProjector(bookmarks: bookmarkProjection.rows)
                    let live = try projector.project(context: context, archiveID: incoming.archiveID, createdAt: observedAt)
                    let current: NyoraBackupSnapshot
                    if let stored {
                        current = try NyoraBackupReconciler.reconcile(
                            durable: NyoraBackupCodec.decode(stored.archiveBytes),
                            live: live,
                            baseline: stored.baseline,
                            observedAt: observedAt
                        )
                    } else {
                        current = live
                    }
                    let plan = try NyoraBackupPlanner.plan(
                        current: current,
                        incoming: incoming,
                        mode: mode,
                        availableSourceIDs: Set(live.sources.filter { $0.deletedAt == nil }.map(\.id))
                    )
                    var categoryMap = stored?.categoryMap ?? [:]
                    var bookmarkMap = stored?.bookmarkMap ?? [:]
                    bookmarkMap.merge(bookmarkProjection.bindings) { _, current in current }
                    try cancellationCheck()
                    let materialized = try NyoraCoreDataMaterializer().materialize(
                        plan.preview,
                        in: context,
                        categoryMap: &categoryMap,
                        bookmarkMap: &bookmarkMap
                    )
                    try writeDurableState(
                        archiveBytes: NyoraBackupCodec.encode(plan.preview),
                        baseline: structuralProjection(plan.preview),
                        categoryMap: categoryMap,
                        bookmarkMap: bookmarkMap,
                        in: context
                    )
                    syncBarrier.observeMutation(in: context)
                    try cancellationCheck()
                    try save(context)
                    return (
                        plan,
                        .init(
                            rows: materialized.bookmarks,
                            identityMap: bookmarkMap,
                            replacingLocalIDs: bookmarkProjection.localIDs
                        ),
                        materialized.portableState
                    )
                } catch {
                    context.rollback()
                    throw error
                }
            }
            bookmarkSink.publish(result.1)
            portableStateSink.publish(result.2)
            syncBarrier.exitAndScheduleReconciliation(committed: true)
            return result.0
        } catch {
            syncBarrier.exitAndScheduleReconciliation(committed: false)
            throw error
        }
    }

    func export(archiveID: String, observedAt: String) async throws -> Export {
        let portableState = portableStateSink.snapshot(observedAt: observedAt)
        return try await container.performBackgroundTask { context in
            try prepareForExport(portableState: portableState, observedAt: observedAt, in: context)
            let stored = try loadDurableStateIfPresent(in: context)
            let bookmarkProjection = bookmarkSink.snapshot(identityMap: stored?.bookmarkMap ?? [:])
            let live = try NyoraCoreDataProjector(bookmarks: bookmarkProjection.rows).project(
                context: context,
                archiveID: archiveID,
                createdAt: observedAt
            )
            guard let stored else {
                let bytes = try NyoraBackupCodec.encode(live)
                try writeDurableState(
                    archiveBytes: bytes,
                    baseline: structuralProjection(live),
                    categoryMap: try categoryIdentityMap(in: context),
                    bookmarkMap: bookmarkProjection.bindings,
                    in: context
                )
                try save(context)
                return Export(bytes: bytes, snapshot: live)
            }
            let durable = try NyoraBackupCodec.decode(stored.archiveBytes)
            var bookmarkMap = stored.bookmarkMap
            bookmarkMap.merge(bookmarkProjection.bindings) { _, current in current }
            var reconciled = try NyoraBackupReconciler.reconcile(
                durable: durable,
                live: live,
                baseline: stored.baseline,
                observedAt: observedAt
            )
            if reconciled == durable, bookmarkMap == stored.bookmarkMap {
                return Export(bytes: stored.archiveBytes, snapshot: durable)
            }
            if reconciled == durable {
                try writeDurableState(
                    archiveBytes: stored.archiveBytes,
                    baseline: structuralProjection(live),
                    categoryMap: try categoryIdentityMap(in: context),
                    bookmarkMap: bookmarkMap,
                    in: context
                )
                try save(context)
                return Export(bytes: stored.archiveBytes, snapshot: durable)
            }
            reconciled.archiveID = archiveID
            reconciled.createdAt = observedAt
            let bytes = try NyoraBackupCodec.encode(reconciled)
            try writeDurableState(
                archiveBytes: bytes,
                baseline: structuralProjection(live),
                categoryMap: try categoryIdentityMap(in: context),
                bookmarkMap: bookmarkMap,
                in: context
            )
            try save(context)
            return Export(bytes: bytes, snapshot: reconciled)
        }
    }

    func migrateLegacyAliases(aliases: [String: String]) async throws {
        try await NyoraLegacySourceMigration.run(container: container, aliases: aliases, save: save)
    }

    func recoverExternalState() async throws {
        let recovery: (NyoraBookmarkPublication, NyoraPortableApplicationState) = try await container.performBackgroundTask { context in
            let state = try loadDurableState(in: context)
            let snapshot = try NyoraBackupCodec.decode(state.archiveBytes)
            return (
                .init(
                    rows: snapshot.bookmarks.filter { $0.deletedAt == nil },
                    identityMap: state.bookmarkMap,
                    replacingLocalIDs: Set(state.bookmarkMap.values)
                ),
                .init(
                    sources: snapshot.sources.filter { $0.deletedAt == nil },
                    preferences: snapshot.preferences.filter { $0.deletedAt == nil }
                )
            )
        }
        bookmarkSink.publish(recovery.0)
        portableStateSink.publish(recovery.1)
    }

    private func loadDurableState(in context: NSManagedObjectContext) throws -> NyoraCoreDataDurableState {
        let request = NSFetchRequest<NSManagedObject>(entityName: "NyoraBackupState")
        request.fetchLimit = 1
        guard let object = try context.fetch(request).first,
              let archiveBytes = object.value(forKey: "archiveBytes") as? Data,
              let baselineBytes = object.value(forKey: "baselineBytes") as? Data else {
            throw Error.missingDurableState
        }
        let baseline: NyoraBackupSnapshot
        do {
            baseline = try NyoraBackupCodec.decode(baselineBytes)
        } catch {
            throw Error.invalidDurableState
        }
        let identities = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "NyoraBackupIdentity"))
        return NyoraCoreDataDurableState(
            archiveBytes: archiveBytes,
            baseline: baseline,
            categoryMap: identityMap(kind: "category", from: identities),
            bookmarkMap: identityMap(kind: "bookmark", from: identities)
        )
    }

    private func writeDurableState(
        archiveBytes: Data,
        baseline: NyoraBackupSnapshot,
        categoryMap: [String: String],
        bookmarkMap: [String: String],
        in context: NSManagedObjectContext
    ) throws {
        let stateRequest = NSFetchRequest<NSManagedObject>(entityName: "NyoraBackupState")
        let states = try context.fetch(stateRequest)
        let state = states.first ?? NSEntityDescription.insertNewObject(
            forEntityName: "NyoraBackupState",
            into: context
        )
        for duplicate in states.dropFirst() {
            context.delete(duplicate)
        }
        state.setValue(archiveBytes, forKey: "archiveBytes")
        state.setValue(try NyoraBackupCodec.encode(baseline), forKey: "baselineBytes")

        let identityRequest = NSFetchRequest<NSManagedObject>(entityName: "NyoraBackupIdentity")
        for identity in try context.fetch(identityRequest) {
            context.delete(identity)
        }
        insertIdentityMap(categoryMap, kind: "category", in: context)
        insertIdentityMap(bookmarkMap, kind: "bookmark", in: context)
    }

    private func loadDurableStateIfPresent(in context: NSManagedObjectContext) throws -> NyoraCoreDataDurableState? {
        do {
            return try loadDurableState(in: context)
        } catch Error.missingDurableState {
            return nil
        }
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
        result.chapters = result.chapters.map { var row = $0; row.uploadedAt = nil; return row }
        result.library = result.library.map { var row = $0; row.updatePolicy = nil; return row }
        result.history = result.history.map { var row = $0; row.readDurationSeconds = nil; return row }
        return result
    }

    private func identityMap(kind: String, from objects: [NSManagedObject]) -> [String: String] {
        var result: [String: String] = [:]
        for object in objects where object.value(forKey: "kind") as? String == kind {
            guard let portableID = object.value(forKey: "portableID") as? String,
                  let localID = object.value(forKey: "localID") as? String else { continue }
            result[portableID] = localID
        }
        return result
    }

    private func insertIdentityMap(
        _ map: [String: String],
        kind: String,
        in context: NSManagedObjectContext
    ) {
        for portableID in map.keys.sorted() {
            guard let localID = map[portableID] else { continue }
            let object = NSEntityDescription.insertNewObject(
                forEntityName: "NyoraBackupIdentity",
                into: context
            )
            object.setValue(kind, forKey: "kind")
            object.setValue(portableID, forKey: "portableID")
            object.setValue(localID, forKey: "localID")
        }
    }

    private func prepareForExport(
        portableState: NyoraPortableApplicationState,
        observedAt: String,
        in context: NSManagedObjectContext
    ) throws {
        let observedDate = NyoraBackupDate.parse(observedAt) ?? Date(timeIntervalSince1970: 0)
        for entity in ["Category", "Manga", "Chapter", "LibraryManga", "History", "Track", "Source"] {
            for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) {
                if entity == "Category", (object.value(forKey: "group") as? NSNumber)?.boolValue == true { continue }
                if entity == "LibraryManga",
                   let manga = object.value(forKey: "manga") as? NSManagedObject,
                   !isPortableSourceID(manga.value(forKey: "sourceId") as? String) {
                    continue
                }
                if entity != "Category", entity != "LibraryManga" {
                    let sourceKey = object.entity.attributesByName["sourceId"] == nil ? "id" : "sourceId"
                    guard isPortableSourceID(object.value(forKey: sourceKey) as? String) else { continue }
                }
                if object.entity.attributesByName["nyoraUpdatedAt"] != nil,
                   object.value(forKey: "nyoraUpdatedAt") == nil {
                    object.setValue(observedDate, forKey: "nyoraUpdatedAt")
                }
                if entity == "Category", object.value(forKey: "nyoraPortableID") == nil {
                    object.setValue(UUID().uuidString.lowercased(), forKey: "nyoraPortableID")
                }
            }
        }
        try materializePortableState(portableState, in: context)
    }

    private func materializePortableState(
        _ state: NyoraPortableApplicationState,
        in context: NSManagedObjectContext
    ) throws {
        try replacePortableRows(
            entity: "NyoraPortableSourceState",
            ids: Set(state.sources.map(\.id)),
            in: context
        )
        for row in state.sources where isPortableSourceID(row.id) {
            let object = try object(entity: "NyoraPortableSourceState", key: "id", value: row.id, in: context)
            let previousPreferences = (object.value(forKey: "preferencesBytes") as? Data)
                .flatMap { try? JSONDecoder().decode([String: NyoraJSONValue].self, from: $0) }
            let unchanged = object.value(forKey: "id") as? String == row.id
                && object.value(forKey: "catalogueRevision") as? String == row.catalogueRevision
                && (object.value(forKey: "installed") as? NSNumber)?.boolValue == row.installed
                && (object.value(forKey: "pinned") as? NSNumber)?.boolValue == row.pinned
                && previousPreferences == row.preferences
                && (object.value(forKey: "deletedAt") as? Date).map(NyoraBackupDate.string) == row.deletedAt
            let updatedAt = unchanged
                ? (object.value(forKey: "updatedAt") as? Date ?? NyoraBackupDate.parse(row.updatedAt))
                : NyoraBackupDate.parse(row.updatedAt)
            object.setValue(row.id, forKey: "id")
            object.setValue(row.catalogueRevision, forKey: "catalogueRevision")
            object.setValue(row.installed, forKey: "installed")
            object.setValue(row.pinned, forKey: "pinned")
            object.setValue(try JSONEncoder().encode(row.preferences), forKey: "preferencesBytes")
            object.setValue(updatedAt, forKey: "updatedAt")
            object.setValue(row.deletedAt.flatMap(NyoraBackupDate.parse), forKey: "deletedAt")
        }
        try replacePortableRows(
            entity: "NyoraPortablePreference",
            ids: Set(state.preferences.map(\.id)),
            in: context
        )
        for row in state.preferences {
            let object = try object(entity: "NyoraPortablePreference", key: "key", value: row.id, in: context)
            let previousValue = (object.value(forKey: "valueBytes") as? Data)
                .flatMap { try? JSONDecoder().decode(NyoraJSONValue.self, from: $0) }
            let unchanged = object.value(forKey: "key") as? String == row.id
                && previousValue == row.value
                && (object.value(forKey: "deletedAt") as? Date).map(NyoraBackupDate.string) == row.deletedAt
            let updatedAt = unchanged
                ? (object.value(forKey: "updatedAt") as? Date ?? NyoraBackupDate.parse(row.updatedAt))
                : NyoraBackupDate.parse(row.updatedAt)
            object.setValue(row.id, forKey: "key")
            object.setValue(try JSONEncoder().encode(row.value), forKey: "valueBytes")
            object.setValue(updatedAt, forKey: "updatedAt")
            object.setValue(row.deletedAt.flatMap(NyoraBackupDate.parse), forKey: "deletedAt")
        }
    }

    private func replacePortableRows(
        entity: String,
        ids: Set<String>,
        in context: NSManagedObjectContext
    ) throws {
        let key = entity == "NyoraPortablePreference" ? "key" : "id"
        for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) {
            guard let id = object.value(forKey: key) as? String else { continue }
            if !ids.contains(id) { context.delete(object) }
        }
    }

    private func isPortableSourceID(_ sourceID: String?) -> Bool {
        guard let sourceID else { return false }
        return (try? NyoraBackupIdentity.requireRemoteSourceID(sourceID)) != nil
    }

    private func object(
        entity: String,
        key: String,
        value: String,
        in context: NSManagedObjectContext
    ) throws -> NSManagedObject {
        let request = NSFetchRequest<NSManagedObject>(entityName: entity)
        request.predicate = NSPredicate(format: "%K == %@", key, value)
        request.fetchLimit = 1
        return try context.fetch(request).first
            ?? NSEntityDescription.insertNewObject(forEntityName: entity, into: context)
    }

    private func categoryIdentityMap(in context: NSManagedObjectContext) throws -> [String: String] {
        var result: [String: String] = [:]
        for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Category")) {
            guard (object.value(forKey: "group") as? NSNumber)?.boolValue != true,
                  let portableID = object.value(forKey: "nyoraPortableID") as? String,
                  !portableID.isEmpty else { continue }
            if object.objectID.isTemporaryID { try context.obtainPermanentIDs(for: [object]) }
            result[portableID] = object.objectID.uriRepresentation().absoluteString
        }
        return result
    }
}
