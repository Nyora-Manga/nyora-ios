# Nyora iOS — on-device parser engine (GraalVM native-image)

Runs the **real** kotatsu-parsers JVM engine (~960 sources, OkHttp + Jsoup + coroutines)
**locally on iOS**, AOT-compiled to native ARM64 with **GraalVM Native Image + Gluon
Substrate**. No cloud helper (`api.nyora.xyz`), no JavaScript bundle, no JIT (App-Store
clean — nothing is downloaded or interpreted at runtime).

This module lives entirely inside `nyora-ios` and depends on the **published**
`kotatsu-parsers-redo` artifact. It does **not** depend on `nyora-mac` / `nyora-shared`
(those were used only as read-only reference).

---

## How it fits together

```
┌──────────────────────────── Nyora.xcodeproj (Swift) ────────────────────────────┐
│  NyoraSourceRunner ── NyoraHelper.get(path, items)                               │
│                          │                                                       │
│         isEnabled ? ─────┼─────────────────► cloud URLSession → api.nyora.xyz    │
│                          ▼ (local)                                               │
│               NyoraLocalEngine.request(path, items)                              │
│                          │  nyora_request(thread, path, paramsJson)              │
│                          ▼                                                        │
│  libnyoraengine.a  ◄── NyoraNativeBridge.h (C ABI)                               │
│      ▲  nyoraHttpTransport (URLSession)  ◄── engine's OkHttp worker threads       │
└──────┼──────────────────────────────────────────────────────────────────────────┘
       │ GraalVM native-image (Gluon Substrate)
┌──────┴──────────────────────── native-engine (Kotlin) ───────────────────────────┐
│  NyoraNativeEntry (@CEntryPoint)  →  ParserEngine.handle(path, params)           │
│  ParserEngine → KotatsuHost (MangaLoaderContext) → kotatsu-parsers-redo parser   │
│  KotatsuHost.httpClient → NativeTransportInterceptor → URLSession (via callback) │
│  → JSON identical to the cloud helper's REST shapes (EngineDto)                  │
└──────────────────────────────────────────────────────────────────────────────────┘
```

The engine speaks the **same JSON protocol** as the cloud helper, so the Swift decoders
and mappers in `NyoraSource.swift` are unchanged — only the transport swaps.

### Endpoints the engine answers (in-process)
| path | params | response |
|---|---|---|
| `sources/catalog` | — | `{entries:[{id,name,lang,isNsfw,contentType}]}` |
| `sources/popular` | `id`,`page` | `{entries:[Manga],hasNextPage}` |
| `sources/latest` | `id`,`page` | `{entries:[Manga],hasNextPage}` |
| `sources/search` | `id`,`q`,`page` | `{entries:[Manga],hasNextPage}` |
| `manga/details` | `id`,`url` | `{manga:Manga,chapters:[Chapter]}` |
| `manga/pages` | `id`,`url` | `{pages:[{url}]}` |
| `sources/install` | `id` | `{ok:true}` (no-op; parsers are resident) |

`manga_id` (`Manga.id`) uses the identical cross-platform hash as web/mac (seed
`1125899906842597`, rolling `31*h+charCode` over `sourceName+url`) so a user's library
still merges across platforms.

---

## Prerequisites

- **macOS host + Xcode** (device/simulator SDK + `clang`/`ld` for arm64).
- **Gluon's GraalVM** for JDK 21 — the *only* GraalVM distribution with the iOS/LLVM
  backend. (Community GraalVM cannot cross-compile to iOS.) Set `GRAALVM_HOME` to it.
- Gluon Substrate on the classpath/tooling (the `nativeImageIos.sh` script is where the
  exact invocation lives — reconcile with your installed Gluon version).

---

## Build

### 1. Compile + generate reachability config (any macOS, no iOS toolchain needed)
```bash
cd native-engine
./gradlew assemble                 # plain Kotlin/JVM compile — verifies the engine code
./scripts/traceConfig.sh           # runs real parsers under the tracing agent, writes
                                   # META-INF/native-image/**  (commit the diff)
```
`traceConfig.sh` runs on a normal JVM where the URLSession reroute is inactive, so OkHttp
hits the network directly and the agent records the **real** reflection/resource/JNI paths
the parsers use. This is the accurate way to feed native-image — don't hand-maintain the
JSON.

