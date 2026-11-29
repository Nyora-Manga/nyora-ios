# nyora-ios-engine

Nyora's on-device, data-driven source engine for iOS. A fixed set of generic Kotlin engines reads
validated `{engine, domain, config}` definitions from `nyora-data-driven`; no source-specific
bytecode, downloaded executable extension, JavaScript, or Kotatsu parser library is used.

The JVM code is AOT-compiled for arm64 iOS with GraalVM Native Image and Gluon Substrate, then
packaged as `NyoraEngine.xcframework`. Its C bridge preserves the JSON protocol consumed by
`NyoraSourceRunner`.

## Build

Requirements: Xcode, OpenJDK 17, and Gluon GraalVM 22.1.0.1 (Java 17).

```sh
./gradlew test
GRAALVM_HOME=/path/to/graalvm-svm-java17-darwin-m1-gluon-22.1.0.1-Final/Contents/Home \
  OUT_DIR=../nyora-ios/vendor/nyora-engine \
  ./scripts/buildIosXcframework.sh
```

The generated framework is device-only (`ios-arm64`). See [NATIVE_IOS.md](NATIVE_IOS.md) for the
architecture, toolchain constraints, and verification commands.
