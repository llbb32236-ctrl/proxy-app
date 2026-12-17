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
#
# Diagnostics: on GitHub Actions the script re-executes itself through
# tee and, on any failure, emits ONE ::error:: annotation containing
# the failing stage plus the last 30 log lines (annotations are
# readable via the public API even when job logs are not). Stage
# boundaries are ::notice:: annotations for the same reason.
set -euo pipefail

CI_LOG="${RUNNER_TEMP:-/tmp}/ci-build.log"
CI_STAGE_FILE="${RUNNER_TEMP:-/tmp}/ci-build.stage"

if [ -n "${GITHUB_ACTIONS:-}" ] && [ -z "${CI_BUILD_TEE:-}" ]; then
  export CI_BUILD_TEE=1
  : > "$CI_LOG"
  echo "startup" > "$CI_STAGE_FILE"
  set +e
  bash "$0" "$@" 2>&1 | tee -a "$CI_LOG"
  rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -ne 0 ]; then
    stage=$(cat "$CI_STAGE_FILE" 2>/dev/null || echo unknown)
    # Single multiline annotation (GitHub caps annotation count per
    # step, so 30 separate ::error:: lines could be truncated).
    # Escape %, CR, LF for the workflow-command format.
    tail -30 "$CI_LOG" | sed -e 's/%/%25/g' -e 's/\r/%0D/g' > "$CI_LOG.tail"
    body=$(awk 'BEGIN{ORS=""} {if(NR>1)printf "%%0A"; printf "%s",$0}' "$CI_LOG.tail")
    echo "::error::ci/build.sh failed rc=$rc stage=$stage%0A--- last 30 log lines ---%0A$body"
  fi
  exit "$rc"
fi

stage() {
  echo "$1" > "$CI_STAGE_FILE" 2>/dev/null || true
  echo "::notice::stage: $1"
  echo "=== stage: $1 ==="
}

# Pinned concord commit; bump deliberately and re-verify the C ABI /
# RPC surface in lib/core_bridge.dart + android JNI shim when doing so.
# CONCORD_REF (workflow_dispatch input) overrides it for one run.
CONCORD_SHA="${CONCORD_REF:-0b9ec3d6200428f03647bda4de7a534878021aa7}"
CONCORD_REPO="${CONCORD_REPO:-https://github.com/concord-net/concord.git}"

# Pinned CA bundle, mirroring concord .github/actions/ca-bundle.
CA_BUNDLE="cacert-2026-09-25.pem"
CA_BUNDLE_SHA256="a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505"

prepare() {
  stage prepare
  if [ ! -d concord-src/.git ]; then
    git clone --filter=blob:none "$CONCORD_REPO" concord-src
  fi
  git -C concord-src fetch --depth 1 origin "$CONCORD_SHA" || true
  git -C concord-src checkout --detach "$CONCORD_SHA"
  git -C concord-src rev-parse HEAD | tee concord-commit.txt
}

build_core() {
  stage core-toolchain
  # Rust toolchain is pinned by concord's rust-toolchain.toml.
  (cd concord-src && rustup show && rustup target add aarch64-linux-android)

  stage core-ca-bundle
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
  stage core-cargo-build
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
      while IFS= read -r line; do echo "::error::$line"; done || true
    tail -30 "${RUNNER_TEMP:-/tmp}/core-build.log"
    exit 1
  }

  stage core-symbol-check
  local so=concord-src/target/aarch64-linux-android/release/libconcord.so
  ls -lh "$so"
  file "$so"
  # Accept T or W symbols and an optional @@version suffix; the old
  # exact " T sym$" match could false-fail on either variation.
  local syms_file="${RUNNER_TEMP:-/tmp}/libconcord-symbols.txt"
  nm -D --defined-only "$so" > "$syms_file" || true
  echo "exported concord_* symbols:"
  grep -E " concord_[a-z_]+(@@.*)?$" "$syms_file" || echo "(none found by nm)"
  local sym missing=0
  for sym in concord_start concord_set_platform_host concord_adopt_fd \
             concord_init_dart_api concord_open concord_send concord_close; do
    if ! grep -qE " [TW] ${sym}(@@[^ ]*)?$" "$syms_file"; then
      echo "::error::missing symbol in libconcord.so: $sym"
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    echo "all defined dynamic symbols matching concord (for diagnosis):"
    grep -i concord "$syms_file" || true
    exit 1
  fi
  mkdir -p android/app/src/main/jniLibs/arm64-v8a
  cp "$so" android/app/src/main/jniLibs/arm64-v8a/libconcord.so
}

