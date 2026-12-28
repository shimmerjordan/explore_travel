import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'device_profile.dart';

/// 和原生一侧（DeviceChannel.kt）说话的地方。界面与录制服务两个 isolate 都能用；别的平台没有
/// 这条通道，问什么都当「没有」。
abstract final class DeviceBridge {
  static const _channel = MethodChannel('explorejournal/device');

  static Future<T?> _call<T>(String method, [Object? arg]) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
    try {
      return await _channel.invokeMethod<T>(method, arg);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      debugPrint('[Device] $method failed: $e');
      return null;
    }
  }

  /// 重建界面，让新的界面大小生效，重建后停在 [route]。录制服务不受影响。返回是否真的
  /// 会重建；会的话这个 isolate 马上就没了。
  static Future<bool> relaunch(String route) async =>
      await _call<bool>('relaunch', route) ?? false;

  /// 现在能不能自动开始记录：开关开着，而且这次用车没有手动停过。
  static Future<bool> mayAutoRecord() async =>
      await _call<bool>('mayAutoRecord') ?? false;

  /// 用户手动停止了记录。下次上车之前不再自动开始。
  static Future<void> markStopped() => _call<void>('markStopped');

  /// 自动记录的开关变了，原生据此挂上或撤掉定时检查。
  static Future<void> autoRecordChanged() => _call<void>('autoRecordChanged');

  /// 界面是从启动参数里拿到它的，录制服务没有启动参数，得来问。
  static Future<DeviceProfile> profile() async =>
      DeviceProfile.parse([await _call<String>('facts') ?? '']).profile;

  /// 诊断用的现状快照。
  static Future<Map<String, dynamic>> info() async =>
      Map<String, dynamic>.from(await _call<Map<Object?, Object?>>('info') ?? {});
}
