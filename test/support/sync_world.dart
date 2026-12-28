import 'dart:math';

import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart';
import 'package:drift/native.dart' show NativeDatabase, SqliteException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart' show fail;

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/backup/backup_service.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_merge.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/fog/fow_sync.dart';
import 'package:explore_journal/services/sync/onedrive_sync_engine.dart';
import 'package:explore_journal/services/sync/sync_storage.dart';

import 'fog_compare.dart';
import 'roundtrip_harness.dart' show FakeSyncStorage;

/// 会断网、会不认条件写、会被别的设备插队的云端。
class FlakyStorage extends FakeSyncStorage {
  FlakyStorage([this.id = 'fake']);

  @override
  final String id;

  bool ignoreConditions = false;

  /// 自己给的标签自己都不认，条件写永远不通过；[bounced] 数它拒绝了几次。
  bool neverMatches = false;
  int bounced = 0;

  /// 再过几个请求断网；null = 网络正常。[late] = 服务器已经做了，只是回复丢了。
  int? failAfter;
  bool late = false;

  /// 每个请求之前先让别人动一下手。
  Future<void> Function()? between;

  Future<T> _call<T>(Future<T> Function() body) async {
    final hook = between;
    if (hook != null) {
      between = null;
      await hook();
      between ??= hook;
    }
    final left = failAfter;
    if (left == null) return body();
    failAfter = max(0, left - 1);
    if (left > 0) return body();
    if (late) {
      late = false;
      await body();
    }
    throw StateError('断网了');
  }

  @override
  Future<String> putSyncFile(String rel, List<int> bytes,
          {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken}) =>
      _call(() {
        if (neverMatches && ifMatch != null) {
          bounced++;
          throw SyncConflict(rel);
        }
        return super.putSyncFile(rel, bytes,
            ifMatch: ignoreConditions ? null : ifMatch,
            ifAbsent: !ignoreConditions && ifAbsent);
      });

  @override
  Future<SyncFile?> getSyncFile(String rel,
          {String? knownTag, CancelToken? cancelToken}) =>
      _call(() => super.getSyncFile(rel, knownTag: knownTag));

  @override
  Future<void> deleteSyncFile(String rel, {CancelToken? cancelToken}) =>
      _call(() => super.deleteSyncFile(rel));

  @override
  Future<SyncListing?> listSyncDir(String dir,
          {String? cursor, CancelToken? cancelToken}) =>
      _call(() => super.listSyncDir(dir, cursor: cursor));
}

/// 和别人连着同一个 [cloud]，自己的每个请求动手之前先过一遍 [gate]：在里面让别的设备抢先一步，
/// 或者抛异常当作断网。
class GatedStorage extends FakeSyncStorage {
  GatedStorage(this.cloud, this.gate);

  final FakeSyncStorage cloud;
  final Future<void> Function(String op, String rel) gate;

  @override
  Map<String, Uint8List> get store => cloud.store;

  @override
  Future<String> putSyncFile(String rel, List<int> bytes,
      {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken}) async {
    await gate('put', rel);
    return super.putSyncFile(rel, bytes, ifMatch: ifMatch, ifAbsent: ifAbsent);
  }

  @override
  Future<SyncFile?> getSyncFile(String rel,
      {String? knownTag, CancelToken? cancelToken}) async {
    await gate('get', rel);
    return super.getSyncFile(rel, knownTag: knownTag);
  }
}

/// 磁盘满：往 [table] 里写就失败。
class FullDisk extends QueryInterceptor {
  String? table;

  void _check(String sql) {
    if (table != null && RegExp('INSERT.*INTO "?$table"? ').hasMatch(sql)) {
      throw SqliteException(13, 'database or disk is full');
    }
  }

  @override
  Future<int> runInsert(
      QueryExecutor executor, String statement, List<Object?> args) {
    _check(statement);
    return super.runInsert(executor, statement, args);
  }