### 2. Cross-compile to a static library for iOS
```bash
export GRAALVM_HOME=/path/to/gluon-graalvm
./gradlew nativeImageIos           # → build/ios/libnyoraengine.a + libnyoraengine.h
```

### 3. Link into Nyora.xcodeproj
- Add `build/ios/libnyoraengine.a` to **Link Binary With Libraries**.
- Add `native-engine/ios/NyoraNativeBridge.h` (or the generated `libnyoraengine.h`) to the
  app's **Objective-C bridging header** (`#import "NyoraNativeBridge.h"`).
- Add `-DNYORA_LOCAL_ENGINE` (or a `NyoraNativeBridge` module map) so
  `NyoraLocalEngine.swift` and the `NyoraHelper` local branch compile in.
- iOS needs `libz`, `libc++`; GraalVM output may also need `-lstdc++`. Link as the linker asks.

### 4. Turn it on
```swift
NyoraLocalEngine.isEnabled = true   // persisted; expose as a Settings toggle
```
With it off (or the lib unlinked) the app runs exactly as today against the cloud helper.

---

## Verification status (read this)

Validated on macOS arm64 with the installed Gluon GraalVM (java23, `gluon-23+25.1-dev`).
**The native path is proven end-to-end on the host.** Reproduce with `scripts/nativeImageHost.sh`.

| Layer | Status |
|---|---|
| Kotlin engine + `@CEntryPoint` | ✅ **Compiles** against `kotatsu-parsers-redo@59c033ecfd` + OkHttp 5 + Jsoup + coroutines + graal-sdk. |
| Engine runtime (JVM, real network) | ✅ **Runs** — `MANGADEX` popular/details/pages + `catalog` return correct JSON (`TraceDriver`). nyoraId hash matches web/mac. |
| Reachability config | ✅ **Generated** by the tracing agent (238 reflect entries incl. the reflected parser + proxy/jni/serialization). |
| `native-image --shared` (host darwin-aarch64) | ✅ **Builds** `nyoraengine.dylib` with **all 1346 sources** (81 MB) + C header, exporting `nyora_create_isolate/register_http/request/free`. |
| Native library executes | ✅ A C harness calls `nyora_request("sources/catalog")` → **1346 sources** (incl. KOMIIC); `sources/popular` builds the real MangaDex API URL and **fires the C transport callback** (URLSession bridge + cross-thread Word reconstruction proven). |
| iOS cross-compile (device arm64) | ✅ **Built** via Gluon Substrate + GraalVM 22.1.0.1 (Java 17). `nyoraengine.dylib`, `platform IOS minos 12.0`, 66 MB, all `nyora_*`/`graal_*` symbols exported. |
| `.xcframework` + Xcode integration | ✅ `NyoraEngine.xcframework` (both slices, `module NyoraNativeBridge`) linked + embedded into `Nyora (iOS)`; `NyoraLocalEngine.swift` added to the target; local engine **on by default**. |
| App builds | ✅ `xcodebuild … -sdk iphonesimulator` → **BUILD SUCCEEDED**. App embeds `nyoraengine.dylib` and `Nyora.debug.dylib` has `LC_LOAD_DYLIB @rpath/nyoraengine.dylib`. |
| App runs | ✅ Verified on the simulator back when Substrate's x86_64 slice was still loadable under Rosetta — no dyld crash, engine dylib loaded at launch. That slice has since been dropped (arm64-only simulators), so verify on a real device. Live click-through parse not automated; engine parsing is proven identical on-host. |

### ⚠️ Toolchain note (important)
The build uses **Gluon GraalVM 22.1.0.1 (Java 17)** + **Substrate 0.0.69**, NOT the java23 GraalVM
(no iOS static SDK exists for java23). Substrate ships arm64 **device** + x86_64 **simulator**
(we build the device slice only — see "Building the iOS engine")
static SDKs only — there is **no arm64-iOS-simulator SDK**, so on Apple-Silicon Macs the
simulator runs the x86_64 slice under Rosetta. The device (arm64) slice is the real target.

