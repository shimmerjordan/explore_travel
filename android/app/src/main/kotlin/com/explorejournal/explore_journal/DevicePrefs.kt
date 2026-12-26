package com.explorejournal.explore_journal

import android.content.Context

/**
 * 只属于这台设备的设置。写入方是 Dart 的 `device_controller.dart`（shared_preferences 把键加上
 * `flutter.` 前缀存在同一个文件里），这里在 Dart 还没跑起来的时候读。
 */
internal class DevicePrefs(context: Context) {
    private val prefs =
        context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)

    /** Dart 判断出来的结论：这是不是车机。 */
    val car get() = prefs.getBoolean("flutter.device.car", false)

    /** 用户自己指定的类型，`car` / `phone`；空表示自动。 */
    val type: String? get() = prefs.getString("flutter.device.type", null)
    val uiPercent get() = prefs.getLong("flutter.device.ui_percent", 100).toInt()
    val autoRecord: Boolean?
        get() = AUTO_RECORD.let { if (prefs.contains(it)) prefs.getBoolean(it, true) else null }
    val gcj02 get() = prefs.getBoolean("flutter.device.gcj02", false)

    /** 录制标志位，见 `background_task.dart` 的 `_kRecordingFlagKey`。 */
    val recording
        get() = prefs.getBoolean(
            "flutter.com.pravera.flutter_foreground_task.prefs.recording_active", false)

    private companion object {
        const val AUTO_RECORD = "flutter.device.auto_record"
    }
}
