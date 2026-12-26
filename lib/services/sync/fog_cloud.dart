import 'dart:async';
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import '../../data/db/database.dart';
import '../fog/fog_cells.dart';
import '../fog/fog_engine.dart';
import '../fog/fog_merge.dart';
import '../fog/fog_migration.dart';
import '../fog/fow_compat.dart';
import 'sync_index.dart';
import 'sync_net.dart';
import 'sync_storage.dart';

/// 自家云里的迷雾：每个图层一个目录 `fow/<图层 uuid>/`，里面就是世界迷雾的瓦片文件，
/// 擦除记录另放在 `fogindex.zip`。
///
/// 每个文件单独合并、单独记进度（[FogSyncBases]）：没变过的一个字节都不传，断在哪儿
/// 下次就从哪儿接着来。擦除记录总是先于迷雾上传、先于迷雾合并 —— 别的设备看到格子少了
/// 的时候，手里必须已经有证据，否则会当成意外给补回来。
class FogCloud {
  FogCloud({
    required this.db,
    required this.storage,
    required this.index,
    required this.push,
    this.onProgress,
    this.cancelToken,
  });

  final AppDb db;
  final SyncStorage storage;
  final SyncIndex index;

  /// false = 只拉取，绝不写云端。
  final bool push;
  final void Function(int done, int total)? onProgress;
  final CancelToken? cancelToken;

  static const erasesFile = 'fogindex.zip';

  int uploaded = 0, deleted = 0, unchanged = 0;

  /// 本机被改写的块数。
  int changedBlocks = 0;

  /// 总目录里有、却下载不到完整内容的文件数。本机有这些内容的已经重新传好，不算在内。
  int broken = 0;

  Map<String, int> _layers = {};
  int? _defaultLayer;

  /// 云端的擦除记录与旧布局附带的每块时间，按图层 uuid。
  Map<String, Map<int, FogEraseMark>> _erases = {};
  Map<String, Map<int, DateTime>> _times = {};
  String _erasesTag = '';

  /// 旧版 App 写的粗瓦片，按图层攒齐了一起还原成细线。
  final Map<String, List<_Tile>> _fat = {};

  int _done = 0, _total = 0;
  final _sinceFlush = Stopwatch();

  Future<void> run() async {
    await _loadLayers();
    final dead = (await db.tombstonedUuids('track_layers'))
      ..removeAll(_layers.keys);

    final known = _unpack((await _load(storage.id, erasesFile))?.content);
    await dropRelitErases(db, {
      for (final MapEntry(:key, :value) in known.erases.entries)
        if (_layers[key] case final layer?) layer: value,
    });
    await _pullErases();
    if (push) await _pushErases();

    _sinceFlush.start();
    final done = await _rescue(dead);
    final tiles = await _plan(dead);
    await _each(tiles, (t) => t.foreign ? _adopt(t) : _sync(t));
    await _thinFat();
    if (!push) return;

    // 擦过又走亮的格子刚从擦除记录里划掉，云端那份也要跟着改。
    await _pushErases();
    for (final uuid in done) {
      await _deleteLayer(uuid);
    }
    await _forget(storage.id, _legacyErases);
  }

  /// 把所有迷雾文件原样下载回来，不动本机，也不写云端。
  Future<Map<String, SyncFile>> download() async {
    await _loadLayers();
    final files = <String, SyncFile>{};
    await _each(_cloudTiles(const {}).values.toList(), (t) async {
      final file =
          await storage.getSyncFile(t.file, cancelToken: cancelToken);
      try {
        if (file == null) throw const FormatException('missing');
        parseFowTile(t.name, file.bytes!);
        files[t.file] = file;
      } on FormatException {
        broken++;
      }
    });
    return files;
  }

  /// [download] 拿到的已经整个导入本机了，记成同步过的，下次不用再下一遍。
  Future<void> remember(Map<String, SyncFile> files) async {
    await _loadLayers();
    for (final t in _cloudTiles(const {}).values) {
      final file = files[t.file];
      if (file == null || parseFowTile(t.name, file.bytes!).fat) continue;
      await _save(t.target, t.name,
          value: index[t.file]!,
          etag: file.tag,
          content: t.foreign ? Uint8List(0) : file.bytes!);
    }
  }