  @override
  Future<void> runBatched(QueryExecutor executor, BatchedStatements statements) {
    statements.statements.forEach(_check);
    return super.runBatched(executor, statements);
  }
}

/// 记下单次查询最多读回来多少行。
class RowCounter extends QueryInterceptor {
  int most = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
      QueryExecutor executor, String statement, List<Object?> args) async {
    final rows = await super.runSelect(executor, statement, args);
    most = max(most, rows.length);
    return rows;
  }
}

/// 一台设备。
class SyncDevice {
  SyncDevice(this.name, SyncStorage cloud, {QueryInterceptor? disk})
      : db = AppDb.forTesting(disk == null
            ? NativeDatabase.memory()
            : NativeDatabase.memory().interceptWith(disk)) {
    container = ProviderContainer(overrides: [
      dbProvider.overrideWithValue(db),
      backupServiceProvider.overrideWithValue(BackupService(db)),
      syncStorageProvider.overrideWithValue(cloud),
    ]);
  }

  final String name;
  final AppDb db;
  late final ProviderContainer container;

  static const modules = {'layers', 'fog_tiles', 'track_points'};

  Future<int> layerId(String uuid) async =>
      (await db.allLayers()).firstWhere((l) => l.uuid == uuid).id;

  Future<FogCells> cells(String uuid) async {
    final out = FogCells();
    for (final r in await db
        .fogTilesForLayers([await layerId(uuid)], FogEngine.tileZoom)) {
      out.addBlock(r.tileX, r.tileY, r.bitmap);
    }
    return out;
  }

  Future<FogCells> erases(String uuid) async {
    final out = FogCells();
    for (final e in await db.fogErasesForLayer(await layerId(uuid))) {
      out.addBlock(e.tileX, e.tileY, e.mask);
    }
    return out;
  }

  /// 与世界迷雾两边都见过的格子。
  Future<FogCells> seenByFow() async => unionOf([
        for (final b in await (db.select(db.fogSyncBases)
              ..where((b) => b.target.like('fow:%') & b.name.equals('.').not()))
            .get())
          parseFowTile(b.name, b.content).cells,
      ]);

  /// 上次与云端同步时共同的内容。
  Future<FogCells> base(String uuid) async => unionOf([
        for (final b in await (db.select(db.fogSyncBases)
              ..where((b) => b.target.equals('fake/$uuid')))
            .get())
          parseFowTile(b.name, b.content).cells,
      ]);

  /// 在这台设备上擦了、还没确认同步出去的格子。
  Future<FogCells> pendingErases(String uuid) async => both(
      await base(uuid), (await erases(uuid)).minus(await cells(uuid)));

  Future<void> close() async {
    container.dispose();
    await db.close();
  }
}

/// 两份都亮着的格子。
FogCells both(FogCells a, FogCells b) => a.minus(a.minus(b));

/// 装着世界迷雾的手机：只会往上加，和我们读写同一个 Sync 文件夹。
class FowApp {
  FowApp(this.folder);
  final FlakyStorage folder;
  final cells = FogCells();

  Future<void> sync() async {
    final names = {
      for (final path in folder.store.keys)
        if (fowTileNameOf(path) case final name?) name,
      for (final id in cells.keysByTile().keys) tileIdToFilename(id),
    };
    for (final name in names) {
      final id = filenameToTile(name)!.id;
      for (var again = true; again;) {
        again = false;
        final file = await folder.getSyncFile(name);
        final remote =
            file == null ? FogCells() : parseFowTile(name, file.bytes!).cells;
        cells.addAll(remote);
        final own = FogCells()
          ..blocks.addAll({
            for (final k in cells.keysByTile()[id] ?? const <int>[])
              k: cells.blocks[k]!,
          });
        if (own.minus(remote).isEmpty) continue;
        try {
          await folder.putSyncFile(name, encodeFogTile(id, own),
              ifMatch: file?.tag, ifAbsent: file == null);
        } on SyncConflict {
          again = true;
        }
      }
    }
  }
}

