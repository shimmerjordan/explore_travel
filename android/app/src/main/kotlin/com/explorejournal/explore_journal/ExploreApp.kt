package com.explorejournal.explore_journal

import android.app.Application
import com.pravera.flutter_foreground_task.FlutterForegroundTaskLifecycleListener
import com.pravera.flutter_foreground_task.FlutterForegroundTaskPlugin
import com.pravera.flutter_foreground_task.FlutterForegroundTaskStarter
import io.flutter.embedding.engine.FlutterEngine

class ExploreApp : Application() {
    override fun onCreate() {
        super.onCreate()
        RecorderGuard.install(this)
        // 录制服务有自己的引擎，开机自动拉起时界面从没建过，所以得在这里登记。
        FlutterForegroundTaskPlugin.addTaskLifecycleListener(
            object : FlutterForegroundTaskLifecycleListener {
                private var detach: (() -> Unit)? = null

                override fun onEngineCreate(flutterEngine: FlutterEngine?) {
                    detach = flutterEngine?.let { DeviceChannel.attach(it, this@ExploreApp) }
                }

                override fun onTaskStart(starter: FlutterForegroundTaskStarter) {}
                override fun onTaskRepeatEvent() {}
                override fun onTaskDestroy() {}
                override fun onEngineWillDestroy() {
                    detach?.invoke()
                }
            })
        if (AutoRecord.enabled(this)) AutoRecord.schedule(this)
    }
}
