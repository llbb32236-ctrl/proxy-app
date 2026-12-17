package com.example.proxyapp

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.os.Handler
import android.os.Looper

class MainActivity : FlutterActivity() {

    private var pendingVpnResult: MethodChannel.Result? = null
    private var pendingMock: Boolean = true
    private var pendingFileResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "storageDir" -> result.success(filesDir.absolutePath)
                    "coreStatus" -> result.success(coreStatus())
                    "startCore" -> result.success(startCore())
                    "startVpn" -> {
                        pendingMock = call.argument<Boolean>("mock") ?: true
                        startVpnFlow(result)
                    }
                    "stopVpn" -> {
                        startService(
                            Intent(this, ProxyVpnService::class.java)
                                .setAction(ProxyVpnService.ACTION_STOP)
                        )
                        result.success(null)
                    }
                    "vpnRunning" -> result.success(VpnState.running)
                    "pickTextFile" -> pickTextFile(result)
                    else -> result.notImplemented()
                }
            }
    }

    private fun coreStatus(): Map<String, Any?> {
        return mapOf(
            "libPresent" to ConcordNative.coreBundled(this),
            "shimLoaded" to ConcordNative.available,
            // Original dlopen/JNI failure message, so the log page shows
            // the concrete reason instead of a generic failure.
            "loadError" to ConcordNative.loadError,
            "startRc" to ConcordNative.lastStartRc,
            // Passed through to core.init as sdkInt (concord schema
            // CoreInitParams); Android-only field, 0/absent elsewhere.
            "sdkInt" to Build.VERSION.SDK_INT,
            "abi" to (Build.SUPPORTED_ABIS.firstOrNull() ?: ""),
            "tunFd" to VpnState.tunFd,
            "tunHandle" to VpnState.tunHandle,
            "vpnRunning" to VpnState.running,
        )
    }

    /**
     * Loads the JNI shim and starts the Concord core (once per process) so
     * the Dart side can open its RPC session before the VPN is established.
     * Returns a structured result (ok / libPresent / shimLoaded /
     * loadError / startRc / sdkInt); demo builds report libPresent=false.
     */
    private fun startCore(): Map<String, Any?> {
        return ConcordNative.startCoreChecked(this) +
            mapOf("sdkInt" to Build.VERSION.SDK_INT)
    }

    private fun startVpnFlow(result: MethodChannel.Result) {
        if (VpnState.running) {
            result.success(true)
            return
        }
        val consent = VpnService.prepare(this)
        if (consent != null) {
            pendingVpnResult = result
            @Suppress("DEPRECATION")
            startActivityForResult(consent, REQ_VPN_CONSENT)
        } else {
            launchVpnService()
            awaitVpnReady(result, System.currentTimeMillis() + VPN_READY_TIMEOUT_MS)
        }
    }

    /**
     * The service establishes the TUN asynchronously; only report success
     * once it is up (in real-core mode: once the core has adopted the fd),
     * so the Dart side can immediately issue RPC tun.start.
     */
    private fun awaitVpnReady(result: MethodChannel.Result, deadlineMs: Long) {
        val ready = VpnState.running && (pendingMock || VpnState.tunHandle != 0L)
        when {
            ready -> result.success(true)
            System.currentTimeMillis() > deadlineMs -> result.success(false)
            else -> Handler(Looper.getMainLooper()).postDelayed(
                { awaitVpnReady(result, deadlineMs) }, 100
            )
        }
    }

    private fun launchVpnService() {
        val intent = Intent(this, ProxyVpnService::class.java)
            .putExtra(ProxyVpnService.EXTRA_MOCK, pendingMock)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    private fun pickTextFile(result: MethodChannel.Result) {
        pendingFileResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQ_PICK_FILE)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            REQ_VPN_CONSENT -> {
                val result = pendingVpnResult
                pendingVpnResult = null
                if (resultCode == Activity.RESULT_OK) {
                    launchVpnService()
                    if (result != null) {
                        awaitVpnReady(result, System.currentTimeMillis() + VPN_READY_TIMEOUT_MS)
                    }
                } else {
                    result?.success(false)
                }
            }
            REQ_PICK_FILE -> {
                val result = pendingFileResult
                pendingFileResult = null
                val uri = data?.data
                if (resultCode == Activity.RESULT_OK && uri != null) {
                    try {
                        val text = contentResolver.openInputStream(uri)
                            ?.bufferedReader()?.use { it.readText() }
                        result?.success(text)
                    } catch (e: Exception) {
                        result?.error("read_failed", e.message, null)
                    }
                } else {
                    result?.success(null)
                }
            }
        }
    }

    companion object {
        private const val CHANNEL = "proxyapp/core"
        private const val REQ_VPN_CONSENT = 4101
        private const val REQ_PICK_FILE = 4102
        private const val VPN_READY_TIMEOUT_MS = 10_000L
    }
}
