#!/usr/bin/env bash
# PROVEN host smoke build + run. Compiles the engine to a native shared library for the
# host (macOS arm64) and calls it from C — the end-to-end validation that the GraalVM path
# works before tackling the iOS cross-link. Reproduces the result documented in NATIVE_IOS.md.
#
# Builds the same data-driven runtime for the host and calls the catalogue endpoint from C.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${GRAALVM_HOME:-}" ]; then
  GRAALVM_HOME="$(ls -d "$HOME/.gluon/graalvm"/*/Contents/Home 2>/dev/null | head -1)"
  export GRAALVM_HOME
fi
: "${GRAALVM_HOME:?Gluon GraalVM not found (see NATIVE_IOS.md).}"
NI="$GRAALVM_HOME/bin/native-image"
OUT="build/host"

echo "==> 1/3 compile"; ./gradlew --quiet engineRuntimeClasspath
CP="$(cat build/engine-classpath.txt)"

echo "==> 2/3 native-image --shared (host)"
mkdir -p "$OUT"
"$NI" -H:+UnlockExperimentalVMOptions --shared -H:Name=nyoraengine -H:Path="$(pwd)/$OUT" -cp "$CP"

echo "==> 3/3 call it from C"
cat > "$OUT/smoke.c" <<'C'
#include <stdio.h>
#include "nyoraengine.h"
int main(void){
  graal_isolatethread_t* t = nyora_create_isolate();
  char* r = nyora_request(t, "sources/catalog", "{}");
  printf("catalog -> %s\n", r);
  nyora_free(t, r);
  return 0;
}
C
( cd "$OUT" && clang smoke.c -I. ./nyoraengine.dylib -o smoke -Wl,-rpath,. && DYLD_LIBRARY_PATH=. ./smoke )
echo "==> host validation OK"
