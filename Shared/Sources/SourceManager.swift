//
//  SourceManager.swift
//  Aidoku
//
//  Created by Skitty on 1/10/22.
//

import AidokuRunner
import CoreData
import Foundation
import ZIPFoundation

#if canImport(UIKit)
import UIKit
#endif

class SourceManager {
    static let shared = SourceManager()

    private static let reservedAppPreferencePrefixes = [
        "Flag", "Data", "General", "Library", "Browse", "History", "Reader", "Tracker",
        "Tracking", "AutomaticBackups", "Downloads", "Manga", "Logs", "Search", "Token"
    ]
    private static let legacyDataIDMigrationKey = "Nyora.legacyDataIDMigration.v1"

    static let directory = FileManager.default.applicationSupportDirectory.appendingPathComponent("Sources", isDirectory: true)
    static let oldDirectory = FileManager.default.documentDirectory.appendingPathComponent("Sources", isDirectory: true) // used for migration

    private func isNyoraSource(_ source: AidokuRunner.Source) -> Bool {
        source.key.hasPrefix("data:") ||
            UserDefaults.standard.string(forKey: "\(source.key).parserSource")?.hasPrefix("data:") == true
    }

    var sources: [AidokuRunner.Source] = []
    var sourceLists: [SourceList] = []
    var sourceListURLs: [URL]
    var sourceListLanguages: Set<String> = []

    private var loadSourcesTask: Task<(), Never>?
    private var loadSourceListsTask: Task<(), Never>?

    static let languageCodes = [
        "multi", "en", "ca", "de", "es", "fr", "id", "it", "pl", "pt-br", "vi", "tr", "ru", "ar", "zh", "zh-hans", "ja", "ko"
    ]

    static func replacePortablePreferenceSchemas(
        from entries: [NyoraCatalogEntry],
        in store: NyoraPortableSourcePreferenceRegistryStore = .live
    ) {
        let schemas = Dictionary(entries.map { ($0.id, $0.portablePreferenceKeys) }, uniquingKeysWith: { _, latest in latest })
        store.replaceAuthoritativeSchemas(schemas)
    }

    /// Whether a catalogue source should be shown, given the user's `Browse.languages` /
    /// `Browse.contentRatings` selections and the global `Sources.disableNsfw` toggle.
    ///
    /// Mirrors the language + content-type + NSFW gate the Android app applies when assembling
    /// its source catalogue (`MangaSourcesRepository`): a source is hidden if its language isn't
    /// one of the selected browse languages, or its content rating isn't one of the selected
    /// content ratings, or NSFW sources are globally disabled and the source isn't `.safe`.
    static func isSourceVisibleInCatalogue(
        languages: [String],
        contentRating: AidokuRunner.SourceContentRating
    ) -> Bool {
        // global "disable NSFW sources" toggle always wins, regardless of the content rating menu
        if UserDefaults.standard.bool(forKey: "Sources.disableNsfw") && contentRating != .safe {
            return false
        }

        let selectedRatings = UserDefaults.standard.stringArray(forKey: "Browse.contentRatings") ?? []
        if !selectedRatings.isEmpty && !selectedRatings.contains(contentRating.stringValue) {
            return false
        }

        let selectedLanguages = UserDefaults.standard.stringArray(forKey: "Browse.languages") ?? []
        let sourceLanguages = languages.isEmpty ? ["multi"] : languages
        if !selectedLanguages.isEmpty && !sourceLanguages.contains(where: { selectedLanguages.contains($0) }) {
            return false
        }

        return true
    }

    var sourceListsStrings: [String] {
        sourceListURLs.map { $0.absoluteString }
    }

    var localSourceInstalled: Bool {
        sources.contains(where: { $0.id == LocalSourceRunner.sourceKey })
    }

    /// Installs the built-in local-files source if it isn't already. The "Local" quick action used
    /// to import .cbz/.zip into an un-installed source, so imported titles were orphaned (invisible
    /// in Browse and unreadable). Mirrors `LocalSetupView.submit()`.
    @MainActor
    func installLocalSourceIfNeeded() async {
        guard !localSourceInstalled else { return }
        let config = CustomSourceConfig.local
        let source = config.toSource()
        await CoreDataManager.shared.container.performBackgroundTask { context in
            let result = CoreDataManager.shared.createSource(source: source, context: context)
            result.customSource = config.encode() as NSObject
            try? context.save()
        }
        sources.append(source)
        sortSources()
        NotificationCenter.default.post(name: Notification.Name("updateSourceList"), object: nil)
    }