  /// 忘掉在这个位置的迷雾进度。
  static Future<void> forget(AppDb db, SyncStorage storage) =>
      (db.delete(db.fogSyncBases)
            ..where((b) =>
                b.target.equals(storage.id) |
                (b.target.isBiggerThanValue('${storage.id}/') &
                    b.target.isSmallerThanValue('${storage.id}0'))))
          .go();

  Future<void> _loadLayers() async {
    final layers = await db.allLayers();
    _layers = {
      for (final l in layers)
        if (l.uuid.isNotEmpty) l.uuid: l.id,
    };
    for (final l in layers) {
      if (_defaultLayer == null || l.id < _defaultLayer!) _defaultLayer = l.id;
    }
  }

  /// 并行处理一批，边做边报进度；总目录隔一阵写一次，断了也不至于从头来。
  Future<void> _each(List<_Tile> tiles, Future<void> Function(_Tile) fn) {
    _total += tiles.length;
    onProgress?.call(_done, _total);
    return forEachParallel(tiles, cancelToken: cancelToken, (t) async {
      await fn(t);
      _done++;
      onProgress?.call(_done, _total);
      if (push && (_done % 50 == 0 || _sinceFlush.elapsed.inSeconds >= 15)) {
        _sinceFlush.reset();
        await index.flush(cancelToken: cancelToken);
      }
    });
  }

  // ─── 要处理哪些 ─────────────────────────────────────────────────────────

  /// 总目录里的迷雾文件；[dead] 是本机删掉的图层，不要了。
  Map<String, _Tile> _cloudTiles(Set<String> dead) {
    final tiles = <String, _Tile>{};
    for (final file in index.files) {
      final parts = file.split('/');
      if (parts.length != 3 || parts[0] != 'fow') continue;
      final id = filenameToTile(parts[2])?.id;
      if (id == null || dead.contains(parts[1])) continue;
      final own = _layers[parts[1]];
      final layer = own ?? _defaultLayer;
      if (layer == null) continue;
      tiles[file] =
          _Tile(storage.id, parts[1], id, layer, foreign: own == null);
    }
    return tiles;
  }

  Future<List<_Tile>> _plan(Set<String> dead) async {
    final signatures = await fogSignatures(db);
    final progress = <(String, String), _Progress>{};
    // 主键范围扫描：'0' 是 '/' 的下一个字符。
    for (final r in await db.customSelect(
        'SELECT target, name, tag FROM fog_sync_bases '
        'WHERE target > ? AND target < ?',
        variables: [
          Variable.withString('${storage.id}/'),
          Variable.withString('${storage.id}0'),
        ]).get()) {
      progress[(r.read<String>('target'), r.read<String>('name'))] =
          _Progress.parse(r.read<String>('tag'));
    }

    final tiles = _cloudTiles(dead);
    if (push) {
      final uuids = {for (final e in _layers.entries) e.value: e.key};
      for (final (layer, id) in signatures.keys) {
        final uuid = uuids[layer];
        if (uuid == null) continue;
        final t = _Tile(storage.id, uuid, id, layer);
        tiles.putIfAbsent(t.file, () => t);
      }
    }

    bool needed(_Tile t) {
      final value = index[t.file];
      final p = progress[(t.target, t.name)];
      if (t.foreign || !push) return value != null && value != p?.value;
      if (p == null || value != p.value || !SyncIndex.isCurrent(value!)) {
        return true;
      }
      final now = signatures[(t.layer, t.id)] ?? 'none';
      return now.isEmpty || now != p.signature;
    }

    final out = [for (final t in tiles.values) if (needed(t)) t];
    unchanged = tiles.length - out.length;
    return out;
  }

