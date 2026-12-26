import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import '../../data/db/database.dart';
import '../../ui/common/format.dart' show fmtCount;
import '../sync/sync_net.dart';
import '../sync/sync_storage.dart';
import 'fog_cells.dart';
import 'fog_engine.dart';
import 'fog_merge.dart';
import 'fow_compat.dart';

/// 一次互通的结果。
class FowSyncResult {
  const FowSyncResult(this.pulled, this.pushed, this.broken);

  /// 从世界迷雾带来的、送过去的格子数。
  final int pulled, pushed;

  /// 读不出来、跳过了的文件数。
  final int broken;

  /// 说给用户听的一句话。
  String get summary {
    final moved = [
      if (pulled > 0) '从世界迷雾带来 ${fmtCount(pulled)} 格新足迹',
      if (pushed > 0) '送过去 ${fmtCount(pushed)} 格',
    ];
    return '${moved.isEmpty ? '两边已经一样，没有新足迹' : moved.join('，')}'
        '${broken > 0 ? '。有 $broken 个文件读不出来，先跳过了' : ''}';
  }
}

/// 与世界迷雾（Fog of World）直接互通：读写它自己放在网盘里的 Sync 文件夹。
///
/// 世界迷雾只把别处的格子并进来，从不因为文件里少了什么就擦掉自己的，所以这里两边也只加
/// 不减：它的文件没了、格子少了，不动本机；本机擦掉的，也不去改它那边。
///
/// 每个瓦片记着两边都见过的格子（[FogSyncBases]）。对方有、没见过的才是新走的，写进
/// [landing]；本机有、没见过的才送过去。见过的就不再管：在本机擦掉的不会被它的文件带
/// 回来，在世界迷雾里擦掉的也不会被我们送回去。还没对过就擦掉的，见 [FogEngine.noteErased]。
class FowSync {
  FowSync({
    required this.db,
    required this.storage,
    required this.layers,
    required this.landing,
    this.onProgress,
    this.cancelToken,
  });

  final AppDb db;

  /// 根目录就是世界迷雾的 Sync 文件夹。
  final SyncStorage storage;

  /// 参与的图层，按编号排好；[landing] 也在里面。
  final List<int> layers;

  /// 新格子写进哪个图层。
  final int landing;
  final void Function(int done, int total)? onProgress;
  final CancelToken? cancelToken;

  /// 对完、还剩几个文件。中断时用来告诉用户做到哪儿了。
  int done = 0, left = 0;

  /// 到现在为止带来的格子数。
  int pulled = 0;
  int _pushed = 0, _broken = 0;

  /// 本机擦掉、那边还没见过的亮格，和它们按瓦片分的块键。
  final _erased = FogCells();
  Map<int, List<int>> _erasedIn = const {};

  /// 本机所有的擦除记录，只在头一次对的时候用：那时没有「见过的」可查，只能靠它认出
  /// 旧足迹。
  final _swept = FogCells();

  /// 进度按位置分开记，换了文件夹不会拿旧进度去判断新地方。
  late final String _target = '${FogEngine.fowTarget}${storage.id}';

  /// 整个文件夹对完一遍才有的一行，记着下次列目录的起点。
  static const _listed = '.';

  /// 忘掉对过什么，下次从头对一遍。
  static Future<void> forget(AppDb db) => (db.delete(db.fogSyncBases)
        ..where((b) =>
            b.target.like('${FogEngine.fowTarget}%') |
            b.target.equals(FogEngine.erasedTarget)))
      .go();

