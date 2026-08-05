#!/usr/bin/env bash
# Generate/refresh GraalVM reachability config by running real parsers on the desktop
# JVM under the native-image tracing agent. Merges into the module's
# META-INF/native-image config so the iOS native-image build has accurate reflection/
# resource/JNI metadata.
#
# Requirements: a GraalVM JDK on PATH (java -version mentions "GraalVM"), internet
# (it hits real sources). Run from the native-engine module dir.
set -euo pipefail
cd "$(dirname "$0")/.."

# Auto-detect the Gluon GraalVM installed under ~/.gluon/graalvm if GRAALVM_HOME is unset.
if [ -z "${GRAALVM_HOME:-}" ]; then
  GRAALVM_HOME="$(ls -d "$HOME/.gluon/graalvm"/*/Contents/Home 2>/dev/null | head -1)"
  export GRAALVM_HOME
fi
: "${GRAALVM_HOME:?Gluon GraalVM not found. Install it or set GRAALVM_HOME (see NATIVE_IOS.md).}"
JAVA="$GRAALVM_HOME/bin/java"   # GraalVM java carries the native-image tracing agent

CONFIG_DIR="src/main/resources/META-INF/native-image/com.nyora.ios/nyora-native-engine"
mkdir -p "$CONFIG_DIR"

echo "==> Building runtime classpath"
./gradlew --quiet engineRuntimeClasspath
CP="$(cat build/engine-classpath.txt)"

echo "==> Running TraceDriver under native-image-agent (merging into $CONFIG_DIR)"
"$JAVA" \
  -agentlib:native-image-agent=config-merge-dir="$CONFIG_DIR" \
  -cp "$CP" \
  com.nyora.ios.engine.TraceDriver "${1:-}"

echo "==> Done. Review the diff in $CONFIG_DIR before committing."