  /// [dead] 是本机删掉、并走的图层，云端的整个目录待会儿要删。里面也许有别的设备刚传上去、
  /// 这台从没见过的格子，那是唯一的一份：先收进它该去的图层。返回可以放心删的。
  ///
  /// 别的设备删的图层，分不清哪些是它不知道的，留给它自己来收拾。
  Future<Set<String>> _rescue(Set<String> dead) async {
    final done = {...dead};
    for (final uuid in dead) {
      final files = [
        for (final f in index.files)
          if (f.startsWith('fow/$uuid/')) f,
      ];
      if (files.isEmpty) continue;
      final fate = await db.layerFate(uuid);
      final layer = fate?.dest ?? _defaultLayer;
      final unseen = <_Tile>[];
      for (final f in files) {
        final id = filenameToTile(f.split('/').last)?.id;
        if (id == null || layer == null) continue;
        final t =
            _Tile(storage.id, uuid, id, layer, foreign: true, gone: true);
        final known = [
          for (final target in [t.synced, t.target])
            if (await _load(target, t.name) case final p?)
              _Progress.parse(p.tag).value,
        ];
        if (!known.contains(index[f])) unseen.add(t);
      }
      if (unseen.isEmpty) continue;
      if (fate?.until != null && !await db.deletedHere(uuid)) {
        done.remove(uuid);
        continue;
      }
      await _each(unseen, _adopt);
    }
    await _thinFat();
    return done;
  }

  // ─── 单个瓦片 ───────────────────────────────────────────────────────────

  Future<void> _sync(_Tile t) async {
    // 上次条件写没通过时用的标签；重读之后还是它，说明服务器根本不会比。
    String? refused;
    for (var attempt = 1;; attempt++) {
      final saved = await _load(t.target, t.name);
      final p = saved == null ? null : _Progress.parse(saved.tag);
      final base = saved == null || saved.content.isEmpty
          ? null
          : parseFowTile(t.name, saved.content).cells;
      final value = index[t.file];

      if (attempt == 1 && base != null && value == p!.value) {
        // 云端没动过。先在本机算一遍，结果还是上次那样就不用联网。
        final m = await _merge(t, remote: base, base: base, saved: saved);
        if (m.print == p.value) {
          unchanged++;
          return;
        }
      }

      final brandNew = value == null && p == null && attempt == 1;
      final file = brandNew ? null : await _fetch(t, base == null ? null : p);
      FowTile? got;
      var torn = false;
      if (file?.bytes != null) {
        try {
          got = parseFowTile(t.name, file!.bytes!);
        } on FormatException {
          // 多半是另一台设备正传到一半，隔一会儿再读一遍；还是坏的就用本机的盖掉，它
          // 自己那边留着完整的，下次会再并进来。
          if (attempt == 1) {
            await Future<void>.delayed(SyncNet.backoff);
            continue;
          }
          torn = true;
        }
      }
      if (!push && (file == null || torn)) {
        broken++;
        return;
      }
      if (got != null && got.fat) {
        await _save(t.stash, t.name,
            value: value ?? '?', etag: file!.tag, content: file.bytes!);
        (_fat[t.uuid] ??= []).add(t);
        return;
      }

      if (got != null && base != null && base.minus(got.cells).isNotEmpty) {
        // 云端少了格子。也许是另一台设备在我们动手之后擦的，再看一眼有没有证据。
        await _pullErases(recheck: true);
      }
      // 文件没了、坏了都不等于擦掉了：当作和上次一样。
      final remote = got?.cells ?? base ?? FogCells();
      final intact = file != null && !torn;
      final print = SyncIndex.valueOf(fogFingerprint(remote));
      final m = await _merge(t,
          remote: remote,
          base: base,
          saved: !intact
              ? null
              : FogSyncBase(
                  target: t.target,
                  name: t.name,
                  // 只拉取的设备改不了总目录，照目录里的原样记，免得每次都来问一遍。
                  tag: _Progress(push ? print : value!, '', file.tag).encode(),
                  content: file.bytes ?? saved!.content));
      if (!push) return;
      if (intact) {
        index[t.file] = print;
        if (m.print == print) return;
      } else if (m.merged.isEmpty) {
        // 文件没了或者坏了，本机也补不上：从总目录里去掉，手里有完整内容的设备下次同步
        // 就会重新传一份。坏文件本身留着不动。
        if (torn) broken++;
        index[t.file] = null;
        return;
      }

      final bytes = encodeFogTile(t.id, m.merged);
      final tag = file?.tag ?? '';
      try {
        final written = await storage.putSyncFile(t.file, bytes,
            ifMatch: tag.isEmpty || tag == refused ? null : tag,
            ifAbsent: file == null && refused == null,
            cancelToken: cancelToken);
        await _save(t.target, t.name,
            value: m.print,
            signature: m.signature,
            etag: written,
            content: bytes);
      } on SyncConflict {
        if (attempt >= 5) rethrow;
        refused = tag;
        continue;
      }
      index[t.file] = m.print;
      uploaded++;
      return;
    }
  }

