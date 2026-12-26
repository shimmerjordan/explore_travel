package com.explorejournal.explore_journal

import android.Manifest
import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.SystemClock
import android.provider.Settings
import androidx.core.content.ContextCompat
import com.pravera.flutter_foreground_task.PreferencesKey
import com.pravera.flutter_foreground_task.models.ForegroundServiceAction
import com.pravera.flutter_foreground_task.models.ForegroundServiceStatus
import com.pravera.flutter_foreground_task.models.ForegroundTaskData
import com.pravera.flutter_foreground_task.service.ForegroundService
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 车机上车就自动开始记录。手机上不启用：Android 10 以后后台本来就不许这样起服务。
 *
 * 车机熄火多半是睡眠，再上车不算开机，收不到开机广播；应用要是在这期间被清掉，就没人把它拉
 * 起来。所以除了几条系统广播，再挂一个 15 分钟一次的定时检查。用的是不唤醒的那种：主机睡着
 * 时不会为它醒（醒一次耗一次蓄电池），醒来时过了点的那次立刻补上。
 */
internal object AutoRecord {
    private const val EVERY_MS = 15 * 60_000L

    /** 停止记录之后主机又睡了这么久，就算下一次用车。 */
    private const val NEXT_DRIVE_MS = 3 * 60_000L

    fun enabled(context: Context) = DevicePrefs(context).run { car && autoRecord != false }

    /** 开机以来一共睡了多久。 */
    fun slept() = SystemClock.elapsedRealtime() - SystemClock.uptimeMillis()

    fun bootCount(context: Context) =
        Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, 0)

    private fun stopped(context: Context) =
        context.getSharedPreferences("auto_record", Context.MODE_PRIVATE)

    /** 要在停服之前调：前台服务插件一停就把启动参数（跑哪段代码、通知怎么写）全清了。 */
    fun markStopped(context: Context) {
        stopped(context).edit()
            .putInt("boot", bootCount(context)).putLong("slept", slept()).apply()
        if (ready(context)) SERVICE_PREFS.forEach { copyPrefs(context, it, "auto_record.$it") }
    }

    private val SERVICE_PREFS = listOf(
        PreferencesKey.FOREGROUND_TASK_OPTIONS_PREFS, PreferencesKey.NOTIFICATION_OPTIONS_PREFS)

    private fun ready(context: Context) = ForegroundTaskData.getData(context).callbackHandle != null

    private fun copyPrefs(context: Context, from: String, to: String) {
        val edit = context.getSharedPreferences(to, Context.MODE_PRIVATE).edit().clear()
        for ((k, v) in context.getSharedPreferences(from, Context.MODE_PRIVATE).all) {
            when (v) {
                is Boolean -> edit.putBoolean(k, v)
                is Int -> edit.putInt(k, v)
                is Long -> edit.putLong(k, v)
                is Float -> edit.putFloat(k, v)
                is String -> edit.putString(k, v)
            }
        }
        edit.commit()
    }

    /** 开关开着，而且这次用车没有手动停过。 */
    fun allowed(context: Context): Boolean {
        if (!enabled(context)) return false
        val p = stopped(context)
        return p.getInt("boot", -1) != bootCount(context) ||
            slept() - p.getLong("slept", 0) > NEXT_DRIVE_MS
    }

    /** 挂上下一次检查；开关关着就撤掉。 */
    fun schedule(context: Context, delayMs: Long = EVERY_MS) {
        val alarms = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val check = PendingIntent.getBroadcast(
            context, 0, Intent(context, AutoRecordReceiver::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        if (enabled(context)) {
            alarms.setAndAllowWhileIdle(
                AlarmManager.ELAPSED_REALTIME, SystemClock.elapsedRealtime() + delayMs, check)
        } else {
            alarms.cancel(check)
        }
    }

    /** 该记而没在记，就把录制服务拉起来。 */
    fun check(context: Context, why: String) {
        if (ForegroundService.isRunningServiceState.value) return
        if (!DevicePrefs(context).recording && !allowed(context)) return
        if (!ready(context)) SERVICE_PREFS.forEach { copyPrefs(context, "auto_record.$it", it) }
        // 从没录过：服务不知道该跑哪段代码，等用户第一次打开应用。
        if (!ready(context)) return
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION)
            != PackageManager.PERMISSION_GRANTED
        ) return log(context, "$why：没有定位权限，没法自动记录")
        try {
            ForegroundServiceStatus.setData(context, ForegroundServiceAction.RESTART)
            ContextCompat.startForegroundService(
                context, Intent(context, ForegroundService::class.java))
            log(context, "$why：自动开始记录")
        } catch (_: IllegalStateException) {
            // Android 12 起后台不许起服务。车机还是 9，但手机也能被手动指定成车机。
            log(context, "$why：系统不让在后台开始记录")
        }
    }

    /** 和 Dart 的 `RecorderLog` 写同一个文件。 */
    fun log(context: Context, text: String) {
        val now = SimpleDateFormat("MM-dd HH:mm:ss", Locale.US).format(Date())
        try {
            File(context.filesDir, "recorder_log.txt").appendText("$now $text\n")
        } catch (_: java.io.IOException) {
        }
    }
}

class AutoRecordReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!AutoRecord.enabled(context)) return
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            "android.intent.action.QUICKBOOT_POWERON",
            Intent.ACTION_MY_PACKAGE_REPLACED -> {
                // 上次就在录的，前台服务插件自己会恢复；一分钟后再看一眼它起没起来。
                AutoRecord.schedule(context, 60_000)
                if (ForegroundServiceStatus.getData(context).isCorrectlyStopped()) {
                    AutoRecord.check(context, "开机")
                }
            }
            else -> {
                AutoRecord.schedule(context)
                AutoRecord.check(
                    context,
                    if (intent.action == Intent.ACTION_TIME_CHANGED) "系统校时" else "定时检查")
            }
        }
    }
}