  Future<FowSyncResult> run() async {
    final rows = {
      for (final r in await db.customSelect(
          'SELECT name, tag FROM fog_sync_bases WHERE target = ?',
          variables: [Variable.withString(_target)]).get())
        r.read<String>('name'): r.read<String>('tag'),
    };
    var cursor = rows.remove(_listed);
    final listing = await storage.listSyncDir('',
        cursor: cursor ?? '', cancelToken: cancelToken);
    if (listing == null) {
      throw StateError('没有找到世界迷雾的 Sync 文件夹。先在世界迷雾里同步一次，再核对这里选的位置');
    }

    final remote = <String, Map<String, String>>{};
    for (final e in listing.entries) {
      final name = e.isDir ? null : fowTileNameOf(e.name);
      if (name != null) (remote[name] ??= {})[e.name] = e.tag;
    }
    if (listing.complete && remote.isEmpty && rows.isNotEmpty) {
      // 文件夹被清空了，或者换了个新的：以前对过的都不算数。
      await forget(db);
      rows.clear();
      cursor = null;
    }
    if (cursor == null) {
      for (final layer in layers) {
        for (final e in await db.fogErasesForLayer(layer)) {
          _swept.addBlock(e.tileX, e.tileY, e.mask);
        }
      }
    }
    final erased = await (db.select(db.fogSyncBases)
          ..where((b) => b.target.equals(FogEngine.erasedTarget)))
        .get();
    for (final e in erased) {
      final key = int.parse(e.name);
      _erased.addBlock(
          FogCells.blockXOf(key), FogCells.blockYOf(key), e.content);
    }
    _erasedIn = _erased.keysByTile();

    final marks = <int, List<String>>{};
    final signatures = await fogSignatures(db);
    for (final MapEntry(key: (layer, tile), value: s) in signatures.entries) {
      if (layers.contains(layer)) (marks[tile] ??= []).add(_mark(layer, s));
    }
    final jobs = <_Job>[];
    final names = {...remote.keys, ...marks.keys.map(tileIdToFilename)};
    for (final name in names) {
      final id = filenameToTile(name)!.id;
      final row = switch (rows[name]) { final tag? => _Row.parse(tag), _ => null };
      final files = {
        if (!listing.complete) ...?row?.files,
        ...?remote[name],
      };
      if (row != null &&
          row.knows(files) &&
          row.mark.isNotEmpty &&
          row.mark == _join(marks[id])) {
        continue;
      }
      jobs.add(_Job(name, id, files,
          unsure: !listing.complete && files.isEmpty, first: row == null));
    }

    left = jobs.length;
    onProgress?.call(0, jobs.length);
    await forEachParallel(jobs, cancelToken: cancelToken, (job) async {
      await _tile(job);
      done++;
      left--;
      onProgress?.call(done, jobs.length);
    });
    await _save(_listed, listing.cursor ?? '', Uint8List(0));
    return FowSyncResult(pulled, _pushed, _broken);
  }

  Future<void> _tile(_Job job) async {
    // 上次条件写没通过时用的标签；重读之后还是它，说明服务器根本不会比。
    String? refused;
    for (var attempt = 1;; attempt++) {
      final saved = await (db.select(db.fogSyncBases)
            ..where((b) => b.target.equals(_target) & b.name.equals(job.name)))
          .getSingleOrNull();
      final row = saved == null ? null : _Row.parse(saved.tag);
      final seen = saved == null
          ? FogCells()
          : parseFowTile(job.name, saved.content).cells;

      if (attempt == 1 && row != null && row.knows(job.files)) {
        // 它那边没动过。本机也没有新的，就不用联网。
        final m = await _merge(job, seen, FogCells(), job.files);
        if (m.fresh.isEmpty) return;
      }

      FowTile? main;
      var tag = '';
      final copies = FogCells(), regions = <(int, int), int>{};
      for (final file in {
        if (job.unsure || job.files.containsKey(job.name)) job.name,
        ...job.files.keys,
      }) {
        // 冲突副本看过一次就够了；正名那个要往里添东西，每次都得读。
        if (file != job.name && row != null && row.knows({file: job.files[file]!})) {
          continue;
        }
        final got = await storage.getSyncFile(file, cancelToken: cancelToken);
        if (got == null) {
          job.files.remove(file);
          continue;
        }
        final FowTile tile;
        try {
          tile = parseFowTile(job.name, got.bytes!);
          // 旧版 App 导出的，里面是撑粗的迷雾。
          if (tile.fat) throw const FormatException('fat');
        } on FormatException catch (e) {
          // 原样留着，等世界迷雾自己传一份好的。
          debugPrint('[FoW] $file skipped: $e');
          _broken++;
          if (file == job.name) return;
          job.files.remove(file);
          continue;
        }
        job.files[file] = got.tag;
        for (final b in tile.blocks) {
          if (b.region != kFowUnknownRegion) {
            regions.putIfAbsent((b.bx, b.by), () => b.region);
          }
        }
        if (file == job.name) {
          main = tile;
          tag = got.tag;
        } else {
          copies.addAll(tile.cells);
        }
      }

      // 只在冲突副本里有的，也写回正名那个文件：世界迷雾不一定认得副本。
      final out = main?.cells ?? FogCells();
      final stray = copies.minus(out);
      out.addAll(stray);
      final m = await _merge(job, seen, out, {
        // 还没写回去之前，副本不算看过。
        for (final MapEntry(:key, :value) in job.files.entries)
          if (stray.isEmpty || key == job.name) key: value,
      });
      if (m.fresh.isEmpty && stray.isEmpty) return;

      out.addAll(m.fresh);
      try {
        final written = await storage.putSyncFile(
            job.name,
            buildFowTile(
                job.id % 512,
                job.id ~/ 512,
                {
                  for (final MapEntry(:key, :value) in out.blocks.entries)
                    (
                      FogCells.blockXOf(key) % FogCells.tileBlocks,
                      FogCells.blockYOf(key) % FogCells.tileBlocks
                    ): value,
                },
                regions: regions),
            ifMatch: tag.isEmpty || tag == refused ? null : tag,
            ifAbsent: main == null && refused == null,
            cancelToken: cancelToken);
        job.files[job.name] = written;
      } on SyncConflict {
        if (attempt >= 5) rethrow;
        refused = tag;
        job.unsure = true;
        continue;
      }
      await _save(job.name, _Row(job.files, m.mark).encode(),
          encodeFogTile(job.id, m.seen..addAll(m.fresh)));
      _pushed += m.fresh.count;
      return;
    }
  }

