plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The real Concord core (libconcord.so) is built by GitHub Actions and
// placed in src/main/jniLibs/arm64-v8a/ before the Flutter build. The JNI
// shim is compiled only when the core is present, so a plain checkout
// still builds the demo-mode APK without an NDK.
val concordCore = file("src/main/jniLibs/arm64-v8a/libconcord.so")
val hasConcordCore = concordCore.exists()

android {
    namespace = "com.example.proxyapp"
    compileSdk = flutter.compileSdkVersion
    if (hasConcordCore) {
        // Same NDK the core itself is built with (concord CI recipe).
        ndkVersion = "28.2.13676358"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.proxyapp"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // The bundled core is arm64-only for now.
        ndk {
            abiFilters += "arm64-v8a"
        }
    }

    if (hasConcordCore) {
        // The core is arm64-only, but AGP/CMake still produce placeholder
        // shim stubs (and Flutter engine libs) for other ABIs; keep them
        // out of the APK so it cannot be installed on a device where the
        // core cannot run. Conditional on the core so demo builds for
        // other ABIs (e.g. an x86_64 emulator) keep their engine libs.
        // ci/build.sh collect asserts no non-arm64 lib/ entries remain.
        packaging {
            jniLibs {
                excludes += "lib/armeabi-v7a/**"
                excludes += "lib/x86/**"
                excludes += "lib/x86_64/**"
            }
        }
        externalNativeBuild {
            cmake {
                path = file("src/main/cpp/CMakeLists.txt")
                version = "3.22.1"
                // NOTE: no abiFilters here (AGP 9 DSL rejects it in
                // this block); CMakeLists.txt guards non-arm64 ABIs,
                // since AGP builds CMake for armeabi-v7a too despite
                // defaultConfig.ndk.abiFilters.
            }
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
