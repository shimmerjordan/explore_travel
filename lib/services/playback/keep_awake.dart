import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 放回放、导视频的时候别让屏幕自己熄灭：熄了就没有下一帧，导出会停在半路。
abstract final class KeepAwake {
  static const _channel = MethodChannel('explorejournal/screen');

  static Future<void> hold(bool on) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('keepOn', on);
    } on MissingPluginException catch (_) {
    } on PlatformException catch (_) {}
  }
}