  /// 本机这个瓦片与 [remote] 合并，同一事务里把 [saved] 记成新的进度。
  Future<({FogCells merged, String print, String signature})> _merge(_Tile t,
      {required FogCells remote, FogCells? base, FogSyncBase? saved}) async {
    late String print;
    final times = _times[t.uuid];
    final m = await mergeFogTile(
      db,
      layerId: t.layer,
      tileId: t.id,
      remote: remote,
      base: base,
      remoteErases: _erases[t.uuid] ?? const {},
      remoteTime: times == null ? null : (key) => times[key],
      commit: (m) async {
        print = SyncIndex.valueOf(fogFingerprint(m.merged));
        if (saved == null) return;
        final p = _Progress.parse(saved.tag);
        // 本机比云端多出来的还没传上去，就不能说「没变过」。
        await _save(t.target, t.name,
            value: p.value,
            signature: print == p.value ? m.signature : '',
            etag: p.etag,
            content: saved.content);
      },
    );
    changedBlocks += m.changed;
    return (merged: m.merged, print: print, signature: m.signature);
  }

  Future<SyncFile?> _fetch(_Tile t, _Progress? known) async {
    final value = index[t.file];
    final stash = await _load(t.stash, t.name);
    if (stash != null) {
      final s = _Progress.parse(stash.tag);
      if (s.value == value) return SyncFile(stash.content, s.etag);
      await _forget(t.stash, t.name);
    }
    return storage.getSyncFile(t.file,
        knownTag: known?.etag, cancelToken: cancelToken);
  }

  /// 本机没有这个图层（没选同步图层，或同名图层合并掉了）：并进默认图层，云端原样留着。
  Future<void> _adopt(_Tile t) async {
    final file = await _fetch(t, null);
    if (file == null) {
      push ? index[t.file] = null : broken++;
      return;
    }
    final FowTile tile;
    try {
      tile = parseFowTile(t.name, file.bytes!);
    } on FormatException {
      broken++;
      if (push) index[t.file] = null;
      return;
    }
    if (tile.fat) {
      await _save(t.stash, t.name,
          value: index[t.file]!, etag: file.tag, content: file.bytes!);
      (_fat[t.uuid] ??= []).add(t);
      return;
    }
    await _land(t, tile.cells, file.tag);
  }

  Future<void> _land(_Tile t, FogCells landed, String etag) =>
      db.transaction(() async {
        var cells = landed;
        // 删图层之前就同步过的，是用户不要的，或者早跟着并过去了。
        final seen = t.gone ? await _load(t.synced, t.name) : null;
        if (seen != null && seen.content.isNotEmpty) {
          cells = cells.minus(parseFowTile(t.name, seen.content).cells);
        }
        await minusErased(db, t.layer, cells);
        changedBlocks +=
            (await FogEngine(db).mergeCells(cells, t.layer)).length;
        await _save(t.target, t.name,
            value: index[t.file]!, etag: etag, content: Uint8List(0));
      });

  // ─── 旧版的粗瓦片 ───────────────────────────────────────────────────────

  Future<void> _thinFat() async {
    final fat = _fat.values.toList();
    _fat.clear();
    for (final group in fat) {
      await _thin(group);
    }
  }