    init() {
        sourceListURLs = (UserDefaults.standard.array(forKey: "Browse.sourceLists") as? [String] ?? [])
            .compactMap { URL(string: $0) }

        loadSourcesTask = Task {
            await reloadSources()
            await NyoraCatalogueStore.shared.activate()
            await migrateNyoraSourcesToDataIds()
            await ensureDefaultNyoraSource()
            await migrateNyoraFavicons()
        }

        Task {
            await loadSourceLists(reload: true)
        }
    }

    /// A few popular parser sources pre-installed on first launch so the app is
    /// usable out of the box. The user adds/removes more from Browse → Add source
    /// (which lists the helper's full ~960-source catalog like a repository).
    // Real, already-installed catalog ids (verified against /sources/catalog).
    private static let defaultNyoraSources: [(id: String, name: String, lang: String)] = [
        ("data:mangadex", "MangaDex", "multi"),
        ("data:asurascans", "AsuraComic", "en"),
        ("data:batoto", "Bato.To", "multi"),
    ]

    /// Nyora fork: pre-install a curated default set once (first launch), only if
    /// the user has no Nyora sources yet. We seed the full `NyoraCatalog.recommended`
    /// set (the app's live-probed, working JVM sources) — resolving each id's name +
    /// language from the helper's catalog — so the app ships with a proper set of JVM
    /// sources out of the box, not just three. The rest of the ~960-source catalog stays
    /// available in Browse → Add source. Falls back to the tiny built-in list if the
    /// catalog can't be reached on first launch.
    private func ensureDefaultNyoraSource() async {
        guard !UserDefaults.standard.bool(forKey: "Nyora.defaultsInstalled") else { return }
        guard !sources.contains(where: isNyoraSource) else {
            UserDefaults.standard.set(true, forKey: "Nyora.defaultsInstalled")
            return
        }

        let catalog = await NyoraCatalog.fetchAll()
        // Keep NyoraCatalog.recommended's order, and only ids the live catalog actually has.
        let byId = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let seed = NyoraCatalog.recommended.compactMap { byId[$0] }

        if !seed.isEmpty {
            await replaceNyoraSources(with: seed)   // installs the set, marks defaults handled
            return
        }

        // Catalog unreachable — fall back to the built-in trio so the app still boots usable.
        for entry in Self.defaultNyoraSources {
            await addNyoraSource(
                id: entry.id,
                name: entry.name,
                lang: entry.lang
            )
        }
        UserDefaults.standard.set(true, forKey: "Nyora.defaultsInstalled")
    }

    /// Install one Nyora parser source (a repository entry) as its own Aidoku
    /// source. No-op if already installed. Returns the Aidoku source key.
    @discardableResult
    func addNyoraSource(
        id parserSource: String,
        name: String,
        lang: String,
        portablePreferenceKeys: [String] = [],
        installOnServer: Bool = true
    ) async -> String {
        let parserSource = NyoraSourceIdentity.canonicalDataId(parserSource)
        NyoraPortableSourcePreferenceRegistryStore.live.replaceSchema(
            portablePreferenceKeys,
            for: parserSource
        )
        // already installed? (match by the bound parser source id)
        if let existing = sources.first(where: {
            UserDefaults.standard.string(forKey: "\($0.key).parserSource") == parserSource
        }) {
            return existing.key
        }

        // `data:<catalogue-id>` is the only identity written by new installs.
        // Legacy `nyora.<slug>` keys are rewritten by the migration below.
        let key = parserSource

        // The source's site domain (from the engine) is stored so its favicon can be shown.
        let domain = await NyoraHelper().domain(for: parserSource)
        let config = CustomSourceConfig.nyora(
            key: key,
            name: name,
            server: domain,
            parserSource: parserSource,
            lang: lang
        )
        let source = config.toSource()

        await CoreDataManager.shared.container.performBackgroundTask { context in
            let result = CoreDataManager.shared.createSource(source: source, context: context)
            result.customSource = config.encode() as NSObject
            try? context.save()
        }

        UserDefaults.standard.setValue(parserSource, forKey: "\(key).parserSource")

        // No cloud install step — every parser is resident in the on-device engine.

        sources.append(source)
        sortSources()
        NotificationCenter.default.post(name: .updateSourceList, object: nil)
        return key
    }

