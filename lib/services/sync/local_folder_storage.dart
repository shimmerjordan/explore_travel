import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:path/path.dart' as p;

import 'sync_storage.dart';

/// 本机文件夹当作同步存储，目录结构与云端完全一样。
///
/// 两个用处：「导出到本地文件夹 → 从本地文件夹导入」与云同步走同一段代码，没有网络、
/// 没有第二台设备也能复现同步问题；以及与放在本机文件夹里的世界迷雾数据互通。
class LocalFolderStorage implements SyncStorage {
  /// Absolute path to the sync-root directory.
  final String root;
  LocalFolderStorage(this.root);

  @override
  String get id => 'dir:$root';

  String _path(String rel) {
    final parts = rel.split('/');
    // 相对路径来自文件夹里的索引，别让一份动过手脚的索引指到文件夹外面去。
    if (parts.contains('..')) throw ArgumentError('同步文件夹里的索引有问题：$rel');
    return p.join(root, p.joinAll(parts));
  }

  static String _tagOf(FileStat s) =>
      '${s.modified.millisecondsSinceEpoch}-${s.size}';

  Future<String?> _currentTag(File f) async {
    final s = await f.stat();
    return s.type == FileSystemEntityType.file ? _tagOf(s) : null;
  }

  @override
  Future<String> putSyncFile(String rel, List<int> bytes,
      {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken}) async {
    final f = File(_path(rel));
    final now = await _currentTag(f);
    if (ifAbsent && now != null) throw SyncConflict(rel);
    if (ifMatch != null && ifMatch != now) throw SyncConflict(rel);
    await f.parent.create(recursive: true);
    // 先写到旁边再改名：写到一半断电、拔卡，原来的文件还是完整的。
    final part = File(p.join(f.parent.path, '.${p.basename(f.path)}.part'));
    try {
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(f.path);
    } catch (_) {
      if (await part.exists()) await part.delete();
      rethrow;
    }
    return await _currentTag(f) ?? '';
  }

  @override
  Future<SyncFile?> getSyncFile(String rel,
      {String? knownTag, CancelToken? cancelToken}) async {
    final f = File(_path(rel));
    final tag = await _currentTag(f);
    if (tag == null) return null;
    return SyncFile(tag == knownTag ? null : await f.readAsBytes(), tag);
  }

  @override
  Future<void> deleteSyncFile(String rel, {CancelToken? cancelToken}) async {
    final path = _path(rel);
    final type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      await File(path).delete();
    }
  }

  @override
  Future<SyncListing?> listSyncDir(String dir,
      {String? cursor, CancelToken? cancelToken}) async {
    final d = Directory(dir.isEmpty ? root : _path(dir));
    if (!await d.exists()) return null;
    final entries = <SyncEntry>[];
    await for (final e in d.list(followLinks: false)) {
      final s = await e.stat();
      entries.add(SyncEntry(
        p.basename(e.path),
        size: s.size,
        tag: _tagOf(s),
        isDir: s.type == FileSystemEntityType.directory,
      ));
    }
    return SyncListing(entries);
  }
}