bootstrap_binary_assets() {
  stage bootstrap-binary-assets
  # The initial repository push went through a text-only snapshot, so
  # binary assets (gradle-wrapper.jar, launcher icons) are not in git.
  # Regenerate them from a throwaway Flutter template when missing;
  # once they are committed normally this becomes a no-op.
  chmod +x android/gradlew || true
  if [ ! -f android/gradle/wrapper/gradle-wrapper.jar ] ||
     [ ! -f android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png ]; then
    local tmp d src
    tmp=$(mktemp -d)
    flutter create --platforms=android --project-name bootstrap_tmp \
      "$tmp/app"
    mkdir -p android/gradle/wrapper
    # Prefer the canonical template paths; fall back to a search in
    # case a future Flutter template moves them.
    src="$tmp/app/android/gradle/wrapper/gradle-wrapper.jar"
    [ -f "$src" ] || src=$(find "$tmp/app" -name gradle-wrapper.jar | head -1)
    if [ -n "${src:-}" ] && [ -f "$src" ]; then
      cp -n "$src" android/gradle/wrapper/gradle-wrapper.jar || true
    fi
    for d in mdpi hdpi xhdpi xxhdpi xxxhdpi; do
      mkdir -p "android/app/src/main/res/mipmap-$d"
      src="$tmp/app/android/app/src/main/res/mipmap-$d/ic_launcher.png"
      [ -f "$src" ] || src=$(find "$tmp/app" -path "*mipmap-$d/ic_launcher.png" | head -1)
      if [ -n "${src:-}" ] && [ -f "$src" ]; then
        cp -n "$src" "android/app/src/main/res/mipmap-$d/ic_launcher.png" || true
      fi
    done
    if [ ! -f android/gradle/wrapper/gradle-wrapper.jar ] ||
       [ ! -f android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png ]; then
      echo "::error::bootstrap template missing expected assets; template tree:"
      find "$tmp/app/android" -maxdepth 6 | head -50
    fi
    rm -rf "$tmp"
  fi
  ls -lh android/gradle/wrapper/gradle-wrapper.jar \
         android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png
}

ensure_android_sdk_bits() {
  stage android-sdk-preflight
  # build.gradle.kts pins cmake 3.22.1 + NDK 28.2.13676358 when the
  # core is present. The NDK action installs the NDK, but the pinned
  # CMake may be absent from the runner image and AGP's auto-download
  # can fail on unaccepted licenses; install explicitly instead.
  local sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
  echo "ANDROID_SDK_ROOT=${ANDROID_SDK_ROOT:-} ANDROID_HOME=${ANDROID_HOME:-} ANDROID_NDK_ROOT=${ANDROID_NDK_ROOT:-}"
  if [ -n "$sdk" ]; then
    ls "$sdk/cmake" 2>/dev/null || echo "no cmake dir under SDK"
    ls "$sdk/ndk" 2>/dev/null || echo "no ndk dir under SDK"
    local mgr="$sdk/cmdline-tools/latest/bin/sdkmanager"
    if [ -x "$mgr" ]; then
      yes 2>/dev/null | "$mgr" --licenses > /dev/null 2>&1 || true
      if [ ! -d "$sdk/cmake/3.22.1" ]; then
        echo "installing cmake;3.22.1"
        "$mgr" --install "cmake;3.22.1"
      fi
      if [ ! -d "$sdk/ndk/28.2.13676358" ]; then
        echo "installing ndk;28.2.13676358"
        "$mgr" --install "ndk;28.2.13676358"
      fi
    fi
  fi
  flutter --version
  java -version 2>&1 || true
}

build_apk() {
  bootstrap_binary_assets
  ensure_android_sdk_bits
  stage flutter-pub-get
  flutter pub get
  stage flutter-analyze
  # Warnings/infos must not block shipping an APK; real errors still fail.
  flutter analyze --no-fatal-infos --no-fatal-warnings
  stage flutter-test
  flutter test test/yaml_parse_test.dart test/subscription_test.dart test/core_bridge_test.dart
  stage flutter-build-apk
  flutter build apk --debug --target-platform android-arm64
}