    /// Rebind old `parser:*`/`DD_*` installs to live catalogue rows without changing their
    /// Aidoku source keys or manga/chapter identities.
    private func migrateNyoraSourcesToDataIds() async {
        let resolution = await NyoraCatalog.resolveAll()
        guard case let .authoritative(catalogue) = resolution else { return }
        var aliases: [String: String] = [:]
        var configurations: [String: Data] = [:]
        var committedSettings: [(oldKey: String, dataID: String)] = []
        for source in sources {
            guard let stored = UserDefaults.standard.string(forKey: "\(source.key).parserSource") else { continue }
            let dataId = stored.hasPrefix("data:")
                ? NyoraSourceIdentity.canonicalDataId(stored)
                : NyoraSourceIdentity.currentDataId(for: stored, in: catalogue)
            guard let dataId, dataId.hasPrefix("data:") else { continue }
            aliases[source.key] = dataId
            aliases[stored] = dataId
            guard let entry = catalogue.first(where: { $0.id == dataId }) else {
                committedSettings.append((source.key, dataId))
                continue
            }
            let config = CustomSourceConfig.nyora(
                key: dataId,
                name: entry.name,
                server: entry.domain ?? "",
                parserSource: dataId,
                lang: entry.lang
            )
            configurations[dataId] = config.encode()
            committedSettings.append((source.key, dataId))
        }
        let settingsToCommit = committedSettings
        do {
            let migrated = try await NyoraLegacySourceMigration.runIfAuthoritative(
                container: CoreDataManager.shared.container,
                aliases: aliases,
                sourceConfigurations: configurations,
                catalogueIsAuthoritative: true,
                catalogueEntryCount: catalogue.count,
                alreadyCompleted: UserDefaults.standard.bool(forKey: Self.legacyDataIDMigrationKey),
                markCompleted: {
                    for setting in settingsToCommit {
                        UserDefaults.standard.set(setting.dataID, forKey: "\(setting.dataID).parserSource")
                        if setting.oldKey != setting.dataID {
                            UserDefaults.standard.removeObject(forKey: "\(setting.oldKey).parserSource")
                        }
                    }
                    UserDefaults.standard.set(true, forKey: Self.legacyDataIDMigrationKey)
                }
            )
            guard migrated else { return }
        } catch {
            LogManager.logger.error("Nyora source migration failed: \(error.localizedDescription)")
            return
        }
        await reloadSources()
    }

    /// The parser-source ids currently installed as Nyora sources.
    func installedNyoraParserSources() -> Set<String> {
        Set(
            sources
                .filter(isNyoraSource)
                .compactMap { UserDefaults.standard.string(forKey: "\($0.key).parserSource") }
        )
    }

    /// Replace the installed Nyora source set with exactly `entries` (used by the
    /// onboarding Preferences step to seed the sources matching the user's picks).
    /// Removes Nyora sources not in the set and installs the missing ones. The
    /// per-source server install is skipped — the runner self-heals on first
    /// browse — so seeding a large set stays fast and offline.
    func replaceNyoraSources(with entries: [NyoraCatalogEntry]) async {
        let desired = Set(entries.map { $0.id })
        for entry in entries {
            NyoraPortableSourcePreferenceRegistryStore.live.replaceSchema(
                entry.portablePreferenceKeys,
                for: entry.id
            )
        }

        // Remove installed Nyora sources that aren't in the desired set.
        let installedNyora = sources.filter(isNyoraSource)
        for source in installedNyora {
            let parser = UserDefaults.standard.string(forKey: "\(source.key).parserSource")
            if let parser, !desired.contains(parser) {
                remove(source: source)
            }
        }

        // Install desired entries that aren't already present.
        let alreadyInstalled = installedNyoraParserSources()
        for entry in entries where !alreadyInstalled.contains(entry.id) {
            await addNyoraSource(
                id: entry.id,
                name: entry.name,
                lang: entry.lang,
                portablePreferenceKeys: entry.portablePreferenceKeys,
                installOnServer: false
            )
        }

        // Mark defaults handled so ensureDefaultNyoraSource never re-adds the
        // curated 3 on top of the user's seeded selection.
        UserDefaults.standard.set(true, forKey: "Nyora.defaultsInstalled")
    }

