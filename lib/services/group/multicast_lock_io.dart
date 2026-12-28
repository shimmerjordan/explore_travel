import 'dart:io';

import 'package:flutter/services.dart';

/// 安卓为了省电默认把组播包挡在 Wi-Fi 芯片外，要收到别人的广播得先拿这把锁。
/// 别的平台没有这回事，什么也不做。拿着它很费电，手机上只在前台拿。
class MulticastLock {
  static const _channel = MethodChannel('explorejournal/multicast_lock');
  static final _users = <Object>{};

  /// [user] 要用时、用完时各说一声。组队和互联可能同时在用，都用完了才放手。
  static Future<void> hold(Object user, bool on) async {
    if (!Platform.isAndroid) return;
    on ? _users.add(user) : _users.remove(user);
    try {
      await _channel.invokeMethod<Object?>(_users.isEmpty ? 'release' : 'acquire');
    } on PlatformException catch (_) {
      // 拿不到只是发现队友慢一点，还有扫描和手动填地址。
    } on MissingPluginException catch (_) {}
  }
}
