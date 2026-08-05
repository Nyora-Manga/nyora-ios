# nyora-ios-engine

The on-device manga parser engine for **[Nyora for iOS](https://github.com/Nyora-Manga/nyora-ios)** —
the real [kotatsu-parsers](https://github.com/KotatsuApp/kotatsu-parsers) JVM engine (~1346 sources,
OkHttp + Jsoup + coroutines) AOT-compiled to native ARM64 with **GraalVM Native Image + Gluon
Substrate**, packaged as `NyoraEngine.xcframework`.

It lives in its own repository because it is a **build-time artifact**: the app repo links the
published xcframework instead of carrying a binary and a slow native-image toolchain.

## Why this repo exists (the sync problem)

Android is data-driven — it fetches `catalogue.json` at runtime, so a source fix lands the moment
it is pushed. iOS compiles its sources into the binary, so the same fix only arrives when something
rebuilds the engine. This repo is that something:

```
nyora-data-driven/patches.json          (single source of truth for source fixes)
        │  repository_dispatch: sources-updated
        ▼
nyora-ios-engine                        regenerate SourcePatches.kt → rebuild xcframework
        │  release: engine-latest
        ▼
nyora-ios                               CI downloads the xcframework at build time
```

`SourcePatches.kt` is **generated**, never hand-edited — CI calls nyora-data-driven's own
generator (`generate-overlays.py --emit-kotlin com.nyora.ios.engine`), so the overlay format has
exactly one implementation across every client.

## Building locally

Requires **Gluon GraalVM 22.1.0.1 (Java 17)** at `GRAALVM_HOME` and Xcode — see
[`NATIVE_IOS.md`](NATIVE_IOS.md).

```sh
./gradlew compileKotlin            # fast check, no native image
./scripts/buildIosXcframework.sh   # device arm64 + simulator x86_64 → ./dist
```

Drop a local build straight into an app checkout:

```sh
OUT_DIR=../nyora-ios/vendor/nyora-engine ./scripts/buildIosXcframework.sh
```

## Custom sources

Most sources come from the kotatsu parser library unchanged. A few sites were rewritten and no
longer match their bundled parser; those are served by hand-written implementations in
`CustomExtensions.kt` (MangaFire, ToonDex, and the MangaNato / Mangakakalot / MangaNelo family),
mirroring the equivalents in `nyora-android` and `nyora-shared`.