    /// One-time back-fill: Nyora sources installed before favicons existed have an empty stored
    /// domain, so no favicon shows. Fetch each source's domain from the engine and rewrite its
    /// config so its icon becomes the source's favicon. Retries next launch if some fail.
    func migrateNyoraFavicons() async {
        guard !UserDefaults.standard.bool(forKey: "Nyora.faviconDomains.v1") else { return }
        let nyoraSources = sources.filter(isNyoraSource)
        var allResolved = true
        for source in nyoraSources {
            guard let parserSource = UserDefaults.standard.string(forKey: "\(source.key).parserSource") else { continue }
            let domain = await NyoraHelper().domain(for: parserSource)
            guard !domain.isEmpty else { allResolved = false; continue }
            let lang = source.languages.first.map { $0 == "multi" ? "" : $0 } ?? ""
            let config = CustomSourceConfig.nyora(
                key: source.key, name: source.name, server: domain, parserSource: parserSource, lang: lang
            )
            updateCustomSource(key: source.key, config: config, updateSourceList: true)
        }
        // Only mark done once every source resolved, so a source whose parser was momentarily
        // slow gets another chance on the next launch.
        if allResolved {
            UserDefaults.standard.set(true, forKey: "Nyora.faviconDomains.v1")
        }
    }

    func reloadSources() async {
        _ = await NyoraCatalog.resolveAll()
        // load installed sources
        sources = await getInstalledSources()
        sortSources()
        await MainActor.run {
            for source in sources {
                NotificationCenter.default.post(name: .sourceLoaded, object: source.key)
            }
            NotificationCenter.default.post(name: .updateSourceList, object: nil)
        }

        // load source filters
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                if let legacySource = source.legacySource {
                    group.addTask {
                        _ = try? await legacySource.getFilters()
                    }
                }
            }
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .loadedSourceFilters, object: nil)
        }
    }

    func waitForSourcesLoad() async {
        await loadSourcesTask?.value
    }

    func loadSourceLists(reload: Bool = false) async {
        if let loadSourceListsTask {
            await loadSourceListsTask.value
            self.loadSourceListsTask = nil
        }
        if reload {
            loadSourceListsTask = Task {
                sourceLists = await withTaskGroup(of: SourceList?.self) { group in
                    for url in sourceListURLs {
                        // load sources from list
                        group.addTask {
                            await self.loadSourceList(url: url)
                        }
                    }
                    var results: [SourceList] = []
                    for await result in group {
                        guard let result else { continue }
                        results.append(result)
                    }
                    return results
                }
                loadSourceListLanguages()
                NotificationCenter.default.post(name: .updateSourceLists, object: nil)
            }
            await loadSourceListsTask?.value
        }
    }

    func getInstalledSources() async -> [AidokuRunner.Source] {
        let objects: [SourceObjectData] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getSources(context: context).map { $0.toData() }
        }
        var sources: [AidokuRunner.Source] = []
        for dbSource in objects {
            if let source = await dbSource.toNewSource() {
                if sources.contains(where: { $0.id == source.id }) {
                    // remove duplicate coredata sources
                    CoreDataManager.shared.remove(dbSource.objectID)
                } else {
                    sources.append(source)
                }
            } else {
                LogManager.logger.error("Failed to load source \(dbSource.id)")
            }
        }
        return sources
    }
}

// MARK: - Source Management
extension SourceManager {
    func source(for id: String) -> AidokuRunner.Source? {
        sources.first { $0.id == id }
    }

    func hasSourceInstalled(id: String) -> Bool {
        sources.contains { $0.id == id }
    }

