import CoreData
import Foundation
import Testing
import AidokuRunner
@testable import Aidoku

@Suite("Nyora backup Core Data repository", .serialized)
struct NyoraBackupCoreDataTests {
    @Test("Projection is complete, canonical, and excludes local-only rows")
    func exactPortableProjection() async throws {
        _ = NyoraCoreDataProjector.self
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        try await harness.seedLocalOnlyGraph()

        let result = try await harness.repository.project(
            archiveID: archiveID,
            createdAt: timestamp
        )

        #expect(result.sources.map(\.id) == [sourceID])
        #expect(result.categories.map(\.title) == ["Shelf"])
        #expect(result.manga.map(\.id) == [mangaID])
        #expect(result.chapters.map(\.id) == [chapterID])
        #expect(result.library.single?.categoryIDs == [categoryID])
        #expect(result.history.single?.page == 4)
        #expect(result.tracking.single?.id == "anilist:42")
        #expect(result.manga.contains { $0.sourceID == "LOCAL" } == false)
        #expect(result.omissions["localManga"] == 1)
    }

    @Test("Projection supplies a valid tracking status and excludes filter groups")
    func trackingFallbackAndFilterGroupExclusion() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        try await harness.clearTrackingStatusAndAddFilterGroup()

        let result = try await harness.repository.project(
            archiveID: archiveID,
            createdAt: timestamp
        )

