import 'dart:async';

import '../debug/bounded_log.dart';

/// 互联大事记：和谁配对、什么时候连上和断开、同步了什么、为什么没成。
abstract final class LinkLog {
  static final _log = BoundedLog('link_log.txt');

  static void add(String text) => unawaited(_log.add(text));
  static Future<String> text() => _log.text();
}