/// 几台设备共用一个云端，随机走路、擦除、同步、断网，同时记着每一格「该不该亮」。
class SyncWorld {
  SyncWorld(int seed, {required int count, bool ignoreConditions = false})
      : rng = Random(seed) {
    cloud.ignoreConditions = folder.ignoreConditions = ignoreConditions;
    devices = [for (var i = 0; i < count; i++) SyncDevice('设备$i', cloud)];
    linked = devices.take(1 + rng.nextInt(2)).toList();
  }

  final Random rng;
  final cloud = FlakyStorage();
  late final List<SyncDevice> devices;

  /// 世界迷雾，和它的 Sync 文件夹；[linked] 是开了互通的设备。
  late final fow = FowApp(folder);
  final folder = FlakyStorage('fow');
  late final List<SyncDevice> linked;

  /// 只在世界迷雾里走过的格子。
  final fowWalked = FogCells();
  final log = <String>[];

  /// 虚拟时间，一步一分钟。库里的时间只到秒，用真实时间的话所有事都发生在同一秒。
  int now = 0;
  final _epoch = DateTime.now().subtract(const Duration(days: 60));

  /// 格子 → 最后一次新走亮、最后一次被擦掉的时刻。
  final walked = <(String, int, int), int>{};
  final swept = <(String, int, int), int>{};

  /// 先后说不清的格子（一台擦、另一台同时在走），亮不亮都行。
  final excused = <(String, int, int)>{};

  /// 橡皮扫到过的地方，不管当时亮不亮。
  final brushed = <String, FogCells>{for (final l in layers) l: FogCells()};

  /// 该有的轨迹点。
  final points = <String>{}, deletedPoints = <String>{};

  static const layers = [kDefaultLayerUuid, 'layer-b'];

  /// 从世界迷雾来的写进这个图层。
  static const landing = 'layer-b';

  Future<void> setUp() async {
    // 开互通之前，世界迷雾自己先同步过一次，文件夹才会在。
    fow.cells.addLine(1000, 8192 * 210, 1020, 8192 * 210);
    await fow.sync();
    for (final (i, d) in devices.indexed) {
      // 让各台设备的图层编号错开。
      for (var k = 0; k < i; k++) {
        final id = await d.db.insertLayer(TrackLayersCompanion.insert(
            name: '占位$k', colorValue: 0, createdAt: DateTime(2026)));
        await (d.db.delete(d.db.trackLayers)..where((l) => l.id.equals(id)))
            .go();
      }
      await d.db.insertLayer(TrackLayersCompanion.insert(
          uuid: const Value('layer-b'),
          name: 'B',
          colorValue: 0xFF00BCD4,
          createdAt: DateTime(2026)));
    }
  }

  Future<void> tearDown() async {
    for (final d in devices) {
      await d.close();
    }
  }

  T pick<T>(List<T> from) => from[rng.nextInt(from.length)];

  /// 四个瓦片交界处的一小块地方，大家都在这儿活动。
  (int, int) _spot() => (
        8192 * 400 - 60 + rng.nextInt(120),
        8192 * 210 - 60 + rng.nextInt(120),
      );

  Future<void> _stamp(SyncDevice d) async {
    final cut = DateTime.now().subtract(const Duration(days: 1));
    final at = _epoch.add(Duration(minutes: now));
    for (final (table, column) in [
      ('fog_tiles', 'updated_at'),
      ('fog_erases', 'erased_at'),
    ]) {
      await d.db.customUpdate(
          'UPDATE $table SET $column = ? WHERE $column > ?',
          variables: [Variable.withDateTime(at), Variable.withDateTime(cut)]);
    }
  }

  FogCells cloudCells(String layer) => unionOf([
        for (final MapEntry(key: path, value: bytes) in cloud.store.entries)
          if (path.startsWith('fow/$layer/'))
            parseFowTile(path.split('/').last, bytes).cells,
      ]);

