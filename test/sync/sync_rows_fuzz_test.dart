import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' show Value, Variable, driftRuntimeOptions;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/sync/onedrive_sync_engine.dart';
import 'package:explore_journal/services/sync/sync_net.dart';

import '../support/fog_compare.dart';
import '../support/sync_world.dart';

/// 几台设备随机写手账、改、删、建图层、并图层、走路、断网、存储写满，最后核对：写过的一篇
/// 不少，删掉的不回来，并走的图层里的东西都在，几台设备一模一样。迷雾逐格的规则另见
/// sync_fuzz_test。`SYNC_FUZZ=300` 多跑一些。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  SyncNet.backoff = const Duration(milliseconds: 1);
  final rounds = int.parse(Platform.environment['SYNC_FUZZ'] ?? '8');
  final first = int.parse(Platform.environment['SYNC_FUZZ_FROM'] ?? '1');

  late DebugPrintCallback print;
  setUp(() {
    print = debugPrint;
    debugPrint = (_, {wrapWidth}) {};
  });
  tearDown(() => debugPrint = print);

  for (var i = 0; i < rounds; i++) {
    for (final overlap in [false, true]) {
      test('${overlap ? '同时' : '轮流'}同步 #${first + i}',
          () => _World(first + i).play(overlap: overlap),
          timeout: const Timeout(Duration(minutes: 2)));
    }
  }
}

class _World {
  _World(int seed) : rng = Random(seed) {
    devices = [
      for (var i = 0; i < 2 + seed % 2; i++)
        SyncDevice('设备$i', cloud, disk: disks[i]),
    ];
  }

  static const modules = {
    'journal', 'layers', 'fog_tiles', 'track_points', 'trips', //
    'song_favorites', 'chat_messages',
  };

  final Random rng;
  final cloud = FlakyStorage();
  final disks = [for (var i = 0; i < 3; i++) FullDisk()];
  late final List<SyncDevice> devices;
  final log = <String>[];

  /// 手账 → 可以接受的标题。同时改的留哪一份都行。
  final titles = <String, Set<String>>{};

  final gone = <String>{}, points = <String>{};
  final merged = <String>{};
  Map<String, Uint8List>? _old;
  final walked = FogCells();

  int now = 0;
  final _epoch = DateTime.now().subtract(const Duration(days: 60));

  T pick<T>(List<T> from) => from[rng.nextInt(from.length)];

  /// 库里的时间只到秒，用真实时间的话所有事都发生在同一秒。一步算一分钟。
  Future<void> _stamp(SyncDevice d) async {
    final cut = DateTime.now().subtract(const Duration(days: 1));
    final at = _epoch.add(Duration(minutes: now));
    for (final (table, column) in [
      ('journal_entries', 'updated_at'),
      ('track_layers', 'updated_at'),
      ('merged_trips', 'updated_at'),
      ('fog_tiles', 'updated_at'),
      ('tombstones', 'deleted_at'),
    ]) {
      await d.db.customUpdate(
          'UPDATE $table SET $column = ? WHERE $column > ?',
          variables: [Variable.withDateTime(at), Variable.withDateTime(cut)]);
    }
  }

  Future<List<JournalEntry>> journals(SyncDevice d) =>
      d.db.select(d.db.journalEntries).get();

