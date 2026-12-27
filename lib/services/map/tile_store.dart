import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 一张底图下载后多久算旧。高德和谷歌都只给 `max-age=3600`，照它来的话每小时把
/// 看过的地方重下一遍；道路和楼不会一小时一变。
///
/// 旧了不等于不能用：先把旧图画出来，再在后台换新；没网时旧图照常显示。
const Duration kTileFreshFor = Duration(days: 60);

/// 底图的磁盘缓存：`<缓存目录>/explore_map_tiles` 下一张图一个文件，看过的地方断网也能看。
///
/// 不用数据库记索引。从前用的通用图片缓存每存取一张要在数据库里走三趟，几百张图排在同
/// 一条线程上，手机上比下载本身还慢；系统清掉缓存目录之后，索引还留着几兆的空记录。
/// 现在网址的哈希就是文件名，文件的修改时间就是下载时间。
///
/// 网页版没有它，由浏览器自己缓存。
class TileStore {
  TileStore([Future<Directory> Function()? open])
      : _open = open ?? _defaultFolder;

  /// 看过的最多留这么久。
  static const Duration keepFor = Duration(days: 365);

  final Future<Directory> Function() _open;
  late final Future<Directory> _folder = _open();

  static Future<Directory> _defaultFolder() async => Directory(
      p.join((await getTemporaryDirectory()).path, 'explore_map_tiles'));

  Future<File> _file(String url) async {
    final name = sha1.convert(utf8.encode(url)).toString();
    // 十万个文件放在一个目录里会拖慢查找，按头两位分成 256 份。
    return File(p.join((await _folder).path, name.substring(0, 2), name));
  }

  /// 存过的那张图，以及还算不算新；没存过、存坏了都是 null。
  Future<({Uint8List bytes, bool fresh})?> read(String url) async {
    final file = await _file(url);
    try {
      final (bytes, at) = await (file.readAsBytes(), file.lastModified()).wait;
      if (!isTileImage(bytes)) return null;
      return (
        bytes: bytes,
        fresh: DateTime.now().difference(at) < kTileFreshFor
      );
    } on ParallelWaitError {
      return null; // 没有这个文件
    }
  }

  /// 存一张。存不进去（空间满了、目录刚被清掉）只是下次要重下，不影响显示。
  Future<void> write(String url, Uint8List bytes) async {
    try {
      final file = await _file(url);
      // 先写到旁边再改名，读的人不会看到写了一半的图。
      final part = File('${file.path}.part');
      await file.parent.create(recursive: true);
      await part.writeAsBytes(bytes);
      await part.rename(file.path);
    } on Exception catch (e) {
      debugPrint('[TILE] 存不下来：$e');
    }
  }

  /// 丢掉一张解不开的图。
  Future<void> remove(String url) async {
    try {
      await (await _file(url)).delete();
    } on Exception {
      // 本来就没有。
    }
  }

  /// 全清掉。
  Future<void> clear() async {
    final folder = await _folder;
    if (!await folder.exists()) return;
    // 这时可能正好有图下完往里写，边写边删会报“目录不空”。先整个挪开，再慢慢删。
    final aside = await folder.parent.createTemp('explore_map_tiles_old');
    await folder.rename(p.join(aside.path, 'tiles'));
    await aside.delete(recursive: true);
  }

  /// 清掉放了一年以上的、超出 [keep] 张的，以及旧版缓存留下的。每天最多做一次；几万个文件
  /// 要翻一会儿，放到后台线程。
  Future<void> tidy({int keep = 100000}) async {
    try {
      final folder = (await _folder).path;
      final support = (await getApplicationSupportDirectory()).path;
      await Isolate.run(() => _tidy(folder, support, keep));
    } on Exception catch (e) {
      debugPrint('[TILE] 没整理成：$e');
    }
  }

  static void _tidy(String folder, String support, int keep) {
    if (!Directory(folder).existsSync()) return;
    final now = DateTime.now();
    final done = File(p.join(folder, 'tidied'));
    if (done.existsSync() &&
        now.difference(done.lastModifiedSync()).abs() <
            const Duration(days: 1)) {
      return;
    }
    done.writeAsStringSync('');
    // 旧版的索引库。它认的图用的是另一套文件名，这里不认，留着只占地方。
    for (final suffix in ['', '-journal', '-wal', '-shm']) {
      _delete(File(p.join(support, 'explore_map_tiles.db$suffix')));
    }
    final kept = <(DateTime, File)>[];
    for (final e in Directory(folder).listSync(recursive: true)) {
      if (e is! File || e.path == done.path) continue;
      final at = e.statSync().modified, age = now.difference(at);
      final ours = p.basename(p.dirname(e.path)).length == 2;
      final half = e.path.endsWith('.part') && age > const Duration(days: 1);
      if (!ours || half || age > keepFor) {
        _delete(e);
      } else {
        kept.add((at, e));
      }
    }
    if (kept.length <= keep) return;
    kept.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (_, file) in kept.take(kept.length - keep)) {
      _delete(file);
    }
  }

  /// 翻到一半，别处可能刚好把它改了名或者删了。
  static void _delete(File file) {
    try {
      file.deleteSync();
    } on FileSystemException {
      // 已经不在了。
    }
  }
}

/// [bytes] 开头像不像一张图（PNG、JPEG、GIF、WebP）。
///
/// 车机熄火是直接断电，刚存的文件可能名字在、内容是空的或全是零；连上要登录的热点时，
/// 不加密的地址回来的是登录网页。这两种都不能当底图留着，否则那一格要空上两个月。
bool isTileImage(Uint8List bytes) {
  if (bytes.length < 12) return false;
  return switch ((bytes[0], bytes[1])) {
    (0x89, 0x50) || (0xFF, 0xD8) || (0x47, 0x49) || (0x52, 0x49) => true,
    _ => false,
  };
}

/// [bytes] 是不是高德的占位图：那里没有地图，它不报错，照样给一张。
///
/// 国外从第 10 级起（卫星图第 8 级起）全是这样，国内的戈壁、深山里也有。标准地图是一整片
/// 米色，卫星图上的“此区域无卫星图”淡得看不见，再罩上迷雾，都像是卡住了。
bool isNoMapTile(Uint8List bytes) => switch (bytes.length) {
      179 => bytes[101] == 0xFC, // 是蓝色的话，那是海
      4235 => bytes[0] == 0x89, // 真的卫星图都是 JPEG
      _ => false,
    };