  /// 一个图层的粗瓦片一起还原成细线，并进来，再把细的传回去。还原要看整层，不能一个
  /// 一个来；下载下来的先存在本机，中途断了不用重下。
  Future<void> _thin(List<_Tile> tiles) async {
    throwIfCancelled(cancelToken);
    final layer = tiles.first.layer, uuid = tiles.first.uuid;
    final fat = FogCells(), known = FogCells();
    final etags = <_Tile, String>{};
    for (final t in tiles) {
      final stash = (await _load(t.stash, t.name))!;
      etags[t] = _Progress.parse(stash.tag).etag;
      parseFowTile(t.name, stash.content).cells.blocks.forEach((k, v) =>
          fat.addBlock(FogCells.blockXOf(k), FogCells.blockYOf(k), v));
    }
    for (final r in await db.fogTilesForLayers([layer], FogEngine.tileZoom)) {
      known.addBlock(r.tileX, r.tileY, r.bitmap);
    }
    final thin = await FogMigration.thinFor(db, layer, fat, known);
    final byTile = thin.keysByTile();
    debugPrint('[Sync] thinned ${tiles.length} old fog files of $uuid: '
        '${fat.count} → ${thin.count} new cells');

    await _each(tiles, (t) async {
      final cells = FogCells()
        ..blocks.addAll({
          for (final k in byTile[t.id] ?? const <int>[]) k: thin.blocks[k]!,
        });
      if (t.foreign) {
        await _land(t, cells, etags[t]!);
        return _forget(t.stash, t.name);
      }
      final m = await _merge(t,
          remote: cells,
          saved: push
              ? null
              : FogSyncBase(
                  target: t.target,
                  name: t.name,
                  tag: _Progress(index[t.file]!, '', etags[t]!).encode(),
                  content: Uint8List(0)));
      if (push) {
        final bytes = encodeFogTile(t.id, m.merged);
        try {
          final written = await storage.putSyncFile(t.file, bytes,
              ifMatch: etags[t]!.isEmpty ? null : etags[t],
              cancelToken: cancelToken);
          await _save(t.target, t.name,
              value: m.print,
              signature: m.signature,
              etag: written,
              content: bytes);
        } on SyncConflict {
          // 另一台设备刚改过：先前下载的作废，重新来。又是粗的就留到下次。
          await _forget(t.stash, t.name);
          return _sync(t);
        }
        index[t.file] = m.print;
        uploaded++;
      }
      await _forget(t.stash, t.name);
    });
  }

  // ─── 擦除记录 ───────────────────────────────────────────────────────────

  static const _legacyErases = 'old-$erasesFile';

  /// 云端的擦除记录变过就并进本机。[recheck] = 不管总目录怎么说，都去问一声。
  Future<void> _pullErases({bool recheck = false}) async {
    final saved = await _load(storage.id, erasesFile);
    final p = saved == null ? null : _Progress.parse(saved.tag);
    final value = index[erasesFile];
    var bytes = saved?.content;
    var etag = p?.etag ?? '';
    if (recheck || value != null && value != p?.value) {
      final file = await storage.getSyncFile(erasesFile,
          knownTag: p?.etag, cancelToken: cancelToken);
      if (file?.bytes case final fresh?) {
        try {
          // 旧布局那份带着每块的时间，粗瓦片全部换完之前都用得上，另存一份。
          if (_unpack(fresh).times.isNotEmpty) {
            await _save(storage.id, _legacyErases,
                value: '', etag: '', content: fresh);
          }
          bytes = fresh;
        } catch (e) {
          // 坏的当作没有，推送时用本机的盖掉。
          if (!push) broken++;
          debugPrint('[Sync] $erasesFile unreadable: $e');
        }
      }
      etag = file?.tag ?? '';
    }
    _times =
        _unpack((await _load(storage.id, _legacyErases))?.content).times;
    _erasesTag = etag;
    if (bytes == null) return;
    final now = _erases = _unpack(bytes).erases;
    await db.transaction(() async {
      final before =
          _unpack((await _load(storage.id, erasesFile))?.content).erases;
      for (final uuid in {...before.keys, ...now.keys}) {
        final layer = _layers[uuid];
        if (layer == null) continue;
        await mergeFogErases(db, layer, now[uuid] ?? const {},
            base: before[uuid] ?? const {});
      }
      await _save(storage.id, erasesFile,
          value: value ?? '', etag: etag, content: bytes!);
    });
  }

