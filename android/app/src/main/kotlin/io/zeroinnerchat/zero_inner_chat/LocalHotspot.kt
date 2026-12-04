package io.zeroinnerchat.zero_inner_chat

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings

internal class LocalHotspot(
    private val activity: Activity,
    private val update: (Map<String, String>) -> Unit,
) {
    private val wifi = activity.applicationContext.getSystemService(WifiManager::class.java)
    private val handler = Handler(Looper.getMainLooper())
    private var reservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var generation = 0
    private var awaitingPermission: Int? = null
    private var awaitingSystem: Int? = null
    private var lastReleaseMillis: Long? = null
    private var disposed = false
    private val requestPending: Boolean get() = awaitingPermission != null || awaitingSystem != null
    private val systemDeadline = Runnable {
        if (disposed || awaitingSystem == null) return@Runnable
        // Keep ownership until the system callback. A second request would conflict.
        generation++
        publish(
            "waiting_system",
            "message" to "暂未收到系统的热点结果。可检查系统网络设置，收到结果后可重新创建",
            "recovery" to "network",
        )
    }

    var status: Map<String, String> = mapOf("state" to "idle")
        private set

    fun start() {
        if (disposed || status["state"] in listOf("starting", "queued", "ready", "waiting_system")) return
        if (wifi == null || !activity.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI)) {
            fail("设备没有可用的 Wi-Fi 硬件。可在双方已连通的局域网中使用手动地址")
            return
        }
        val token = ++generation
        if (requestPending) publish("queued") else begin(token)
    }

    private fun begin(token: Int) {
        publish("starting")
        if (activity.checkSelfPermission(permission()) != PackageManager.PERMISSION_GRANTED) {
            awaitingPermission = token
            val permissions = if (Build.VERSION.SDK_INT >= 33) {
                arrayOf(permission())
            } else {
                arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION, permission())
            }
            activity.requestPermissions(permissions, REQUEST_PERMISSION)
        } else {
            request(token)
        }
    }

    fun onPermissionResult(code: Int): Boolean {
        if (code != REQUEST_PERMISSION) return false
        val token = awaitingPermission ?: return true
        awaitingPermission = null
        if (token != generation) {
            finishCancelledRequest()
            return true
        }
        if (activity.checkSelfPermission(permission()) == PackageManager.PERMISSION_GRANTED) {
            request(token)
        } else {
            fail("创建连接需要${permissionLabel()}权限，请在应用权限设置中允许后重试", "permissions")
        }
        return true
    }

    fun stop() {
        generation++
        reservation?.let(::release)
        reservation = null
        if (disposed || !requestPending) publish("idle")
        else if (status["state"] != "waiting_system") publish("stopping")
    }

    fun dispose() {
        disposed = true
        handler.removeCallbacks(systemDeadline)
        stop()
    }

    private fun finishCancelledRequest() {
        if (disposed || requestPending) return
        when (status["state"]) {
            "queued" -> begin(generation)
            "stopping" -> publish("idle")
            "waiting_system" -> publish("idle", "message" to "上一次热点请求已结束，可以重新创建临时连接")
        }
    }

    private fun finishSystemRequest(token: Int): Boolean {
        if (awaitingSystem != token) return false
        awaitingSystem = null
        handler.removeCallbacks(systemDeadline)
        return true
    }

    private fun release(lease: WifiManager.LocalOnlyHotspotReservation) {
        lease.close()
        lastReleaseMillis = SystemClock.elapsedRealtime()
    }

    private fun request(token: Int, retryOnRelease: Boolean = true) {
        if (Build.VERSION.SDK_INT < 33 && !locationEnabled()) {
            fail("请在系统设置中打开定位，再创建临时连接", "location")
            return
        }
        val releaseAge = lastReleaseMillis?.let { SystemClock.elapsedRealtime() - it }
        val followsOwnRelease = retryOnRelease && releaseAge != null && releaseAge < RELEASE_RETRY_WINDOW_MILLIS
        awaitingSystem = token
        handler.postDelayed(systemDeadline, SYSTEM_REQUEST_TIMEOUT_MILLIS)
        try {
            wifi!!.startLocalOnlyHotspot(
                object : WifiManager.LocalOnlyHotspotCallback() {
                    override fun onStarted(lease: WifiManager.LocalOnlyHotspotReservation) {
                        if (!finishSystemRequest(token)) return
                        if (generation != token) {
                            // Only a completed request exposes a public handle to close.
                            release(lease)
                            finishCancelledRequest()
                            return
                        }
                        val (ssid, password) = credentials(lease)
                        if (ssid.isNullOrBlank() || password.isNullOrBlank()) {
                            release(lease)
                            fail("系统没有返回完整的入网信息，请关闭个人热点后重试", "network")
                            return
                        }
                        reservation = lease
                        publish("ready", "ssid" to ssid, "password" to password)
                    }

                    override fun onStopped() {
                        if (finishSystemRequest(token)) {
                            if (generation != token) {
                                finishCancelledRequest()
                                return
                            }
                        } else if (reservation == null) {
                            return
                        }
                        if (generation != token) return
                        reservation?.let(::release)
                        reservation = null
                        fail("系统已关闭临时连接，可以重新创建")
                    }

                    override fun onFailed(reason: Int) {
                        if (!finishSystemRequest(token)) return
                        if (generation != token) {
                            finishCancelledRequest()
                            return
                        }
                        if (followsOwnRelease && reason == WifiManager.LocalOnlyHotspotCallback.ERROR_GENERIC) {
                            // The OS can still be removing the interface after close() returns.
                            handler.postDelayed({
                                if (!disposed && generation == token) request(++generation, retryOnRelease = false)
                            }, RELEASE_RETRY_DELAY_MILLIS)
                            return
                        }
                        reportStartFailure(reason)
                    }
                },
                handler,
            )
        } catch (_: SecurityException) {
            finishSystemRequest(token)
            fail("系统拒绝创建连接，请在应用权限设置中检查${permissionLabel()}权限", "permissions")
        } catch (_: IllegalStateException) {
            finishSystemRequest(token)
            fail("Wi-Fi 正在被其他热点请求使用，请关闭冲突的热点后重试", "network")
        }
    }

    private fun reportStartFailure(reason: Int) = when (reason) {
        WifiManager.LocalOnlyHotspotCallback.ERROR_NO_CHANNEL ->
            fail("没有可用的 Wi-Fi 信道，请检查无线网络后重试", "network")
        WifiManager.LocalOnlyHotspotCallback.ERROR_INCOMPATIBLE_MODE ->
            fail("Wi-Fi 模式冲突，请先关闭个人热点或 Wi-Fi 直连", "network")
        WifiManager.LocalOnlyHotspotCallback.ERROR_TETHERING_DISALLOWED ->
            fail("系统策略禁止创建热点。可在双方已连通的局域网中使用手动地址")
        else -> fail("系统未能启动临时网络，请打开 Wi-Fi、关闭个人热点后重试", "network")
    }

    private fun permissionLabel(): String =
        if (Build.VERSION.SDK_INT >= 33) "附近 Wi-Fi 设备" else "精确定位"

    private fun permission(): String = if (Build.VERSION.SDK_INT >= 33) {
        Manifest.permission.NEARBY_WIFI_DEVICES
    } else {
        Manifest.permission.ACCESS_FINE_LOCATION
    }

    @Suppress("DEPRECATION")
    private fun locationEnabled(): Boolean = if (Build.VERSION.SDK_INT >= 28) {
        activity.getSystemService(LocationManager::class.java)?.isLocationEnabled == true
    } else {
        Settings.Secure.getInt(activity.contentResolver, Settings.Secure.LOCATION_MODE, 0) != 0
    }

    @Suppress("DEPRECATION")
    private fun credentials(lease: WifiManager.LocalOnlyHotspotReservation): Pair<String?, String?> {
        if (Build.VERSION.SDK_INT >= 30) {
            val configuration = lease.softApConfiguration
            val ssid = if (Build.VERSION.SDK_INT >= 33) {
                configuration.wifiSsid?.bytes?.toString(Charsets.UTF_8)
            } else {
                configuration.ssid
            }
            return Pair(ssid, configuration.passphrase)
        }
        val configuration = lease.wifiConfiguration
        return Pair(
            configuration?.SSID?.removeSurrounding("\""),
            configuration?.preSharedKey?.removeSurrounding("\""),
        )
    }

    private fun fail(message: String, recovery: String? = null) {
        if (recovery == null) publish("error", "message" to message)
        else publish("error", "message" to message, "recovery" to recovery)
    }

    private fun publish(state: String, vararg fields: Pair<String, String>) {
        status = mapOf("state" to state, *fields)
        if (!disposed) update(status)
    }

    private companion object {
        const val REQUEST_PERMISSION = 17091
        const val SYSTEM_REQUEST_TIMEOUT_MILLIS = 20_000L
        const val RELEASE_RETRY_WINDOW_MILLIS = 1000L
        const val RELEASE_RETRY_DELAY_MILLIS = 250L
    }
}
