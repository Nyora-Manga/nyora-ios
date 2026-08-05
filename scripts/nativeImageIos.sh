#!/usr/bin/env bash
# Cross-compile the engine to a static library for iOS arm64.
#
# STATE (validated 2026 on Gluon GraalVM java23 gluon-23+25.1-dev, see NATIVE_IOS.md):
#   • The host build is PROVEN — scripts/nativeImageHost.sh produces a working dylib.
#   • `-H:TargetPlatform=ios-aarch64` IS accepted by this GraalVM's DEFAULT backend
#     (do NOT pass -H:CompilerBackend=llvm — the LLVM backend is not built into this distro).
#   • The one missing piece: native-image aborts with
#       "Building images for Platform$IOS_AARCH64 requires static JDK libraries."
#     Those iOS static JDK libs (libc/zlib/svm for ios-aarch64) are supplied by GLUON SUBSTRATE.
#
# So the iOS build = the proven host recipe + iOS target + Substrate-provided static libs +
# an iOS-SDK link. Two ways to get the static libs and do the link:
#
#   A) Let Gluon Substrate/gluonfx manage it (recommended). Add the gluonfx tooling, which
#      downloads the ios-aarch64 static JDK libs for this GraalVM and runs the iOS link.
#   B) Point native-image at the libs yourself once you have them:
#         -H:TargetPlatform=ios-aarch64 -H:CLibraryPath=<dir-with-ios-static-libs>
#      then finish the link with:  xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=13.0 …
#
# This script encodes route (B) as a template; fill in IOS_CLIB_PATH once Substrate has
# fetched the libs (typically under ~/.gluon/substrate/…).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${GRAALVM_HOME:-}" ]; then
  GRAALVM_HOME="$(ls -d "$HOME/.gluon/graalvm"/*/Contents/Home 2>/dev/null | head -1)"
  export GRAALVM_HOME
fi
: "${GRAALVM_HOME:?Set GRAALVM_HOME to the Gluon GraalVM. See NATIVE_IOS.md}"
NI="$GRAALVM_HOME/bin/native-image"
OUT="build/ios"

: "${IOS_CLIB_PATH:?Set IOS_CLIB_PATH to the dir of ios-aarch64 static JDK libs (from Gluon Substrate). See NATIVE_IOS.md route A/B.}"

echo "==> compile + fresh reachability config"
./gradlew --quiet engineRuntimeClasspath
bash scripts/traceConfig.sh "MANGADEX" >/dev/null
./gradlew --quiet engineRuntimeClasspath
CP="$(cat build/engine-classpath.txt)"
mkdir -p "$OUT"

echo "==> native-image --shared (ios-aarch64, default backend)"
"$NI" -H:+UnlockExperimentalVMOptions --shared \
  -H:Name=nyoraengine -H:Path="$(pwd)/$OUT" \
  -H:TargetPlatform=ios-aarch64 \
  -H:CLibraryPath="$IOS_CLIB_PATH" \
  -cp "$CP"

echo "==> Built (or object emitted) in $OUT. If native-image stopped before linking, finish with"
echo "    xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=13.0 -shared … "
echo "    then link libnyoraengine into Nyora.xcodeproj (see NATIVE_IOS.md)."
ls -la "$OUT" || true
