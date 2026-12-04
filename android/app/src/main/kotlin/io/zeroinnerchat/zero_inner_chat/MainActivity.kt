package io.zeroinnerchat.zero_inner_chat

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.StatFs
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private lateinit var channel: MethodChannel
    private lateinit var hotspot: LocalHotspot
    private lateinit var documents: AndroidDocuments
    private lateinit var receiveTree: AndroidReceiveTree
    private var multicast: WifiManager.MulticastLock? = null

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "zero_inner_chat/platform")
        hotspot = LocalHotspot(this) { channel.invokeMethod("hotspot", it) }
        receiveTree = AndroidReceiveTree(this)
        documents = AndroidDocuments(this, receiveTree) { channel.invokeMethod("shareReady", null) }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "deviceDescription" -> {
                    val name = try {
                        Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)
                    } catch (_: SecurityException) {
                        null
                    }
                    result.success(mapOf("name" to name, "model" to Build.MODEL))
                }
                "hotspotStatus" -> result.success(hotspot.status)
                "startHotspot" -> { hotspot.start(); result.success(null) }
                "stopHotspot" -> { hotspot.stop(); result.success(null) }
                "multicast" -> {
                    setMulticast(call.arguments == true)
                    result.success(null)
                }
                "appSettings" -> openSettings(
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")),
                    result,
                )
                "locationSettings" -> openSettings(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS), result)
                "networkSettings" -> openSettings(Intent(Settings.ACTION_WIRELESS_SETTINGS), result)
                "availableBytes" -> {
                    try {
                        result.success(StatFs(call.arguments as String).availableBytes)
                    } catch (_: IllegalArgumentException) {
                        result.error("storage", "无法读取接收目录的可用空间", null)
                    }
                }
                "pickFiles" -> documents.pick(result)
                "pickSendFolder" -> documents.pickSendFolder(result)
                "pickMedia" -> documents.pick(result, mediaOnly = true)
                "pickWallpaper" -> documents.pickWallpaper(result)
                "recordVideo" -> documents.recordVideo(result)
                "composeEmail" -> composeEmail(call.arguments as? String, result)
                "takeShare" -> documents.takeShare(result)
                "discardPendingImports" -> {
                    documents.discardPendingImports()
                    result.success(null)
                }
                "openSource" -> documents.open(
                    call.argument<String>("source"),
                    call.argument<Number>("lastModified")?.toLong(),
                    result,
                )
                "readSource" -> documents.read(call.arguments as? Int, result)
                "closeSource" -> documents.close(call.arguments as? Int, result)
                "viewFile" -> documents.view(call.argument("source"), call.argument<Number>("lookupId")?.toLong(), result)
                "saveFileAs" -> documents.saveAs(call.argument("source"), call.argument<Number>("lookupId")?.toLong(), result)
                "cancelReceivedFileLookup" -> {
                    documents.cancelReceivedLookup((call.arguments as? Number)?.toLong())
                    result.success(null)
                }
                else -> if (call.method.startsWith("receiveTree")) receiveTree.handle(call, result)
                    else result.notImplemented()
            }
        }
    }

    private fun composeEmail(address: String?, result: MethodChannel.Result) {
        if (address == null || !address.startsWith("mailto:") || address.length > 8000 ||
            address.any { it.code < 32 || it.code == 127 }) {
            result.error("invalid_email", "邮件地址无效", null)
            return
        }
        try {
            startActivity(Intent(Intent.ACTION_SENDTO, Uri.parse(address)))
            result.success(null)
        } catch (_: ActivityNotFoundException) {
            result.error("no_mail_app", "系统没有配置邮件应用", null)
        } catch (_: SecurityException) {
            result.error("no_mail_app", "系统无法打开邮件应用", null)
        }
    }

    private fun openSettings(intent: Intent, result: MethodChannel.Result) {
        try {
            startActivity(intent)
            result.success(null)
        } catch (_: ActivityNotFoundException) {
            result.error("settings_unavailable", "无法打开系统设置，请在设备设置中手动检查", null)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) documents.acceptShare(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        documents.acceptShare(intent)
    }

    @Deprecated("FlutterActivity delivers the Storage Access Framework result here")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!documents.onResult(requestCode, resultCode, data) &&
            !receiveTree.onResult(requestCode, resultCode, data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (!hotspot.onPermissionResult(requestCode)) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }

    private fun setMulticast(enabled: Boolean) {
        if (!enabled) {
            multicast?.let { if (it.isHeld) it.release() }
            multicast = null
        } else if (multicast == null) {
            multicast = applicationContext.getSystemService(WifiManager::class.java)
                ?.createMulticastLock("ZeroLocalTransfer")
                ?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
        }
    }

    override fun onDestroy() {
        setMulticast(false)
        if (::hotspot.isInitialized) hotspot.dispose()
        if (::documents.isInitialized) documents.dispose()
        if (::receiveTree.isInitialized) receiveTree.dispose()
        super.onDestroy()
    }
}