  FogCells _stroll() {
    final cells = FogCells();
    var (x, y) = _spot();
    for (var leg = 1 + rng.nextInt(3); leg > 0; leg--) {
      final (nx, ny) = (x + rng.nextInt(41) - 20, y + rng.nextInt(41) - 20);
      cells.addLine(x, y, nx, ny);
      (x, y) = (nx, ny);
    }
    return cells;
  }

  Future<void> walk(SyncDevice d) async {
    now++;
    final layer = pick(layers);
    final cells = _stroll();
    final fresh = cells.minus(await d.cells(layer));
    // 别人擦了还没同步出去的、自己擦了而云端也已经没了的，现在又走亮：谁先谁后说不清。
    final base = await d.base(layer);
    final unclear = unionOf([
      for (final o in devices)
        if (o != d) both(fresh, await o.pendingErases(layer)),
      both(fresh, base.minus(cloudCells(layer))),
    ]);
    await FogEngine(d.db).mergeCells(cells, await d.layerId(layer));
    await _stamp(d);
    for (final (x, y) in litCells(fresh)) {
      walked[(layer, x, y)] = now;
      excused.remove((layer, x, y));
    }
    for (final (x, y) in litCells(unclear)) {
      excused.add((layer, x, y));
    }
    if (layer != landing) {
      // 从世界迷雾绕一圈到别的设备，就进了 [landing]。
      for (final (x, y) in litCells(fresh)) {
        excused.add((landing, x, y));
      }
    }

    final id = 'p$now';
    await d.db.insertPoints([
      TrackPointsCompanion.insert(
        uuid: Value(id),
        lat: 20 + now * 0.01,
        lng: 100,
        time: DateTime(2026, 1 + rng.nextInt(3), 1 + rng.nextInt(28)),
        layerId: await d.layerId(layer),
      )
    ]);
    points.add(id);
    log.add('$now ${d.name} 走路 $layer +${fresh.count}');
  }

  Future<void> erase(SyncDevice d) async {
    now++;
    final layer = pick(layers);
    final (x, y) = _spot();
    final lat = FogEngine.globalYToLat(y), radius = 3 + rng.nextInt(25);
    final before = await d.cells(layer);
    final base = await d.base(layer);
    await FogEngine(d.db).erase(
        lat: lat,
        lng: FogEngine.globalXToLng(x),
        radiusMeters: radius * FogEngine.metersPerPixelAt(lat),
        layerId: await d.layerId(layer));
    await _stamp(d);
    final gone = before.minus(await d.cells(layer));
    // 别的设备有同一格、还没同步过的足迹；或者云端有、这台设备还不知道：允许再亮起来。
    final unsynced = gone.minus(base);
    // 另一台开了互通的设备还不知道这里擦了，它会把手里的（或者刚从云端拿到的）送给世界
    // 迷雾；没见过这一格的设备再从那边拿到，就当成新走的了。
    final elsewhere = unionOf([
      for (final l in layers) ...[
        cloudCells(l),
        for (final o in devices)
          if (o != d) await o.cells(l),
      ],
    ]);
    final passing = unionOf([
      for (final o in linked)
        if (o != d) elsewhere.minus(await o.seenByFow()),
    ]);
    final fowUnclear = unionOf([
      for (final o in linked)
        both(gone, passing.minus(await o.seenByFow())),
      for (final o in linked)
        if (o != d)
          both(gone, unionOf([fow.cells, fowCells()]).minus(await o.seenByFow())),
    ]);
    final unclear = unionOf([
      for (final o in devices)
        if (o != d) ...[
          both(gone, (await o.cells(layer)).minus(await o.base(layer))),
          both(unsynced, await o.cells(layer)),
        ],
      both(unsynced, cloudCells(layer)),
      // 这一片里别的设备更早走过、这台设备还不知道的：算擦了还是没擦都说得通。
      (FogCells()..addDisc(x, y, radius + 1)).minus(gone),
    ]);
    brushed[layer]!.addDisc(x, y, radius + 1);
    for (final (x, y) in litCells(gone)) {
      swept[(layer, x, y)] = now;
      excused.remove((layer, x, y));
    }
    for (final (x, y) in litCells(unclear)) {
      excused.add((layer, x, y));
    }
    for (final (x, y) in litCells(fowUnclear)) {
      excused.add((landing, x, y));
    }
    log.add('$now ${d.name} 擦除 $layer -${gone.count}');
  }