# Hard native-lib assertions on the collected APK. v0.1.1 shipped a shim
# whose DT_NEEDED was the CI runner's absolute path to libconcord.so
# (no SONAME + CMake IMPORTED full-path link), so dlopen failed on every
# device while CI stayed green -- the old collect only checked the .so
# files were present. These checks fail the build instead:
#   * no DT_NEEDED entry in either arm64 .so contains '/' (bare names)
#   * shim DT_NEEDED includes bare libconcord.so
#   * shim exports the 3 Java_* JNI symbols, core the 7 concord_* symbols
#   * every LOAD segment align >= 0x4000 (16 KB page devices)
#   * no non-arm64 lib/ entries (armeabi-v7a/x86/x86_64 stub dirs)
verify_apk_native() {
  stage collect-native-verify
  local apk="$1" listing="$2"
  local fail=0
  if grep -qE "lib/(armeabi-v7a|x86|x86_64)/" "$listing"; then
    echo "::error::APK contains non-arm64 native libs (stub ABIs must be excluded by packaging jniLibs excludes):"
    grep -E "lib/(armeabi-v7a|x86|x86_64)/" "$listing" || true
    fail=1
  fi
  local dir
  dir=$(mktemp -d)
  unzip -o -q "$apk" "lib/arm64-v8a/libconcord.so" \
    "lib/arm64-v8a/libconcord_jni.so" -d "$dir"
  local shim="$dir/lib/arm64-v8a/libconcord_jni.so"
  local core="$dir/lib/arm64-v8a/libconcord.so"
  # readelf/nm: system binutils on the runner, else the NDK's llvm tools.
  local readelf_bin="" nm_bin="" root
  if command -v readelf > /dev/null 2>&1; then readelf_bin=readelf; fi
  if command -v nm > /dev/null 2>&1; then nm_bin=nm; fi
  for root in "${ANDROID_NDK_ROOT:-}" "${ANDROID_SDK_ROOT:-}/ndk" \
              "${ANDROID_HOME:-}/ndk"; do
    [ -n "$root" ] && [ -d "$root" ] || continue
    if [ -z "$readelf_bin" ]; then
      readelf_bin=$(find "$root" -name llvm-readelf -type f 2>/dev/null | head -1)
    fi
    if [ -z "$nm_bin" ]; then
      nm_bin=$(find "$root" -name llvm-nm -type f 2>/dev/null | head -1)
    fi
  done
  if [ -z "$readelf_bin" ] || [ -z "$nm_bin" ]; then
    echo "::error::readelf/nm not found (system or NDK); cannot verify APK native libs"
    rm -rf "$dir"
    exit 1
  fi
  local so needed n aligns a shim_needed=""
  for so in "$shim" "$core"; do
    needed=$("$readelf_bin" -d "$so" |
      sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p')
    echo "DT_NEEDED $(basename "$so"): $(echo "$needed" | tr '\n' ' ')"
    if [ "$so" = "$shim" ]; then shim_needed="$needed"; fi
    while IFS= read -r n; do
      [ -n "$n" ] || continue
      case "$n" in
        */*)
          echo "::error::DT_NEEDED of $(basename "$so") contains a path: $n (must be a bare library name; link with -L/-l, not an imported full path)"
          fail=1
          ;;
      esac
    done <<< "$needed"
    aligns=$("$readelf_bin" -lW "$so" | awk '$1 == "LOAD" {print $NF}')
    echo "LOAD aligns $(basename "$so"): $(echo "$aligns" | tr '\n' ' ')"
    if [ -z "$aligns" ]; then
      echo "::error::no LOAD segments found in $(basename "$so")"
      fail=1
    fi
    for a in $aligns; do
      if [ "$((a))" -lt 16384 ]; then
        echo "::error::LOAD align $a below 0x4000 in $(basename "$so") (16 KB page devices would fail to load it)"
        fail=1
      fi
    done
  done
  if ! grep -qx "libconcord.so" <<< "$shim_needed"; then
    echo "::error::shim DT_NEEDED does not contain bare libconcord.so: $(echo "$shim_needed" | tr '\n' ' ')"
    fail=1
  fi
  local shim_syms core_syms sym
  shim_syms=$("$nm_bin" -D --defined-only "$shim")
  for sym in Java_com_example_proxyapp_ConcordNative_startCore \
             Java_com_example_proxyapp_ConcordNative_registerPlatformHost \
             Java_com_example_proxyapp_ConcordNative_adoptTunFd; do
    if ! grep -qE " [TW] ${sym}(@@[^ ]*)?$" <<< "$shim_syms"; then
      echo "::error::missing JNI symbol in libconcord_jni.so: $sym"
      fail=1
    fi
  done
  core_syms=$("$nm_bin" -D --defined-only "$core")
  for sym in concord_start concord_set_platform_host concord_adopt_fd \
             concord_init_dart_api concord_open concord_send concord_close; do
    if ! grep -qE " [TW] ${sym}(@@[^ ]*)?$" <<< "$core_syms"; then
      echo "::error::missing symbol in libconcord.so: $sym"
      fail=1
    fi
  done
  rm -rf "$dir"
  if [ "$fail" -ne 0 ]; then
    echo "::error::APK native-lib verification FAILED (see annotations above); not shipping this APK"
    exit 1
  fi
  echo "::notice::native verify OK: shim DT_NEEDED=[$(echo "$shim_needed" | tr '\n' ' ')] bare names only, JNI symbols 3/3, concord symbols 7/7, LOAD align >= 0x4000, arm64-only"
}

collect_apk() {
  stage collect-apk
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
  local listing="${RUNNER_TEMP:-/tmp}/apk-listing.txt"
  unzip -l "out/proxy-app-${version}-arm64-debug.apk" > "$listing"
  grep -E "lib/arm64-v8a/lib(concord|concord_jni)\.so" "$listing" || true
  local lib
  for lib in libconcord.so libconcord_jni.so; do
    if ! grep -q "lib/arm64-v8a/$lib" "$listing"; then
      echo "::error::$lib missing from APK; native libs present:"
      grep -E "lib/.*\.so" "$listing" || echo "(no .so entries at all)"
      exit 1
    fi
  done
  verify_apk_native "out/proxy-app-${version}-arm64-debug.apk" "$listing"
  echo "::notice::APK collected: out/proxy-app-${version}-arm64-debug.apk"
}

collect_core() {
  stage collect-core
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
stage done
