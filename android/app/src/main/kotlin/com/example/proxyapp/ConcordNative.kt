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
 */
object ConcordNative {
    private const val TAG = "ConcordNative"

    @Volatile
    var available: Boolean = false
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
            true
        } catch (e: UnsatisfiedLinkError) {
            Log.e(TAG, "failed to load concord_jni shim", e)
            false
        }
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
