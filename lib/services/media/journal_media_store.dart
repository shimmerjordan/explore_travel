import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 手账照片的长期存放处：`documents/journal_media/`。
///
/// 选照片拿到的是应用缓存里的副本，系统随时会清；搬到这里才在系统备份范围内，覆盖安装也不丢。
/// 文件名取内容的指纹，同一张选两次只存一份、只传一次。
abstract final class JournalMediaStore {
  static Future<Directory> dir() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory(p.join(docs.path, 'journal_media')).create();
  }

  /// 存一份，返回新路径。存不进去（没空间、源文件没了）就返回原路径：缓存里那份眼下还能看，
  /// 启动时会再试着搬一次。
  static Future<String> persist(String srcPath) async {
    if (kIsWeb) return srcPath;
    try {
      final d = await dir();
      final src = File(srcPath);
      if (p.isWithin(d.path, srcPath) || !await src.exists()) return srcPath;
      final name = '${await sha1.bind(src.openRead()).first}'
          '${p.extension(srcPath).toLowerCase()}';
      final kept = File(p.join(d.path, name));
      if (await kept.exists() && await kept.length() == await src.length()) {
        // 清理按「多久没动过」判断，重新选中的要从现在算起。
        await kept.setLastModified(DateTime.now());
      } else {
        // 先写到旁边、落了盘再改名：写到一半断电，不能留下一个名字正确、内容残缺的文件。
        final part = await src.copy('${kept.path}.part');
        final disk = await part.open(mode: FileMode.append);
        await disk.flush();
        await disk.close();
        await part.rename(kept.path);
      }
      return kept.path;
    } catch (e) {
      debugPrint('[JournalMediaStore] 没能存下照片：$e');
      return srcPath;
    }
  }

  /// 把备份里带来的一张放回去，[name] 是原来的文件名。本机已经有的不动。
  static Future<void> restore(String name, List<int> bytes) async {
    if (name.isEmpty || name != p.basename(name) || name.startsWith('.')) {
      throw ArgumentError.value(name, 'name', '不是一个文件名');
    }
    final kept = File(p.join((await dir()).path, name));
    if (await kept.exists()) return;
    final part = File('${kept.path}.part');
    await part.writeAsBytes(bytes, flush: true);
    await part.rename(kept.path);
  }

  /// [stored] 现在在本机的哪里；不在这台设备上返回 null。
  ///
  /// 存的是绝对路径，换设备恢复之后应用目录会变，所以按文件名再找一次。
  static Future<String?> find(String stored) async {
    if (kIsWeb) return null;
    if (await File(stored).exists()) return stored;
    final kept = p.join((await dir()).path, p.basename(stored));
    return await File(kept).exists() ? kept : null;
  }
}