    func importSource(from url: URL) async -> AidokuRunner.Source? {
        Self.directory.createDirectory()

        // download and unzip source aix
        guard let temporaryDirectory = FileManager.default.temporaryDirectory else { return nil }
        var secured = false
        var fileUrl = url
        if fileUrl.scheme != "file" {
            do {
                let location = try await URLSession.shared.download(for: URLRequest.from(url))
                fileUrl = location
            } catch {
                LogManager.logger.error("Failed to download source from \(url)")
                return nil
            }
        } else {
            secured = url.startAccessingSecurityScopedResource()
        }
        defer {
            if secured {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            try FileManager.default.unzipItem(at: fileUrl, to: temporaryDirectory)
        } catch {
            LogManager.logger.error("Failed to unarchive source package: \(error)")
            return nil
        }

        // try initializing the source
        let payload = temporaryDirectory.appendingPathComponent("Payload")
        var newSource: AidokuRunner.Source?
        let legacySource: Source?

        do {
            newSource = try await AidokuRunner.Source(url: payload)
            legacySource = nil
        } catch {
            newSource = nil
            legacySource = try? Source(from: payload)

            if legacySource == nil {
                LogManager.logger.error("Failed to load source: \(error)")
                return nil
            }
        }

        let id: String
        if let newSource {
            id = newSource.id
        } else if let legacySource {
            id = legacySource.id
        } else {
            return nil
        }

        // ensure id is valid
        guard isValidSourceKey(id) else {
            LogManager.logger.error("Invalid source key: \(id)")
            return nil
        }

        // move to final location
        let destination = Self.directory.appendingPathComponent(id)
        if destination.exists {
            try? FileManager.default.removeItem(at: destination)
        }
        do {
            try FileManager.default.moveItem(at: payload, to: destination)
        } catch {
            LogManager.logger.error("Failed to unarchive source package: \(error)")
            return nil
        }
        try? FileManager.default.removeItem(at: temporaryDirectory)

        // update initialized location
        if newSource != nil {
            newSource = try? await AidokuRunner.Source(id: id, url: destination)
        } else if let legacySource {
            legacySource.url = destination
        }

        // remove old source version (on update)
        let installedSource = sources
            .firstIndex { $0.id == id }
            .flatMap { sources.remove(at: $0) }
        if installedSource != nil {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.removeSource(id: id, context: context)
                try? context.save()
            }
        }

        // add to coredata
        let result: AidokuRunner.Source

        if let newSource {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.createSource(source: newSource, context: context)
                try? context.save()
            }

            if
                let installedVersion = installedSource?.version,
                let breakingChangeVersion = newSource.config?.breakingChangeVersion,
                installedVersion < breakingChangeVersion
            {
                // if there was a breaking change, prompt for migration
#if !os(macOS)
                Task { @MainActor in
                    (UIApplication.shared.delegate as? AppDelegate)?.handleSourceMigration(source: newSource)
                }
#endif
            }

            result = newSource
        } else if let legacySource {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.createSource(source: legacySource, context: context)
                try? context.save()
            }

            Task {
                _ = try? await legacySource.getFilters()
            }

