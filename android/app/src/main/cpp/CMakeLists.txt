cmake_minimum_required(VERSION 3.22.1)
project(concord_jni C)

# The real Concord core is built by GitHub Actions (see
# .github/workflows/build.yml) and dropped into jniLibs before the Flutter
# build runs. build.gradle.kts only enables this CMake build when
# libconcord.so is present, so a checkout without the core still builds the
# demo-mode APK.
add_library(concord SHARED IMPORTED)
set_target_properties(concord PROPERTIES
    IMPORTED_LOCATION
    ${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libconcord.so)

add_library(concord_jni SHARED concord_jni.c)
target_link_libraries(concord_jni concord log)