        #expect(result.tracking.single?.status == NyoraPortableTrackingStatus.fallback)
        #expect(result.categories.map(\.title) == ["Shelf"])
        #expect(NyoraPortableCategoryFilter.includes(isFilterGroup: true) == false)
        #expect(throws: Never.self) { try NyoraBackupCodec.encode(result) }
    }

    @Test("Source state and explicitly portable preferences round-trip through Core Data")
    func sourceAndPreferenceState() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        harness.portableState.state = .init(
            sources: [.init(
                id: sourceID,
                catalogueRevision: "catalogue-7",
                installed: true,
                pinned: true,
                preferences: ["languages": .array([.string("en")])],
                updatedAt: timestamp
            )],
            preferences: [.init(key: "browse.languages", value: .array([.string("en")]), updatedAt: timestamp)]
        )

        let exported = try await harness.repository.export(archiveID: archiveID, observedAt: timestamp)
        #expect(exported.snapshot.sources.single?.catalogueRevision == "catalogue-7")
        #expect(exported.snapshot.sources.single?.installed == true)
        #expect(exported.snapshot.sources.single?.pinned == true)
        #expect(exported.snapshot.sources.single?.preferences["languages"] == .array([.string("en")]))
        #expect(exported.snapshot.preferences.single?.key == "browse.languages")

        var replacement = exported.snapshot
        replacement.sources[0].pinned = false
        replacement.sources[0].preferences = ["languages": .array([.string("ja")])]
        replacement.preferences[0].value = .array([.string("ja")])
        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(replacement),
            mode: .replace,
            observedAt: newerTimestamp
        )

        #expect(harness.portableState.publicationCount == 1)
        #expect(harness.portableState.state.sources.single?.pinned == false)
        #expect(harness.portableState.state.preferences.single?.value == .array([.string("ja")]))
        #expect(try await harness.sourceIDs() == [sourceID])
        let projected = try await harness.repository.project(archiveID: secondArchiveID, createdAt: newerTimestamp)
        #expect(projected.sources.single?.preferences == replacement.sources.single?.preferences)
        #expect(projected.preferences == replacement.preferences)
    }

    @Test("Export observes fresh per-source preference edits")
    func exportObservesFreshSourcePreferences() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        harness.portableState.state = .init(sources: [
            .init(
                id: sourceID,
                catalogueRevision: "",
                installed: true,
                preferences: ["language": .string("en")],
                updatedAt: timestamp
            ),
        ])
        _ = try await harness.repository.export(archiveID: archiveID, observedAt: timestamp)
        harness.portableState.state.sources[0].preferences = ["language": .string("ja")]
        harness.portableState.state.sources[0].updatedAt = newerTimestamp

        let edited = try await harness.repository.export(
            archiveID: secondArchiveID,
            observedAt: newerTimestamp
        )

        #expect(edited.snapshot.sources.single?.preferences == ["language": .string("ja")])
        #expect(edited.snapshot.sources.single?.updatedAt == newerTimestamp)
    }

    @Test("First export persists category identity and timestamps and then stays byte-stable")
    func exportBackfillsDurableMetadata() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        try await harness.clearPortableMetadata()

        let first = try await harness.repository.export(archiveID: archiveID, observedAt: timestamp)
        let persistedID = try #require(first.snapshot.categories.single?.id)
        #expect(UUID(uuidString: persistedID) != nil)
        #expect(first.snapshot.categories.single?.updatedAt == timestamp)
        #expect(first.snapshot.manga.single?.updatedAt == timestamp)
        #expect(first.snapshot.chapters.single?.updatedAt == timestamp)
        #expect(first.snapshot.library.single?.updatedAt == timestamp)
        #expect(first.snapshot.history.single?.updatedAt == timestamp)
        #expect(first.snapshot.tracking.single?.updatedAt == timestamp)

        let second = try await harness.repository.export(archiveID: secondArchiveID, observedAt: newerTimestamp)
        #expect(second.snapshot.categories.single?.id == persistedID)
        #expect(second.bytes == first.bytes)
        #expect(try await harness.persistedCategoryPortableID() == persistedID)
    }

    @Test("Replace hides absent portable rows without losing device-only metadata")
    func replaceVisibilityPreservesMetadata() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        let deviceDate = try #require(NyoraBackupDate.parse("2025-01-02T03:04:05.000Z"))
        try await harness.attachDeviceOnlyMetadata(date: deviceDate)
        var replacement = try snapshot()
        replacement.categories = []
        replacement.library = []
        replacement.history = []

        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(replacement),
            mode: .replace,
            observedAt: newerTimestamp
        )

        let visibility = try await harness.visibilityAndMetadata()
        #expect(visibility.rawCategories == 1)
        #expect(visibility.visibleCategories == 0)
        #expect(visibility.rawLibrary == 1)
        #expect(visibility.visibleLibrary == 0)
        #expect(visibility.rawHistory == 1)
        #expect(visibility.visibleHistory == 0)
        #expect(visibility.lastOpened == deviceDate)
        #expect(visibility.lastUpdated == deviceDate)
        #expect(visibility.readingSessions == 1)
        #expect(visibility.excludedLibraryMatchesVisible == false)
    }

    @Test("Tombstoned category, manga, and chapter rows are hidden by ordinary visibility")
    func tombstonesAreNotVisible() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        try await harness.tombstonePortableGraph()

        let result = try await harness.portableGraphVisibility()
        #expect(result.categories == 0)
        #expect(result.manga == 0)
        #expect(result.chapters == 0)
        #expect(result.categoryExists == false)
        #expect(result.mangaExists == false)
        #expect(result.chapterExists == false)
    }

    @Test("Replace restores the installed source set and clears absent source preferences")
    func replaceInstalledSourcesAndPreferences() async throws {
        let suite = "NyoraBackupCoreDataTests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("data:old", forKey: "data:old.parserSource")
        defaults.set("old", forKey: "data:old.language")
        defaults.set("compact", forKey: "data:old.customLayout")
        defaults.set("secret", forKey: "data:old.apiToken")
        defaults.set("data:kept", forKey: "data:kept.parserSource")
        defaults.set("stale", forKey: "data:kept.language")
        defaults.set(["theme": "dark"], forKey: "data:kept.readerAppearance")
        let registry = NyoraPortableSourcePreferenceRegistry.standard
            .registering(["readerAppearance"], for: "data:kept")
        let sink = NyoraApplicationPortableStateSink(defaults: defaults, preferenceRegistry: registry)

        sink.publish(.init(sources: [
            .init(
                id: "data:kept",
                catalogueRevision: "",
                installed: true,
                pinned: false,
                preferences: [
                    "language": .string("ja"),
                    "readerAppearance": .object([
                        "theme": .string("sepia"),
                        "columns": .number(2),
                    ]),
                    "unknownArchiveKey": .string("must-not-apply"),
                ],
                updatedAt: timestamp
            ),
        ]))

        #expect(defaults.string(forKey: "data:kept.parserSource") == "data:kept")
        #expect(defaults.string(forKey: "data:kept.language") == "ja")
        #expect(defaults.object(forKey: "data:old.parserSource") == nil)
        #expect(defaults.object(forKey: "data:old.language") == nil)
        #expect(defaults.string(forKey: "data:old.customLayout") == "compact")
        #expect(defaults.object(forKey: "data:kept.unknownArchiveKey") == nil)
        #expect(defaults.string(forKey: "data:old.apiToken") == "secret")
        defaults.set("session", forKey: "data:old.cookies")
        defaults.set("password", forKey: "data:old.password")
        defaults.set("credential", forKey: "data:old.credentials")
        defaults.set("bearer", forKey: "data:old.authHeader")
        defaults.set("device-session", forKey: "data:old.sessionId")
        sink.publish(.init(sources: []))
        #expect(defaults.string(forKey: "data:old.cookies") == "session")
        #expect(defaults.string(forKey: "data:old.password") == "password")
        #expect(defaults.string(forKey: "data:old.credentials") == "credential")
        #expect(defaults.string(forKey: "data:old.authHeader") == "bearer")
        #expect(defaults.string(forKey: "data:old.sessionId") == "device-session")
    }

    @Test("Snapshot retains portable preferences for an uninstalled source")
    func preferenceOnlySourceIsPortable() throws {
        let suite = "NyoraBackupCoreDataTests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["theme": "sepia", "columns": 2], forKey: "data:catalogue.readerAppearance")
        defaults.set("secret", forKey: "data:catalogue.with.dots.apiToken")
        let registry = NyoraPortableSourcePreferenceRegistry.standard
            .registering(["readerAppearance"], for: "data:catalogue")

        let state = NyoraApplicationPortableStateSink(
            defaults: defaults,
            preferenceRegistry: registry
        ).snapshot(observedAt: timestamp)

        #expect(state.sources.single?.id == "data:catalogue")
        #expect(state.sources.single?.installed == false)
        #expect(state.sources.single?.preferences == [
            "readerAppearance": .object([
                "theme": .string("sepia"),
                "columns": .number(2),
            ]),
        ])
    }

    @Test("Credential-shaped source preferences never export even if registration is attempted")
    func sensitiveSourcePreferencesNeverExport() throws {
        let suite = "NyoraBackupCoreDataTests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = "data:catalogue"
        let sensitive = ["bearer", "jwt", "privateKey", "accessKey", "csrf", "apiToken", "sessionId"]
        defaults.set("ja", forKey: "\(source).language")
        for key in sensitive { defaults.set("secret", forKey: "\(source).\(key)") }
        let registry = NyoraPortableSourcePreferenceRegistry.standard
            .registering(Set(sensitive), for: source)

        let state = NyoraApplicationPortableStateSink(
            defaults: defaults,
            preferenceRegistry: registry
        ).snapshot(observedAt: timestamp)

        #expect(state.sources.single?.preferences == ["language": .string("ja")])
    }

    @Test("Authoritative catalogue schema registers only safe live source preferences")
    func catalogueRegistersLivePreferenceSchema() throws {
        let entry = try JSONDecoder().decode(NyoraCatalogEntry.self, from: Data(#"""
        {
          "id": "MANGADEX",
          "name": "MangaDex",
          "lang": "en",
          "portablePreferenceKeys": [
            "readerAppearance", "credentials", "bearer", "jwt", "privateKey", "accessKey", "csrf"
          ]
        }
        """#.utf8))
        let legacyEntry = try JSONDecoder().decode(NyoraCatalogEntry.self, from: Data(#"""
        { "id": "batoto", "name": "Bato", "lang": "en" }
        """#.utf8))
        let registryStore = NyoraPortableSourcePreferenceRegistryStore()
        SourceManager.replacePortablePreferenceSchemas(
            from: [entry, legacyEntry],
            in: registryStore
        )

        let suite = "NyoraBackupCoreDataTests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["theme": "sepia"], forKey: "data:mangadex.readerAppearance")
        defaults.set("device-secret", forKey: "data:mangadex.credentials")
        let sink = NyoraApplicationPortableStateSink(
            defaults: defaults,
            preferenceRegistryStore: registryStore
        )

        var state = sink.snapshot(observedAt: timestamp)
        #expect(entry.portablePreferenceKeys == ["readerAppearance"])
        #expect(legacyEntry.portablePreferenceKeys.isEmpty)
        #expect(state.sources.single?.preferences == [
            "readerAppearance": .object(["theme": .string("sepia")]),
        ])

        defaults.removeObject(forKey: "data:mangadex.readerAppearance")
        defaults.removeObject(forKey: "data:mangadex.credentials")
        state.sources[0].preferences["credentials"] = .string("archive-secret")
        sink.publish(state)
        #expect(
            defaults.dictionary(forKey: "data:mangadex.readerAppearance")?["theme"] as? String == "sepia"
        )
        #expect(defaults.object(forKey: "data:mangadex.credentials") == nil)
    }

    @Test("A live backup waits for authoritative portable preference readiness")
    func liveBackupWaitsForPortablePreferenceReadiness() async throws {
        let suite = "NyoraBackupCoreDataTests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["theme": "sepia"], forKey: "data:mangadex.readerAppearance")
        let registryStore = NyoraPortableSourcePreferenceRegistryStore()
        let sink = NyoraApplicationPortableStateSink(
            defaults: defaults,
            preferenceRegistryStore: registryStore
        )
        let catalogue = DelayedCatalogueResolution()
        let readiness = NyoraPortablePreferenceRegistryReadiness(
            registryStore: registryStore,
            resolveCatalogue: { await catalogue.resolve() }
        )
        let invocation = AsyncInvocationRecorder()
        let operations = NyoraBackupOperations(
            preparing: { await readiness.waitUntilReady() },
            export: { archiveID, observedAt in
                await invocation.record()
                let state = sink.snapshot(observedAt: observedAt)
                let projected = try snapshot(sources: state.sources)
                return .init(bytes: try NyoraBackupCodec.encode(projected), snapshot: projected)
            },
            plan: { _, _, _ in throw TestFailure.save },
            apply: { _, _, _ in throw TestFailure.save }
        )

        let export = Task { try await operations.export(archiveID, timestamp) }
        await catalogue.waitUntilRequested()
        #expect(await invocation.count == 0)
        await catalogue.complete(with: .authoritative([
            .init(
                id: sourceID,
                name: "MangaDex",
                lang: "en",
                portablePreferenceKeys: ["readerAppearance"]
            ),
        ]))

        let result = try await export.value
        #expect(await invocation.count == 1)
        let expectedPreferences: [String: NyoraJSONValue] = [
            "readerAppearance": .object(["theme": .string("sepia")]),
        ]
        #expect(result.snapshot.sources.single?.preferences == expectedPreferences)
    }

    @Test("Unavailable catalogue completes readiness once with standard preferences only")
    func unavailableCatalogueReadinessIsFailClosed() async throws {
        let suite = "NyoraBackupCoreDataTests.\(#function).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ja", forKey: "data:mangadex.language")
        defaults.set(["theme": "sepia"], forKey: "data:mangadex.readerAppearance")
        let registryStore = NyoraPortableSourcePreferenceRegistryStore(
            registry: .standard.registering(["readerAppearance"], for: sourceID)
        )
        let sink = NyoraApplicationPortableStateSink(
            defaults: defaults,
            preferenceRegistryStore: registryStore
        )
        let catalogue = ImmediateCatalogueResolution(.unavailable)
        let readiness = NyoraPortablePreferenceRegistryReadiness(
            registryStore: registryStore,
            resolveCatalogue: { await catalogue.resolve() }
        )
        let operations = NyoraBackupOperations(
            preparing: { await readiness.waitUntilReady() },
            export: { _, observedAt in
                let state = sink.snapshot(observedAt: observedAt)
                let projected = try snapshot(sources: state.sources)
                return .init(bytes: try NyoraBackupCodec.encode(projected), snapshot: projected)
            },
            plan: { _, mode, _ in
                try NyoraBackupPlanner.plan(
                    current: snapshot(),
                    incoming: snapshot(),
                    mode: mode,
                    availableSourceIDs: [sourceID]
                )
            },
            apply: { _, mode, _ in
                try NyoraBackupPlanner.plan(
                    current: snapshot(),
                    incoming: snapshot(),
                    mode: mode,
                    availableSourceIDs: [sourceID]
                )
            }
        )

        let first = try await operations.export(archiveID, timestamp)
        _ = try await operations.plan(first.bytes, .merge, timestamp)
        _ = try await operations.apply(first.bytes, .merge, timestamp)

        #expect(await catalogue.resolveCount == 1)
        let expectedPreferences: [String: NyoraJSONValue] = ["language": .string("ja")]
        #expect(first.snapshot.sources.single?.preferences == expectedPreferences)
    }

    @Test("Unknown archive source preferences remain durable without becoming device defaults")
    func unknownArchivePreferenceRemainsDurable() async throws {
        let harness = try await Harness()
        let unknown: NyoraJSONValue = .object(["future": .boolean(true)])
        let incoming = try snapshot(sources: [
            .init(
                id: sourceID,
                catalogueRevision: "r1",
                preferences: ["futureReaderMode": unknown],
                updatedAt: timestamp
            ),
        ])

        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(incoming),
            mode: .merge,
            observedAt: timestamp
        )
        let durable = try await harness.repository.durableState()

        #expect(durable.baseline.sources.single?.preferences["futureReaderMode"] == unknown)
    }

    @Test("Hidden manga and chapters are revived without losing relationships")
    func revivePreservedRows() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Shelf")
        try await harness.excludePortableMangaAndChapter()

        let result = try await harness.revivePortableMangaAndChapter()

        #expect(result.mangaCount == 1)
        #expect(result.chapterCount == 1)
        #expect(result.mangaVisible)
        #expect(result.chapterVisible)
        #expect(result.chapterStillLinked)
    }

    @Test("Bookmark-only sync materializes a portable manga and chapter graph before publication")
    func bookmarkOnlySyncMaterializesGraph() async throws {
        let harness = try await Harness()

        let projected = try await harness.materializeBookmarkOnlyGraph()

        #expect(projected.manga.single?.contentKey == "/bookmark-only-manga")
        #expect(projected.chapters.single?.chapterKey == "/bookmark-only-chapter")
        #expect(projected.chapters.single?.mangaID == projected.manga.single?.id)
    }

    @Test("Durable archive, baseline, and collision-safe maps survive repository restart")
    func durableStateSurvivesRestart() async throws {
        let harness = try await Harness()
        let incoming = try snapshot(categories: [
            .init(id: categoryID, title: "Same", sortOrder: 0, updatedAt: timestamp),
            .init(id: secondCategoryID, title: "Same", sortOrder: 1, updatedAt: timestamp)
        ], bookmarks: [
            .init(id: bookmarkID, mangaID: mangaID, chapterID: chapterID, page: 1, updatedAt: timestamp),
            .init(id: secondBookmarkID, mangaID: mangaID, chapterID: chapterID, page: 1, updatedAt: timestamp)
        ])
        let bytes = try NyoraBackupCodec.encode(incoming)

        _ = try await harness.repository.apply(bytes: bytes, mode: .merge, observedAt: timestamp)
        let restarted = NyoraCoreDataBackupRepository(
            container: harness.container,
            bookmarkSink: harness.bookmarks,
            syncBarrier: harness.sync
        )
        let state = try await restarted.durableState()

        #expect(state.archiveBytes == bytes)
        #expect(state.baseline == incoming)
        #expect(Set(state.categoryMap.keys) == [categoryID, secondCategoryID])
        #expect(Set(state.bookmarkMap.keys) == [bookmarkID, secondBookmarkID])
        #expect(Set(state.bookmarkMap.values).count == 2)
        #expect(Set(harness.bookmarks.rows.map(\.id)) == [bookmarkID, secondBookmarkID])
    }

    @Test("Bookmark planning is pure and consumes the durable Core Data identity map")
    func bookmarkPlanningIsPure() async throws {
        let harness = try await Harness()
        let incoming = try snapshot()
        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(incoming),
            mode: .merge,
            observedAt: timestamp
        )
        let before = try await harness.repository.durableState()
        let snapshotCount = harness.bookmarks.snapshotCount

        _ = try await harness.repository.plan(
            bytes: NyoraBackupCodec.encode(incoming),
            mode: .merge,
            observedAt: newerTimestamp
        )
        let after = try await harness.repository.durableState()

        #expect(after.bookmarkMap == before.bookmarkMap)
        #expect(harness.bookmarks.identityMutationCount == 0)
        #expect(harness.bookmarks.snapshotCount == snapshotCount + 1)
        #expect(harness.bookmarks.lastSnapshotIdentityMap == before.bookmarkMap)
    }

    @Test("Durable bookmark ledger recovers publication after restart")
    func bookmarkCrashRecovery() async throws {
        let harness = try await Harness()
        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(try snapshot()),
            mode: .merge,
            observedAt: timestamp
        )
        harness.bookmarks.rows = []
        harness.bookmarks.liveLocalIDs = []
        let restarted = NyoraCoreDataBackupRepository(
            container: harness.container,
            bookmarkSink: harness.bookmarks,
            portableStateSink: harness.portableState,
            syncBarrier: harness.sync
        )

        try await restarted.recoverExternalState()

        #expect(harness.bookmarks.rows.map(\.id) == [bookmarkID])
        #expect(harness.bookmarks.liveLocalIDs == Set((try await restarted.durableState()).bookmarkMap.values))
    }

    @Test("Bookmark publication preserves portable additions made after projection")
    func concurrentBookmarkAdditionSurvivesApply() async throws {
        let harness = try await Harness()
        harness.bookmarks.onBeforePublish = {
            harness.bookmarks.liveLocalIDs.insert("data:mangadex\u{1}/other\u{1}/chapter\u{1}9")
        }

        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(try snapshot()),
            mode: .replace,
            observedAt: timestamp
        )

        #expect(harness.bookmarks.liveLocalIDs.contains("data:mangadex\u{1}/other\u{1}/chapter\u{1}9"))
        #expect(harness.bookmarks.lastPublication?.replacingLocalIDs.contains("data:mangadex\u{1}/other\u{1}/chapter\u{1}9") == false)
    }

    @Test("A failed save rolls back mutations and does not publish bookmarks or reconcile")
    func atomicRollbackAfterMutation() async throws {
        _ = NyoraCoreDataMaterializer.self
        let harness = try await Harness(save: { context in
            #expect(context.insertedObjects.isEmpty == false)
            throw TestFailure.save
        })
        let bytes = try NyoraBackupCodec.encode(try snapshot())

        await #expect(throws: TestFailure.self) {
            try await harness.repository.apply(bytes: bytes, mode: .merge, observedAt: timestamp)
        }

        #expect(try await harness.count("Manga") == 0)
        #expect(try await harness.count("NyoraBackupState") == 0)
        #expect(harness.bookmarks.publicationCount == 0)
        #expect(harness.sync.reconciliationCount == 0)
        #expect(harness.sync.exitResults == [false])
    }

    @Test("Merge preserves newer live data while replace removes only portable managed rows")
    func mergeAndReplace() async throws {
        let harness = try await Harness()
        try await harness.seedPortableGraph(categoryTitle: "Newer local", date: newerTimestamp)
        try await harness.seedLocalOnlyGraph()
        var incoming = try snapshot()
        incoming.categories[0].title = "Older incoming"
        let bytes = try NyoraBackupCodec.encode(incoming)

        _ = try await harness.repository.apply(bytes: bytes, mode: .merge, observedAt: latestTimestamp)
        #expect(try await harness.categoryTitles() == ["Newer local"])

        var replacement = incoming
        replacement.categories = []
        replacement.library[0].categoryIDs = []
        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(replacement),
            mode: .replace,
            observedAt: latestTimestamp
        )
        #expect(try await harness.categoryTitles().isEmpty)
        #expect(try await harness.mangaSources().contains("LOCAL"))
    }

    @Test("Live edits and hard deletes are observed once and unchanged exports are stable")
    func liveEditDeleteAndStableExport() async throws {
        let harness = try await Harness()
        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(try snapshot()),
            mode: .merge,
            observedAt: timestamp
        )
        try await harness.renamePortableManga("Edited")

        let edited = try await harness.repository.export(archiveID: secondArchiveID, observedAt: newerTimestamp)
        #expect(edited.snapshot.manga.single?.title == "Edited")
        #expect(edited.snapshot.manga.single?.updatedAt == newerTimestamp)

        try await harness.deletePortableManga()
        let deleted = try await harness.repository.export(archiveID: thirdArchiveID, observedAt: latestTimestamp)
        #expect(deleted.snapshot.manga.single?.deletedAt == latestTimestamp)
        let unchanged = try await harness.repository.export(archiveID: thirdArchiveID, observedAt: "2026-08-24T00:00:00.000Z")
        #expect(unchanged.bytes == deleted.bytes)
    }

    @Test("Restore planning observes current live edits without mutating durable state")
    func planningUsesCurrentLiveStateAndIsPure() async throws {
        let harness = try await Harness()
        let original = try snapshot()
        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(original),
            mode: .merge,
            observedAt: timestamp
        )
        try await harness.renamePortableManga("Edited locally")
        let before = try await harness.repository.durableState()

        let plan = try await harness.repository.plan(
            bytes: NyoraBackupCodec.encode(original),
            mode: .merge,
            observedAt: newerTimestamp
        )
        let after = try await harness.repository.durableState()

        #expect(plan.preview.manga.single?.title == "Edited locally")
        #expect(plan.preview.manga.single?.updatedAt == newerTimestamp)
        #expect(after.archiveBytes == before.archiveBytes)
        #expect(after.baseline == before.baseline)
        #expect(after.categoryMap == before.categoryMap)
        #expect(after.bookmarkMap == before.bookmarkMap)
    }

    @Test("Uncategorized membership stays empty and does not create an internal category")
    func uncategorizedMembership() async throws {
        let harness = try await Harness()
        var incoming = try snapshot()
        incoming.categories = []
        incoming.library[0].categoryIDs = []

        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(incoming),
            mode: .merge,
            observedAt: timestamp
        )

        #expect(try await harness.categoryTitles().isEmpty)
        #expect(try await harness.libraryCategoryCount() == 0)
        #expect(try await harness.repository.project(archiveID: archiveID, createdAt: timestamp).library.single?.categoryIDs == [])
    }

    @Test("Legacy aliases migrate to canonical identities and unresolved placeholders are purged")
    func aliasCleanupMigration() async throws {
        let harness = try await Harness()
        try await harness.seedLegacyAliases()

        try await harness.repository.migrateLegacyAliases(
            aliases: ["parser:MANGADEX": "data:mangadex"]
        )

        #expect(try await harness.mangaSources() == ["data:mangadex"])
        #expect(try await harness.chapterSources() == ["data:mangadex"])
        #expect(try await harness.historySources() == ["data:mangadex"])
    }

    @Test("Legacy startup cleanup rolls back and retains configuration when save fails")
    func legacyCleanupSaveFailure() async throws {
        let harness = try await Harness()
        try await harness.seedLegacyAliases()
        var configurationRemoved = false

        await #expect(throws: TestFailure.self) {
            try await NyoraLegacySourceMigration.run(
                container: harness.container,
                aliases: ["parser:MANGADEX": sourceID],
                save: { context in
                    #expect(context.hasChanges)
                    throw TestFailure.save
                },
                afterCommit: { configurationRemoved = true }
            )
        }

        #expect(configurationRemoved == false)
        #expect(try await harness.mangaSources() == ["123456789", "parser:MANGADEX"])
    }

    @Test("Legacy cleanup requires a nonempty authoritative catalogue and completes once")
    func legacyCleanupCatalogueGate() async throws {
        let harness = try await Harness()
        try await harness.seedLegacyAliases()
        let completion = CompletionRecorder()

        let unavailable = try await NyoraLegacySourceMigration.runIfAuthoritative(
            container: harness.container,
            aliases: [:],
            catalogueIsAuthoritative: false,
            catalogueEntryCount: 0,
            alreadyCompleted: false,
            markCompleted: { completion.completed = true }
        )
        #expect(unavailable == false)
        #expect(completion.completed == false)
        #expect(try await harness.mangaSources() == ["123456789", "parser:MANGADEX"])

        let empty = try await NyoraLegacySourceMigration.runIfAuthoritative(
            container: harness.container,
            aliases: [:],
            catalogueIsAuthoritative: true,
            catalogueEntryCount: 0,
            alreadyCompleted: false,
            markCompleted: { completion.completed = true }
        )
        #expect(empty == false)
        #expect(try await harness.mangaSources() == ["123456789", "parser:MANGADEX"])

        let migrated = try await NyoraLegacySourceMigration.runIfAuthoritative(
            container: harness.container,
            aliases: ["parser:MANGADEX": sourceID],
            catalogueIsAuthoritative: true,
            catalogueEntryCount: 1,
            alreadyCompleted: false,
            markCompleted: { completion.completed = true }
        )
        #expect(migrated == true)
        #expect(completion.completed == true)
        #expect(try await harness.mangaSources() == [sourceID])

        let second = try await NyoraLegacySourceMigration.runIfAuthoritative(
            container: harness.container,
            aliases: ["unexpected": "data:unexpected"],
            catalogueIsAuthoritative: true,
            catalogueEntryCount: 1,
            alreadyCompleted: true,
            markCompleted: { Issue.record("completed migration ran twice") }
        )
        #expect(second == false)
    }

    @Test("Cancellation immediately before save rolls back and publishes nothing")
    func cancellationRollsBack() async throws {
        var checks = 0
        let harness = try await Harness(cancellationCheck: {
            checks += 1
            if checks == 3 { throw CancellationError() }
        })

        await #expect(throws: CancellationError.self) {
            try await harness.repository.apply(
                bytes: NyoraBackupCodec.encode(try snapshot()),
                mode: .merge,
                observedAt: timestamp
            )
        }

        #expect(try await harness.count("Manga") == 0)
        #expect(harness.bookmarks.publicationCount == 0)
        #expect(harness.portableState.publicationCount == 0)
        #expect(harness.sync.exitResults == [false])
    }

    @Test("Apply holds the sync barrier and schedules exactly one reconciliation after commit")
    func syncBarrierExactlyOnce() async throws {
        let harness = try await Harness()
        harness.sync.onDuringApply = { context in
            #expect(context.insertedObjects.isEmpty == false)
        }

        _ = try await harness.repository.apply(
            bytes: NyoraBackupCodec.encode(try snapshot()),
            mode: .merge,
            observedAt: timestamp
        )

        #expect(harness.sync.enterCount == 1)
        #expect(harness.sync.exitResults == [true])
        #expect(harness.sync.reconciliationCount == 1)
        #expect(harness.bookmarks.publicationCount == 1)
    }
}

private enum TestFailure: Error { case save }

private final class CompletionRecorder: @unchecked Sendable {
    var completed = false
}

private actor AsyncInvocationRecorder {
    private(set) var count = 0

    func record() { count += 1 }
}

private actor DelayedCatalogueResolution {
    private var requested = false
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var resolutionContinuation: CheckedContinuation<NyoraCatalog.Resolution, Never>?

    func resolve() async -> NyoraCatalog.Resolution {
        requested = true
        let waiters = requestWaiters
        requestWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { continuation in
            resolutionContinuation = continuation
        }
    }

    func waitUntilRequested() async {
        if requested { return }
        await withCheckedContinuation { continuation in
            requestWaiters.append(continuation)
        }
    }

    func complete(with resolution: NyoraCatalog.Resolution) {
        resolutionContinuation?.resume(returning: resolution)
        resolutionContinuation = nil
    }
}

private actor ImmediateCatalogueResolution {
    private let resolution: NyoraCatalog.Resolution
    private(set) var resolveCount = 0

    init(_ resolution: NyoraCatalog.Resolution) {
        self.resolution = resolution
    }

    func resolve() -> NyoraCatalog.Resolution {
        resolveCount += 1
        return resolution
    }
}

private final class RecordingBookmarks: NyoraBackupBookmarkSink, @unchecked Sendable {
    var rows: [NyoraBackupBookmark] = []
    var liveLocalIDs = Set<String>()
    var publicationCount = 0
    var snapshotCount = 0
    var identityMutationCount = 0
    var lastSnapshotIdentityMap: [String: String] = [:]
    var lastPublication: NyoraBookmarkPublication?
    var onBeforePublish: (() -> Void)?
    func snapshot(identityMap: [String: String]) -> NyoraBookmarkProjection {
        snapshotCount += 1
        lastSnapshotIdentityMap = identityMap
        let bindings = Dictionary(uniqueKeysWithValues: rows.map { row in
            (row.id, identityMap[row.id] ?? "local:\(row.id)")
        })
        return .init(rows: rows, bindings: bindings, localIDs: Set(bindings.values))
    }
    func publish(_ publication: NyoraBookmarkPublication) {
        onBeforePublish?()
        liveLocalIDs.subtract(publication.replacingLocalIDs)
        liveLocalIDs.formUnion(publication.rows.compactMap { publication.identityMap[$0.id] })
        self.rows = publication.rows
        lastPublication = publication
        publicationCount += 1
    }
}

private final class RecordingSyncBarrier: NyoraBackupSyncBarrier, @unchecked Sendable {
    var enterCount = 0
    var exitResults: [Bool] = []
    var reconciliationCount = 0
    var onDuringApply: ((NSManagedObjectContext) -> Void)?
    func acquireRestore() async { enterCount += 1 }
    func observeMutation(in context: NSManagedObjectContext) { onDuringApply?(context) }
    func exitAndScheduleReconciliation(committed: Bool) {
        exitResults.append(committed)
        if committed { reconciliationCount += 1 }
    }
}

private final class RecordingPortableState: NyoraBackupPortableStateSink, @unchecked Sendable {
    var state = NyoraPortableApplicationState()
    var publicationCount = 0
    func snapshot(observedAt: String) -> NyoraPortableApplicationState { state }
    func publish(_ state: NyoraPortableApplicationState) {
        self.state = state
        publicationCount += 1
    }
}

private final class Harness: @unchecked Sendable {
    let container: NSPersistentContainer
    let bookmarks = RecordingBookmarks()
    let sync = RecordingSyncBarrier()
    let portableState = RecordingPortableState()
    let repository: NyoraCoreDataBackupRepository

    init(
        save: @escaping NyoraCoreDataBackupRepository.Save = { try $0.save() },
        cancellationCheck: @escaping NyoraCoreDataBackupRepository.CancellationCheck = { try Task.checkCancellation() }
    ) async throws {
        guard let modelURL = Bundle(for: MangaObject.self).url(forResource: "Aidoku", withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: modelURL) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let configuredContainer = NSPersistentContainer(name: "Aidoku", managedObjectModel: model)
        let cloud = NSPersistentStoreDescription(url: URL(fileURLWithPath: "/dev/null/cloud-\(UUID().uuidString)"))
        cloud.type = NSInMemoryStoreType
        cloud.configuration = "Cloud"
        let local = NSPersistentStoreDescription(url: URL(fileURLWithPath: "/dev/null/local-\(UUID().uuidString)"))
        local.type = NSInMemoryStoreType
        local.configuration = "Local"
        configuredContainer.persistentStoreDescriptions = [cloud, local]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var errors: [Error] = []
            var loaded = 0
            configuredContainer.loadPersistentStores { _, error in
                if let error { errors.append(error) }
                loaded += 1
                if loaded == 2 {
                    if let error = errors.first { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }
        container = configuredContainer
        repository = NyoraCoreDataBackupRepository(
            container: container,
            bookmarkSink: bookmarks,
            portableStateSink: portableState,
            syncBarrier: sync,
            save: save,
            cancellationCheck: cancellationCheck
        )
    }

    func seedPortableGraph(categoryTitle: String, date: String = timestamp) async throws {
        let parsed = try #require(NyoraBackupDate.parse(date))
        try await container.performBackgroundTask { context in
            let category = CategoryObject(context: context)
            category.title = categoryTitle
            category.sort = 0
            category.setValue(categoryID, forKey: "nyoraPortableID")
            category.setValue(parsed, forKey: "nyoraUpdatedAt")
            let manga = MangaObject(context: context)
            manga.sourceId = sourceID
            manga.id = "/manga"
            manga.title = "Manga"
            manga.setValue(parsed, forKey: "nyoraUpdatedAt")
            let chapter = ChapterObject(context: context)
            chapter.sourceId = sourceID
            chapter.mangaId = manga.id
            chapter.id = "/chapter"
            chapter.title = "Chapter"
            chapter.manga = manga
            chapter.setValue(parsed, forKey: "nyoraUpdatedAt")
            let library = LibraryMangaObject(context: context)
            library.manga = manga
            library.dateAdded = parsed
            library.categories = [category]
            library.setValue(parsed, forKey: "nyoraUpdatedAt")
            let history = HistoryObject(context: context)
            history.sourceId = sourceID
            history.mangaId = manga.id
            history.chapterId = chapter.id
            history.chapter = chapter
            history.progress = 4
            history.total = 10
            history.dateRead = parsed
            history.setValue(parsed, forKey: "nyoraUpdatedAt")
            let track = TrackObject(context: context)
            track.id = "42"
            track.trackerId = "anilist"
            track.sourceId = sourceID
            track.mangaId = manga.id
            track.title = "Manga"
            track.setValue("reading", forKey: "nyoraStatus")
            track.setValue(parsed, forKey: "nyoraUpdatedAt")
            try context.save()
        }
    }

    func seedLocalOnlyGraph() async throws {
        try await container.performBackgroundTask { context in
            let manga = MangaObject(context: context)
            manga.sourceId = "LOCAL"
            manga.id = "local"
            manga.title = "Local"
            let file = LocalFileInfoObject(context: context)
            file.path = "/private/local.cbz"
            manga.fileInfo = file
            try context.save()
        }
    }

    func materializeBookmarkOnlyGraph() async throws -> NyoraBackupSnapshot {
        portableState.state = .init(sources: [
            .init(
                id: sourceID,
                catalogueRevision: "",
                installed: false,
                pinned: false,
                preferences: [:],
                updatedAt: timestamp
            ),
        ])
        try await container.performBackgroundTask { context in
            _ = NyoraSyncGraphMaterializer.ensureMangaAndChapter(
                sourceID: sourceID,
                mangaKey: "/bookmark-only-manga",
                mangaTitle: "Bookmark manga",
                mangaCover: nil,
                chapterKey: "/bookmark-only-chapter",
                chapterTitle: "Bookmark chapter",
                context: context
            )
            try context.save()
        }
        return try await repository.project(archiveID: archiveID, createdAt: timestamp)
    }

    func clearTrackingStatusAndAddFilterGroup() async throws {
        try await container.performBackgroundTask { context in
            let track = try #require(context.fetch(TrackObject.fetchRequest()).first)
            track.setValue(nil, forKey: "nyoraStatus")
            let filterGroup = CategoryObject(context: context)
            filterGroup.title = "Unread"
            filterGroup.group = true
            filterGroup.sort = 1
            filterGroup.setValue(secondCategoryID, forKey: "nyoraPortableID")
            filterGroup.setValue(try #require(NyoraBackupDate.parse(timestamp)), forKey: "nyoraUpdatedAt")
            try context.save()
        }
    }

    func clearPortableMetadata() async throws {
        try await container.performBackgroundTask { context in
            for entity in ["Category", "Manga", "Chapter", "LibraryManga", "History", "Track"] {
                for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) {
                    if object.entity.attributesByName["nyoraPortableID"] != nil {
                        object.setValue(nil, forKey: "nyoraPortableID")
                    }
                    if object.entity.attributesByName["nyoraUpdatedAt"] != nil {
                        object.setValue(nil, forKey: "nyoraUpdatedAt")
                    }
                }
            }
            try context.save()
        }
    }

    func persistedCategoryPortableID() async throws -> String? {
        try await container.performBackgroundTask { context in
            try context.fetch(CategoryObject.fetchRequest()).first?.value(forKey: "nyoraPortableID") as? String
        }
    }

    func attachDeviceOnlyMetadata(date: Date) async throws {
        try await container.performBackgroundTask { context in
            let library = try #require(context.fetch(LibraryMangaObject.fetchRequest()).first)
            library.lastOpened = date
            library.lastUpdated = date
            let history = try #require(context.fetch(HistoryObject.fetchRequest()).first)
            let session = ReadingSessionObject(context: context)
            session.startDate = date
            session.endDate = date
            session.pagesRead = 1
            session.history = history
            try context.save()
        }
    }

    func tombstonePortableGraph() async throws {
        try await container.performBackgroundTask { context in
            let deleted = Date(timeIntervalSince1970: 1_776_729_600)
            for entity in ["Category", "Manga", "Chapter"] {
                for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) {
                    object.setValue(false, forKey: "nyoraBackupExcluded")
                    object.setValue(deleted, forKey: "nyoraDeletedAt")
                }
            }
            try context.save()
        }
    }

    func excludePortableMangaAndChapter() async throws {
        try await container.performBackgroundTask { context in
            for entity in ["Manga", "Chapter", "History"] {
                for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity)) {
                    object.setValue(true, forKey: "nyoraBackupExcluded")
                    object.setValue(Date(), forKey: "nyoraDeletedAt")
                }
            }
            try context.save()
        }
    }

    struct RevivalResult: Sendable {
        let mangaCount: Int
        let chapterCount: Int
        let mangaVisible: Bool
        let chapterVisible: Bool
        let chapterStillLinked: Bool
    }

    func revivePortableMangaAndChapter() async throws -> RevivalResult {
        try await container.performBackgroundTask { context in
            let manga = CoreDataManager.shared.getOrCreateManga(
                .init(sourceKey: sourceID, key: "/manga", title: "Refreshed"),
                context: context
            )
            let chapter = try #require(CoreDataManager.shared.createChapter(
                .init(key: "/chapter", title: "Refreshed chapter"),
                sourceId: sourceID,
                mangaId: "/manga",
                sourceOrder: 0,
                mangaObject: manga,
                context: context
            ))
            let linkedHistory = try #require(context.fetch(HistoryObject.fetchRequest()).first)
            #expect(chapter.history == linkedHistory)
            try context.save()
            return RevivalResult(
                mangaCount: try context.count(for: MangaObject.fetchRequest()),
                chapterCount: try context.count(for: ChapterObject.fetchRequest()),
                mangaVisible: NyoraCoreDataVisibility.visiblePredicate.evaluate(with: manga),
                chapterVisible: NyoraCoreDataVisibility.visiblePredicate.evaluate(with: chapter),
                chapterStillLinked: chapter.value(forKey: "manga") as? NSManagedObject == manga
            )
        }
    }

    struct PortableGraphVisibility: Sendable {
        let categories: Int
        let manga: Int
        let chapters: Int
        let categoryExists: Bool
        let mangaExists: Bool
        let chapterExists: Bool
    }

    func portableGraphVisibility() async throws -> PortableGraphVisibility {
        try await container.performBackgroundTask { context in
            let category = CategoryObject.fetchRequest()
            category.predicate = NyoraCoreDataVisibility.visiblePredicate
            let manga = MangaObject.fetchRequest()
            manga.predicate = NyoraCoreDataVisibility.visiblePredicate
            let chapter = ChapterObject.fetchRequest()
            chapter.predicate = NyoraCoreDataVisibility.visiblePredicate
            return PortableGraphVisibility(
                categories: try context.count(for: category),
                manga: try context.count(for: manga),
                chapters: try context.count(for: chapter),
                categoryExists: NyoraCoreDataVisibility.visiblePredicate.evaluate(
                    with: try #require(context.fetch(CategoryObject.fetchRequest()).first)
                ),
                mangaExists: NyoraCoreDataVisibility.visiblePredicate.evaluate(
                    with: try #require(context.fetch(MangaObject.fetchRequest()).first)
                ),
                chapterExists: NyoraCoreDataVisibility.visiblePredicate.evaluate(
                    with: try #require(context.fetch(ChapterObject.fetchRequest()).first)
                )
            )
        }
    }

    struct VisibilityResult: @unchecked Sendable {
        let rawCategories: Int
        let visibleCategories: Int
        let rawLibrary: Int
        let visibleLibrary: Int
        let rawHistory: Int
        let visibleHistory: Int
        let lastOpened: Date
        let lastUpdated: Date
        let readingSessions: Int
        let excludedLibraryMatchesVisible: Bool
    }

    func visibilityAndMetadata() async throws -> VisibilityResult {
        try await container.performBackgroundTask { context in
            let categoryRequest = CategoryObject.fetchRequest()
            let rawCategories = try context.count(for: categoryRequest)
            categoryRequest.predicate = NyoraCoreDataVisibility.visiblePredicate
            let visibleCategories = try context.count(for: categoryRequest)
            let libraryRequest = LibraryMangaObject.fetchRequest()
            let rawLibrary = try context.count(for: libraryRequest)
            libraryRequest.predicate = NyoraCoreDataVisibility.visiblePredicate
            let visibleLibrary = try context.count(for: libraryRequest)
            let historyRequest = HistoryObject.fetchRequest()
            let rawHistory = try context.count(for: historyRequest)
            historyRequest.predicate = NyoraCoreDataVisibility.visiblePredicate
            let visibleHistory = try context.count(for: historyRequest)
            let library = try #require(try context.fetch(LibraryMangaObject.fetchRequest()).first)
            let history = try #require(try context.fetch(HistoryObject.fetchRequest()).first)
            return VisibilityResult(
                rawCategories: rawCategories,
                visibleCategories: visibleCategories,
                rawLibrary: rawLibrary,
                visibleLibrary: visibleLibrary,
                rawHistory: rawHistory,
                visibleHistory: visibleHistory,
                lastOpened: library.lastOpened,
                lastUpdated: library.lastUpdated,
                readingSessions: history.sessions?.count ?? 0,
                excludedLibraryMatchesVisible: NyoraCoreDataVisibility.visiblePredicate.evaluate(with: library)
            )
        }
    }

    func seedLegacyAliases() async throws {
        try await container.performBackgroundTask { context in
            for source in ["parser:MANGADEX", "123456789"] {
                let manga = MangaObject(context: context)
                manga.sourceId = source
                manga.id = "/manga-\(source)"
                manga.title = source
                let chapter = ChapterObject(context: context)
                chapter.sourceId = source
                chapter.mangaId = manga.id
                chapter.id = "/chapter"
                chapter.manga = manga
                let history = HistoryObject(context: context)
                history.sourceId = source
                history.mangaId = manga.id
                history.chapterId = chapter.id
                history.chapter = chapter
            }
            try context.save()
        }
    }

    func count(_ entity: String) async throws -> Int {
        try await container.performBackgroundTask { context in
            try context.count(for: NSFetchRequest<NSFetchRequestResult>(entityName: entity))
        }
    }

    func categoryTitles() async throws -> [String] {
        try await container.performBackgroundTask { context in
            try context.fetch(CategoryObject.fetchRequest()).compactMap(\.title).sorted()
        }
    }

    func mangaSources() async throws -> [String] {
        try await container.performBackgroundTask { context in
            try context.fetch(MangaObject.fetchRequest()).map(\.sourceId).sorted()
        }
    }

    func chapterSources() async throws -> [String] {
        try await container.performBackgroundTask { context in
            try context.fetch(ChapterObject.fetchRequest()).map(\.sourceId).sorted()
        }
    }

    func historySources() async throws -> [String] {
        try await container.performBackgroundTask { context in
            try context.fetch(HistoryObject.fetchRequest()).map(\.sourceId).sorted()
        }
    }

    func sourceIDs() async throws -> [String] {
        try await container.performBackgroundTask { context in
            try context.fetch(SourceObject.fetchRequest()).compactMap(\.id).sorted()
        }
    }

    func libraryCategoryCount() async throws -> Int {
        try await container.performBackgroundTask { context in
            try #require(context.fetch(LibraryMangaObject.fetchRequest()).first).categories?.count ?? 0
        }
    }

    func renamePortableManga(_ title: String) async throws {
        try await container.performBackgroundTask { context in
            let manga = try #require(context.fetch(MangaObject.fetchRequest()).first { $0.sourceId == sourceID })
            manga.title = title
            try context.save()
        }
    }

    func deletePortableManga() async throws {
        try await container.performBackgroundTask { context in
            let manga = try #require(context.fetch(MangaObject.fetchRequest()).first { $0.sourceId == sourceID })
            context.delete(manga)
            try context.save()
        }
    }
}

private let sourceID = "data:mangadex"
private let categoryID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
private let secondCategoryID = "cccccccc-cccc-cccc-cccc-cccccccccccc"
private let bookmarkID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
private let secondBookmarkID = "dddddddd-dddd-dddd-dddd-dddddddddddd"
private let archiveID = "11111111-1111-1111-1111-111111111111"
private let secondArchiveID = "22222222-2222-2222-2222-222222222222"
private let thirdArchiveID = "33333333-3333-3333-3333-333333333333"
private let timestamp = "2026-08-20T00:00:00.000Z"
private let newerTimestamp = "2026-08-21T00:00:00.000Z"
private let latestTimestamp = "2026-08-22T00:00:00.000Z"
private let mangaID = "c7d9397e9d48e2380df1d59b6bfa2d900d59a98950f3ff18201c7c81f420122b"
private let chapterID = "075ff42ef10861573d75b04ef8cbec8fc3fbe8d71ce5381cf6d2ece334d29b32"

private func snapshot(
    sources: [NyoraBackupSource] = [.init(id: sourceID, catalogueRevision: "r1", updatedAt: timestamp)],
    categories: [NyoraBackupCategory] = [.init(id: categoryID, title: "Shelf", sortOrder: 0, updatedAt: timestamp)],
    bookmarks: [NyoraBackupBookmark] = [.init(id: bookmarkID, mangaID: mangaID, chapterID: chapterID, page: 1, updatedAt: timestamp)]
) throws -> NyoraBackupSnapshot {
    #expect(try NyoraBackupIdentity.mangaID(sourceID: sourceID, contentKey: "/manga") == mangaID)
    #expect(try NyoraBackupIdentity.chapterID(mangaID: mangaID, chapterKey: "/chapter") == chapterID)
    return NyoraBackupSnapshot(
        archiveID: archiveID,
        createdAt: timestamp,
        appVersion: "test",
        platform: "ios",
        sources: sources,
        categories: categories,
        manga: [.init(id: mangaID, sourceID: sourceID, contentKey: "/manga", title: "Manga", updatedAt: timestamp)],
        chapters: [.init(id: chapterID, mangaID: mangaID, chapterKey: "/chapter", name: "Chapter", updatedAt: timestamp)],
        library: [.init(mangaID: mangaID, addedAt: timestamp, categoryIDs: categories.map(\.id))],
        history: [.init(mangaID: mangaID, chapterID: chapterID, page: 1, percent: 0.1, updatedAt: timestamp)],
        bookmarks: bookmarks,
        tracking: [.init(id: "anilist:42", mangaID: mangaID, service: "anilist", status: "reading", updatedAt: timestamp)]
    )
}

private extension Array {
    var single: Element? { count == 1 ? first : nil }
}
