package com.explorejournal.explore_journal

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Point
import android.location.LocationManager
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.MediaStore
import android.view.Surface
import android.view.WindowManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

/** 界面和录制服务各有一个引擎，两边都要用的通道挂在这里。对端是 `DeviceBridge`、`gpsFixes` 等。 */
internal object DeviceChannel {
    /** 返回的那个要在引擎没了的时候叫一声。 */
    fun attach(
        engine: FlutterEngine, context: Context, relaunch: ((String) -> Unit)? = null
    ): () -> Unit {
        val messenger = engine.dartExecutor.binaryMessenger
        val app = context.applicationContext
        val ears = MulticastLock(app)
        MethodChannel(messenger, "explorejournal/multicast_lock").setMethodCallHandler(ears)
        MethodChannel(messenger, "explorejournal/link").setMethodCallHandler(LinkNet(app))
        EventChannel(messenger, "explorejournal/gps").setStreamHandler(GpsSource(app))
        MethodChannel(messenger, "explorejournal/device").setMethodCallHandler { call, result ->
            when (call.method) {
                "relaunch" -> {
                    result.success(relaunch != null)
                    relaunch?.invoke(call.arguments as String)
                }
                "mayAutoRecord" -> result.success(AutoRecord.allowed(app))
                "markStopped" -> {
                    AutoRecord.markStopped(app)
                    result.success(null)
                }
                "autoRecordChanged" -> {
                    AutoRecord.schedule(app)
                    result.success(null)
                }
                "facts" -> result.success(facts(app, null))
                "info" -> result.success(info(app))
                else -> result.notImplemented()
            }
        }
        return ears::release
    }

    /** 交给 Dart `main` 的启动参数，字段见 `DeviceProfile.parse`。只报事实，不下结论。 */
    @Suppress("DEPRECATION")
    fun facts(context: Context, relaunchedTo: String?): String {
        val display =
            (context.getSystemService(Context.WINDOW_SERVICE) as WindowManager).defaultDisplay
        val size = Point().also(display::getRealSize)
        val turned = display.rotation == Surface.ROTATION_90 || display.rotation == Surface.ROTATION_270
        val pm = context.packageManager
        val prefs = DevicePrefs(context)
        return JSONObject()
            .put("widthPx", if (turned) size.y else size.x)
            .put("heightPx", if (turned) size.x else size.y)
            .put("systemDpi", context.applicationContext.resources.configuration.densityDpi)
            .put("sdk", Build.VERSION.SDK_INT)
            .put("release", Build.VERSION.RELEASE)
            .put("maker", Build.MANUFACTURER)
            .put("brand", Build.BRAND)
            .put("model", Build.MODEL)
            .put("abis", JSONArray(Build.SUPPORTED_ABIS))
            .put("automotive", pm.hasSystemFeature(PackageManager.FEATURE_AUTOMOTIVE))
            .put("tv", pm.hasSystemFeature(PackageManager.FEATURE_LEANBACK))
            .put("car", prefs.car)
            .put("type", prefs.type)
            .put("uiPercent", prefs.uiPercent)
            .put("autoRecord", prefs.autoRecord)
            .put("gcj02", prefs.gcj02)
            .put("relaunchedTo", relaunchedTo)
            .toString()
    }

    /** 设备信息页要的现状。车机上接不了调试线，能从界面上看到的越全越好。 */
    @SuppressLint("QueryPermissionsNeeded")
    private fun info(context: Context): Map<String, Any?> {
        val pm = context.packageManager
        val location = context.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        fun opens(intent: Intent) = intent.resolveActivity(pm) != null
        val gms = try {
            pm.getApplicationInfo("com.google.android.gms", 0).enabled
        } catch (_: PackageManager.NameNotFoundException) {
            false
        }
        return mapOf(
            "gms" to gms,
            "providers" to location.allProviders,
            "enabledProviders" to location.getProviders(true),
            "elapsedMs" to SystemClock.elapsedRealtime(),
            "sleptMs" to AutoRecord.slept(),
            "bootCount" to AutoRecord.bootCount(context),
            "browser" to opens(Intent(Intent.ACTION_VIEW, Uri.parse("https://example.com"))),
            "filePicker" to opens(
                Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("*/*")),
            "camera" to opens(Intent(MediaStore.ACTION_IMAGE_CAPTURE)),
            "freeBytes" to context.filesDir.usableSpace,
        )
    }
}