            result = .legacy(source: legacySource)
        } else {
            return nil
        }

        sources.append(result)
        sortSources()

        NotificationCenter.default.post(name: .sourceLoaded, object: result.key)
        NotificationCenter.default.post(name: .updateSourceList, object: nil)

        return result
    }

    enum CustomSourceKind {
        case komga
        case kavita
    }

    @discardableResult
    func createCustomSource(
        kind: CustomSourceKind,
        name: String,
        server: URL,
        username: String? = nil,
        password: String? = nil,
    ) async -> String {
        let keyPrefix = switch kind {
            case .komga: KomgaSourceRunner.sourceKeyPrefix
            case .kavita: KavitaSourceRunner.sourceKeyPrefix
        }
        let nameEncoded = name.lowercased().replacingOccurrences(of: " ", with: "-")
        var key = "\(keyPrefix).\(nameEncoded)"

        // make sure key is unique
        var counter = 1
        while SourceManager.shared.hasSourceInstalled(id: key) {
            key = "\(keyPrefix).\(nameEncoded)-\(counter)"
            counter += 1
        }

        let config = switch kind {
            case .komga: CustomSourceConfig.komga(key: key, name: name, server: server.absoluteString)
            case .kavita: CustomSourceConfig.kavita(key: key, name: name, server: server.absoluteString)
        }
        let source = config.toSource()

        // add to coredata
        await CoreDataManager.shared.container.performBackgroundTask { context in
            let result = CoreDataManager.shared.createSource(source: source, context: context)
            result.customSource = config.encode() as NSObject
            try? context.save()
        }

        // register details
        var url = server.absoluteString
        if url.last == "/" {
            url.removeLast()
        }
        UserDefaults.standard.setValue(url, forKey: "\(key).server")
        if username != nil || password != nil {
            UserDefaults.standard.setValue("logged_in", forKey: "\(key).login")
        }
        if let username {
            UserDefaults.standard.setValue(username, forKey: "\(key).login.username")
        }
        if let password {
            UserDefaults.standard.setValue(password, forKey: "\(key).login.password")
        }

        sources.append(source)
        sortSources()

        NotificationCenter.default.post(name: .updateSourceList, object: nil)

        return key
    }

    func sortSources() {
        sources.sort { $0.name < $1.name }
        sources.sort {
            let lhs = Self.languageCodes.firstIndex(of: $0.languages.count == 1 ? $0.languages[0] : "multi") ?? Int.max
            let rhs = Self.languageCodes.firstIndex(of: $1.languages.count == 1 ? $1.languages[0] : "multi") ?? Int.max
            return lhs < rhs
        }
    }

    func clearSources() {
        let sourceKeys = sources.map { $0.key }
        for source in sources {
            guard let url = source.url else { continue }
            try? FileManager.default.removeItem(at: url)
        }
        sources = []
        Task {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.clearSources(context: context)
                try? context.save()
            }
            for key in sourceKeys {
                NotificationCenter.default.post(name: .sourceUnloaded, object: key)
            }
            NotificationCenter.default.post(name: .updateSourceList, object: nil)
        }
    }

    func remove(source: AidokuRunner.Source) {
        removeSettings(from: source)
        if let url = source.url {
            try? FileManager.default.removeItem(at: url)
        }
        sources.removeAll { $0.id == source.id }
        Task {
            if source.key.hasPrefix(KomgaSourceRunner.sourceKeyPrefix) {
                await TrackerManager.komga.removeTrackItems(source: source)
            } else if source.key.hasPrefix(KavitaSourceRunner.sourceKeyPrefix) {
                await TrackerManager.kavita.removeTrackItems(source: source)
            }
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.removeSource(id: source.key, context: context)
                try? context.save()
            }
            NotificationCenter.default.post(name: .sourceUnloaded, object: source.key)
            NotificationCenter.default.post(name: .updateSourceList, object: nil)
        }
    }

    func removeSettings(from source: AidokuRunner.Source) {
        let userDefaults = UserDefaults.standard
        let keys = userDefaults.dictionaryRepresentation().keys

        for key in keys where key.hasPrefix(source.key) {
            userDefaults.removeObject(forKey: key)
        }
    }

    // Pin a source in browse tab.
    func pin(source: AidokuRunner.Source) {
        let key = "Browse.pinnedList"
        var pinnedList = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !pinnedList.contains(source.id) {
            pinnedList.append(source.id)
            UserDefaults.standard.set(pinnedList, forKey: key)
        }
        NotificationCenter.default.post(name: .updateSourceList, object: nil)
    }

    /// Gets a list of pinned sources.
    func getPinned() -> [AidokuRunner.Source] {
        let key = "Browse.pinnedList"
        let pinnedList = UserDefaults.standard.stringArray(forKey: key) ?? []
        return self.sources.filter { pinnedList.contains($0.id) }
    }

    // Unpin a source in browse tab.
    func unpin(source: AidokuRunner.Source) {
        let key = "Browse.pinnedList"
        var pinnedList = UserDefaults.standard.stringArray(forKey: key) ?? []
        if let index = pinnedList.firstIndex(of: source.id) {
            pinnedList.remove(at: index)
            UserDefaults.standard.set(pinnedList, forKey: key)
        }
        NotificationCenter.default.post(name: .updateSourceList, object: nil)
    }

    func updateCustomSource(key: String, config: CustomSourceConfig, updateSourceList: Bool = false) {
        Task {
            _ = await updateCustomSourceAndWait(key: key, config: config, updateSourceList: updateSourceList)
        }
    }

    @discardableResult
    private func updateCustomSourceAndWait(
        key: String,
        config: CustomSourceConfig,
        updateSourceList: Bool
    ) async -> Bool {
        let newDbSource: SourceObjectData? = await CoreDataManager.shared.container.performBackgroundTask { context -> SourceObjectData? in
            guard let source = CoreDataManager.shared.getSource(id: key, context: context) else { return nil }
            source.customSource = config.encode() as NSObject
            do {
                try context.save()
                return source.toData()
            } catch {
                return nil
            }
        }
        guard let newDbSource else { return false }
        if updateSourceList, let newSource = await newDbSource.toNewSource() {
            await MainActor.run {
                if let index = self.sources.firstIndex(where: { $0.id == newSource.id }) {
                    self.sources[index] = newSource
                }
                NotificationCenter.default.post(name: .updateSourceList, object: nil)
            }
        }
        return true
    }

    // checks if a source key matches ^[A-Za-z0-9.\-]+$ and doesn't use a reserved prefix
    private func isValidSourceKey(_ sourceKey: String) -> Bool {
        guard !sourceKey.isEmpty else {
            return false
        }

        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        let allCharactersValid = sourceKey.unicodeScalars.allSatisfy { allowedCharacters.contains($0) }
        guard allCharactersValid else {
            return false
        }

        let reservedPrefixes = ["komga", "kavita", "local"] + Self.reservedAppPreferencePrefixes
        let usesReservedPrefix = reservedPrefixes.contains(where: { sourceKey.hasPrefix($0) })
        guard !usesReservedPrefix else {
            return false
        }

        return true
    }
}