  /// 把 [remote] 里没见过的写进本机，同一事务里记下两边都见过了什么。返回本机有、它那边
  /// 还没有的格子（[fresh]）。
  Future<({FogCells fresh, FogCells seen, String mark})> _merge(_Job job,
      FogCells seen, FogCells remote, Map<String, String> files) async {
    var added = 0;
    final result = await db.transaction(() async {
      final x = job.id % 512 * FogCells.tileBlocks;
      final y = job.id ~/ 512 * FogCells.tileBlocks;
      const last = FogCells.tileBlocks - 1;
      final local = FogCells();
      for (final r in await db.fogTilesInRange(
          layers, FogEngine.tileZoom, x, x + last, y, y + last)) {
        local.addBlock(r.tileX, r.tileY, r.bitmap);
      }
      var incoming = remote.minus(seen).minus(local).minus(_erased);
      if (job.first) incoming = incoming.minus(_swept);
      if (incoming.isNotEmpty) {
        await FogEngine(db).mergeCells(incoming, landing);
        added = incoming.count;
      }
      final both = FogCells()
        ..addAll(seen)
        ..addAll(remote);
      final fresh = local.minus(both);
      final mark = _join([
        for (final layer in layers)
          if (await fogSignature(db, layer, job.id) case final s
              when s != 'none')
            _mark(layer, s),
      ]);
      await _save(
          job.name,
          // 还有要送的，就不能说「没变过」。
          _Row(files, fresh.isEmpty ? mark : '').encode(),
          encodeFogTile(job.id, both));
      await _settleErased(job.id, both);
      return (fresh: fresh, seen: both, mark: mark);
    });
    pulled += added;
    return result;
  }

  /// 擦掉的格子里，两边都见过的划掉，以后有「见过的」管着。那边还没有的要一直留着：世界
  /// 迷雾常常隔几天才同步，对完就划掉的话，等它传上来，擦掉的又亮了。
  Future<void> _settleErased(int tile, FogCells both) async {
    for (final key in _erasedIn[tile] ?? const <int>[]) {
      final seen = both.blocks[key];
      if (seen == null) continue;
      final row = db.select(db.fogSyncBases)
        ..where((b) =>
            b.target.equals(FogEngine.erasedTarget) & b.name.equals('$key'));
      final gone = (await row.getSingleOrNull())?.content;
      if (gone == null) continue;
      final left = Uint8List.fromList(
          [for (var i = 0; i < gone.length; i++) gone[i] & ~seen[i]]);
      if (FogCells.popcount(left) == 0) {
        await (db.delete(db.fogSyncBases)
              ..where((b) =>
                  b.target.equals(FogEngine.erasedTarget) &
                  b.name.equals('$key')))
            .go();
      } else {
        await db.into(db.fogSyncBases).insertOnConflictUpdate(
            FogSyncBasesCompanion.insert(
                target: FogEngine.erasedTarget, name: '$key', content: left));
      }
    }
  }

  static String _mark(int layer, String signature) =>
      signature.isEmpty ? '' : '$layer=$signature';

  /// 几个图层的记号合成一个；有一个说不准，就都说不准。
  static String _join(List<String>? marks) => marks == null || marks.isEmpty
      ? 'none'
      : marks.contains('')
          ? ''
          : (marks..sort()).join(',');

  Future<void> _save(String name, String tag, Uint8List content) =>
      db.into(db.fogSyncBases).insertOnConflictUpdate(
          FogSyncBasesCompanion.insert(
              target: _target,
              name: name,
              tag: Value(tag),
              content: content));
}

/// 一个要对的瓦片。
class _Job {
  _Job(this.name, this.id, this.files,
      {required this.unsure, required this.first});

  final String name;
  final int id;

  /// 它那边属于这个瓦片的文件 → 版本标签。除了正名的，还可能有网盘留下的冲突副本。
  final Map<String, String> files;

  /// 不知道正名的文件在不在，要去问一声。
  bool unsure;

  /// 以前从没对过。
  final bool first;
}

/// [FogSyncBase.tag] 里的两样：对过的文件和版本，本机参与图层当时的记号。
class _Row {
  const _Row(this.files, this.mark);

  factory _Row.parse(String tag) {
    final j = jsonDecode(tag) as List;
    return _Row((j[0] as Map).cast<String, String>(), j[1] as String);
  }

  final Map<String, String> files;
  final String mark;

  /// [now] 里的文件都是对过的那个版本。
  bool knows(Map<String, String> now) => now.entries
      .every((f) => f.value.isNotEmpty && f.value == files[f.key]);

  String encode() => jsonEncode([files, mark]);
}
