import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show debugPrint;

import '../../data/db/database.dart';
import 'sync_net.dart' show throwIfCancelled;
import 'sync_storage.dart';

/// 云端总目录 `.ej_index.json`：每个文件现在是什么内容。
///
/// 有了它，看一个文件就知道哪些变过，不用挨个去问。它只是线索，文件本身才算数：先传
/// 文件、后写目录，中途断了最多是目录旧了，下次对一遍就补上。
///
/// 值是 `2:<内容指纹>[:<改之前的指纹>]`，说不准是哪一份时是 `2:?`；没有这个前缀的是旧版
/// App 写的（压缩包的 MD5），或者目录丢了、列文件重建出来的（`?`），都要读过文件才算数。
class SyncIndex {
  SyncIndex(this._db, this._storage);

  static const fileName = '.ej_index.json';

  /// [parent] 是写的人动手之前已经并进来的那一份的指纹。
  static String valueOf(String fingerprint, {String? parent}) =>
      '2:$fingerprint${parent == null ? '' : ':$parent'}';
  static bool isCurrent(String value) => value.startsWith('2:');
  static String? printOf(String? value) => _part(value, 1);
  static String? parentOf(String? value) => _part(value, 2);

  static String? _part(String? value, int i) {
    if (value == null || !isCurrent(value)) return null;
    final parts = value.split(':');
    return i < parts.length ? parts[i] : null;
  }

  final AppDb _db;
  final SyncStorage _storage;

  Map<String, String> _entries = {};

  /// 云端的总目录上次是什么样，用来认出别的设备这期间改过哪些。
  Map<String, String> _remote = const {};

  /// 还没写上去的改动；null = 去掉这一项。
  final Map<String, String?> _pending = {};

  /// 我们记的 [mine] 和别的设备这期间写上去的 [theirs]，哪个才是文件现在的样子。盖错了，
  /// 那台设备传的内容就没有人知道要来拿。
  static String? _latest(String? mine, String? theirs) {
    if (theirs != null && !isCurrent(theirs)) return theirs;
    final m = printOf(mine), t = printOf(theirs);
    if (m != null && t != null) {
      if (t == m || t == parentOf(mine)) return mine;
      if (m == parentOf(theirs)) return theirs;
    }
    return '2:?';
  }

  String get _cacheKey => _cacheKeyOf(_storage);
  static String _cacheKeyOf(SyncStorage storage) => 'sync_index:${storage.id}';

  static Future<void> forget(AppDb db, SyncStorage storage) =>
      db.writeMeta(_cacheKeyOf(storage), null);

  String? operator [](String file) => _entries[file];
  Iterable<String> get files => _entries.keys;
  bool get isEmpty => _entries.isEmpty;

  void operator []=(String file, String? value) {
    if (_entries[file] == value) return;
    _apply(file, value);
    _pending[file] = value;
  }

  void _apply(String file, String? value) {
    if (value == null) {
      _entries.remove(file);
    } else {
      _entries[file] = value;
    }
  }

  Future<void> load({CancelToken? cancelToken}) async {
    final (_, entries) = await _read(cancelToken);
    if (entries != null) {
      _remote = entries;
      _entries = Map.of(entries);
    } else {
      await _rebuild(cancelToken);
    }
  }

  /// 总目录没了或坏了，不能当成云端是空的：照着实际的文件重建一份。
  Future<void> _rebuild(CancelToken? cancelToken) async {
    Future<List<SyncEntry>> list(String dir) async =>
        (await _storage.listSyncDir(dir, cancelToken: cancelToken))?.entries ??
        const [];
    final root = await list('');
    for (final top in root) {
      if (top.name.startsWith('.')) continue;
      if (!top.isDir) {
        this[top.name] = '?';
        continue;
      }
      for (final e in await list(top.name)) {
        final path = '${top.name}/${e.name}';
        if (!e.isDir) {
          this[path] = '?';
          continue;
        }
        for (final f in await list(path)) {
          if (!f.isDir) this['$path/${f.name}'] = '?';
        }
      }
    }
    if (root.isNotEmpty) {
      debugPrint('[Sync] index missing — rebuilt ${_entries.length} entries');
    }
  }

  /// 读云端的总目录，返回（版本标签，内容）；没有或者坏了时内容是 null。
  Future<(String, Map<String, String>?)> _read(CancelToken? cancelToken) async {
    // 本机留一份上次的，没变时只花一个来回、不传内容。
    Map<String, dynamic>? cached;
    try {
      final raw = await _db.readMeta(_cacheKey);
      if (raw != null) cached = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {}
    final file = await _storage.getSyncFile(fileName,
        knownTag: cached?['tag'] as String?, cancelToken: cancelToken);
    if (file == null) return ('', null);
    try {
      final json = file.bytes == null
          ? cached!['entries']
          : jsonDecode(utf8.decode(file.bytes!));
      final entries =
          (json as Map<String, dynamic>).map((k, v) => MapEntry(k, '$v'));
      if (file.bytes != null) await _cache(file.tag, entries);
      return (file.tag, entries);
    } catch (e) {
      debugPrint('[Sync] index unreadable: $e');
      return (file.tag, null);
    }
  }

  Future<void> _cache(String tag, Map<String, String> entries) => _db.writeMeta(
      _cacheKey, jsonEncode({'tag': tag, 'entries': entries}));

  Future<void>? _flushing;

  /// 把攒下的改动写上去；没有改动就什么都不做。
  Future<void> flush({CancelToken? cancelToken}) => _flushing ??=
      _flush(cancelToken).whenComplete(() => _flushing = null);

  Future<void> _flush(CancelToken? cancelToken) async {
    // 上次条件写没通过时用的标签；重读之后还是它，说明服务器根本不会比。
    String? refused;
    for (var attempt = 1; _pending.isNotEmpty; attempt++) {
      throwIfCancelled(cancelToken);
      // 写之前再看一眼：别的设备这会儿可能也写过，把我们的改动叠到最新的那份上。
      // 不少服务器不认条件写，全靠这一步。
      final (tag, latest) = await _read(cancelToken);
      if (latest != null) {
        _pending.updateAll((f, mine) =>
            latest[f] == _remote[f] || latest[f] == mine
                ? mine
                : _latest(mine, latest[f]));
        _remote = latest;
        _entries = Map.of(latest);
      }
      _pending.forEach(_apply);
      final mine = Map.of(_pending);
      final entries = Map.of(_entries);
      final String written;
      try {
        written = await _storage.putSyncFile(
          fileName,
          utf8.encode(jsonEncode(entries)),
          ifMatch: tag.isEmpty || tag == refused ? null : tag,
          ifAbsent: latest == null && tag.isEmpty && refused == null,
          cancelToken: cancelToken,
        );
      } on SyncConflict {
        if (attempt >= 4) rethrow;
        refused = tag;
        continue;
      }
      // 上传期间又记下的改动留给下一次。
      mine.forEach((k, v) {
        if (_pending[k] == v) _pending.remove(k);
      });
      _remote = entries;
      await _cache(written, entries);
      return;
    }
  }
}
