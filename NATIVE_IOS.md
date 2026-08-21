# Nyora iOS data-driven engine

## Runtime path

```text
NyoraSourceRunner (data:<catalogue-id>)
  -> NyoraLocalEngine / nyora_request
  -> DataDrivenEngine
  -> DataDrivenCatalog + EngineRegistry
  -> bundled generic SourceEngine
  -> IosEngineContext / NativeTransportInterceptor
  -> URLSession callback in Swift
```

`sources/catalogue` validates and atomically swaps a catalogue snapshot. Existing bound engines are
discarded only after a valid replacement. `sources/catalog`, browse, search, details, pages, headers,
and the no-op install route retain the existing JSON wire shapes.

Current source references are `data:<catalogue-id>`. The old parser name is retained solely for the
stable manga hash and Mihon/sync compatibility boundary.

## Toolchain

- OpenJDK 17 for Gradle and the Substrate driver.
- Gluon GraalVM 22.1.0.1 / Java 17 for iOS native-image.
- Substrate 0.0.69 and Xcode's iPhoneOS SDK.

Do not use the Java 23 Gluon image: its CAP cache format is incompatible with the Java 17 iOS static
SDK used by Substrate 0.0.69.

## Commands

```sh
./gradlew clean test -Pkotlin.compiler.execution.strategy=in-process -Pkotlin.incremental=false

GRAALVM_HOME="$HOME/.gluon/graalvm/graalvm-svm-java17-darwin-m1-gluon-22.1.0.1-Final/Contents/Home" \
JAVA_HOME=/path/to/openjdk-17/Contents/Home \
OUT_DIR=../nyora-ios/vendor/nyora-engine \
./scripts/buildIosXcframework.sh

xcodebuild build-for-testing -project ../nyora-ios/Nyora.xcodeproj \
  -scheme 'Nyora (iOS)' -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

The framework has an arm64 device slice only because this Substrate release has no arm64 simulator
target. Runtime smoke testing therefore requires a signed physical-device build.
