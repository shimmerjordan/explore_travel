import 'package:drift/drift.dart' show Value, Variable, driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/playback/merged_trip_model.dart';
import 'package:explore_journal/services/sync/onedrive_sync_engine.dart';

import '../support/sync_world.dart';

/// 一台设备删掉、合并图层，另一台同步之后也要是同样的结果：删掉的不能换个名字再冒出来，
/// 并走的一个点都不能少。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late SyncDevice phone, car;
  late FlakyStorage cloud;
  final now = DateTime.now();
  final before = now.subtract(const Duration(days: 20));
  final after = now.add(const Duration(hours: 1));

  Future<void> sync(SyncDevice d) =>
      d.container.read(syncEngineProvider).syncUp(modules: const {
        'journal', 'layers', 'fog_tiles', 'track_points', 'visits', 'trips', //
      });

  /// 第 [i] 段路，落在不同的瓦片里。
  FogCells road(int i) => FogCells()
    ..addLine(8192 * (400 + i) + 100, 8192 * 210 + 100, 8192 * (400 + i) + 300,
        8192 * 210 + 160);

  /// 在 [layer] 上走第 [i] 段路：两个点，加上点亮的格子。
  Future<void> walk(SyncDevice d, String layer, int i, DateTime at) async {
    final id = await d.layerId(layer);
    await d.db.insertPoints([
      for (final k in [0, 1])
        TrackPointsCompanion.insert(
            uuid: Value('road$i-$k'),
            lat: 30.0 + i,
            lng: 104,
            time: at.add(Duration(minutes: k)),
            layerId: id),
    ]);
    await FogEngine(d.db).mergeCells(road(i), id);
    for (final key in road(i).blocks.keys) {
      await d.db.customUpdate(
          'UPDATE fog_tiles SET updated_at = ? WHERE tile_x = ? AND tile_y = ?',
          variables: [
            Variable.withDateTime(at),
            Variable.withInt(FogCells.blockXOf(key)),
            Variable.withInt(FogCells.blockYOf(key)),
          ],
          updates: {d.db.fogTiles});
    }
  }

  /// 这台设备上：图层 → 走过哪几段路（轨迹 | 迷雾）、有几篇手账。
  Future<Map<String, String>> state(SyncDevice d) async {
    final out = <String, String>{};
    for (final l in await d.db.allLayers()) {
      final points = {
        for (final p in await d.db.pointsForLayer(l.id))
          p.uuid.substring(4).split('-').first,
      }.toList()
        ..sort();
      final cells = await d.cells(l.uuid);
      final lit = [
        for (var i = 0; i < 6; i++)
          if (road(i).minus(cells).isEmpty) '$i',
      ];
      final journals = (await d.db.select(d.db.journalEntries).get())
          .where((j) => j.layerId == l.id)
          .length;
      out[l.uuid] = '${points.join()}|${lit.join()}|$journals';
    }
    return out;
  }

  setUp(() async {
    cloud = FlakyStorage();
    phone = SyncDevice('phone', cloud);
    car = SyncDevice('car', cloud);
    for (final uuid in ['trip', 'work']) {
      await phone.db.insertLayer(TrackLayersCompanion.insert(
          uuid: Value(uuid), name: uuid, colorValue: 0, createdAt: before));
    }
    await walk(phone, kDefaultLayerUuid, 0, before);
    await walk(phone, 'trip', 1, before);
    await walk(phone, 'work', 2, before);
    await phone.db.insertJournal(JournalEntriesCompanion.insert(
        uuid: const Value('j'),
        time: before,
        lat: 30,
        lng: 104,
        title: '山里',
        layerId: await phone.layerId('trip')));
    await sync(phone);
    await sync(car);
    expect(await state(car), await state(phone));
  });
  tearDown(() async {
    await phone.close();
    await car.close();
  });

  /// 两台轮流同步到都没有变化。
  Future<void> settle(Map<String, String> want) async {
    for (var i = 0; i < 2; i++) {
      await sync(car);
      await sync(phone);
    }
    expect(await state(car), want);
    expect(await state(phone), want);
    // 重启也不会再冒出图层来。
    expect(await car.db.ensureLayersForContent(), 0);
    expect(await phone.db.ensureLayersForContent(), 0);
  }

  test('手机上合并图层，车机还没同步又在原图层上走了一段', () async {
    await phone.db.mergeLayers([await phone.layerId('trip')],
        await phone.layerId('work'));
    await walk(car, 'trip', 3, after);
    await sync(phone);
    await settle({kDefaultLayerUuid: '0|0|0', 'work': '123|123|1'});
  });

  test('手机上删掉图层：车机上轨迹和点亮的一起删，手账和之后走的留下', () async {
    await phone.db.deleteLayer(await phone.layerId('trip'));
    await walk(car, 'trip', 3, after);
    await sync(phone);
    await settle({kDefaultLayerUuid: '03|03|1', 'work': '2|2|0'});
  });

  test('旧版本合并的图层：分不清是删是并，车机上一样不少', () async {
    final trip = await phone.layerId('trip');
    await phone.db.mergeLayers([trip], await phone.layerId('work'));
    await phone.db.customStatement(
        "DELETE FROM tombstones WHERE uuid LIKE '%>%'");
    await walk(car, 'trip', 3, after);
    await sync(phone);
    await sync(car);
    expect(await state(car),
        {kDefaultLayerUuid: '013|013|0', 'work': '2|12|1'});
  });

  // 车机在同一周走了别的路、抢先传了，云端那周的文件里就还有这个图层的轨迹。
  test('手机上删掉图层，再收到车机更早传的那一周：删掉的不回来', () async {
    await walk(car, 'work', 4, before.add(const Duration(hours: 2)));
    await sync(car);
    await phone.db.deleteLayer(await phone.layerId('trip'));
    await sync(phone);
    await settle({kDefaultLayerUuid: '0|0|1', 'work': '24|24|0'});
  });

  test('手机上合并图层，再收到车机更早传的那一周：新走的也进目标图层', () async {
    await walk(car, 'trip', 4, before.add(const Duration(hours: 2)));
    await sync(car);
    await phone.db.mergeLayers([await phone.layerId('trip')],
        await phone.layerId('work'));
    await sync(phone);
    await settle({kDefaultLayerUuid: '0|0|0', 'work': '124|124|1'});
  });

  test('手机上合并图层，车机在原图层里改了手账、又写了一篇：都进目标图层', () async {
    await phone.db.mergeLayers([await phone.layerId('trip')],
        await phone.layerId('work'));
    final trip = await car.layerId('trip');
    await car.db.customUpdate(
        "UPDATE journal_entries SET title = '改过', updated_at = ? WHERE uuid = 'j'",
        variables: [Variable.withDateTime(after)]);
    await car.db.insertJournal(JournalEntriesCompanion.insert(
        uuid: const Value('k'),
        time: after,
        lat: 30,
        lng: 104,
        title: '新的',
        layerId: trip));
    await sync(car);
    await sync(phone);
    await settle({kDefaultLayerUuid: '0|0|0', 'work': '12|12|2'});
    expect({
      for (final j in await phone.db.select(phone.db.journalEntries).get())
        j.title,
    }, {'改过', '新的'});
  });

  test('手机上刚改了手账和行程的名字，车机接着合并了图层：改的都在，行程还找得到那几段', () async {
    await phone.db.insertMergedTrip(MergedTripsCompanion.insert(
        uuid: const Value('t'),
        name: '旧名字',
        segmentsJson: '[{"layer":"trip","startMs":0,"endMs":1}]',
        createdAt: before,
        updatedAt: Value(before)));
    await sync(phone);
    await sync(car);
    final hourAgo = Variable.withDateTime(
        now.subtract(const Duration(hours: 1)));
    await phone.db.customUpdate(
        "UPDATE journal_entries SET title = '改过', updated_at = ? WHERE uuid = 'j'",
        variables: [hourAgo]);
    await phone.db.customUpdate(
        "UPDATE merged_trips SET name = '新名字', updated_at = ?",
        variables: [hourAgo]);
    await phone.db.insertMergedTrip(MergedTripsCompanion.insert(
        uuid: const Value('u'),
        name: '刚合并的',
        segmentsJson: '[{"layer":"trip","startMs":2,"endMs":3}]',
        createdAt: now));
    await car.db.mergeLayers([await car.layerId('trip')],
        await car.layerId('work'));
    for (final d in [car, phone, car, phone]) {
      await sync(d);
    }
    for (final d in [phone, car]) {
      final j = await d.db.select(d.db.journalEntries).getSingle();
      expect((j.title, j.layerId), ('改过', await d.layerId('work')),
          reason: d.name);
      expect({
        for (final t in await d.db.allMergedTrips())
          t.name: decodeTripSegments(t.segmentsJson).single.layerUuid,
      }, {
        '新名字': 'work',
        '刚合并的': 'work',
      }, reason: d.name);
    }
  });

  test('手机建了图层在里面写了一篇，传到一半断网；车机这时也写了一篇：手账仍在它的图层里', () async {
    await phone.db.insertLayer(TrackLayersCompanion.insert(
        uuid: const Value('new'),
        name: '新图层',
        colorValue: 0,
        createdAt: now));
    await phone.db.insertJournal(JournalEntriesCompanion.insert(
        uuid: const Value('k'),
        time: now,
        lat: 30,
        lng: 104,
        title: '手机写的',
        layerId: await phone.layerId('new')));
    await walk(phone, 'new', 4, now);
    // 总目录最后才写，断在它之前。
    cloud.onRequest = (op, rel) {
      if (op == 'put' && rel.startsWith('fow/')) throw StateError('断网了');
    };
    await expectLater(sync(phone), throwsStateError);
    cloud.onRequest = null;
    await car.db.insertJournal(JournalEntriesCompanion.insert(
        uuid: const Value('c'),
        time: now,
        lat: 30,
        lng: 104,
        title: '车机写的',
        layerId: await car.layerId('work')));
    await sync(car);
    final got = await car.db.select(car.db.journalEntries).get();
    expect(got.firstWhere((j) => j.uuid == 'k').layerId,
        await car.layerId('new'));
  });

  for (final restart in [false, true]) {
    test('车机把图层并进新建的图层，手机存储满、收不下那个图层'
        '${restart ? '，接着重启' : ''}：腾出空间再同步，路都在新图层里', () async {
      final disk = FullDisk(), pad = SyncDevice('平板', cloud, disk: disk);
      addTearDown(pad.close);
      await sync(pad);
      final to = await car.db.insertLayer(TrackLayersCompanion.insert(
          uuid: const Value('new'), name: '新的', colorValue: 0, createdAt: now));
      await car.db.mergeLayers([await car.layerId('trip')], to);
      await walk(pad, 'trip', 3, after);
      await sync(car);

      disk.table = 'track_layers';
      await expectLater(sync(pad), throwsStateError);
      disk.table = null;
      if (restart) await pad.db.ensureLayersForContent();
      for (var i = 0; i < 2; i++) {
        await sync(pad);
        await sync(car);
      }
      expect(await state(pad), {
        kDefaultLayerUuid: '0|0|0',
        'work': '2|2|0',
        'new': '13|13|1',
      });
      expect(await state(car), await state(pad));
      expect([
        for (final l in await pad.db.allLayers())
          if (l.uuid == 'new') l.name
      ], ['新的']);
    });
  }

  test('手机并走了图层，平板照着搬的时候存储满：没着落的先不传，腾出空间再同步都在目标图层里', () async {
    final disk = FullDisk(), pad = SyncDevice('平板', cloud, disk: disk);
    addTearDown(pad.close);
    await sync(pad);
    await walk(pad, 'trip', 3, after);
    // 目标图层里也走过这一段，两边的格子得合起来写。
    await FogEngine(pad.db).mergeCells(road(3), await pad.layerId('work'));
    await phone.db.mergeLayers(
        [await phone.layerId('trip')], await phone.layerId('work'));
    await sync(phone);

    disk.table = 'fog_tiles';
    await expectLater(sync(pad), throwsA(anything));
    disk.table = null;
    await sync(phone);
    await sync(pad);
    await sync(phone);
    expect(await state(pad),
        {kDefaultLayerUuid: '0|0|0', 'work': '123|123|1'});
    expect(await state(phone), await state(pad));
  });

  test('手机把图层并进刚建的图层，断在任何一步：车机里的都跟着去新图层', () async {
    final (from, into) = (await phone.layerId('trip'), 'new');
    await phone.db.insertLayer(TrackLayersCompanion.insert(
        uuid: Value(into), name: '新图层', colorValue: 0, createdAt: now));
    await phone.db.mergeLayers([from], await phone.layerId(into));
    // 车机还不知道图层没了，又在里面走了一段。
    await walk(car, 'trip', 3, after);
    var cuts = 0;
    for (var at = 1;; at++) {
      cloud.failAfter = at;
      try {
        await sync(phone);
        break;
      } on StateError {
        cuts++;
      } finally {
        cloud.failAfter = null;
      }
      // 车机自己也删过东西，这时会撞上手机传到一半的那份删除记录。
      await car.db.recordTombstones('song_favorites', ['song$at']);
      await sync(car);
    }
    expect(cuts, greaterThan(3));
    await sync(car);
    await settle({kDefaultLayerUuid: '0|0|0', 'work': '2|2|0', into: '13|13|1'});
  });

  test('手机合并图层传到一半断网，新来的设备这时第一次同步：路都在目标图层里', () async {
    await phone.db.mergeLayers([await phone.layerId('trip')],
        await phone.layerId('work'));
    final pads = <SyncDevice>[];
    for (var at = 1;; at++) {
      cloud.failAfter = at;
      try {
        await sync(phone);
        break;
      } on StateError {
        cloud.failAfter = null;
        final pad = SyncDevice('平板$at', cloud);
        pads.add(pad);
        addTearDown(pad.close);
        await sync(pad);
      }
    }
    cloud.failAfter = null;
    expect(pads.length, greaterThan(3));
    const want = {kDefaultLayerUuid: '0|0|0', 'work': '12|12|1'};
    for (var i = 0; i < 2; i++) {
      for (final d in [...pads, phone]) {
        await sync(d);
      }
    }
    expect([for (final d in pads) await state(d)], [for (final _ in pads) want]);
    await settle(want);
  });

  // 断在传哪个文件之前。最后一种没断，而是总目录丢了，看不出哪些是刚换过的。
  for (final cut in [
    '', 'tombstones.zip', 'journal.zip', '.ej_index.json', '总目录丢了', //
  ]) {
    final how = switch (cut) { '' => '', '总目录丢了' => '，$cut', _ => '，断在 $cut 之前' };
    test('新来的设备正同步着，手机恰好传了一次图层合并$how：路都在新图层里', () async {
      final pads = <SyncDevice>[];
      var from = 'trip';
      for (var at = 0, met = true; met; at++) {
        final into = 'new$at';
        await phone.db.insertLayer(TrackLayersCompanion.insert(
            uuid: Value(into), name: into, colorValue: 0, createdAt: now));
        await phone.db.mergeLayers(
            [await phone.layerId(from)], await phone.layerId(into));
        from = into;
        met = false;
        // 平板的第 [at] 个请求慢了一步，同时发出去的别的请求不受影响。
        var left = at;
        final pad = SyncDevice(
            '平板$at',
            GatedStorage(cloud, (_, __) async {
              if (left-- != 0) return;
              met = true;
              cloud.onRequest = (op, rel) {
                if (op == 'put' && rel == cut) throw StateError('断网了');
              };
              await sync(phone).onError<StateError>((_, __) {});
              cloud.onRequest = null;
            }));
        pads.add(pad);
        addTearDown(pad.close);
        if (cut == '总目录丢了') cloud.store.remove('.ej_index.json');
        await sync(pad);
        await sync(phone);
      }
      final want = {
        kDefaultLayerUuid: '0|0|0', 'work': '2|2|0', from: '1|1|1', //
      };
      for (final d in pads) {
        await sync(d);
      }
      expect({
        for (final d in pads)
          if (await state(d) case final got when '$got' != '$want') d.name: got,
      }, isEmpty);
      await settle(want);
    });
  }

  test('平板新建图层走了一段，传的时候手机抢先改了图层表，平板接着断网：新来的设备不会放错图层', () async {
    for (var cut = 0, broke = true; broke; cut++) {
      broke = false;
      final layer = 'new$cut';
      var watching = false, raced = false, left = cut;
      final pad = SyncDevice(
          '平板$cut',
          GatedStorage(cloud, (_, rel) async {
            if (!watching) return;
            if (!raced && rel == 'layers.zip') {
              raced = true;
              await phone.db.insertLayer(TrackLayersCompanion.insert(
                  uuid: Value('p$cut'),
                  name: 'p$cut',
                  colorValue: 0,
                  createdAt: now));
              await sync(phone);
            }
            if (raced && left-- == 0) {
              broke = true;
              throw StateError('断网了');
            }
          }));
      addTearDown(pad.close);
      await sync(pad);
      await pad.db.insertLayer(TrackLayersCompanion.insert(
          uuid: Value(layer), name: layer, colorValue: 0, createdAt: now));
      final id = await pad.layerId(layer);
      await pad.db.insertPoints([
        TrackPointsCompanion.insert(
            uuid: Value(layer), lat: 30, lng: 104, time: before, layerId: id),
      ]);
      watching = true;
      await sync(pad).onError<StateError>((_, __) {});
      watching = false;
      final late = SyncDevice('新设备$cut', cloud);
      addTearDown(late.close);
      await sync(late);
      await sync(pad);
      await sync(late);
      final got = (await late.db.select(late.db.trackPoints).get())
          .firstWhere((p) => p.uuid == layer);
      expect(got.layerId, await late.layerId(layer), reason: '断在第 $cut 个请求');
    }
  });

  test('手机上有两个同名的图层（导入了两份同名的轨迹）：车机上也是两个，各走各的', () async {
    for (final (uuid, i) in [('a', 3), ('b', 4)]) {
      await phone.db.insertLayer(TrackLayersCompanion.insert(
          uuid: Value(uuid), name: '晨跑', colorValue: 0, createdAt: now));
      await walk(phone, uuid, i, now);
    }
    await sync(phone);
    await settle({
      kDefaultLayerUuid: '0|0|0',
      'trip': '1|1|1',
      'work': '2|2|0',
      'a': '3|3|0',
      'b': '4|4|0',
    });
    final puts = cloud.puts;
    await sync(car);
    await sync(phone);
    expect(cloud.puts, puts);
  });

  test('两台各自建了同名的图层，合成一个以后，车机上合并过的行程还找得到那几段', () async {
    for (final (d, uuid, i) in [(phone, 'a', 3), (car, 'c', 4)]) {
      await d.db.insertLayer(TrackLayersCompanion.insert(
          uuid: Value(uuid), name: '周末', colorValue: 0, createdAt: now));
      await walk(d, uuid, i, now);
    }
    await car.db.insertMergedTrip(MergedTripsCompanion.insert(
        uuid: const Value('t'),
        name: '两段',
        segmentsJson: '[{"layer":"c","startMs":0,"endMs":1}]',
        createdAt: now));
    await sync(phone);
    await settle({
      kDefaultLayerUuid: '0|0|0',
      'trip': '1|1|1',
      'work': '2|2|0',
      'a': '34|34|0',
    });
    for (final d in [phone, car]) {
      final trip = (await d.db.allMergedTrips()).single;
      expect(decodeTripSegments(trip.segmentsJson).single.layerUuid, 'a',
          reason: d.name);
    }
  });

  test('车机把图层并进自己新建的「周末」，它又和手机上的「周末」合成一个：里面的都跟着去', () async {
    await phone.db.insertLayer(TrackLayersCompanion.insert(
        uuid: const Value('a'), name: '周末', colorValue: 0, createdAt: now));
    await sync(phone);
    await car.db.insertLayer(TrackLayersCompanion.insert(
        uuid: const Value('c'), name: '周末', colorValue: 0, createdAt: now));
    await car.db.mergeLayers(
        [await car.layerId('trip')], await car.layerId('c'));
    // 手机还不知道，又在原图层里走了一段。
    await walk(phone, 'trip', 3, after);
    await settle({
      kDefaultLayerUuid: '0|0|0',
      'work': '2|2|0',
      'a': '13|13|1',
    });
  });

  test('同步时手机接连抢先改了图层表、删除记录、手账：重来几轮，一次就同步完', () async {
    var n = 0;
    Future<void> change(SyncDevice d) async {
      final id = '${d.name}${n++}';
      await d.db.insertLayer(TrackLayersCompanion.insert(
          uuid: Value(id), name: id, colorValue: 0, createdAt: now));
      await d.db.recordTombstones('song_favorites', [id]);
      await d.db.insertJournal(JournalEntriesCompanion.insert(
          uuid: Value(id),
          time: now,
          lat: 30,
          lng: 104,
          title: id,
          layerId: await d.layerId(id)));
    }

    final races = ['layers.zip', 'layers.zip', 'tombstones.zip', 'journal.zip'];
    final pad = SyncDevice(
        '平板',
        GatedStorage(cloud, (op, rel) async {
          if (op != 'put' || races.isEmpty || rel != races.first) return;
          races.removeAt(0);
          await change(phone);
          await sync(phone);
        }));
    addTearDown(pad.close);
    final keep = [...races];
    races.clear();
    await sync(pad);
    await change(pad);
    races.addAll(keep);
    await sync(pad);
    expect(races, isEmpty);
    await sync(phone);
    await sync(pad);
    expect(await state(pad), await state(phone));
    expect((await pad.db.select(pad.db.journalEntries).get()).length, 6);
  });

  test('车机确认过的到访在被并走的图层里：手机收到后放进目标图层，云端也不少', () async {
    await car.db.insertVisits([
      VisitsCompanion.insert(
          uuid: const Value('v'),
          layerId: await car.layerId('trip'),
          startedAt: before,
          endedAt: before.add(const Duration(hours: 1)),
          lat: 31,
          lng: 104,
          radius: 50,
          pointCount: 9,
          status: const Value(1),
          createdAt: before,
          updatedAt: Value(before)),
    ]);
    await sync(car);
    await phone.db.mergeLayers([await phone.layerId('trip')],
        await phone.layerId('work'));
    await sync(phone);
    final got = await phone.db.select(phone.db.visits).get();
    expect([for (final v in got) (v.uuid, v.layerId)],
        [('v', await phone.layerId('work'))]);
    expect(cloud.store.keys, contains('visits.zip'));
  });

  // 删除记录传上去了，还没来得及删云端的迷雾就断了。
  test('手机上删掉图层，同步断在半路：车机没见过的那段路不会在车机上复活', () async {
    await walk(phone, 'trip', 5, before);
    await sync(phone);
    await phone.db.deleteLayer(await phone.layerId('trip'));
    await phone.container.read(syncEngineProvider).syncUp(modules: const {
      'layers', 'journal', 'track_points', //
    });
    expect(cloud.store.keys.where((f) => f.startsWith('fow/trip/')), isNotEmpty);
    const want = {kDefaultLayerUuid: '0|0|1', 'work': '2|2|0'};
    await sync(car);
    expect(await state(car), want);
    await settle(want);
    expect(cloud.store.keys.where((f) => f.startsWith('fow/trip/')), isEmpty);
  });

  // 车机传完就卖了，云端是那段路唯一的一份。
  for (final (name, gone, want) in [
    ('合并', (int trip, int work) => phone.db.mergeLayers([trip], work),
        {kDefaultLayerUuid: '0|0|0', 'work': '124|124|1'}),
    ('删掉', (int trip, int work) => phone.db.deleteLayer(trip),
        {kDefaultLayerUuid: '04|04|1', 'work': '2|2|0'}),
  ]) {
    test('手机上$name图层，车机刚传上去的那段路还没收到，之后车机再也不来：不能丢', () async {
      await walk(car, 'trip', 4, after);
      await sync(car);
      await gone(await phone.layerId('trip'), await phone.layerId('work'));
      await sync(phone);
      expect(await state(phone), want);
    });
  }
}
