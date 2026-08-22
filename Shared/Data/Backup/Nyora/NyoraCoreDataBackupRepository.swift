import CoreData
import Foundation

struct NyoraCoreDataBackupRepository {
    typealias Save = (NSManagedObjectContext) throws -> Void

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
    private let syncBarrier: NyoraBackupSyncBarrier
    private let save: Save

    init(
        container: NSPersistentContainer,
        bookmarkSink: NyoraBackupBookmarkSink,
        syncBarrier: NyoraBackupSyncBarrier,
        save: @escaping Save = { try $0.save() }
    ) {
        self.container = container
        self.bookmarkSink = bookmarkSink
        self.syncBarrier = syncBarrier
        self.save = save
    }

    func durableState() async throws -> NyoraCoreDataDurableState {
        try await container.performBackgroundTask { context in
            try loadDurableState(in: context)
        }
    }

    func project(archiveID: String, createdAt: String) async throws -> NyoraBackupSnapshot {
        try await NyoraCoreDataProjector(bookmarkSink: bookmarkSink).project(
            container: container,
            archiveID: archiveID,
            createdAt: createdAt
        )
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
            let live = try NyoraCoreDataProjector(bookmarkSink: bookmarkSink).project(
                context: context,
                archiveID: incoming.archiveID,
                createdAt: observedAt
            )
            let current: NyoraBackupSnapshot
            if let stored = try loadDurableStateIfPresent(in: context) {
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
        syncBarrier.enter()
        do {
            let result: (NyoraRestorePlan, [NyoraBackupBookmark]) = try await container.performBackgroundTask { context in
                do {
                    let projector = NyoraCoreDataProjector(bookmarkSink: bookmarkSink)
                    let live = try projector.project(context: context, archiveID: incoming.archiveID, createdAt: observedAt)
                    let stored = try loadDurableStateIfPresent(in: context)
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
                    try save(context)
                    return (plan, materialized.bookmarks)
                } catch {
                    context.rollback()
                    throw error
                }
            }
            bookmarkSink.publish(result.1)
            syncBarrier.exit(committed: true)
            syncBarrier.scheduleReconciliation()
            return result.0
        } catch {
            syncBarrier.exit(committed: false)
            throw error
        }
    }

    func export(archiveID: String, observedAt: String) async throws -> Export {
        try await container.performBackgroundTask { context in
            let live = try NyoraCoreDataProjector(bookmarkSink: bookmarkSink).project(
                context: context,
                archiveID: archiveID,
                createdAt: observedAt
            )
            guard let stored = try loadDurableStateIfPresent(in: context) else {
                let bytes = try NyoraBackupCodec.encode(live)
                try writeDurableState(
                    archiveBytes: bytes,
                    baseline: structuralProjection(live),
                    categoryMap: [:],
                    bookmarkMap: [:],
                    in: context
                )
                try save(context)
                return Export(bytes: bytes, snapshot: live)
            }
            let durable = try NyoraBackupCodec.decode(stored.archiveBytes)
            var reconciled = try NyoraBackupReconciler.reconcile(
                durable: durable,
                live: live,
                baseline: stored.baseline,
                observedAt: observedAt
            )
            if reconciled == durable {
                return Export(bytes: stored.archiveBytes, snapshot: durable)
            }
            reconciled.archiveID = archiveID
            reconciled.createdAt = observedAt
            let bytes = try NyoraBackupCodec.encode(reconciled)
            try writeDurableState(
                archiveBytes: bytes,
                baseline: structuralProjection(live),
                categoryMap: stored.categoryMap,
                bookmarkMap: stored.bookmarkMap,
                in: context
            )
            try save(context)
            return Export(bytes: bytes, snapshot: reconciled)
        }
    }

    func migrateLegacyAliases(aliases: [String: String]) async throws {
        try await container.performBackgroundTask { context in
            for entity in ["Manga", "Chapter", "History", "Track", "MangaUpdate"] {
                for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) {
                    guard let sourceID = object.value(forKey: "sourceId") as? String else { continue }
                    if let canonical = aliases[sourceID], canonical.hasPrefix("data:") {
                        object.setValue(canonical, forKey: "sourceId")
                    } else if isUnresolvedLegacySource(sourceID) {
                        context.delete(object)
                    }
                }
            }
            for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Source")) {
                guard let sourceID = object.value(forKey: "id") as? String else { continue }
                if let canonical = aliases[sourceID], canonical.hasPrefix("data:") {
                    object.setValue(canonical, forKey: "id")
                } else if isUnresolvedLegacySource(sourceID) {
                    context.delete(object)
                }
            }
            try save(context)
        }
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
        result.sources = result.sources.map { var row = $0; row.preferences = [:]; return row }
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

    private func isUnresolvedLegacySource(_ value: String) -> Bool {
        value.hasPrefix("mihon:") || value.hasPrefix("MIHON_") || Int64(value) != nil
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
}
