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
# placeholder shim there instead of failing on the missing imported
# libconcord.so; packaging abiFilters keep only arm64-v8a in the APK.
if(ANDROID_ABI STREQUAL "arm64-v8a")
    add_library(concord SHARED IMPORTED)
    set_target_properties(concord PROPERTIES
        IMPORTED_LOCATION
        ${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libconcord.so)

    add_library(concord_jni SHARED concord_jni.c)
    target_link_libraries(concord_jni concord log)
else()
    file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/concord_jni_stub.c
         "/* placeholder for ABIs without a Concord core */\n")
    add_library(concord_jni SHARED
        ${CMAKE_CURRENT_BINARY_DIR}/concord_jni_stub.c)
endif()
