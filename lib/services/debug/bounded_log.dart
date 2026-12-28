import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 存在本机的一份大事记，一行一件，写满了就砍掉旧的一半。车机上看不了系统日志，出了问题只能
/// 靠它回头查。只记事件：不记位置，不记密码。
class BoundedLog {
  BoundedLog(this.name);
  final String name;

  static const _maxBytes = 32 * 1024;

  Future<File> _file() async =>
      File(p.join((await getApplicationSupportDirectory()).path, name));

  Future<void> _writing = Future.value();

  Future<void> add(String text) => _writing = _writing.then((_) => _write(text));

  /// 断电会在文件里留下乱码，按严格的 UTF-8 读就再也读不出来了。
  static Future<List<String>> _lines(File f) =>
      f.readAsLines(encoding: const Utf8Codec(allowMalformed: true));

  Future<void> _write(String text) async {
    try {
      final f = await _file();
      if (await f.exists() && await f.length() > _maxBytes) {
        final lines = await _lines(f);
        await f.writeAsString(
            '${lines.sublist(lines.length ~/ 2).join('\n')}\n');
      }
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      await f.writeAsString(
          '${two(now.month)}-${two(now.day)} '
          '${two(now.hour)}:${two(now.minute)}:${two(now.second)} $text\n',
          mode: FileMode.append,
          flush: true);
    } catch (_) {}
  }

  /// 整份，旧的在前。
  Future<String> text() async => (await read(max: 1 << 20)).reversed.join('\n');

  /// 最近的若干行，新的在前。这边刚记下、还在写的也算。
  Future<List<String>> read({int max = 200}) async {
    await _writing;
    try {
      final lines = await _lines(await _file());
      return lines.reversed.where((l) => l.isNotEmpty).take(max).toList();
    } catch (_) {
      return const [];
    }
  }
}