  Future<void> _step(SyncDevice d) async {
    now++;
    final layers = await d.db.allLayers(), layer = pick(layers);
    switch (rng.nextInt(100)) {
      case < 16:
        final id = 'j$now';
        await d.db.insertJournal(JournalEntriesCompanion.insert(
            uuid: Value(id),
            time: _epoch.add(Duration(minutes: now)),
            lat: 30,
            lng: 104,
            title: id,
            updatedAt: Value(_epoch.add(Duration(minutes: now))),
            layerId: layer.id));
        titles[id] = {id};
        log.add('$now ${d.name} 写 $id 在 ${layer.name}');
      case < 30:
        final all = await journals(d);
        if (all.isEmpty) return;
        final j = pick(all), title = '${j.uuid}改$now';
        await d.db.updateJournal(
            j.id, JournalEntriesCompanion(title: Value(title)));
        // 别处有这台没见过的改动：谁先谁后都说得通。
        var alone = true;
        for (final o in devices) {
          final theirs =
              (await journals(o)).where((e) => e.uuid == j.uuid).firstOrNull;
          if (o != d && theirs != null && theirs.title != j.title) alone = false;
        }
        final known = titles[j.uuid]!;
        if (alone && known.length == 1) known.clear();
        known.add(title);
        log.add('$now ${d.name} 改 $title');
      case < 36:
        final all = await journals(d);
        if (all.isEmpty) return;
        final j = pick(all);
        await d.db.deleteJournalById(j.id);
        gone.add(j.uuid);
        log.add('$now ${d.name} 删 ${j.uuid}');
      case < 46:
        final x = 8192 * (400 + rng.nextInt(3)) + rng.nextInt(400);
        final cells = FogCells()..addLine(x, 8192 * 210, x + 30, 8192 * 210 + 9);
        await FogEngine(d.db).mergeCells(cells, layer.id);
        walked.addAll(cells);
        await d.db.insertPoints([
          TrackPointsCompanion.insert(
              uuid: Value('p$now'),
              lat: 30,
              lng: 104,
              time: _epoch.add(Duration(days: rng.nextInt(50))),
              layerId: layer.id),
        ]);
        points.add('p$now');
        log.add('$now ${d.name} 走路 p$now 在 ${layer.name}');
      case < 52:
        await d.db.insertLayer(TrackLayersCompanion.insert(
            uuid: Value('l$now'),
            // 几台设备上、同一台设备上都会有重名的。
            name: rng.nextBool() ? '晨跑' : 'l$now',
            colorValue: 0,
            createdAt: _epoch.add(Duration(minutes: now))));
        log.add('$now ${d.name} 建图层 l$now');
      case < 60:
        final others = layers.where((l) => l.id != layer.id).toList();
        // 两台把同一个图层并去不同的地方，里面的点各在各的图层，算不出谁对。重名的会和别的设备
        // 上的合成一个，也是并走，所以只往里并。
        if (others.isEmpty ||
            layer.uuid == kDefaultLayerUuid ||
            layer.name == '晨跑') {
          return;
        }
        if (!merged.add(layer.uuid)) return;
        final into = pick(others);
        await d.db.mergeLayers([layer.id], into.id);
        log.add('$now ${d.name} 并图层 ${layer.uuid} → ${into.uuid}');
      case < 63:
        await d.db.insertMergedTrip(MergedTripsCompanion.insert(
            uuid: Value('t$now'),
            name: 't$now',
            segmentsJson: '[]',
            createdAt: _epoch));
        log.add('$now ${d.name} 行程 t$now');
      case < 64:
        // 用户清空了云端的文件夹，或者换到了另一个空账号，而我们认不出是换了。
        cloud.store.clear();
        log.add('$now 云端被清空');
      case 64:
        _old ??= Map.of(cloud.store);
      case 65:
        // 服务器从备份里恢复，云端退回早先的样子。
        if (_old == null) return;
        cloud.store
          ..clear()
          ..addAll(_old!);
        _old = null;
        log.add('$now 云端退回旧版');
      case < 82:
        await sync(d);
      case < 90:
        await sync(d, failAfter: rng.nextInt(14), late: rng.nextBool());
      case < 95:
        final disk = disks[devices.indexOf(d)]
          ..table = pick(const [
            'journal_entries', 'track_points', 'track_layers', 'fog_tiles', //
            'merged_trips', 'local_meta', 'tombstones', 'fog_sync_bases', //
          ]);
        log.add('  （${disk.table} 写不进）');
        await sync(d, mayFail: true);
        disk.table = null;
      default:
        await sync(d, pullOnly: true);
    }
    await _stamp(d);
  }

  Future<void> sync(SyncDevice d,
      {int? failAfter,
      bool late = false,
      bool pullOnly = false,
      bool mayFail = false}) async {
    cloud
      ..failAfter = failAfter
      ..late = late;
    log.add('$now ${d.name} ${pullOnly ? '拉取' : '同步'}'
        '${failAfter == null ? '' : '，$failAfter 个请求后断网'}');
    final engine = d.container.read(syncEngineProvider);
    try {
      pullOnly
          ? await engine.syncDown(modules: modules, clearBeforeImport: false)
          : await engine.syncUp(modules: modules);
    } on StateError catch (e) {
      if (failAfter == null && !mayFail) fail('${e.message}\n${log.join('\n')}');
      log.add('  没做完：${e.message}');
    } finally {
      cloud.failAfter = null;
    }
  }

  Future<void> play({required bool overlap}) async {
    for (var i = 0; i < 60; i++) {
      final d = pick(devices);
      if (overlap) {
        var skip = rng.nextInt(20);
        final others = devices.where((o) => o != d).toList();
        cloud.between = () async {
          if (skip-- == 0) await sync(pick(others));
        };
      }
      await _step(d);
      cloud.between = null;
    }
    for (var i = 0; i < 3; i++) {
      for (final d in devices) {
        now++;
        await sync(d);
        await _stamp(d);
      }
    }
    await _check();
    final puts = cloud.puts;
    for (final d in devices) {
      await sync(d);
    }
    expect(cloud.puts, puts,
        reason: '没有变化还在传：${cloud.putLog.skip(puts)}\n${log.join('\n')}');
    for (final d in devices) {
      await d.close();
    }
  }

  Future<void> _check() async {
    String? before;
    for (final d in devices) {
      final layers = {for (final l in await d.db.allLayers()) l.id: l.uuid};
      final own = {for (final j in await journals(d)) j.uuid: j};
      String trace(Object about) => '${d.name} $about\n${log.join('\n')}';
      expect(own.keys.toSet(), titles.keys.toSet().difference(gone),
          reason: trace('手账'));
      for (final j in own.values) {
        expect(titles[j.uuid], contains(j.title), reason: trace(j.uuid));
        expect(layers.keys, contains(j.layerId), reason: trace(j.uuid));
      }
      final track = await d.db.select(d.db.trackPoints).get();
      expect({for (final p in track) p.uuid}, points, reason: trace('轨迹'));
      expect(track, hasLength(points.length), reason: trace('轨迹重复'));
      final fog = unionOf([for (final uuid in layers.values) await d.cells(uuid)]);
      expect(walked.minus(fog).count, 0, reason: trace('迷雾'));
      final state = [
        layers.values.toList()..sort(),
        [for (final j in own.values) '${j.uuid} ${j.title} ${layers[j.layerId]}']
          ..sort(),
        [for (final p in track) '${p.uuid} ${layers[p.layerId]}']..sort(),
        [
          for (final uuid in layers.values.toList()..sort())
            '$uuid ${(await d.cells(uuid)).count}',
        ],
        [for (final t in await d.db.allMergedTrips()) t.uuid]..sort(),
      ].join('\n');
      expect(state, before ?? state, reason: trace('几台不一样'));
      before = state;
    }
  }
}
