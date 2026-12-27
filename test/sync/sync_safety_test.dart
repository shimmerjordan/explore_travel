import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value, Variable, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/ai/chat_session.dart';
import 'package:explore_journal/services/backup/backup_service.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/sync/onedrive_sync_engine.dart';
import 'package:explore_journal/services/sync/sync_net.dart';

import '../support/fog_compare.dart';
import '../support/legacy_fog.dart';
import '../support/sync_world.dart';

/// 看一眼交给它的归档，再照常导入。
class _Peek extends BackupService {
  _Peek(super.db, this.look);

  final void Function(Map<String, List<int>> files) look;

  @override
  Future<ImportSummary> importFromFiles(
    Map<String, List<int>> files, {
    required Set<String> modules,
    bool clearBeforeImport = false,
    bool restore = false,
    bool forSync = false,
    String? credentialsPassword,
    BackupProgress? onProgress,
  }) {
    look(files);
    return super.importFromFiles(files,
        modules: modules,
        clearBeforeImport: clearBeforeImport,
        restore: restore,
        forSync: forSync,
        credentialsPassword: credentialsPassword,
        onProgress: onProgress);
  }
}

/// 「数据绝不能丢」的几种具体情形。随机组合的见 sync_fuzz_test。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  SyncNet.backoff = const Duration(milliseconds: 1);

  /// 不碰 SharedPreferences 的模块。
  const all = {
    'journal', 'layers', 'fog_tiles', 'track_points', 'visits', 'trips',
    'chat_messages', 'song_favorites', //
  };
  late FlakyStorage cloud;
  final opened = <SyncDevice>[];

  SyncDevice device(String name) {
    final d = SyncDevice(name, cloud);
    opened.add(d);
    return d;
  }

  setUp(() => cloud = FlakyStorage());
  tearDown(() async {
    for (final d in opened) {
      await d.close();
    }
    opened.clear();
  });

  SyncEngine engine(SyncDevice d) => d.container.read(syncEngineProvider);
  Future<SyncUpResult> sync(SyncDevice d, [Set<String> modules = all]) =>
      engine(d).syncUp(modules: modules);

  /// 第 [i] 段路：落在不同的瓦片里。
  FogCells road(int i) => FogCells()
    ..addLine(8192 * (400 + i) + 100, 8192 * 210 + 100, 8192 * (400 + i) + 300,
        8192 * 210 + 160);

  /// 一台用了一阵子的设备：两个图层、[roads] 段路、三周轨迹、手账、三个人的聊天（两个中文名洗成文件名后一样）。
  Future<SyncDevice> seeded(String name, {int roads = 6}) async {
    final d = device(name);
    final b = await d.db.insertLayer(TrackLayersCompanion.insert(
        uuid: const Value('layer-b'),
        name: 'B',
        colorValue: 0,
        createdAt: DateTime(2026)));
    for (var i = 0; i < roads; i++) {
      await FogEngine(d.db).mergeCells(road(i), i.isEven ? 1 : b);
    }
    await d.db.insertPoints([
      for (final day in [1, 9, 20])
        TrackPointsCompanion.insert(
            uuid: Value('$name-p$day'),
            lat: 30,
            lng: 104,
            time: DateTime(2026, 3, day),
            layerId: 1),
    ]);
    await d.db.into(d.db.journalEntries).insert(JournalEntriesCompanion.insert(
        uuid: Value('$name-j'),
        time: DateTime(2026, 3, 1),
        lat: 30,
        lng: 104,
        title: '$name 的手账',
        layerId: 1));
    for (final peer in ['小明', '小红', 'peer-3']) {
      await d.db.into(d.db.chatMessages).insert(ChatMessagesCompanion.insert(
          uuid: Value('$name-$peer'),
          peerId: peer,
          author: peer,
          content: '你好',
          outbound: true,
          time: DateTime(2026, 3, 1)));
    }
    return d;
  }

  /// 库里都有什么。
  Future<Map<String, Object>> holdings(SyncDevice d) async => {
        'points': {
          for (final p in await d.db.select(d.db.trackPoints).get()) p.uuid,
        },
        'journal': {
          for (final j in await d.db.select(d.db.journalEntries).get()) j.uuid,
        },
        'chat': {
          for (final m in await d.db.select(d.db.chatMessages).get()) m.uuid,
        },
        for (final l in await d.db.allLayers())
          'fog ${l.uuid}': (await d.cells(l.uuid)).count,
      };

  Matcher fails(Object message) => throwsA(
      isA<StateError>().having((e) => e.message, 'message', message));

  Map<String, Uint8List> contents() => {
        for (final MapEntry(:key, :value) in cloud.store.entries)
          if (key != '.ej_index.json') key: value,
      };

  test('新装的设备点「同步」：云端一个文件都不少，内容全拿回来', () async {
    final a = await seeded('A');
    await sync(a);
    final before = contents();
    final b = device('B');
    final r = await sync(b);
    expect(r.deleted, 0);
    expect(contents(), before);
    expect(await holdings(b), await holdings(a));
  });

  test('只勾一个模块：别的文件原样不动，之后勾全了照样拿得到', () async {
    final a = await seeded('A');
    await sync(a);
    final before = contents();
    final b = device('B');
    await sync(b, const {'journal'});
    expect(contents(), before);
    expect((await holdings(b))['points'], isEmpty);
    await sync(b);
    expect(contents(), before);
    expect(await holdings(b), await holdings(a));
  });

  test('第一次同步断在任何一步：另一台接着用，谁的内容都不丢', () async {
    // 先数一共要几个请求，再挑几个断点。
    final probe = await seeded('A');
    await sync(probe);
    final steps = cloud.getLog.length + cloud.putLog.length;
    expect(steps, greaterThan(15));
    for (var at = 1; at < steps; at += 3) {
      cloud = FlakyStorage();
      final a = await seeded('A'), b = await seeded('B', roads: 2);
      cloud
        ..failAfter = at
        ..late = at.isEven;
      await expectLater(sync(a), throwsStateError, reason: '第 $at 步');
      cloud.failAfter = null;
      await sync(b);
      await sync(a);
      await sync(b);
      final got = await holdings(a);
      expect(await holdings(b), got, reason: '第 $at 步');
      expect(got['points'], hasLength(6));
      expect(got['journal'], {'A-j', 'B-j'});
      expect(got['chat'], hasLength(6));
      expect(got['fog layer-b'], 3 * road(0).count);
    }
  });

  test('两台同时同步，另一台不管插在哪一步、之后再也不联网：它传上来的都看得到', () async {
    for (var at = 0;; at++) {
      cloud = FlakyStorage();
      final a = await seeded('A'), b = await seeded('B');
      await sync(a);
      await sync(b);
      await sync(a);
      final layer = await b.db.insertLayer(TrackLayersCompanion.insert(
          uuid: const Value('layer-c'),
          name: 'C',
          colorValue: 0,
          createdAt: DateTime(2026)));
      for (final (d, on, i) in [(a, 1, 6), (b, layer, 7)]) {
        await FogEngine(d.db).mergeCells(road(i), on);
        await FogEngine(d.db).mergeCells(
            FogCells()..addLine(8192 * 400 + 900, 8192 * 210 + i, 8192 * 400 + 950, 8192 * 210 + i),
            1);
        await d.db.insertPoints([
          TrackPointsCompanion.insert(
              uuid: Value('late$i'),
              lat: 30,
              lng: 104,
              time: DateTime(2026, 3, 9, i),
              layerId: on),
        ]);
        await d.db.insertJournal(JournalEntriesCompanion.insert(
            uuid: Value('late$i'),
            time: DateTime(2026, 3, 9),
            lat: 30,
            lng: 104,
            title: d.name,
            layerId: on));
      }
      var step = 0, cut = false;
      cloud.between = () async {
        if (step++ != at) return;
        cut = true;
        await sync(b);
      };
      await sync(a);
      cloud.between = null;
      if (!cut) {
        expect(at, greaterThan(8));
        return;
      }
      await sync(a);
      final want = await holdings(b), got = await holdings(a);
      for (final kind in ['points', 'journal']) {
        expect(got[kind], containsAll(want[kind]! as Set), reason: '第 $at 步');
      }
      expect((await b.cells(kDefaultLayerUuid))
          .minus(await a.cells(kDefaultLayerUuid)).count, 0, reason: '第 $at 步');
      expect((await b.cells('layer-c')).minus(await a.cells('layer-c')).count, 0,
          reason: '第 $at 步');
      final c = await a.layerId('layer-c');
      expect((await a.db.select(a.db.journalEntries).get())
          .firstWhere((j) => j.uuid == 'late7').layerId, c, reason: '第 $at 步');
      expect((await a.db.select(a.db.trackPoints).get())
          .firstWhere((p) => p.uuid == 'late7').layerId, c, reason: '第 $at 步');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('断网后再点一次：只补没做完的，并告诉用户还剩多少', () async {
    final a = await seeded('A', roads: 40);
    // 还没轮到迷雾，不知道后面还有多少，就不乱报。
    cloud.failAfter = 6;
    await expectLater(sync(a),
        fails(matches(r'^断网了。已经同步好 \d+ 个文件，再点一次会接着来$')));
    cloud.failAfter = 34;
    await expectLater(
        sync(a),
        fails(matches(
            r'^断网了。已经同步好 \d+ 个文件，还剩 \d+ 个，再点一次会接着来$')));
    cloud.failAfter = null;
    final first = cloud.putLog.where((p) => p != '.ej_index.json').toList();
    expect(first.length, greaterThan(20));
    cloud.putLog.clear();
    await sync(a);
    final second = cloud.putLog.where((p) => p != '.ej_index.json').toList();
    expect(second.toSet().intersection(first.toSet()), isEmpty,
        reason: '传好的不用再传');
    expect({...first, ...second}, contents().keys.toSet());
  });

  test('总目录丢了或坏了：照实际文件重建，一个都不删', () async {
    final a = await seeded('A');
    await sync(a);
    final before = contents();
    for (final broken in [null, utf8.encode('{"meta')]) {
      if (broken == null) {
        cloud.store.remove('.ej_index.json');
      } else {
        await cloud.putSyncFile('.ej_index.json', broken);
      }
      cloud.putLog.clear();
      final r = await sync(a);
      expect((r.uploaded, r.deleted), (0, 0));
      expect(cloud.putLog, ['.ej_index.json']);
      expect(contents(), before);
      expect(await holdings(await () async {
        final b = device('B');
        await sync(b);
        return b;
      }()), await holdings(a));
    }
  });

  test('云端有文件坏了、没了：别的照常，有完整内容的设备一同步就补好', () async {
    final a = await seeded('A');
    await sync(a);
    final whole = contents();
    final tiles = [for (final f in whole.keys) if (f.startsWith('fow/')) f];
    // 坏一半、没一个，压缩包和迷雾都有。
    await cloud.putSyncFile('journal.zip', whole['journal.zip']!.sublist(0, 40));
    await cloud.putSyncFile(tiles[0], whole[tiles[0]]!.sublist(0, 60));
    cloud.store
      ..remove('chat/peer-3.zip')
      ..remove(tiles[1]);

    final b = device('B');
    final r = await sync(b);
    expect(r.pulled.warnings.single, contains('个文件不完整'));
    expect((await holdings(b))['points'], hasLength(3));
    expect((await holdings(b))['journal'], isEmpty);

    // 坏的不会让 A 少了什么，A 一同步云端就齐了，B 也就全了。
    final own = await holdings(a);
    await sync(a);
    expect(await holdings(a), own);
    expect(contents().keys.toSet(), whole.keys.toSet());
    expect((await sync(b)).pulled.warnings, isEmpty);
    expect(await holdings(b), own);
  });

  test('服务器比不了标签（总说冲突）：照样能同步完，两边一致', () async {
    cloud.neverMatches = true;
    final a = await seeded('A');
    final b = await seeded('B', roads: 2);
    for (final d in [a, b, a, b]) {
      await sync(d);
    }
    await FogEngine(a.db).mergeCells(road(0)..add(8192 * 400 + 9, 9), 1);
    await sync(a);
    await sync(b);
    expect(cloud.bounced, greaterThan(0));
    expect(await holdings(b), await holdings(a));
    cloud.putLog.clear();
    await sync(a);
    await sync(b);
    expect(cloud.putLog, isEmpty);
  });

  // 车机的钟慢几小时、停在好几年前都有。照着它记，刚改的反而比改之前的还「旧」。
  test('车机的钟慢了：在它上面改的，同步之后不会被改之前的盖回去', () async {
    final phone = await seeded('手机'), car = device('车机');
    // 手机的钟是准的，车机慢三小时，相当于手机记的都在车机的三小时以后。
    final ahead = DateTime.now().add(const Duration(hours: 3));
    for (final (table, name) in [
      ('journal_entries', 'title'), ('track_layers', 'name'), //
    ]) {
      await phone.db.customUpdate(
          "UPDATE $table SET $name = $name || '（手机改）', updated_at = ?",
          variables: [Variable.withDateTime(ahead)]);
    }
    await sync(phone);
    await sync(car);

    final j = await car.db.select(car.db.journalEntries).getSingle();
    await car.db.updateJournal(
        j.id, const JournalEntriesCompanion(title: Value('车机改')));
    final b =
        (await car.db.allLayers()).firstWhere((l) => l.uuid == 'layer-b');
    await car.db.updateLayer(b.copyWith(name: '车机改'));
    for (final d in [car, phone, car]) {
      await sync(d);
    }
    for (final d in [car, phone]) {
      expect((await d.db.select(d.db.journalEntries).getSingle()).title, '车机改');
      expect(
          (await d.db.allLayers()).firstWhere((l) => l.uuid == 'layer-b').name,
          '车机改');
    }
  });

  // 一行行往库里写，哪一行没写进去都当成「这行坏了」跳过的话，接着就会把缺了它的一份传上去。
  for (final (table, module, has) in [
    ('journal_entries', 'journal', '手机-j'),
    ('merged_trips', 'trips', '手机-t'),
    ('song_favorites', 'song_favorites', '手机-s'),
  ]) {
    test('存储满了，$module 没写进库：云端那份不能被换成残缺的，腾出空间就好', () async {
      final phone = await seeded('手机');
      await phone.db.insertMergedTrip(MergedTripsCompanion.insert(
          uuid: const Value('手机-t'),
          name: '国庆',
          segmentsJson: '[]',
          createdAt: DateTime(2026)));
      await phone.db.into(phone.db.songFavorites).insert(
          SongFavoritesCompanion.insert(
              uuid: const Value('手机-s'),
              songId: '1',
              title: '山',
              artist: '人',
              source: 'gd',
              addedAt: DateTime(2026)));
      await sync(phone);

      final disk = FullDisk(), car = SyncDevice('车机', cloud, disk: disk);
      opened.add(car);
      await car.db.into(car.db.journalEntries).insert(
          JournalEntriesCompanion.insert(
              uuid: const Value('车机-j'),
              time: DateTime(2026, 3, 2),
              lat: 30,
              lng: 104,
              title: '车机写的',
              layerId: 1));
      disk.table = table;
      try {
        await sync(car);
      } on StateError catch (_) {}
      String there() => [
            for (final e in ZipDecoder()
                .decodeBytes(cloud.store['$module.zip']!)
                .files)
              utf8.decode(e.content as List<int>),
          ].join();
      expect(there(), contains(has));
      Future<String?> done() => car.db.readMeta(SyncEngine.doneKeyOf(cloud));
      expect(await done(), isNull, reason: '有一样没同步成，不能显示「上次同步」');

      disk.table = null;
      await sync(car);
      expect(await done(), isNotNull);
      final got = await car.db
          .customSelect("SELECT 1 FROM $table WHERE uuid = '$has'")
          .get();
      expect(got, hasLength(1));
      expect(there(), contains(has));
    });
  }

  test('正在同步时再点：直接说，不叠着跑', () async {
    final a = await seeded('A');
    final first = sync(a);
    await expectLater(sync(a), fails('上一次同步还没做完，请等它结束'));
    await first;
    expect((await sync(a)).uploaded, 0);
  });

  test('清空本机再同步：全部拿回来，云端不受影响', () async {
    final a = await seeded('A');
    await sync(a);
    final own = await holdings(a), before = contents();
    for (final m in ['fog_tiles', 'track_points', 'journal', 'chat_messages']) {
      await a.container.read(backupServiceProvider).clearModule(m);
    }
    expect((await holdings(a))['points'], isEmpty);
    await sync(a);
    expect(await holdings(a), own);
    expect(contents(), before);
  });

  test('用云端的整个换掉本机：有一个文件不完整就不动手', () async {
    final a = await seeded('A');
    await sync(a);
    final b = await seeded('B');
    final own = await holdings(b);
    final tile = contents().keys.firstWhere((f) => f.startsWith('fow/'));
    final good = cloud.store[tile]!;
    await cloud.putSyncFile(tile, good.sublist(0, 50));
    Future<void> replace() => engine(b)
        .syncDown(modules: all, clearBeforeImport: true)
        .then((_) {});
    await expectLater(replace(), throwsStateError);
    expect(await holdings(b), own);

    await cloud.putSyncFile(tile, good);
    cloud.failAfter = 12;
    await expectLater(replace(), fails('断网了'));
    expect(await holdings(b), own, reason: '下载到一半断了也不动');
    cloud.failAfter = null;
    await replace();
    expect(await holdings(b), await holdings(a));
  });

  test('用云端的整个换掉本机：下载时别的设备正在换图层表，再拿时只有半个，也不动手', () async {
    final a = await seeded('A');
    await sync(a);
    final b = await seeded('B');
    final own = await holdings(b);
    final good = cloud.store['layers.zip']!;
    // 总目录丢了，看不出新旧，图层表会再拿一次。
    cloud.store.remove('.ej_index.json');
    var asked = 0;
    cloud.onRequest = (op, rel) {
      if (op == 'get' && rel == 'layers.zip' && ++asked == 2) {
        cloud.store[rel] = good.sublist(0, 50);
      }
    };
    Future<void> replace() => engine(b)
        .syncDown(modules: all, clearBeforeImport: true)
        .then((_) {});
    await expectLater(replace(), throwsStateError);
    expect(asked, greaterThan(1));
    expect(await holdings(b), own);

    cloud.onRequest = null;
    cloud.store['layers.zip'] = good;
    await replace();
    expect(await holdings(b), await holdings(a));
  });

  test('攒了几年的轨迹，云端只来一周：不把整张表读进内存', () async {
    const weeks = 30, each = 40;
    List<TrackPointsCompanion> week(int w, int n, int layer) => [
          for (var i = 0; i < n; i++)
            TrackPointsCompanion.insert(
                uuid: Value('w$w-$i'),
                lat: 30 + i / 1000,
                lng: 104,
                time: DateTime.utc(2023, 1, 1, 8, i).add(Duration(days: 7 * w)),
                layerId: layer),
        ];
    final a = device('A'), rows = RowCounter();
    final b = SyncDevice('B', cloud, disk: rows);
    opened.add(b);
    final layer = await a.layerId(kDefaultLayerUuid);
    for (var w = 0; w < weeks; w++) {
      await a.db.insertPoints(week(w, each, layer));
    }
    await sync(a);
    await sync(b);
    Future<int> count(SyncDevice d) async =>
        (await d.db.select(d.db.trackPoints).get()).length;
    expect(await count(b), weeks * each);

    await a.db.insertPoints([week(3, each + 1, layer).last]);
    await sync(a);
    rows.most = 0;
    await sync(b);
    expect(rows.most, lessThan(each * 4), reason: '单次查询读回的行数');
    expect(await count(b), weeks * each + 1);
  });

  test('从云端整个搬回来：轨迹用到哪一周才解开哪一周', () async {
    final a = await seeded('A');
    await sync(a);
    late Map<String, List<int>> given;
    final db = AppDb.forTesting(NativeDatabase.memory());
    final b = ProviderContainer(overrides: [
      dbProvider.overrideWithValue(db),
      backupServiceProvider.overrideWithValue(_Peek(db, (f) => given = f)),
      syncStorageProvider.overrideWithValue(cloud),
    ]);
    addTearDown(() async {
      b.dispose();
      await db.close();
    });
    await b.read(syncEngineProvider)
        .syncDown(modules: all, clearBeforeImport: true);
    final weeks = given.keys.where((k) => k.startsWith('track_points/'));
    expect(weeks, hasLength(greaterThan(1)));
    for (final week in weeks) {
      expect(given[week], isNotEmpty);
      expect(identical(given[week], given[week]), isFalse,
          reason: '$week 一直摊在内存里');
    }
  });

  ChatSession session(String id) => ChatSession(
      id: id,
      updatedAt: DateTime.now().subtract(const Duration(days: 1)),
      title: id);

  test('数据库外面存的那几样单独丢了：不当成用户删的，云端那份留着', () async {
    SharedPreferences.setMockInitialValues({});
    final a = device('A');
    await a.container.read(plannerHistoryProvider).put(session('keep'));
    await sync(a, const {'planner_history'});
    final before = contents();
    expect(before.keys, contains('planner_history.zip'));
    SharedPreferences.setMockInitialValues({});
    expect((await sync(a, const {'planner_history'})).deleted, 0);
    expect(contents(), before);
  });

  test('删掉的 AI 规划记录不会被云端带回来，别的设备也跟着删', () async {
    Future<Set<String>> ids(SyncDevice d) async => {
          for (final s
              in await d.container.read(plannerHistoryProvider).load())
            s.id,
        };
    // 两台设备的设置存在同一个地方，轮到谁就换成谁的。
    SharedPreferences.setMockInitialValues({});
    final a = device('A');
    final history = a.container.read(plannerHistoryProvider);
    await history.put(session('keep'));
    await history.put(session('gone'));
    await sync(a, const {'planner_history'});
    SharedPreferences.setMockInitialValues({});
    final b = device('B');
    await sync(b, const {'planner_history'});
    expect(await ids(b), {'keep', 'gone'});

    await b.container.read(plannerHistoryProvider).delete(['gone']);
    await sync(b, const {'planner_history'});
    expect(await ids(b), {'keep'});
    SharedPreferences.setMockInitialValues({});
    await a.container.read(plannerHistoryProvider).put(session('keep'));
    await a.container.read(plannerHistoryProvider).put(session('gone'));
    await sync(a, const {'planner_history'});
    expect(await ids(a), {'keep'});
  });

  group('旧版 App 留在云端的', () {
    Uint8List zip(Map<String, String> entries) {
      final a = Archive();
      entries.forEach((path, text) {
        final bytes = utf8.encode(text);
        a.addFile(ArchiveFile(path, bytes.length, bytes));
      });
      return Uint8List.fromList(ZipEncoder().encode(a)!);
    }

    final layers = jsonEncode([
      {
        'id': 7,
        'uuid': 'layer-old',
        'name': '旧图层',
        'colorValue': 0,
        'visible': true,
        'createdAt': '2026-01-01T00:00:00',
      }
    ]);
    String point(String uuid) => jsonEncode({
          'uuid': uuid,
          'lat': 30.5,
          'lng': 104.5,
          'time': '2026-01-03T09:00:00',
          'layerId': 7,
        });
    void put(Map<String, Uint8List> files) {
      cloud.store.addAll(files);
      cloud.store['.ej_index.json'] = Uint8List.fromList(utf8.encode(
          jsonEncode({for (final f in files.keys) f: 'md5-of-$f'})));
    }

    test('换成新布局后旧文件才删；没勾的模块没拿到之前，旧文件一直留着', () async {
      put({
        'meta.zip': zip({
          'manifest.json': '{"version":3}',
          'layers/layers.json': layers,
          'song_favorites/favorites.jsonl': jsonEncode({
            'uuid': 'fav',
            'songId': '1',
            'source': 'local',
            'title': '歌',
            'artist': '人',
            'addedAt': '2026-01-01T00:00:00',
          }),
        }),
        'tracks/2026-01.zip': zip({'track_points/2026-01.jsonl': point('旧')}),
      });
      final a = device('A');
      await sync(a, const {'track_points'});
      expect((await holdings(a))['points'], {'旧'});
      expect(cloud.store.keys, contains('meta.zip'), reason: '收藏还没拿');
      expect(cloud.store.keys, isNot(contains('tracks/2026-01.zip')));
      expect(cloud.store.keys.where((f) => f.startsWith('tracks/')),
          hasLength(1));

      await sync(a);
      expect(await a.db.select(a.db.songFavorites).get(), hasLength(1));
      expect(cloud.store.keys, isNot(contains('meta.zip')));
      final b = device('B');
      await sync(b);
      expect((await holdings(b))['points'], {'旧'});
      expect(await b.db.select(b.db.songFavorites).get(), hasLength(1));
      expect((await b.db.allLayers()).map((l) => l.name), contains('旧图层'));
    });

    test('粗迷雾先还原成细线再并，云端也换成细的；断在半路接着来', () async {
      const tile = 210 * 512 + 400;
      final line = FogCells()
        ..addLine(8192 * 400 + 300, 8192 * 210 + 300, 8192 * 400 + 900,
            8192 * 210 + 420);
      final fat = LegacyFog.expand(line);
      final name = tileIdToFilename(tile);
      put({
        'meta.zip': zip({
          'manifest.json': '{"version":3}',
          'layers/layers.json': layers,
        }),
        'fow/layer-old/$name': LegacyFog.file(tile, fat),
      });
      final a = device('A');
      // 第几个请求断都一样：不能把粗的并进本机。
      for (final at in [3, 5, 6]) {
        cloud.failAfter = at;
        try {
          await sync(a);
        } on StateError {
          // 预料之中。
        }
      }
      cloud.failAfter = null;
      await sync(a);
      final now = await a.cells('layer-old');
      expect(now.count, lessThan(line.count * 3 ~/ 2));
      expect(line.minus(now).count, lessThan(line.count ~/ 10));
      final up = parseFowTile(name, cloud.store['fow/layer-old/$name']!);
      expect(up.fat, isFalse);
      expect(sameCells(up.cells, now), isTrue);

      final b = device('B');
      await sync(b);
      expect(sameCells(await b.cells('layer-old'), now), isTrue);
      expect((await sync(a)).uploaded, 0);
    });

    test('旧版手动补亮过一大片：先从旧云端、旧备份里拿的设备也整块留着', () async {
      // 旧版「添加」会在圆心造一个点，画笔直径记在 width 上。
      const lat = 30.5, lng = 104.5;
      final x = FogEngine.lngToGlobalX(lng), y = FogEngine.latToGlobalY(lat);
      final fat = FogCells(), line = FogCells()..addLine(x - 90, y - 60, x - 60, y + 60);
      LegacyFog.revealPoint(fat, lat, lng, pen: 200);
      final dab = FogCells()..addAll(fat);
      fat.addAll(LegacyFog.expand(line));
      final files = {
        for (final id in fat.keysByTile().keys)
          'fow/layer-old/${tileIdToFilename(id)}': LegacyFog.file(id, fat),
      };
      final track = '${jsonEncode({
            ...jsonDecode(point('dab')) as Map,
            'width': 400,
          })}\n';
      put({
        'meta.zip': zip({
          'manifest.json': '{"version":3}',
          'layers/layers.json': layers,
        }),
        'tracks/2026-01.zip': zip({'track_points/2026-01.jsonl': track}),
        ...files,
      });
      final a = device('A'), b = device('B');
      await sync(a);
      await b.container.read(backupServiceProvider).importFromFiles({
        'layers/layers.json': utf8.encode(layers),
        'track_points/2026-01.jsonl': utf8.encode(track),
        ...files,
      }, modules: all);
      for (final d in [a, b]) {
        final now = await d.cells('layer-old');
        expect(dab.minus(now).count, 0, reason: d.name);
        expect(now.minus(dab).count, lessThan(line.count * 3 ~/ 2),
            reason: d.name);
      }
    });
  });
}
