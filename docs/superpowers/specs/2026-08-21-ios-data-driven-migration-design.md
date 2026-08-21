# Nyora iOS Data-Driven Source Migration

**Date:** 2026-08-21
**Repos:** `nyora-ios`, `nyora-ios-engine`, `nyora-data-driven` (pinned input)

## Goal

Replace iOS's compiled per-site Kotatsu parser catalogue with Nyora's data-driven source model:
each source is a runtime `{engine, domain, config}` definition, rendered by a fixed set of bundled
generic engines and identified everywhere as `data:<catalogue-id>`.

## Architecture

Keep the proven Swift ↔ C ↔ GraalVM boundary and its helper-shaped JSON protocol. Replace the
Kotlin implementation behind that boundary: `nyora-ios-engine` will compile the pinned
`nyora-data-driven` engine sources, bundle `catalogue.json`, parse supported definitions, and route
browse/details/pages calls through `EngineRegistry`. This isolates the risky native integration
from the app and lets Swift keep its existing `Runner` adapter.

The app owns catalogue lifecycle. It boots from the engine's bundled catalogue, optionally applies
the last accepted cached catalogue, and can download a replacement from a validated HTTPS URL.
Remote bytes are accepted by the native parser before either the cache or preference advances. A
failed download, invalid catalogue, or failed write leaves the last usable catalogue active.

## Source identity and compatibility

- New and migrated Nyora sources persist `data:<catalogue-id>` as their source identity.
- Existing `parser:*`, `DD_*`, `JS_data:*`, and `data:*` values resolve against the live catalogue
  through a single Swift identity codec. Known historical aliases (Asura, MangaNato family,
  MangaFire locale spellings, Webtoons, and renamed catalogue rows) retain their legacy parser name.
- Existing Aidoku source keys such as `nyora.mangadex` remain stable so Core Data relationships,
  downloads, bookmarks, and library rows do not move.
- Manga composite IDs retain their historical legacy parser-name prefix. Source references and
  `source_id` sync fields use canonical `data:*` values. Pull resolution accepts both forms.
- The Mihon bridge keeps its generated `parser:*` table and converts a canonical data identity to
  the corresponding historical parser identity at its boundary.
- Installed legacy WASM/custom sources remain readable. This migration changes the Nyora catalogue
  path; it does not delete user data or unrelated Local/Komga/Kavita compatibility paths.

## Components

### Native engine

- Pin `Nyora-Manga/nyora-data-driven` as the engine repository's `data` submodule.
- Compile its `engine/` and canonical model/runtime source roots directly and bundle
  `data/catalogue.json` as `nyora/catalogue.json`.
- Add a focused catalogue parser/state object that rejects malformed, broken, unsupported, empty,
  and duplicate definitions without changing the active epoch on failure.
- Route `sources/catalog`, `sources/catalogue`, `sources/popular`, `sources/latest`,
  `sources/search`, `sources/headers`, `manga/details`, and `manga/pages` through a cached
  `SourceEngine` bound to the current catalogue revision.
- Preserve the old response DTO shapes and stable legacy manga hash so Swift and cross-platform
  history continue to decode and deduplicate correctly.

### Swift app

- Introduce `NyoraSourceIdentity` as the only parser/data normalization boundary.
- Rename new code from `parserSource` to `sourceIdentity`; the serialized custom-source case keeps
  its existing ordinal/string layout for old backups and Core Data blobs.
- Migrate installed source configs and UserDefaults after catalogue bootstrap, before publishing the
  source list.
- Add a catalogue store/workflow and a Settings screen for the HTTPS catalogue URL, update state,
  and recoverable errors.
- Update onboarding, Add Source, favourites/favicon migration, sync, and Mihon backup mapping to use
  canonical identities.

## Error handling

- Only HTTPS catalogue URLs with a non-empty host are accepted.
- Redirects and non-2xx responses are rejected. Network cancellation propagates.
- Native catalogue replacement is transactional: validation completes before the active snapshot
  changes, and engine caches are revision-scoped.
- Swift persists bytes atomically only after native acceptance. Preference persistence occurs last.
- Empty or unavailable catalogues never replace installed sources or complete onboarding.

## Testing

- Kotlin unit tests cover bundled catalogue loading, canonical `data:*` IDs, broken/unsupported row
  filtering, transactional replacement, routing, cache invalidation, stable manga identity, and
  request headers.
- Swift unit tests cover all legacy identity shapes, alias resolution, source config compatibility,
  catalogue URL validation/workflow ordering, failed acceptance/persistence, and canonical sync/
  Mihon boundaries.
- Verification gates: engine `test` + `assemble`, new xcframework device build, Git LFS tracking,
  focused Swift tests, and the full unsigned generic-device Xcode build.

## Out of scope

- Rewriting the 40+ generic engines in Swift.
- Pulling SQLDelight, the desktop REST server, or desktop sync implementation into iOS.
- Deleting installed legacy Aidoku sources or unrelated Local/Komga/Kavita support.
- Publishing releases, pushing branches, or changing app version numbers.
