import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'bounded_log.dart';

/// 没人接住的错误，记在本机。控制台里的几分钟就冲没了，车机更是接不了线；记下来，过后导出日志
/// 还查得到。
abstract final class ErrorLog {
  static final _log = BoundedLog('error_log.txt');
  static final _last = <String, DateTime>{};

  static void add(Object error, StackTrace? stack) {
    if (!isNews('$error', DateTime.now())) return;
    final where = '${stack ?? ''}'.trim().split('\n').take(12).join('\n  ');
    unawaited(_log.add('$error${where.isEmpty ? '' : '\n  $where'}'));
  }

  static Future<String> text() => _log.text();

  /// 画每一帧都出的错一秒能来六十个，同样的一分钟只记一次。
  @visibleForTesting
  static bool isNews(String error, DateTime now) {
    final last = _last[error];
    if (last != null && now.difference(last).inSeconds < 60) return false;
    if (_last.length > 50) _last.clear();
    _last[error] = now;
    return true;
  }
}
