#!/usr/bin/env bash
# Build the arm64 debug APK with the workspace-local toolchain.
# On a normal developer machine with Flutter/Android SDK installed you can
# simply run: flutter build apk --debug --target-platform android-arm64
set -euo pipefail

TOOLS="${TOOLS:-$HOME/workspace/tools}"
export JAVA_HOME="$TOOLS/jdk"
export ANDROID_SDK_ROOT="$TOOLS/android-sdk"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export GRADLE_USER_HOME="$TOOLS/gradle-home"
export PATH="$TOOLS/flutter/bin:$ANDROID_SDK_ROOT/platform-tools:$PATH"
mkdir -p "$GRADLE_USER_HOME"

cd "$(dirname "$0")/.."

# Sandbox note: Java's default IPv6-mapped loopback connections are
# intercepted in this VM, which breaks Gradle daemon communication.
# Forcing the IPv4 stack fixes daemon/worker sockets.
export GRADLE_OPTS="${GRADLE_OPTS:-} -Xmx1536m -Djava.net.preferIPv4Stack=true"
export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:-} -Djava.net.preferIPv4Stack=true"

# Sandbox egress proxy terminates TLS with a local CA that curl trusts via
# the system store but the JDK does not. Build a truststore that includes it.
EGRESS_CA=/usr/local/share/ca-certificates/hatch-egress-ca.crt
TRUSTSTORE="$GRADLE_USER_HOME/cacerts-with-egress"
if [ -f "$EGRESS_CA" ]; then
  if [ ! -f "$TRUSTSTORE" ]; then
    cp "$JAVA_HOME/lib/security/cacerts" "$TRUSTSTORE"
    "$JAVA_HOME/bin/keytool" -importcert -noprompt -alias hatch-egress-ca \
      -file "$EGRESS_CA" -keystore "$TRUSTSTORE" -storepass changeit >/dev/null
  fi
  export JAVA_TOOL_OPTIONS="$JAVA_TOOL_OPTIONS -Djavax.net.ssl.trustStore=$TRUSTSTORE -Djavax.net.ssl.trustStorePassword=changeit"
fi

CLEANUP_FILES=()
cleanup() {
  for f in "${CLEANUP_FILES[@]:-}"; do
    [ -n "$f" ] && rm -f "$f"
  done
  if [ -f android/gradle/wrapper/gradle-wrapper.properties.bak ]; then
    mv android/gradle/wrapper/gradle-wrapper.properties.bak \
       android/gradle/wrapper/gradle-wrapper.properties
  fi
}
trap cleanup EXIT

# If an HTTP(S) proxy is required (CI sandbox), hand it to Gradle through a
# temporary gradle.properties in GRADLE_USER_HOME (outside the project),
# deleted on exit. Nothing secret is written into the repository.
if [ -n "${https_proxy:-}" ]; then
  python3 - "$GRADLE_USER_HOME/gradle.properties" <<'PY'
import os, sys, urllib.parse
u = urllib.parse.urlparse(os.environ["https_proxy"])
lines = ["kotlin.compiler.execution.strategy=in-process",
         "org.gradle.jvmargs=-Xmx1536m -Djava.net.preferIPv4Stack=true"]
truststore = os.path.join(os.environ["GRADLE_USER_HOME"], "cacerts-with-egress")
if os.path.exists(truststore):
    lines += [f"systemProp.javax.net.ssl.trustStore={truststore}",
              "systemProp.javax.net.ssl.trustStorePassword=changeit"]
for s in ("http", "https"):
    lines += [f"systemProp.{s}.proxyHost={u.hostname}",
              f"systemProp.{s}.proxyPort={u.port}",
              f"systemProp.{s}.nonProxyHosts=localhost|127.0.0.1"]
    if u.username:
        lines += [f"systemProp.{s}.proxyUser={u.username}",
                  f"systemProp.{s}.proxyPassword={u.password}"]
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PY
  CLEANUP_FILES+=("$GRADLE_USER_HOME/gradle.properties")
fi

# Use a pre-downloaded Gradle distribution when present (avoids the wrapper
# having to download it through a proxy); restored on exit.
WRAPPER_PROPS=android/gradle/wrapper/gradle-wrapper.properties
GRADLE_ZIP="$TOOLS/dl/gradle-9.5.0-all.zip"
if [ -f "$GRADLE_ZIP" ]; then
  cp "$WRAPPER_PROPS" "$WRAPPER_PROPS.bak"
  sed -i "s|^distributionUrl=.*|distributionUrl=file\\://$GRADLE_ZIP|" "$WRAPPER_PROPS"
fi

flutter config --android-sdk "$ANDROID_SDK_ROOT" >/dev/null
flutter pub get
flutter build apk --debug --target-platform android-arm64
ls -lh build/app/outputs/flutter-apk/app-debug.apk
