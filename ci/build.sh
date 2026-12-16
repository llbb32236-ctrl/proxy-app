#!/usr/bin/env bash
# All shell-side build logic for the GitHub Actions pipeline lives here.
#
# Why: the connector used to push this repo has no `workflows`
# permission, so .github/workflows/* cannot be updated programmatically.
# The workflow file is therefore a minimal, stable stub (ci/build.yml,
# copied once by hand to .github/workflows/build.yml) that only does
# what must be done by actions (checkout, setup-go/java/flutter, caches,
# upload-artifact, release) and delegates everything else to this
# script. Pipeline changes from now on edit this file (pushable via the
# connector) and never require re-syncing the stub.
#
# Usage:
#   bash ci/build.sh prepare   # clone concord at the pinned commit
#   bash ci/build.sh build     # core + APK + collect out/ (default)
#   bash ci/build.sh core      # core only, collect out/ (build-core.yml)
#
# The stub runs `prepare` before the cache/NDK actions (they need the
# concord-src tree), then `build` after the setup actions.
set -euo pipefail

# Pinned concord commit; bump deliberately and re-verify the C ABI /
# RPC surface in lib/core_bridge.dart + android JNI shim when doing so.
# CONCORD_REF (workflow_dispatch input) overrides it for one run.
CONCORD_SHA="${CONCORD_REF:-0b9ec3d6200428f03647bda4de7a534878021aa7}"
CONCORD_REPO="${CONCORD_REPO:-https://github.com/concord-net/concord.git}"

# Pinned CA bundle, mirroring concord .github/actions/ca-bundle.
CA_BUNDLE="cacert-2026-09-25.pem"
CA_BUNDLE_SHA256="a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505"

prepare() {
  if [ ! -d concord-src/.git ]; then
    git clone --filter=blob:none "$CONCORD_REPO" concord-src
  fi
  git -C concord-src fetch --depth 1 origin "$CONCORD_SHA" || true
  git -C concord-src checkout --detach "$CONCORD_SHA"
  git -C concord-src rev-parse HEAD | tee concord-commit.txt
}

build_core() {
  # Rust toolchain is pinned by concord's rust-toolchain.toml.
  (cd concord-src && rustup show && rustup target add aarch64-linux-android)

  # Install the pinned CA bundle (paths adjusted to concord-src).
  local bundle="${RUNNER_TEMP:-/tmp}/$CA_BUNDLE"
  curl -fsSL --retry 3 -o "$bundle" "https://curl.se/ca/$CA_BUNDLE"
  echo "$CA_BUNDLE_SHA256  $bundle" | sha256sum -c -
  cp "$bundle" concord-src/assets/ca-certificates.crt

  # concord's tsnet build script requires GOVERSION to equal the
  # toolchain line in crates/tsnet/go/go.mod exactly (go1.27.3 at the
  # pinned commit); CONCORD_TSNET_REQUIRED=1 makes a mismatch a hard
  # failure. The stub installs Go 1.27.3; print versions so a future
  # concord bump that changes the toolchain is obvious in the log.
  go version
  rustc --version
  (
    cd concord-src
    export CONCORD_TSNET_REQUIRED=1 GOTOOLCHAIN=local
    export CFLAGS=-DNDEBUG CXXFLAGS=-DNDEBUG
    set -o pipefail
    cargo build --release --locked --target aarch64-linux-android \
      -p concord-android 2>&1 | tee "${RUNNER_TEMP:-/tmp}/core-build.log"
  ) || {
    echo "::error::core build failed; last error lines:"
    grep -E "^(error|warning: .*not built|the Tailscale|.*panicked)" \
      "${RUNNER_TEMP:-/tmp}/core-build.log" | tail -20 |
      while IFS= read -r line; do echo "::error::$line"; done
    tail -30 "${RUNNER_TEMP:-/tmp}/core-build.log"
    exit 1
  }

  local so=concord-src/target/aarch64-linux-android/release/libconcord.so
  ls -lh "$so"
  file "$so"
  local sym
  for sym in concord_start concord_set_platform_host concord_adopt_fd \
             concord_init_dart_api concord_open concord_send concord_close; do
    nm -D --defined-only "$so" | grep -q " T $sym\$" ||
      { echo "missing symbol: $sym"; exit 1; }
  done
  mkdir -p android/app/src/main/jniLibs/arm64-v8a
  cp "$so" android/app/src/main/jniLibs/arm64-v8a/libconcord.so
}

bootstrap_binary_assets() {
  # The initial repository push went through a text-only snapshot, so
  # binary assets (gradle-wrapper.jar, launcher icons) are not in git.
  # Regenerate them from a throwaway Flutter template when missing;
  # once they are committed normally this becomes a no-op.
  chmod +x android/gradlew || true
  if [ ! -f android/gradle/wrapper/gradle-wrapper.jar ] ||
     [ ! -f android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png ]; then
    local tmp d
    tmp=$(mktemp -d)
    flutter create --platforms=android --project-name bootstrap_tmp \
      "$tmp/app" > /dev/null
    mkdir -p android/gradle/wrapper
    cp -n "$tmp/app/android/gradle/wrapper/gradle-wrapper.jar" \
          android/gradle/wrapper/gradle-wrapper.jar || true
    for d in mdpi hdpi xhdpi xxhdpi xxxhdpi; do
      mkdir -p "android/app/src/main/res/mipmap-$d"
      cp -n "$tmp/app/android/app/src/main/res/mipmap-$d/ic_launcher.png" \
            "android/app/src/main/res/mipmap-$d/ic_launcher.png" || true
    done
    rm -rf "$tmp"
  fi
  ls -lh android/gradle/wrapper/gradle-wrapper.jar \
         android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png
}

build_apk() {
  bootstrap_binary_assets
  flutter pub get
  flutter analyze --no-fatal-infos
  flutter test test/yaml_parse_test.dart
  flutter build apk --debug --target-platform android-arm64
}

collect_apk() {
  mkdir -p out
  local version
  version=$(grep '^version:' pubspec.yaml | awk '{print $2}' | cut -d+ -f1)
  cp build/app/outputs/flutter-apk/app-debug.apk \
     "out/proxy-app-${version}-arm64-debug.apk"
  cp concord-commit.txt out/
  cp LICENSE out/LICENSE-GPL-3.0.txt
  cp concord-src/LICENSE out/CONCORD-LICENSE-GPL-3.0.txt
  (cd out && sha256sum *.apk | tee SHA256SUMS)
  ls -lh out/
  # Fail loudly if the core or shim did not make it into the APK.
  unzip -l out/*.apk | grep -E "lib/arm64-v8a/lib(concord|concord_jni)\.so"
}

collect_core() {
  mkdir -p out
  cp concord-src/target/aarch64-linux-android/release/libconcord.so out/
  cp concord-src/LICENSE out/CONCORD-LICENSE-GPL-3.0.txt
  cp concord-commit.txt out/
  ls -lh out/
}

case "${1:-build}" in
  prepare) prepare ;;
  core)    prepare; build_core; collect_core ;;
  build)   prepare; build_core; build_apk; collect_apk ;;
  *) echo "usage: $0 [prepare|build|core]" >&2; exit 2 ;;
esac