  Future<void> _pushErases() async {
    String? refused;
    for (var attempt = 1;; attempt++) {
      final all = {
        // 本机没有的图层也原样带上，别的设备还用得着。
        for (final e in _erases.entries)
          if (!_layers.containsKey(e.key)) e.key: e.value,
        ...await localFogErases(db),
      };
      final text = encodeFogErases(all);
      final value = SyncIndex.valueOf(
          md5.convert(utf8.encode(text)).toString().substring(0, 16));
      if (value == index[erasesFile] ||
          (text.isEmpty && index[erasesFile] == null)) {
        return;
      }
      final entry = utf8.encode(text);
      final bytes = Uint8List.fromList(ZipEncoder().encode(Archive()
        ..addFile(ArchiveFile(kFogErasesPath, entry.length, entry)))!);
      try {
        final known = _erasesTag;
        final tag = await storage.putSyncFile(erasesFile, bytes,
            ifMatch: known.isEmpty || known == refused ? null : known,
            ifAbsent: refused == null &&
                known.isEmpty &&
                index[erasesFile] == null,
            cancelToken: cancelToken);
        await _save(storage.id, erasesFile,
            value: value, etag: tag, content: bytes);
        _erasesTag = tag;
        index[erasesFile] = value;
        uploaded++;
        return;
      } on SyncConflict {
        if (attempt >= 4) rethrow;
        refused = _erasesTag;
        await _pullErases(recheck: true);
      }
    }
  }

  static ({
    Map<String, Map<int, FogEraseMark>> erases,
    Map<String, Map<int, DateTime>> times,
  }) _unpack(Uint8List? zip) {
    if (zip == null) return (erases: {}, times: {});
    String? text(Archive a, String path) {
      final f = a.findFile(path);
      return f == null ? null : utf8.decode(f.content as List<int>);
    }

    final archive = ZipDecoder().decodeBytes(zip);
    final cutoff = DateTime.now().subtract(kFogEraseLife);
    return (
      erases: parseFogErases(text(archive, kFogErasesPath) ?? '')
        ..forEach((_, m) => m.removeWhere((_, e) => e.at.isBefore(cutoff)))
        ..removeWhere((_, m) => m.isEmpty),
      times: parseFogTimes(text(archive, kFogTimesPath) ?? ''),
    );
  }

  /// 用户删掉的图层（有删除记录为证），云端的也删掉。
  Future<void> _deleteLayer(String uuid) async {
    final files = [
      for (final f in index.files)
        if (f.startsWith('fow/$uuid/')) f,
    ];
    if (files.isEmpty) return;
    await storage.deleteSyncFile('fow/$uuid', cancelToken: cancelToken);
    for (final f in files) {
      index[f] = null;
    }
    await (db.delete(db.fogSyncBases)
          ..where((b) => b.target
              .isIn(['${storage.id}/$uuid', '${storage.id}/?$uuid'])))
        .go();
    deleted += files.length;
  }

  // ─── 进度 ───────────────────────────────────────────────────────────────

  Future<FogSyncBase?> _load(String target, String name) =>
      (db.select(db.fogSyncBases)
            ..where((b) => b.target.equals(target) & b.name.equals(name)))
          .getSingleOrNull();

  Future<void> _save(String target, String name,
          {required String value,
          String signature = '',
          required String etag,
          required Uint8List content}) =>
      db.into(db.fogSyncBases).insertOnConflictUpdate(
          FogSyncBasesCompanion.insert(
              target: target,
              name: name,
              tag: Value(_Progress(value, signature, etag).encode()),
              content: content));

  Future<void> _forget(String target, String name) =>
      (db.delete(db.fogSyncBases)
            ..where((b) => b.target.equals(target) & b.name.equals(name)))
          .go();
}

class _Tile {
  _Tile(this.root, this.uuid, this.id, this.layer,
      {this.foreign = false, this.gone = false});

  final String root, uuid;
  final int id, layer;

  /// 云端有这个图层，本机没有。
  final bool foreign;

  /// 本机没有，是因为删掉、并走了。
  final bool gone;

  late final String name = tileIdToFilename(id);
  String get file => 'fow/$uuid/$name';

  /// 进度记在哪一栏；暂存的粗瓦片另放一栏。
  String get target => foreign ? '$root/?$uuid' : synced;

  /// 图层还在本机的时候，进度记在这里。
  String get synced => '$root/$uuid';
  String get stash => '$root/~$uuid';
}

/// [FogSyncBase.tag] 里的三样：总目录里的值、本机当时的记号、文件的版本标签。
class _Progress {
  const _Progress(this.value, this.signature, this.etag);

  factory _Progress.parse(String tag) {
    final a = tag.indexOf('|'), b = tag.indexOf('|', a + 1);
    return _Progress(
        tag.substring(0, a), tag.substring(a + 1, b), tag.substring(b + 1));
  }

  final String value, signature, etag;
  String encode() => '$value|$signature|$etag';
}
