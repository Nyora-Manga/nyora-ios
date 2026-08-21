#!/usr/bin/env bash
# Full iOS pipeline: build the bundled generic data-driven engines for iOS device (arm64) via Gluon
# Substrate and package it into NyoraEngine.xcframework.
#
# Device-only, deliberately. Substrate's IOS_SIM profile is hardcoded to x86_64 (Triplet maps it
# to x86_64-apple-ios, and Gluon publishes static JDKs only for ios-arm64 / ios-x86_64), while
# every current simulator runtime is arm64 — so an x86_64 slice cannot be loaded by the iOS 18+
# simulators anyway. Building it only doubled native-image time and bundle size. Simulator
# support needs a Substrate with an arm64-simulator target, not a flag here.
#
# Output goes to $OUT_DIR (default ./dist). This repo is standalone — nyora-ios consumes the
# xcframework as a released artifact — so pass OUT_DIR=/path/to/nyora-ios/vendor/nyora-engine
# when you want to drop a local build straight into a checkout of the app.
#
# Requires: Gluon GraalVM 22.1.0.1 (Java 17) — see NATIVE_IOS.md — and Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."

export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/Cellar/openjdk@17/17.0.19/libexec/openjdk.jdk/Contents/Home}"
GRAALVM_HOME="${GRAALVM_HOME:-$(ls -d "$HOME/.gluon/graalvm"/*22.1*/Contents/Home 2>/dev/null | head -1)}"
: "${GRAALVM_HOME:?Set GRAALVM_HOME to the Gluon GraalVM 22.1.0.1 (Java 17). See NATIVE_IOS.md}"
JAVA_VERSION="$("$JAVA_HOME/bin/java" -version 2>&1 | head -1)"
GRAAL_VERSION="$("$GRAALVM_HOME/bin/java" -version 2>&1 | head -1)"
[[ "$JAVA_VERSION" == *'17.'* ]] || {
  echo "JAVA_HOME must point to Java 17; found: $JAVA_VERSION" >&2
  exit 1
}
[[ "$GRAAL_VERSION" == *'17.'* && "$GRAALVM_HOME" == *'22.1'* ]] || {
  echo "GRAALVM_HOME must point to Gluon GraalVM 22.1.x on Java 17; found: $GRAAL_VERSION ($GRAALVM_HOME)" >&2
  exit 1
}
VDIR="${OUT_DIR:-$(pwd)/dist}"
mkdir -p "$VDIR"

echo "==> resolve Substrate + engine classpath"
./gradlew -q printSubstrateClasspath engineRuntimeClasspath
SUBCP="$(cat build/substrate-classpath.txt)"
ENGCP="$(cat build/engine-classpath.txt)"
"$JAVA_HOME/bin/javac" -cp "$SUBCP" -d build/iosbuild scripts/IosBuild.java

build_slice() { # $1=profile  $2=buildroot
  echo "==> Substrate build $1"
  "$JAVA_HOME/bin/java" -Dimagecp="$ENGCP" -Dgraalvm="$GRAALVM_HOME" \
    -Dbuildroot="$(pwd)/$2" -DtargetProfile="$1" \
    -cp "build/iosbuild:$SUBCP" IosBuild
}
build_slice IOS build/ios-substrate

DEV="$(find build/ios-substrate -name nyoraengine.dylib | head -1)"
: "${DEV:?Substrate produced no nyoraengine.dylib — check build/ios-substrate}"

echo "==> assemble xcframework"
mkdir -p "$VDIR/ios-arm64" "$VDIR/include"
rm -rf "$VDIR/ios-x86_64-sim"
cp "$DEV" "$VDIR/ios-arm64/nyoraengine.dylib"
cp ios/NyoraNativeBridge.h "$VDIR/include/NyoraNativeBridge.h"
cat > "$VDIR/include/module.modulemap" <<'MM'
module NyoraNativeBridge {
    header "NyoraNativeBridge.h"
    export *
}
MM
rm -rf "$VDIR/NyoraEngine.xcframework"
xcodebuild -create-xcframework \
  -library "$VDIR/ios-arm64/nyoraengine.dylib" -headers "$VDIR/include" \
  -output "$VDIR/NyoraEngine.xcframework"
echo "==> done: $VDIR/NyoraEngine.xcframework"