// MARK: - Source List Management
extension SourceManager {
    func addSourceList(url: URL) async -> Bool {
        guard !sourceListURLs.contains(url) else {
            return false
        }

        let result = await loadSourceList(url: url)
        guard let result else {
            return false
        }

        sourceLists.append(result)
        sourceListURLs.append(url)
        for source in result.sources {
            if let sourceLanguages = source.languages {
                sourceListLanguages.formUnion(sourceLanguages)
            } else if let sourceLang = source.lang {
                sourceListLanguages.insert(sourceLang)
            }
        }
        UserDefaults.standard.set(sourceListsStrings, forKey: "Browse.sourceLists")
        NotificationCenter.default.post(name: .updateSourceLists, object: nil)
        return true
    }

    func removeSourceList(url: URL) {
        sourceLists.removeAll { $0.url == url }
        sourceListURLs.removeAll { $0 == url }
        loadSourceListLanguages()
        UserDefaults.standard.set(sourceListsStrings, forKey: "Browse.sourceLists")
        NotificationCenter.default.post(name: .updateSourceLists, object: nil)
    }

    func clearSourceLists() {
        sourceLists = []
        sourceListURLs = []
        sourceListLanguages = []
        UserDefaults.standard.set([URL](), forKey: "Browse.sourceLists")
        NotificationCenter.default.post(name: .updateSourceLists, object: nil)
    }

    func loadSourceList(url: URL) async -> SourceList? {
        // set request timeout to 15s
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config)

        guard let (data, _) = try? await session.data(from: url) else { return nil }
        let sourceList = try? JSONDecoder().decode(CodableSourceList.self, from: data)

        if let sourceList {
            return sourceList.into(url: url)
        } else {
            // fall back to legacy source loading
            let externalSources: [ExternalSourceInfo]? = if !url.pathExtension.isEmpty {
                try? JSONDecoder().decode([ExternalSourceInfo].self, from: data)
            } else {
                if let sources = try? await session.object(
                    from: url.appendingPathComponent("index.min.json")
                ) as [ExternalSourceInfo] {
                    sources
                } else {
                    nil
                }
            }
            guard var externalSources else { return nil }
            for index in externalSources.indices {
                externalSources[index].sourceUrl = url
            }
            return SourceList(
                url: url,
                name: NSLocalizedString("LEGACY_SOURCE_LIST"),
                sources: externalSources,
                legacy: true
            )
        }
    }

    func loadSourceListLanguages() {
        var languages = Set<String>()
        for sourceList in self.sourceLists {
            for source in sourceList.sources {
                if let sourceLanguages = source.languages {
                    languages.formUnion(sourceLanguages)
                } else if let sourceLanguage = source.lang {
                    languages.insert(sourceLanguage)
                }
            }
        }
        sourceListLanguages = languages
    }
}
