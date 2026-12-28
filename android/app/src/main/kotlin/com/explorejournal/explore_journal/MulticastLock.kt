package com.explorejournal.explore_journal

import android.content.Context
import android.net.wifi.WifiManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 安卓为了省电，默认把别人喊的话（广播、组播）挡在 Wi-Fi 芯片外面，组队和互联要听得见就得拿着这把
 * 锁。Dart 侧是 `multicast_lock_io.dart`；引擎没了它来不及说，由原生 [release]。
 */
internal class MulticastLock(context: Context) : MethodChannel.MethodCallHandler {
    private val lock by lazy {
        (context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
            ?.createMulticastLock("explore_journal")?.apply { setReferenceCounted(false) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "acquire" -> {
                lock?.acquire()
                result.success(lock?.isHeld == true)
            }
            "release" -> {
                release()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    fun release() {
        if (lock?.isHeld == true) lock?.release()
    }
}
