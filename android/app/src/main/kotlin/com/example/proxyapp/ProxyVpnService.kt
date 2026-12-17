package com.example.proxyapp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.Process
import android.util.Log
import java.net.InetSocketAddress

/** Shared, process-local VPN state read by MainActivity. */
object VpnState {
    @Volatile var running: Boolean = false
    @Volatile var mock: Boolean = true
    @Volatile var tunFd: Int = -1

    /** Handle returned by concord_adopt_fd; 0 until the core owns the TUN. */
    @Volatile var tunHandle: Long = 0
    @Volatile var service: ProxyVpnService? = null
}

/**
 * VPN service for proxy-app.
 *
 * Two modes:
 *  - mock (no libconcord.so bundled): establishes a TUN interface WITHOUT a
 *    default route, so the system VPN-consent flow and foreground service
 *    can be exercised on a real device without black-holing its traffic.
 *    Nothing is forwarded; this is a UI/flow demo only.
 *  - real core: default route + DNS are installed, our own package is
 *    excluded, the platform host is registered with the Concord core
 *    (protect / resolveUid / resolvePackage callbacks below), and the TUN
 *    fd is detached and adopted by the core. The Dart side then issues
 *    RPC `tun.start` naming the adopted handle.
 */
class ProxyVpnService : VpnService() {

    private var tun: ParcelFileDescriptor? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopVpn()
            return START_NOT_STICKY
        }
        val mock = intent?.getBooleanExtra(EXTRA_MOCK, true) ?: true
        startForeground(NOTIF_ID, buildNotification(mock))
        if (establish(mock)) {
            VpnState.running = true
            VpnState.mock = mock
            VpnState.service = this
            Log.i(TAG, "VPN established (mock=$mock, fd=${VpnState.tunFd}, handle=${VpnState.tunHandle})")
        } else {
            Log.e(TAG, "VPN establish failed")
            stopSelf()
        }
        return START_STICKY
    }

    private fun establish(mock: Boolean): Boolean {
        return try {
            val builder = Builder()
                .setSession("proxy-app")
                .setMtu(1500)
                .addAddress("10.0.0.2", 32)
            if (!mock) {
                builder
                    .addRoute("0.0.0.0", 0)
                    .addDnsServer("1.1.1.1")
                // Keep our own sockets (subscription fetch, core outbounds
                // that are not protected individually) out of the tunnel.
                try {
                    builder.addDisallowedApplication(packageName)
                } catch (e: Exception) {
                    Log.w(TAG, "addDisallowedApplication failed", e)
                }
            }
            // In mock mode no route is added on purpose: consent + service
            // lifecycle work, device traffic is untouched.
            tun = builder.establish() ?: return false
            VpnState.tunFd = tun!!.fd
            if (!mock) {
                if (!handTunToCore()) {
                    tun?.close()
                    tun = null
                    VpnState.tunFd = -1
                    return false
                }
            }
            true
        } catch (e: Exception) {
            Log.e(TAG, "establish threw", e)
            false
        }
    }

    /**
     * Real-core handoff: make sure the core is started, register this
     * service as platform host, then detach the TUN fd and let the core
     * adopt it. After adoption the core owns (and eventually closes) the
     * fd, so [tun] is dropped without closing.
     */
    private fun handTunToCore(): Boolean {
        if (!ConcordNative.load(this)) {
            Log.e(TAG, "libconcord.so / shim not available: ${ConcordNative.loadError}")
            return false
        }
        val startRc = ConcordNative.startCore()
        if (startRc != 0) {
            Log.e(TAG, "concord_start failed rc=$startRc")
            return false
        }
        if (ConcordNative.registerPlatformHost(this) != 0) {
            Log.e(TAG, "concord_set_platform_host failed")
            return false
        }
        val fd = tun!!.detachFd()
        tun = null
        val handle = ConcordNative.adoptTunFd(fd)
        if (handle == 0L) {
            Log.e(TAG, "concord_adopt_fd failed (fd already closed by core)")
            return false
        }
        VpnState.tunHandle = handle
        return true
    }

    // -- Platform-host callbacks, invoked from core threads via JNI. ------
    // protect(fd) is inherited from VpnService and called directly by the
    // shim; the two resolvers below are looked up by name/signature in
    // concord_jni.c, keep them public and exact.

    /** uid owning the connection, or -1 (API 29+; -1 below that). */
    fun resolveUid(protocol: Int, source: String, target: String): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return -1
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            cm.getConnectionOwnerUid(protocol, parseHostPort(source), parseHostPort(target))
        } catch (e: Exception) {
            Log.w(TAG, "resolveUid failed", e)
            -1
        }
    }

    /** First package name for [uid], or "" when unknown. */
    fun resolvePackage(uid: Int): String {
        if (uid < Process.FIRST_APPLICATION_UID) return ""
        return try {
            packageManager.getPackagesForUid(uid)?.firstOrNull() ?: ""
        } catch (e: Exception) {
            Log.w(TAG, "resolvePackage failed", e)
            ""
        }
    }

    private fun parseHostPort(text: String): InetSocketAddress {
        // Core passes NUL-terminated "host:port" (IPv6 as "[addr]:port").
        val host: String
        val port: Int
        if (text.startsWith("[")) {
            val close = text.indexOf(']')
            host = text.substring(1, close)
            port = text.substring(close + 2).toInt()
        } else {
            val colon = text.lastIndexOf(':')
            host = text.substring(0, colon)
            port = text.substring(colon + 1).toInt()
        }
        return InetSocketAddress(host, port)
    }

    private fun stopVpn() {
        // In real-core mode the TUN fd was adopted (and is closed) by the
        // core; tun is null then and only the platform host is cleared.
        // Dart stops tun/engine over RPC before asking us to stop.
        if (ConcordNative.available) {
            try {
                ConcordNative.registerPlatformHost(null)
            } catch (e: Exception) {
                Log.w(TAG, "clearing platform host failed", e)
            }
        }
        try {
            tun?.close()
        } catch (_: Exception) {
        }
        tun = null
        VpnState.running = false
        VpnState.tunFd = -1
        VpnState.tunHandle = 0
        VpnState.service = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onRevoke() {
        stopVpn()
        super.onRevoke()
    }

    override fun onDestroy() {
        if (VpnState.service === this) {
            VpnState.running = false
            VpnState.service = null
        }
        super.onDestroy()
    }

    private fun buildNotification(mock: Boolean): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "代理服务", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val openIntent = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = PendingIntent.getService(
            this, 1,
            Intent(this, ProxyVpnService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("proxy-app")
            .setContentText(if (mock) "演示模式运行中（不转发流量）" else "代理运行中")
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentIntent(openIntent)
            .addAction(Notification.Action.Builder(null, "断开", stopIntent).build())
            .setOngoing(true)
            .build()
    }

    companion object {
        private const val TAG = "ProxyVpnService"
        private const val CHANNEL_ID = "proxy_vpn"
        private const val NOTIF_ID = 1001
        const val ACTION_STOP = "com.example.proxyapp.STOP_VPN"
        const val EXTRA_MOCK = "mock"
    }
}
