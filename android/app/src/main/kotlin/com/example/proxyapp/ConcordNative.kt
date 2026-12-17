package com.example.proxyapp

import android.content.Context
import android.util.Log

/**
 * JNI entry points into libconcord.so via the concord_jni shim
 * (android/app/src/main/cpp/concord_jni.c).
 *
 * The shim library only exists in builds that bundle the real core
 * (GitHub Actions places libconcord.so into jniLibs before building;
 * build.gradle.kts enables the CMake shim only then). In demo builds
 * [available] is false and none of the external functions may be called.
 *
 * Load failures keep the original [UnsatisfiedLinkError] message in
 * [loadError] so the Dart side can show the concrete reason (v0.1.1
 * failed on device with only a generic "core failed to start" because
 * the dlopen error -- a CI absolute path baked into DT_NEEDED -- was
 * swallowed here).
 */
object ConcordNative {
    private const val TAG = "ConcordNative"

    /** True once libconcord_jni.so (the shim) has loaded successfully. */
    @Volatile
    var available: Boolean = false
        private set

    /** Original load-failure message (core or shim), null when none. */
    @Volatile
    var loadError: String? = null
        private set

    /** Last concord_start return code, null when never called. */
    @Volatile
    var lastStartRc: Int? = null
        private set

    @Volatile
    private var coreProbe: Boolean? = null

    /**
     * True when libconcord.so is bundled in this APK. Probed by actually
     * loading it (ClassLoader.findLibrary is protected); loading also
     * preloads the core for the Dart FFI session. The core does not start
     * until startCore() is called.
     */
    fun coreBundled(context: Context): Boolean {
        coreProbe?.let { return it }
        val present = try {
            System.loadLibrary("concord")
            true
        } catch (e: UnsatisfiedLinkError) {
            // In demo builds this is expected (no libconcord.so bundled);
            // keep the message anyway -- with libPresent=false the Dart
            // side knows it just means "not bundled".
            loadError = e.message ?: e.toString()
            Log.w(TAG, "libconcord.so not loadable: $loadError")
            false
        }
        coreProbe = present
        return present
    }

    /** Loads the JNI shim (which links libconcord.so). Safe to call twice. */
    fun load(context: Context): Boolean {
        if (available) return true
        if (!coreBundled(context)) return false
        return try {
            System.loadLibrary("concord_jni")
            available = true
            loadError = null
            true
        } catch (e: UnsatisfiedLinkError) {
            loadError = e.message ?: e.toString()
            Log.e(TAG, "failed to load concord_jni shim: $loadError", e)
            false
        }
    }

    /**
     * Loads the shim and calls concord_start, returning a structured
     * result for the Dart side: ok / libPresent / shimLoaded / loadError
     * (original message) / startRc (concord_start return code, null when
     * the shim never loaded). Never throws for load failures.
     */
    fun startCoreChecked(context: Context): Map<String, Any?> {
        val libPresent = coreBundled(context)
        if (!libPresent) {
            return mapOf(
                "ok" to false,
                "libPresent" to false,
                "shimLoaded" to false,
                "loadError" to loadError,
                "startRc" to null,
            )
        }
        if (!load(context)) {
            return mapOf(
                "ok" to false,
                "libPresent" to true,
                "shimLoaded" to false,
                "loadError" to loadError,
                "startRc" to null,
            )
        }
        val rc = try {
            startCore()
        } catch (e: UnsatisfiedLinkError) {
            // Shim loaded but a JNI symbol is missing.
            loadError = e.message ?: e.toString()
            Log.e(TAG, "concord_start JNI call failed: $loadError", e)
            return mapOf(
                "ok" to false,
                "libPresent" to true,
                "shimLoaded" to true,
                "loadError" to loadError,
                "startRc" to null,
            )
        }
        lastStartRc = rc
        if (rc != 0) {
            loadError = "concord_start 返回 $rc"
        }
        return mapOf(
            "ok" to (rc == 0),
            "libPresent" to true,
            "shimLoaded" to true,
            "loadError" to if (rc == 0) null else loadError,
            "startRc" to rc,
        )
    }

    /** Starts the core once per process. Returns 0 when it runs. */
    external fun startCore(): Int

    /**
     * Registers [service] as the platform host answering protect /
     * resolveUid / resolvePackage callbacks. Pass null to clear.
     * Returns 0 on success.
     */
    external fun registerPlatformHost(service: ProxyVpnService?): Int

    /**
     * Hands a detached TUN fd to the core (core takes ownership and closes
     * it). Returns the handle to name in the RPC `tun.start` call, 0 on
     * failure.
     */
    external fun adoptTunFd(fd: Int): Long
}
