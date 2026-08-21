# Nyora iOS Data-Driven Source Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make Nyora iOS source discovery and parsing run on the canonical `data:<catalogue-id>` model while preserving existing libraries, manga IDs, backups, and sync data.

**Architecture:** Retain the Swift/C native bridge and helper-shaped JSON DTOs. Replace the iOS engine's parser-enum backend with the pinned `nyora-data-driven` catalogue and `EngineRegistry`, then migrate Swift persistence/sync boundaries to canonical identities and vendor the rebuilt xcframework.

**Tech Stack:** Swift 5/UIKit/SwiftUI/AidokuRunner, Kotlin/JVM 17, kotlinx.coroutines, OkHttp/Jsoup, GraalVM Native Image + Gluon Substrate, Xcode, Git LFS.

## Global Constraints

- Preserve existing Aidoku source keys and historical manga composite IDs.
- New source references and sync `source_id` values use `data:<catalogue-id>`.
- Never hand-edit generated `nyora-data-driven` catalogue or engine files.
- The native catalogue replacement is transactional and accepts supported non-broken rows only.
- Remote catalogue URLs must be HTTPS, reject redirects/non-2xx responses, and persist only after native acceptance.
- Do not modify the dirty sibling `nyora-shared-datadriven` worktree.
- Do not push, tag, publish a release, or change app versions.

---

### Task 1: Data-driven native engine runtime

**Files:**
- Modify: `../nyora-ios-engine/.gitmodules`
- Modify: `../nyora-ios-engine/build.gradle.kts`
- Create: `../nyora-ios-engine/src/main/kotlin/com/nyora/ios/engine/DataDrivenCatalog.kt`
- Create: `../nyora-ios-engine/src/main/kotlin/com/nyora/ios/engine/DataDrivenEngine.kt`
- Modify: `../nyora-ios-engine/src/main/kotlin/com/nyora/ios/engine/EngineDto.kt`
- Delete: parser-registry/runtime files made obsolete by `EngineRegistry`
- Test: `../nyora-ios-engine/src/test/kotlin/com/nyora/ios/engine/DataDrivenCatalogTest.kt`
- Test: `../nyora-ios-engine/src/test/kotlin/com/nyora/ios/engine/DataDrivenEngineTest.kt`

**Interfaces:**
- Consumes: `EngineRegistry.create(engineKey, definition, context)` and bundled `nyora/catalogue.json`.
- Produces: `DataDrivenEngine.handle(path: String, params: Map<String, String>): String` with the existing helper JSON shapes.

- [ ] **Step 1: Add failing catalogue tests** proving the bundled catalogue exposes only supported, non-broken `data:*` entries and an invalid/empty replacement leaves the previous snapshot unchanged.
- [ ] **Step 2: Run `./gradlew test --tests '*DataDrivenCatalogTest' --console=plain`** and verify failure because `DataDrivenCatalog` does not exist.
- [ ] **Step 3: Pin `nyora-data-driven` and wire its engine/model source roots and catalogue resource**; implement strict row parsing into `SourceDef` plus revisioned atomic replacement.
- [ ] **Step 4: Re-run the focused catalogue tests** and require all cases to pass.
- [ ] **Step 5: Add failing routing tests** using a deterministic fake `EngineContext`; assert canonical IDs, 1-based API to 0-based engine pages, stable legacy manga IDs, details/pages mapping, headers, and cache invalidation after catalogue replacement.
- [ ] **Step 6: Run `./gradlew test --tests '*DataDrivenEngineTest' --console=plain`** and verify the new routes fail before implementation.
- [ ] **Step 7: Implement the minimal data-driven router** and switch `NyoraNativeEntry`/trace drivers from `ParserEngine` to `DataDrivenEngine`.
- [ ] **Step 8: Run `./gradlew test assemble --console=plain`** and require a clean build.
- [ ] **Step 9: Commit the engine runtime** as `feat: migrate iOS engine to data-driven sources`.

### Task 2: Canonical Swift source identity and persistence migration

**Files:**
- Create: `Shared/Sources/Nyora/NyoraSourceIdentity.swift`
- Modify: `Shared/Models/CustomSourceConfig.swift`
- Modify: `Shared/Data/Database/Objects/SourceObject.swift`
- Modify: `Shared/Sources/SourceManager.swift`
- Modify: `Shared/Sources/Nyora/NyoraSource.swift`
- Modify: `iOS/New/Views/Browse/AddSourceView.swift`
- Modify: `iOS/Sync/NyoraStartView.swift`
- Test: `AidokuTests/NyoraSourceIdentityTests.swift`

**Interfaces:**
- Produces: `NyoraSourceIdentity.canonical(_:catalogue:)`, `legacyParserName(_:)`, and UserDefaults accessors for a local source key.
- Consumes: `[NyoraCatalogEntry]` whose IDs are canonical `data:*` values.

- [ ] **Step 1: Add failing table-driven identity tests** for `parser:*`, `DD_*`, `JS_data:*`, canonical values, known aliases, unknown IDs, and legacy-name preservation.
- [ ] **Step 2: Run the focused Swift test target** and verify failure because the codec is absent.
- [ ] **Step 3: Implement `NyoraSourceIdentity`** with literal alias rules and catalogue-based resolution; keep expected values hand-derived.
- [ ] **Step 4: Re-run focused tests** and require pass.
- [ ] **Step 5: Add failing compatibility tests** that decode the old `.nyora` custom config layout and re-encode a canonical identity without changing the case ordinal/string order.
- [ ] **Step 6: Rename app-facing `parserSource` parameters/state to `sourceIdentity`**, add UserDefaults fallback from `.sourceIdentity` to `.parserSource`, and migrate Core Data custom configs before source publication.
- [ ] **Step 7: Update Add Source/onboarding/defaults/favicon flows** to install and compare canonical identities; no unavailable/empty catalogue may replace sources.
- [ ] **Step 8: Run focused tests plus `swiftc -parse` on modified Swift files** and require pass.
- [ ] **Step 9: Commit** as `feat(ios): migrate persisted sources to data identities`.

