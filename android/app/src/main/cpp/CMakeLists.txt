cmake_minimum_required(VERSION 3.22.1)
project(concord_jni C)

# The real Concord core is built by GitHub Actions (see
# .github/workflows/build.yml) and dropped into jniLibs before the Flutter
# build runs. build.gradle.kts only enables this CMake build when
# libconcord.so is present, so a checkout without the core still builds the
# demo-mode APK.
#
# The core is arm64-only, but AGP still runs CMake for other ABIs
# (armeabi-v7a) despite defaultConfig.ndk.abiFilters. Build an empty
# placeholder shim there instead of failing on the missing libconcord.so;
# packaging excludes in build.gradle.kts keep non-arm64 libs out of the APK.
if(ANDROID_ABI STREQUAL "arm64-v8a")
    add_library(concord_jni SHARED concord_jni.c)
    # Link libconcord.so BY NAME (-lconcord), never by full path.
    #
    # libconcord.so has no DT_SONAME. Linking an IMPORTED target (or any
    # full path) makes the linker record that exact path as the shim's
    # DT_NEEDED -- in CI that was the runner's absolute path
    # (/home/runner/work/.../libconcord.so), which does not exist on a
    # phone, so dlopen("libconcord_jni.so") failed on every device
    # (v0.1.1 root cause). With -L + -lconcord the DT_NEEDED entry is the
    # bare "libconcord.so", resolved from the APK's native lib dir.
    # ci/build.sh collect asserts no DT_NEEDED entry contains '/'.
    target_link_directories(concord_jni PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI})
    target_link_libraries(concord_jni PRIVATE -lconcord log)
else()
    file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/concord_jni_stub.c
         "/* placeholder for ABIs without a Concord core */\n")
    add_library(concord_jni SHARED
        ${CMAKE_CURRENT_BINARY_DIR}/concord_jni_stub.c)
endif()

# 16 KB page-size devices: keep every LOAD segment aligned to >= 0x4000
# (ci/build.sh collect asserts this for both bundled .so files).
target_link_options(concord_jni PRIVATE -Wl,-z,max-page-size=16384)