### Fixes discovered while proving this (already applied)
1. **`@CEntryPoint` must be top-level Kotlin functions**, not an `object`+`@JvmStatic` — GraalVM
   "Word" types (CCharPointer/IsolateThread/CFunctionPointer) can't cross into Object slots.
2. **The registered callback is stored as a `Long` raw address** and reconstructed per call —
   Words can't be captured in lambdas or held in fields.
3. **`-Xno-param-assertions -Xno-call-assertions -Xno-receiver-assertions`** — Kotlin's
   `Intrinsics.checkNotNullParameter(Object, String)` passed Word params into an Object slot.
4. **Substitute the parser factory + drive parsers by a generated reflection registry.**
   `MangaParserFactoryKt.newParser` is one `when` that hard-references every parser, and the
   base classes (`AbstractMangaParser`/`FlexibleMangaParser` → `LinkResolver`) reach it — so
   including any one parser drags in all ~1346, and a single un-compilable one
   (`KomiicParser.getPages`, a GraalVM frame-state-merge bug) fails the whole image. Fix:
   `Target_MangaParserFactoryKt` (a GraalVM `@Substitute`) replaces the factory with a
   reflection lookup into `ParserRegistry` (all 1346 source→FQCN pairs, generated mechanically
   by `GeneratorMain`). That severs the hard reference, so native-image includes only the
   classes in the reflect-config — letting `scripts/buildAllParsers.sh` auto-exclude the few
   that don't compile. kotatsu's parser classes are Kotlin `internal` (public in bytecode), so
   reflection reaches them.
5. **Patch the one parser native-image can't compile.** `KomiicParser.getPages` crashes analysis
   ("mismatch in rethrowException flag") because of inline `runCatchingCancellable { … }` (inline
   try/catch) inside suspending loops. `svm/Target_KomiicParser.kt` (a GraalVM `@Substitute`)
   reimplements `getPages` with the essential GraphQL query + a plain retry loop (no inline catch),
   `@Alias`-ing only the parser's own private `apiCall`. **Result: all 1346 sources build.**
6. **Re-run `processResources` (recompile) after the tracing agent** updates the config, or the
   native-image build uses stale reflect-config and `Class.forName` fails at runtime.

### Building the iOS engine (done — reproducible)
`scripts/buildIosXcframework.sh` runs the whole pipeline: Substrate downloads the iOS static
JDK SDK + sysroot, native-image cross-compiles the engine for device (arm64), and it is
packaged into `$OUT_DIR/NyoraEngine.xcframework` (default `./dist`).

**Device-only, deliberately.** Substrate's `IOS_SIM` profile is hardcoded to x86_64 — `Triplet`
maps it to `x86_64-apple-ios`, and Gluon publishes static JDKs only for `ios-arm64` /
`ios-x86_64` — while every current simulator runtime is arm64. So the x86_64 slice could not be
loaded by an iOS 18+ simulator on Apple Silicon regardless; it only doubled native-image time
and bundle size (133 MB -> 66 MB once dropped). Restoring simulator support needs a Substrate
with an arm64-simulator target, not a change here. Build and run on a real device.
`scripts/integrate_xcode.rb` links + embeds it into `Nyora.xcodeproj`. Requires **Gluon
GraalVM 22.1.0.1 (Java 17)** at `GRAALVM_HOME`.

### PoC milestone (do this first)
Get **MangaDex** returning `sources/popular` → `manga/details` → `manga/pages` on a real
device. If that round-trips through `libnyoraengine.a` with networking on URLSession, the
architecture holds and the rest is reachability-config grind. If OkHttp-on-iOS or the
Substrate build fights you, you learn it on one source, not 960.

---

## Risk register / known limitations

1. **Gluon iOS toolchain** — the largest unknown. The exact `native-image --shared` + iOS
   target flags depend on your Gluon GraalVM version; `nativeImageIos.sh` is a starting
   point, not a proven recipe.
