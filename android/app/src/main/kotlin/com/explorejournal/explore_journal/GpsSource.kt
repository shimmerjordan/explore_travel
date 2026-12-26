package com.explorejournal.explore_journal

import android.annotation.SuppressLint
import android.content.Context
import android.location.GnssStatus
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.EventChannel

/**
 * 直接读 GPS，一秒一个点，不设最小位移，给车机的录制服务用。
 *
 * 不走 geolocator：它给的点没有开机计时，分不清「设备没给速度」和「速度是零」，还会把时间比
 * 上一个点早的定位整个吞掉 —— 车机校一次时就可能从此没有定位。
 */
internal class GpsSource(context: Context) : EventChannel.StreamHandler {
    private val manager = context.getSystemService(Context.LOCATION_SERVICE) as LocationManager
    private val handler = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var satellites = 0

    /** 最后一次听到 GPS 动静（定位或卫星状态）的时刻。 */
    private var lastSign = 0L

    // Android 11 以前这四个方法都没有默认实现，少写一个就会在回调时崩。
    private val listener = object : LocationListener {
        override fun onLocationChanged(location: Location) {
            lastSign = SystemClock.elapsedRealtime()
            sink?.success(toMap(location))
        }

        override fun onProviderEnabled(provider: String) {
            sink?.success(mapOf("on" to true))
        }

        override fun onProviderDisabled(provider: String) {
            sink?.success(mapOf("on" to false))
        }

        @Deprecated("Deprecated in Java")
        override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {
        }
    }

    private val status = object : GnssStatus.Callback() {
        override fun onSatelliteStatusChanged(status: GnssStatus) {
            lastSign = SystemClock.elapsedRealtime()
            satellites = (0 until status.satelliteCount).count(status::usedInFix)
        }
    }

    /**
     * 系统的定位服务自己重启过的话，登记会悄悄失效。只有连卫星状态都两分钟没动静时才重新登记：
     * 在车库里收不到星是正常的，那时重开一次就要从头找星。
     */
    private val watchdog = object : Runnable {
        override fun run() {
            if (SystemClock.elapsedRealtime() - lastSign > 120_000) {
                unregister()
                register()
            }
            handler.postDelayed(this, 60_000)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
        register()
        handler.postDelayed(watchdog, 60_000)
    }

    override fun onCancel(arguments: Any?) {
        handler.removeCallbacks(watchdog)
        unregister()
        sink = null
    }

    @SuppressLint("MissingPermission")
    private fun register() {
        lastSign = SystemClock.elapsedRealtime()
        try {
            manager.requestLocationUpdates(
                LocationManager.GPS_PROVIDER, 1000L, 0f, listener, Looper.getMainLooper())
            @Suppress("DEPRECATION")
            manager.registerGnssStatusCallback(status)
        } catch (e: SecurityException) {
            sink?.error("permission", "没有定位权限", null)
        } catch (e: IllegalArgumentException) {
            sink?.error("missing", "这台设备没有 GPS", null)
        }
    }

    private fun unregister() {
        manager.removeUpdates(listener)
        manager.unregisterGnssStatusCallback(status)
    }

    private fun toMap(l: Location): Map<String, Any?> {
        val now = SystemClock.elapsedRealtime()
        return mapOf(
            "lat" to l.latitude,
            "lng" to l.longitude,
            "timeMs" to l.time,
            "elapsedMs" to l.elapsedRealtimeNanos.let { if (it > 0) it / 1_000_000 else now },
            "systemBootMs" to System.currentTimeMillis() - now,
            "sleptMs" to AutoRecord.slept(),
            "accuracy" to if (l.hasAccuracy()) l.accuracy.toDouble() else null,
            "altitude" to if (l.hasAltitude()) l.altitude else null,
            "speed" to if (l.hasSpeed()) l.speed.toDouble() else null,
            "heading" to if (l.hasBearing()) l.bearing.toDouble() else null,
            "satellites" to satellites,
        )
    }
}