  Future<void> deletePoint(SyncDevice d) async {
    now++;
    final own = await d.db.select(d.db.trackPoints).get();
    if (own.isEmpty) return;
    final p = pick(own);
    await d.db.erasePointsAround(p.lat, p.lng, 5);
    deletedPoints.add(p.uuid);
    log.add('$now ${d.name} 删轨迹点 ${p.uuid}');
  }

  /// 忘掉同步进度（相当于清过本机数据再恢复）。
  Future<void> forget(SyncDevice d) async {
    now++;
    await d.container.read(syncEngineProvider).forget(cloud.id);
    for (final layer in layers) {
      final held = await d.cells(layer);
      for (final MapEntry(key: c, value: t) in swept.entries) {
        if (c.$1 != layer || t < (walked[c] ?? 0)) continue;
        // 本机还亮着、别人擦过的；和本机擦过、云端还亮着的，都没有凭据了。
        if (held.contains(c.$2, c.$3) || cloudCells(layer).contains(c.$2, c.$3)) {
          excused.add(c);
        }
      }
    }
    log.add('$now ${d.name} 忘掉进度');
  }

  FogCells fowCells() => unionOf([
        for (final MapEntry(key: name, value: bytes) in folder.store.entries)
          parseFowTile(name, bytes).cells,
      ]);

  /// 带着世界迷雾走一段。
  void walkFow() {
    now++;
    final cells = _stroll(), fresh = cells.minus(fow.cells);
    fow.cells.addAll(cells);
    fowWalked.addAll(fresh);
    for (final (x, y) in litCells(fresh)) {
      excused.add((landing, x, y));
    }
    log.add('$now 世界迷雾 走路 +${fresh.count}');
  }

  Future<void> syncFow() async {
    now++;
    log.add('$now 世界迷雾 同步');
    await fow.sync();
  }

  /// 一台设备与世界迷雾的文件夹互通一次。
  Future<FowSyncResult?> link(SyncDevice d,
      {int? failAfter, bool late = false}) async {
    now++;
    folder
      ..failAfter = failAfter
      ..late = late;
    log.add('$now ${d.name} 与世界迷雾互通'
        '${failAfter == null ? '' : '，$failAfter 个请求后断网${late ? '（回复丢了）' : ''}'}');
    try {
      return await FowSync(
        db: d.db,
        storage: folder,
        layers: [for (final l in layers) await d.layerId(l)]..sort(),
        landing: await d.layerId(landing),
      ).run();
    } on StateError catch (e) {
      if (failAfter == null) {
        log.add('  失败：${e.message}');
        rethrow;
      }
      return null;
    } finally {
      folder.failAfter = null;
      await _stamp(d);
    }
  }

  /// 同步一次。[failAfter] 个请求之后断网。
  Future<SyncUpResult?> sync(SyncDevice d,
      {int? failAfter, bool late = false, bool pullOnly = false}) async {
    now++;
    cloud
      ..failAfter = failAfter
      ..late = late;
    log.add('$now ${d.name} ${pullOnly ? '拉取' : '同步'}'
        '${failAfter == null ? '' : '，$failAfter 个请求后断网${late ? '（回复丢了）' : ''}'}');
    try {
      final engine = d.container.read(syncEngineProvider);
      if (pullOnly) {
        await engine.syncDown(
            modules: SyncDevice.modules, clearBeforeImport: false);
        return null;
      }
      return await engine.syncUp(modules: SyncDevice.modules);
    } on StateError catch (e) {
      if (failAfter == null) {
        log.add('  失败：${e.message}');
        rethrow;
      }
      return null;
    } finally {
      cloud.failAfter = null;
      await _stamp(d);
    }
  }

