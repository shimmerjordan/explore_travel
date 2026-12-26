package com.explorejournal.explore_journal

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Point
import android.net.wifi.WifiManager
import android.os.Bundle
import android.provider.MediaStore
import android.view.WindowManager
import android.widget.Toast
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Besides applying the UI size and hooking up [DeviceChannel], adds
 * `explorejournal/multicast_lock`.
 *
 * Why the latter exists: by default the Android Wi-Fi driver silently drops
 * incoming multicast packets to save power. Our group-discovery datagrams
 * therefore never reach `RawDatagramSocket` on un-rooted phones (some
 * vendor-modified ROMs and rooted devices override the default and seem to
 * "just work" — hence the symptom of one phone seeing the other but not
 * vice versa). Acquiring a `MulticastLock` re-enables multicast reception
 * for as long as it's held.
 */
class MainActivity : FlutterActivity() {
    private var lock: WifiManager.MulticastLock? = null
    private var sound: SoundFocus? = null
    private val updates by lazy { AppUpdate(this) }
    private val saves by lazy { SaveFile(this) }

    /** 这个界面是重建出来的，该停在哪一页。只认一次：退出去再打开就是正常启动了。 */
    private val relaunchedTo = nextRoute.also { nextRoute = null }

    override fun attachBaseContext(base: Context) = super.attachBaseContext(uiContext(base))

    /**
     * 按「界面大小」换一个密度。Flutter 的像素比取自 Activity 的资源，整个界面跟着变。
     *
     * 车机给的密度不能信：16 寸 2880×1080 的屏报 160，按它画字只有正常的一半大。所以车机按
     * 短边折成 540 dp 来算，和横过来的平板差不多。
     */
    private fun uiContext(base: Context): Context {
        val prefs = DevicePrefs(base)
        if (!prefs.car && prefs.uiPercent == 100) return base
        val natural = if (prefs.car) {
            val size = Point()
            @Suppress("DEPRECATION")
            (base.getSystemService(Context.WINDOW_SERVICE) as WindowManager)
                .defaultDisplay.getRealSize(size)
            minOf(size.x, size.y) * 160 / 540
        } else {
            base.resources.configuration.densityDpi
        }
        return base.createConfigurationContext(
            Configuration().apply { densityDpi = natural * prefs.uiPercent / 100 })
    }

    /**
     * 车机上可能没有相册、文件管理和相机。系统这时既抛异常、又回一个「已取消」，image_picker
     * 把两样都当结果交出去，应用就闪退了。这里只留「已取消」，再告诉用户为什么没反应。
     */
    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        try {
            super.startActivityForResult(intent, requestCode, options)
        } catch (e: ActivityNotFoundException) {
            // 这几处会自己换一种办法、自己说明。
            if (requestCode in setOf(AppUpdate.ALLOW, AppUpdate.INSTALL, SaveFile.PICK)) throw e
            val missing =
                if (intent.action == MediaStore.ACTION_IMAGE_CAPTURE) "相机" else "相册或文件管理"
            // image_picker 是从后台线程调过来的。
            runOnUiThread {
                Toast.makeText(this, "这台设备没有${missing}应用", Toast.LENGTH_LONG).show()
            }
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        updates.onResult(requestCode, resultCode, data)
        saves.onResult(requestCode, resultCode, data)
    }

    override fun getDartEntrypointArgs() = listOf(DeviceChannel.facts(this, relaunchedTo))

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Embedded frp client (frpc) channel — no-ops gracefully when the
        // gomobile AAR isn't bundled (reflection-based, see FrpBridge).
        FrpBridge.register(flutterEngine)
        DeviceChannel.attach(flutterEngine, this) { route ->
            nextRoute = route
            recreate()
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "explorejournal/update")
            .setMethodCallHandler(updates)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "explorejournal/save_file")
            .setMethodCallHandler(saves)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "explorejournal/multicast_lock"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "acquire" -> {
                    if (lock == null) {
                        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                        lock = wm.createMulticastLock("explore_journal_group").apply {
                            setReferenceCounted(false)
                            acquire()
                        }
                    } else if (lock?.isHeld == false) {
                        lock?.acquire()
                    }
                    result.success(lock?.isHeld == true)
                }
                "release" -> {
                    if (lock?.isHeld == true) lock?.release()
                    result.success(true)
                }
                "status" -> result.success(lock?.isHeld == true)
                else -> result.notImplemented()
            }
        }
        val soundChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "explorejournal/sound_focus")
        sound = SoundFocus(applicationContext, soundChannel).also(soundChannel::setMethodCallHandler)
        // 放回放、导视频时屏幕不能自己熄：熄了就没有下一帧。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "explorejournal/screen")
            .setMethodCallHandler { call, result ->
                val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                if (call.arguments == true) window.addFlags(flag) else window.clearFlags(flag)
                result.success(null)
            }
    }

    override fun onResume() {
        super.onResume()
        RecorderGuard.clear(this)
    }

    override fun onDestroy() {
        try { if (lock?.isHeld == true) lock?.release() } catch (_: Throwable) {}
        sound?.giveBack()
        super.onDestroy()
    }

    private companion object {
        var nextRoute: String? = null
    }
}