### Task 3: Checked catalogue lifecycle and Settings UI

**Files:**
- Create: `Shared/Sources/Nyora/DataDrivenCatalogue.swift`
- Create: `iOS/New/Views/Settings/DataDrivenCatalogueView.swift`
- Modify: `Shared/Sources/Nyora/NyoraLocalEngine.swift`
- Modify: `Shared/Sources/Nyora/NyoraSource.swift`
- Modify: `Shared/Sources/SourceManager.swift`
- Modify: `iOS/New/Views/Settings/SettingsView.swift`
- Modify: `Nyora.xcodeproj/project.pbxproj`
- Test: `AidokuTests/DataDrivenCatalogueTests.swift`

**Interfaces:**
- Produces: `DataDrivenCatalogue.DEFAULT_URL`, URL validation, bootstrap, and apply workflow.
- Consumes: native `sources/catalogue` acceptance and `sources/catalog` refresh.

- [ ] **Step 1: Add failing URL/workflow tests** for HTTPS validation, redirect/non-2xx rejection, helper-before-cache-before-preference ordering, cancellation, and partial persistence failures.
- [ ] **Step 2: Run the focused tests** and verify the missing workflow failure.
- [ ] **Step 3: Implement the catalogue actor/workflow** with injected fetch/apply/cache/persist seams and atomic cache writes.
- [ ] **Step 4: Re-run focused tests** and require pass.
- [ ] **Step 5: Wire native catalogue acceptance, startup bootstrap, reload, and Settings UI** with editable URL, updating state, retry, and honest errors.
- [ ] **Step 6: Run focused tests and unsigned Xcode build** and require pass.
- [ ] **Step 7: Commit** as `feat(ios): add checked data-driven catalogue updates`.

### Task 4: Sync and backup canonicalization

**Files:**
- Modify: `iOS/Sync/NyoraSyncClient.swift`
- Modify: `Shared/Data/Backup/Mihon/MihonSourceBridge.swift`
- Test: `AidokuTests/NyoraSyncIdentityTests.swift`
- Test: `AidokuTests/MihonBackupTests.swift`

**Interfaces:**
- Consumes: `NyoraSourceIdentity` from Task 2.
- Produces: historical manga IDs plus canonical `data:*` source refs/IDs, with pull aliases for both forms.

- [ ] **Step 1: Add failing sync tests** proving manga IDs keep legacy prefixes while metadata/history/bookmark source refs use canonical data IDs and installed-source lookup accepts both.
- [ ] **Step 2: Run focused tests** and verify current parser-only behavior fails.
- [ ] **Step 3: Split legacy manga identity from wire source identity** and apply the canonical identity to every sync source boundary.
- [ ] **Step 4: Update Mihon bridge lookup** so data identities resolve through their legacy parser names without changing generated bridge JSON.
- [ ] **Step 5: Run sync + Mihon focused tests** and require pass.
- [ ] **Step 6: Commit** as `fix(ios): canonicalize data-driven sync identities`.

### Task 5: Native artifact and end-to-end verification

**Files:**
- Modify: `vendor/nyora-engine/NyoraEngine.xcframework/**`
- Modify: `README.md`
- Modify: `../nyora-ios-engine/README.md`
- Modify: `../nyora-ios-engine/NATIVE_IOS.md`

**Interfaces:**
- Consumes: tested native runtime and Swift integration.
- Produces: the LFS-tracked iOS arm64 data-driven engine shipped by the app.

- [ ] **Step 1: Build the xcframework** with `OUT_DIR=../nyora-ios/vendor/nyora-engine ./scripts/buildIosXcframework.sh` under Gluon 22.1.0.1.
- [ ] **Step 2: Verify artifact metadata and symbols** with `plutil -lint`, `file`, and `nm`; ensure every dylib is LFS-tracked.
- [ ] **Step 3: Run native smoke calls** for catalogue, MangaDex browse, details, and pages where network permits; verify the catalogue returns `data:*` and no `parser:*` IDs.
- [ ] **Step 4: Run `xcodebuild test` for the focused identity/catalogue suites** on an available simulator; if the device-only xcframework prevents simulator linking, run the same suites against the app's testable pure Swift seams and record the limitation.
- [ ] **Step 5: Run the full unsigned device build** and require `** BUILD SUCCEEDED **`.
- [ ] **Step 6: Run audits** for obsolete parser-only naming in the Nyora path, `git diff --check`, submodule/LFS state, and unrelated worktree changes.
- [ ] **Step 7: Update docs** to describe the data-driven runtime and compatibility model.
- [ ] **Step 8: Commit the vendored artifact/docs** as `chore(ios): vendor data-driven native engine`.

## Self-review

- Spec coverage: native runtime (Task 1), app identity/persistence (Task 2), catalogue lifecycle/UI (Task 3), sync/backup (Task 4), artifact and full verification (Task 5).
- No placeholders: every task has explicit files, interfaces, red/green commands, and completion gates.
- Type consistency: Tasks 2–4 share `NyoraSourceIdentity`; Task 3 alone owns catalogue lifecycle; Task 1 alone owns native catalogue parsing/routing.
- Scope remains one vertical subsystem: source catalogue identity and execution. Existing Local/Komga/Kavita/legacy-reader compatibility is preserved but not expanded.