2. **OkHttp TLS is bypassed by design** — `NativeTransportInterceptor` short-circuits every
   call onto URLSession, so GraalVM never has to AOT OkHttp's socket/TLS layer (the usual
   iOS blocker). This is the key mitigation, already in code.
3. **Reachability metadata** — reflection/resources must be traced (step 1). Missing entries
   surface as runtime `ClassNotFoundException`/missing-resource on device; re-run the agent
   over the offending source and rebuild.
4. **Threading** — parsers do I/O via `Call.await()`, so requests run on OkHttp worker
   threads (Java threads inside the image → attached to the isolate), and each Swift request
   attaches its own isolate thread. Validate under concurrent load.
5. **Native memory** — strings cross the boundary malloc'd; Swift frees `nyora_request`
   output via `nyora_free`, Kotlin frees the callback output via `UnmanagedMemory.free`.
   Assumes native-image's UnmanagedMemory shares the system allocator with Swift `strdup`
   (true for the default). Confirm with a leak run.
6. **Cookies** — owned by URLSession's `HTTPCookieStorage`, not an OkHttp `CookieJar`.
   Session-cookie-dependent sources may behave differently than on the mac helper.
7. **Cloudflare** — the desktop WebView "Just a moment" solver is not wired on iOS; CF-gated
   sources won't load until that's added (these are largely in `NyoraBlockedSources` anyway).
8. **Image hotlink headers** — `getImageRequest` issues a plain `URLRequest` with no Referer,
   so some Madara/hotlink-protected covers/pages may 403. Add per-source image headers if needed.
9. **evaluateJs / bitmap descrambling unsupported** — same ~12 (obfuscated JS) + ~7
   (image-descramble) sources the mac helper also skips.
10. **Binary size + build time** — native-image of this surface is tens of MB and minutes to
    build. Consider stripping unused parsers if size matters.

---

## File map
```
native-engine/
  build.gradle.kts / settings.gradle.kts / gradle.properties
  excluded-parsers.txt            # committed seed: parser FQCNs that don't compile (KomiicParser)
  scripts/traceConfig.sh          # generate reachability config (JVM + agent)
  scripts/nativeImageHost.sh      # PROVEN host build + C smoke test (reproducible validation)
  scripts/buildAllParsers.sh      # build with ALL parsers, auto-exclude any that won't compile
  scripts/nativeImageIos.sh       # cross-compile to libnyoraengine.a (needs Substrate iOS libs)
  ios/NyoraNativeBridge.h         # C ABI header for the Xcode bridging header
  src/main/kotlin/com/nyora/ios/engine/
    NyoraNativeEntry.kt           # @CEntryPoint C ABI (request/register_http/free/isolate)
    NativeHttpTransport.kt        # OkHttp terminal interceptor → URLSession seam
    KotatsuHost.kt                # MangaLoaderContext host (URLSession transport, no-cookie)
    ParserEngine.kt               # path → parser → JSON (mirrors the REST endpoints)
    ParserRegistry.kt             # GENERATED: all 1346 source name → parser FQCN
    CuratedParsers.kt             # reflection instantiation from ParserRegistry (minus excluded)
    GeneratorMain.kt              # desktop: introspects the factory → ParserRegistry + reflect-config
    SourceCatalog.kt              # sources/catalog from the registry
    EngineDto.kt                  # @Serializable DTOs = the Swift decoders' shapes
    TraceDriver.kt                # desktop driver for the tracing agent
  src/main/java/com/nyora/ios/engine/svm/
    Target_MangaParserFactoryKt.java  # @Substitute: factory → reflection (severs all-parser ref)
  src/main/kotlin/com/nyora/ios/engine/svm/
    Target_KomiicParser.kt            # @Substitute: patch getPages so KomiicParser compiles
  src/main/resources/META-INF/native-image/
    com.nyora.ios/nyora-native-engine/…   # agent-generated runtime reflect/resource/proxy/jni
    com.nyora.ios/nyora-parsers/reflect-config.json  # GENERATED: all 1346 parser classes
../Shared/Sources/Nyora/
  NyoraLocalEngine.swift          # isolate mgmt + URLSession callback + request()
  NyoraSource.swift               # NyoraHelper.get/install now route to the engine when enabled
```