  /// 网络恢复，各同步几轮，然后逐格核对。
  Future<void> settle({bool onlyNeverSwept = false}) async {
    cloud.between = folder.between = null;
    for (var round = 0; round < 3; round++) {
      await syncFow();
      for (final d in linked) {
        await link(d);
      }
      for (final d in devices) {
        await sync(d);
      }
    }
    await syncFow();
    void wrong(String what) => fail('$what\n${log.join('\n')}');

    for (final layer in layers) {
      final cells = await devices.first.cells(layer);
      for (final d in devices.skip(1)) {
        final other = await d.cells(layer);
        if (!sameCells(cells, other)) {
          wrong('$layer：${devices.first.name} 有 ${cells.count} 格，'
              '${d.name} 有 ${other.count} 格，共同的 ${commonCells(cells, other)}');
        }
      }
      if (!sameCells(cells, cloudCells(layer))) wrong('$layer：云端与设备不一致');
      for (final c in litCells(cells)) {
        // 别的设备走的，也可能先从世界迷雾那边绕过来。
        final known = layer == landing
            ? fow.cells.contains(c.$1, c.$2)
            : walked.containsKey((layer, c.$1, c.$2));
        if (!known) wrong('$layer $c 从没走过却亮了');
      }
      for (final MapEntry(key: c, value: t) in walked.entries) {
        if (c.$1 != layer) continue;
        final lit = cells.contains(c.$2, c.$3), sweptAt = swept[c];
        if (onlyNeverSwept
            ? brushed[layer]!.contains(c.$2, c.$3)
            : excused.contains(c)) {
          continue;
        }
        if (sweptAt == null || sweptAt < t) {
          if (!lit) wrong('$c 走过（$t）却丢了，擦除于 $sweptAt');
        } else if (lit) {
          wrong('$c 擦掉了（$sweptAt）又亮起来');
        }
      }
    }
    bool swiped(int x, int y) => brushed.values.any((b) => b.contains(x, y));
    final lit = unionOf([for (final l in layers) await devices.first.cells(l)]);
    for (final (x, y) in litCells(fowWalked)) {
      if (!swiped(x, y) && !lit.contains(x, y)) wrong('世界迷雾走过的 ($x, $y) 没带过来');
    }
    for (final (layer, x, y) in walked.keys) {
      if (!brushed[layer]!.contains(x, y) && !fow.cells.contains(x, y)) {
        wrong('($layer, $x, $y) 没送到世界迷雾');
      }
    }
    final expected = points.difference(deletedPoints);
    for (final d in devices) {
      final uuids = [
        for (final p in await d.db.select(d.db.trackPoints).get()) p.uuid,
      ];
      if (uuids.length != expected.length ||
          !expected.containsAll(uuids)) {
        wrong('${d.name} 的轨迹点不对：多了 '
            '${uuids.toSet().difference(expected)}，少了 '
            '${expected.difference(uuids.toSet())}');
      }
    }

    // 都没再动过：只看一眼总目录。
    for (final d in devices) {
      await sync(d);
      if (linked.contains(d)) await link(d);
    }
    for (final d in linked) {
      folder.getLog.clear();
      folder.putLog.clear();
      final r = await link(d);
      if (r!.pulled + r.pushed != 0 ||
          folder.getLog.isNotEmpty ||
          folder.putLog.isNotEmpty) {
        wrong('${d.name} 与世界迷雾没变过也在传：'
            '读 ${folder.getLog}，写 ${folder.putLog}');
      }
    }
    for (final d in devices) {
      cloud.getLog.clear();
      cloud.putLog.clear();
      final deletes = cloud.deletes;
      final r = await sync(d);
      if (r!.uploaded != 0 ||
          cloud.putLog.isNotEmpty ||
          cloud.deletes != deletes ||
          cloud.getLog.length != 1) {
        wrong('${d.name} 没变过也在传：读 ${cloud.getLog}，写 ${cloud.putLog}');
      }
    }
  }
}
