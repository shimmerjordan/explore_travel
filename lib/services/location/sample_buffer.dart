import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

/// 定位样本的落盘缓冲，一行一个 JSON。
///
/// 录制服务跑在自己的 isolate 里，界面没开（重启后自动恢复、屏幕关久了）时它发过来的样本
/// 没人收。所以每个样本都先写在这里，界面一侧再整批收进库。突然断电也不丢：写一条落盘一条，
/// 入库成功了才删文件。
class SampleBuffer {
  static File? _cached;

  static Future<File> _file() async {
    if (_cached != null) return _cached!;
    final dir = await getApplicationSupportDirectory();
    return _cached = File(p.join(dir.path, 'pending_track.jsonl'));
  }

  static Future<void> _writing = Future.value();

  /// 追加一条。录制服务每得到一个点就调一次；写不进去也不能把定位回调带崩。
  ///
  /// 排着队写：Dart 的追加是「打开、挪到末尾、写」，一次来几个点时同时写会互相覆盖。
  /// 换行放在前头：断电时写到一半的那行没有换行，放在后头的话新的一行会接在它后面一起作废。
  ///
  /// 打开之后、写进去之前，界面可能正好把文件改名收走，读完就删，这一行跟着没了。所以写完看一眼
  /// 文件还在不在，不在就往新的一份里再写一遍：多写的入库时认得出来，丢了的找不回来。
  static Future<void> append(Map<String, dynamic> sample) =>
      _writing = _writing.then((_) async {
        try {
          final f = await _file();
          do {
            await f.writeAsString('\n${jsonEncode(sample)}',
                mode: FileMode.append, flush: true);
          } while (!await f.exists());
        } catch (_) {}
      });

  /// 把攒下的样本交给 [ingest] 入库。
  ///
  /// 先给文件改名再读，写的一方另起一份，互不影响。[ingest] 抛错或者半路断电时改了名的文件
  /// 还在，下次从它接着来 —— 所以 [ingest] 必须认得出已经入过库的点。
  ///
  /// 界面和录制服务偶尔会同时来收（见 recorder_link.dart）：每次改的名都不一样，谁也不会删掉
  /// 对方刚改好、还没收的那份。
  static Future<void> drain(
      Future<void> Function(List<Map<String, dynamic>>) ingest) async {
    final f = await _file();
    while (true) {
      try {
        if (await f.length() > 0) {
          await f.rename('${f.path}.${const Uuid().v4()}.taken');
        }
      } on PathNotFoundException catch (_) {
        // 没有新的，或者被对方先收走了。
      }
      final taken = await _taken(f);
      if (taken.isEmpty) return;
      for (final t in taken) {
        try {
          // 断电可能在文件里留下乱码。按严格的 UTF-8 读会抛错，从此一个点也收不进来。
          await ingest(_parse(await t.readAsLines(
              encoding: const Utf8Codec(allowMalformed: true))));
          await t.delete();
        } on PathNotFoundException catch (_) {
          // 对方收完删掉了。
        }
      }
    }
  }

  /// 改了名、还没收完的，先写的在前。
  static Future<List<File>> _taken(File f) async {
    final all = [
      await for (final e in f.parent.list())
        if (e is File &&
            e.path.startsWith(f.path) &&
            e.path.endsWith('.taken'))
          (file: e, at: (await e.stat()).modified),
    ]..sort((a, b) => a.at.compareTo(b.at));
    return [for (final t in all) t.file];
  }

  static List<Map<String, dynamic>> _parse(List<String> lines) {
    final out = <Map<String, dynamic>>[];
    for (final line in lines) {
      // 断电时写到一半的那一行解析不了，跳过它，别的行还是好的。
      try {
        final m = jsonDecode(line);
        if (m is Map<String, dynamic> &&
            m['lat'] is num &&
            m['lng'] is num &&
            m['timeMs'] is num) {
          out.add(m);
        }
      } catch (_) {}
    }
    return out;
  }
}
