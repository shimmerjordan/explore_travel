import 'dart:math' as math;

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/geo/geocoding_service.dart';
import 'package:explore_journal/services/visits/stay_detector.dart'
    show StayParams;
import 'package:explore_journal/services/visits/visit_builder.dart';
import 'package:explore_journal/services/visits/visit_engine.dart';

const _home = (30.0, 104.0);
const _work = (30.05, 104.05);
const _shop = (30.02, 104.08);

void main() {
  late AppDb db;
  late VisitEngine engine;
  late int asked;
  late bool offline;
  late String spot;

  VisitEngine newEngine(AppDb db,
          {StayParams params = StayParams.defaults,
          Duration every = const Duration(minutes: 5)}) =>
      VisitEngine(db, params: params, every: every, lookup: (lat, lng) async {
        asked++;
        return offline
            ? null
            : GeocodeResult(
                country: '中国',
                province: '四川省',
                city: '成都市',
                spot: spot,
                source: 'test');
      });

  setUp(() {
    db = AppDb.forTesting(NativeDatabase.memory());
    asked = 0;
    offline = false;
    spot = '人民南路';
    engine = newEngine(db);
  });
  tearDown(() async {
    await engine.namePlaces(); // 等手上那趟查完再关库
    engine.dispose();
    await db.close();
  });

  DateTime at(int day, int hour, [int minute = 0]) =>
      DateTime(2026, 8, day, hour, minute);

  /// 在 [spot] 附近待 [minutes] 分钟，每 [every] 分钟记一个点。
  Future<void> dwell((double, double) spot, DateTime from, int minutes,
          {int layer = 1, int every = 5, AppDb? into}) =>
      (into ?? db).insertPoints([
        for (var m = 0; m <= minutes; m += every)
          TrackPointsCompanion.insert(
            lat: spot.$1 + (m.isEven ? 0.00005 : -0.00005),
            lng: spot.$2,
            time: from.add(Duration(minutes: m)),
            layerId: layer,
            accuracy: const Value(12),
          ),
      ]);

  Future<List<Visit>> visits([AppDb? from]) => (from ?? db)
      .visitsBetween(DateTime(2000), DateTime(2100));

  String clock(DateTime t) => '${t.day}日'
      '${'${t.hour}'.padLeft(2, '0')}:${'${t.minute}'.padLeft(2, '0')}';
  Future<List<String>> shown([AppDb? from]) async => [
        for (final v in await visits(from))
          '${clock(v.startedAt)}–${clock(v.endedAt)}',
      ];

  test('认出每段停留，每处建一个地点，名字只问一次', () async {
    await dwell(_home, at(20, 8), 120);
    await dwell(_work, at(20, 11), 300);
    await dwell((30.0001, 104.0001), at(20, 20), 60);
    await engine.catchUp();
    await engine.namePlaces();

    expect(await shown(), [
      '20日08:00–20日10:00',
      '20日11:00–20日16:00',
      '20日20:00–20日21:00',
    ]);
    final all = await visits();
    expect(all.every((v) => v.status == 0 && v.confidence > 0), isTrue);
    expect(all[0].placeId, all[2].placeId);
    expect(all[0].placeId, isNot(all[1].placeId));
    final places = await db.allPlaces();
    expect(places.map((p) => (p.name, p.city)), [
      ('人民南路', '成都市'),
      ('人民南路', '成都市'),
    ]);
    expect(asked, 2);

    await engine.catchUp();
    await engine.namePlaces();
    expect(asked, 2);
  });

  test('再算一遍什么都不变', () async {
    await dwell(_home, at(20, 8), 120);
    await engine.catchUp();
    await engine.namePlaces();
    final before = await visits();

    var changes = 0;
    final sub = engine.changes.listen((_) => changes++);
    await engine.catchUp();
    await engine.detectRange(at(20, 0), at(21, 0));
    await pumpEventQueue();
    await sub.cancel();
    expect(await visits(), before);
    expect(changes, 0);
  });

  test('同一处中间断了几个小时没有记录，接成一段', () async {
    await dwell(_home, at(20, 8), 60);
    await dwell(_home, at(20, 20), 60);
    await engine.catchUp();
    expect(await shown(), ['20日08:00–20日21:00']);
    expect((await visits()).single.bridgedSec, 11 * 3600);
  });

  test('待在一处停录两次，还是同一条到访，只是变长', () async {
    await dwell(_home, at(20, 22), 60);
    await engine.catchUp();
    final id = (await visits()).single.id;
    await dwell(_home, at(20, 23, 5), 9 * 60);
    await engine.catchUp();
    await dwell(_home, at(21, 18), 120);
    await engine.catchUp();
    expect(await shown(), ['20日22:00–21日20:00']);
    expect((await visits()).single.id, id);
  });

  test('一直录了三天才算，前两天的也在', () async {
    for (var d = 18; d <= 20; d++) {
      await dwell(_work, at(d, 9), 8 * 60);
      await dwell(_shop, at(d, 18), 40);
    }
    await engine.catchUp();
    expect(await shown(), [
      for (var d = 18; d <= 20; d++) ...[
        '$d日09:00–$d日17:00',
        '$d日18:00–$d日18:40',
      ],
    ]);
  });

  test('周五晚上停好车断电，周一早上再上电：61 小时都在那儿', () async {
    await dwell(_work, at(21, 17), 30);
    await dwell(_home, at(21, 19), 2, every: 1); // 停好车不到五分钟就断电
    await engine.catchUp();
    expect(await shown(), ['21日17:00–21日17:30']);

    await dwell(_home, at(24, 8), 3, every: 1);
    await engine.catchUp();
    expect(await shown(), ['21日17:00–21日17:30', '21日19:00–24日08:03']);
  });

  test('一个多小时才记一个点，也能攒成一段', () async {
    for (var h = 0; h < 12; h += 2) {
      await dwell(_home, at(20, h), 0);
      await engine.catchUp();
    }
    expect(await shown(), ['20日00:00–20日10:00']);
  });

  test('空库先算过，之后同步、导入进来的老轨迹照样认', () async {
    await engine.catchUp();
    await dwell(_home, at(20, 8), 60);
    await engine.catchUp();
    // 比已有的更早，还和它接得上
    await dwell(_home, at(20, 6), 60);
    await dwell(_work, at(3, 9), 60);
    await engine.catchUp();
    expect(await shown(), ['3日09:00–3日10:00', '20日06:00–20日09:00']);
  });

  test('到访被清空后，下次从头认', () async {
    await dwell(_home, at(20, 8), 60);
    await engine.catchUp();
    await engine.catchUp();
    await db.delete(db.visits).go();
    await db.delete(db.places).go();
    await engine.catchUp();
    expect(await shown(), ['20日08:00–20日09:00']);
  });

  test('轨迹擦掉了，凭它认出来的到访也没了', () async {
    await dwell(_home, at(20, 8), 60);
    await dwell(_work, at(20, 10), 60);
    await engine.catchUp();
    await db.erasePointsAround(_home.$1, _home.$2, 200);
    await engine.catchUp();
    expect(await shown(), ['20日10:00–20日11:00']);
  });

  test('两个图层各录了一份，合并后只算一次', () async {
    final other = await db.into(db.trackLayers).insert(
        TrackLayersCompanion.insert(
            name: '自驾', colorValue: 0, createdAt: at(1, 0)));
    await dwell(_home, at(20, 8), 60);
    await dwell(_home, at(20, 8, 2), 60, layer: other);
    await engine.catchUp();
    expect((await visits()).length, 2);
    await db.mergeLayers([other], 1);
    await engine.catchUp();
    expect(await shown(), ['20日08:00–20日09:02']);
  });

  group('用户处理过的', () {
    test('确认后还待在原地：接着拉长，不另提一条，也不算改动', () async {
      await dwell(_home, at(20, 8), 60);
      await engine.catchUp();
      await engine.confirm((await visits()).single);
      final before = (await visits()).single;

      await dwell(_home, at(20, 9, 5), 175);
      await engine.catchUp();
      final v = (await visits()).single;
      expect(await shown(), ['20日08:00–20日12:00']);
      expect((v.id, v.status, v.updatedAt), (before.id, 1, before.updatedAt));
    });

    test('删掉的不再提，反悔了还能找回来', () async {
      await dwell(_home, at(20, 8), 120);
      await engine.catchUp();
      final gone = await visits();
      await engine.remove(gone);
      await dwell(_home, at(20, 10, 5), 30);
      await engine.catchUp();
      await engine.detectRange(at(20, 0), at(21, 0));
      expect(await visits(), isEmpty);

      await engine.remove(gone, undo: true);
      await engine.detectRange(at(20, 0), at(21, 0));
      expect(await shown(), ['20日08:00–20日10:35']);
      expect((await visits()).single.id, gone.single.id);
    });

    test('别的设备上确认过的同步过来，这边认出来的让给它', () async {
      await dwell(_home, at(20, 8), 60);
      await dwell(_work, at(20, 10), 60);
      await engine.catchUp();
      await engine.catchUp();
      await db.insertVisits([
        VisitsCompanion.insert(
          uuid: const Value('from-phone'),
          layerId: 1,
          startedAt: at(20, 8),
          endedAt: at(20, 9),
          lat: _home.$1,
          lng: _home.$2,
          radius: 50,
          pointCount: 13,
          status: const Value(1),
          createdAt: at(20, 9),
        ),
      ]);
      await engine.catchUp();
      expect(await shown(), ['20日08:00–20日09:00', '20日10:00–20日11:00']);
      expect((await visits()).first.uuid, 'from-phone');
    });

    test('改到别的地点等于确认；没人用的自动地点下次启动清掉，起过名的留着', () async {
      await dwell(_home, at(20, 8), 60);
      await dwell(_work, at(20, 12), 60);
      await engine.catchUp();
      final [atHome, atWork] = await visits();
      final home = atHome.placeId!;
      await engine.namePlace(atHome, '家');
      await engine.assignPlace(atWork, home);
      expect((await visits()).map((v) => (v.placeId, v.status)),
          [(home, 1), (home, 1)]);

      expect(await db.dropUnusedPlaces(), 1);
      final left = (await db.allPlaces()).single;
      expect((left.id, left.name, left.source), (home, '家', 1));
    });

    test('别的设备传来的到访缺了地点，起名时补建一个', () async {
      await db.insertVisits([
        VisitsCompanion.insert(
          layerId: 1,
          startedAt: at(20, 8),
          endedAt: at(20, 9),
          lat: _shop.$1,
          lng: _shop.$2,
          radius: 50,
          pointCount: 13,
          status: const Value(1),
          createdAt: at(20, 9),
        ),
      ]);
      await engine.namePlace((await visits()).single, '菜市场');
      final place = (await db.allPlaces()).single;
      expect((place.name, place.lat, place.source), ('菜市场', _shop.$1, 1));
      expect((await visits()).single.placeId, place.id);
    });
  });

  group('地点名字', () {
    test('断网时不一个个去试，有网了再补上，不算改动', () async {
      for (final (i, s) in [_home, _work, _shop, (30.2, 104.2)].indexed) {
        await dwell(s, at(20, 8 + i * 2), 60);
      }
      offline = true;
      await engine.catchUp();
      await engine.namePlaces();
      expect(asked, 3);
      expect((await db.allPlaces()).map((p) => p.name).toSet(), {kUnnamedPlace});

      offline = false;
      await engine.catchUp();
      await engine.namePlaces();
      final places = await db.allPlaces();
      expect(places.map((p) => (p.name, p.updatedAt)).toSet(), {('人民南路', null)});
    });

    test('用户起过名的只补城市；旧版本起的「城市 · 未命名地点」换成新名字', () async {
      await dwell(_home, at(20, 8), 60);
      await dwell(_work, at(20, 12), 60);
      offline = true;
      await engine.catchUp();
      await engine.namePlaces();
      await engine.namePlace((await visits()).first, '家');
      await db.updatePlace(
          (await db.allPlaces()).last.id,
          const PlacesCompanion(
              name: Value('成都市 · 未命名地点'), city: Value('成都市')));

      offline = false;
      await engine.namePlaces();
      expect((await db.allPlaces()).map((p) => (p.name, p.city)),
          [('家', '成都市'), ('人民南路', '成都市')]);
    });

    test('问到了但没有街道名：记下城市，不再问', () async {
      spot = '';
      await dwell(_home, at(20, 8), 60);
      await engine.catchUp();
      await engine.namePlaces();
      await engine.namePlaces();
      final p = (await db.allPlaces()).single;
      expect((p.name, p.city, asked), (kUnnamedPlace, '成都市', 1));
    });
  });

  test('几趟一起叫也不会算重', () async {
    await dwell(_home, at(20, 8), 120);
    await Future.wait([
      engine.catchUp(),
      engine.detectRange(at(20, 0), at(21, 0)),
      engine.catchUp(),
    ]);
    expect(await shown(), ['20日08:00–20日10:00']);
    expect((await db.allPlaces()).length, 1);
  });

  test('漂移点不算', () async {
    await dwell(_home, at(20, 8), 60);
    await db.insertPoint(TrackPointsCompanion.insert(
        lat: 45, lng: 120, time: at(20, 8, 30), layerId: 1, flags: const Value(1)));
    await engine.catchUp();
    expect((await visits()).single.lat, closeTo(30.0, 0.001));
  });

  test('识别参数在后台也照样生效', () async {
    final strict = newEngine(db, params: const StayParams(minPoints: 30));
    addTearDown(strict.dispose);
    await dwell(_home, at(3, 9), 60);
    await strict.catchUp();
    expect(await visits(), isEmpty);
    await dwell(_home, at(12, 9), 200);
    await strict.catchUp();
    expect((await visits()).length, 1);
  });

  test('不停录也会隔一会儿自己补算', () async {
    final live = newEngine(db, every: const Duration(milliseconds: 100));
    addTearDown(live.dispose);
    live.start();
    await live.catchUp();
    await dwell(_home, at(20, 8), 60);
    await live.changes.first.timeout(const Duration(seconds: 5));
    expect(await shown(), ['20日08:00–20日09:00']);
  });

  test('一次算不完的分几步，最近两天的先出来', () async {
    final now = DateTime.now();
    await dwell(_home, DateTime(2024, 5, 1, 8), 60);
    // 一秒一个点一直在走
    await db.customStatement(
      'INSERT INTO track_points (uuid, lat, lng, time, layer_id) '
      'WITH RECURSIVE n(i) AS '
      '(SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < ?) '
      "SELECT 'p' || i, 31 + i * 0.0001, 105, ? + i, 1 FROM n",
      [
        VisitBuilder.batch + 5000,
        DateTime(2024, 6).millisecondsSinceEpoch ~/ 1000,
      ],
    );
    await dwell(_work, now.subtract(const Duration(hours: 3)), 60);

    final done = <int>[];
    final sub = engine.changes.listen((_) async => done.add((await visits()).length));
    await engine.catchUp();
    await pumpEventQueue();
    await sub.cancel();
    expect((await visits()).length, 2);
    expect(done.length, greaterThanOrEqualTo(2), reason: '最近两天先报一次');
  });

  test('分很多次零碎地算，和一次从头算结果一样', () async {
    final rnd = math.Random(7);
    final spots = [_home, _work, _shop, (30.1, 104.1), (30.15, 104.0)];
    final points = <TrackPointsCompanion>[];
    var t = at(1, 0);
    var here = spots.first;
    void add((double, double) p) => points.add(TrackPointsCompanion.insert(
        lat: p.$1 + rnd.nextDouble() * 0.0002,
        lng: p.$2 + rnd.nextDouble() * 0.0002,
        time: t,
        layerId: 1,
        accuracy: const Value(10)));
    for (var trip = 0; trip < 60; trip++) {
      final next = spots[rnd.nextInt(spots.length)];
      for (var i = 1; i < 20; i++) {
        t = t.add(const Duration(seconds: 30));
        add((
          here.$1 + (next.$1 - here.$1) * i / 20,
          here.$2 + (next.$2 - here.$2) * i / 20
        ));
      }
      here = next;
      // 有的待着一直记，有的中间断开几小时到几天，有的只停一两分钟
      final stay = rnd.nextInt(4);
      for (var i = 0; i < [2, 10, 40, 90][stay]; i++) {
        t = t.add(Duration(seconds: [30, 120, 300, 200][stay]));
        add(here);
      }
      if (rnd.nextInt(3) == 0) t = t.add(Duration(hours: rnd.nextInt(80)));
    }

    final whole = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(whole.close);
    final once = newEngine(whole);
    addTearDown(once.dispose);
    await whole.insertPoints(points);
    await once.catchUp();
    await once.namePlaces();

    for (var i = 0; i < points.length;) {
      final n = 1 + rnd.nextInt(120);
      await db.insertPoints(points.skip(i).take(n).toList());
      await engine.catchUp();
      i += n;
    }
    String key(Visit v) => '${v.startedAt}|${v.endedAt}|${v.pointCount}|'
        '${v.bridgedSec}|${v.lat.toStringAsFixed(6)}|${v.confidence}';
    expect((await visits()).map(key), (await visits(whole)).map(key));
    expect((await visits(whole)).length, greaterThan(20));
  });
}
