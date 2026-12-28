import '../debug/bounded_log.dart';

/// 录制大事记：什么时候起来的、为什么起来、睡过没有、丢星多久。漏录时靠它回头查。
///
/// 原生的 AutoRecord.kt 也往同一个文件里写。
abstract final class RecorderLog {
  static final _log = BoundedLog('recorder_log.txt');

  static Future<void> add(String text) => _log.add(text);
  static Future<List<String>> read({int max = 200}) => _log.read(max: max);
  static Future<String> text() => _log.text();
}
