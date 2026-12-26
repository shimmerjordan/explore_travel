package com.explorejournal.explore_journal

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Process
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.pravera.flutter_foreground_task.models.ForegroundServiceAction
import com.pravera.flutter_foreground_task.models.ForegroundServiceStatus

/**
 * 录制服务起不来时收场。
 *
 * Android 14 起，定位权限被收回了，或者只给了「使用期间」而应用不在前台，起定位类的前台服务会
 * 直接抛异常。录着的时候改了权限、更新了应用、重启了手机，都会走到这里。前台服务插件没接住，
 * 系统就把服务一次次拉起来、一次次崩，弹「屡次停止运行」。插件的类不让继承，只能在最外面接：
 * 记成已停、安静退出，再发一条通知。录制标志位还留着，点开应用就接着记。
 */
internal object RecorderGuard {
    private const val SERVICE = "com.pravera.flutter_foreground_task.service."
    private const val NOTICE = 1001
    private const val CHANNEL = "explore_journal_notice"

    fun install(context: Context) {
        val system = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, e ->
            // 起服务、收广播、超时没露面，系统给的异常里都写着是哪个组件。
            if (SERVICE in e.message.orEmpty()) {
                runCatching { giveUp(context, e) }
                Process.killProcess(Process.myPid())
            } else {
                system?.uncaughtException(thread, e)
            }
        }
    }

    private fun giveUp(context: Context, e: Throwable) {
        // 收拾上一次的时候还会再来一回（系统嫌服务没露面就停了），不重复提醒。
        if (ForegroundServiceStatus.getData(context).isCorrectlyStopped()) return
        ForegroundServiceStatus.setData(context, ForegroundServiceAction.API_STOP)
        AutoRecord.log(context, "录制服务起不来：${(e.cause ?: e).javaClass.simpleName}")
        remind(context)
    }

    private fun located(context: Context) = listOf(
        Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION,
    ).any { ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED }

    private fun remind(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(NotificationChannel(
                CHANNEL, "记录中断提醒", NotificationManager.IMPORTANCE_DEFAULT))
        }
        val open = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        manager.notify(NOTICE, NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_record)
            .setContentTitle("轨迹没有在记了")
            .setContentText(
                if (located(context)) "系统不许它在后台自己接上，点开接着记"
                else "定位权限被关掉了，点开重新允许")
            .setContentIntent(PendingIntent.getActivity(
                context, NOTICE, open,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            .setAutoCancel(true)
            .build())
    }

    /** 应用打开了，提醒就没用了。 */
    fun clear(context: Context) =
        context.getSystemService(NotificationManager::class.java).cancel(NOTICE)
}
