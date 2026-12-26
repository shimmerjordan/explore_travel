import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        ComparableExpr,
        QueryExecutor,
        QueryInterceptor,
        Value;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/geo/admin_regions.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/stats/country_days.dart';
import 'package:explore_journal/services/stats/footprint_stats.dart';
import 'package:explore_journal/services/stats/footprint_summary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 数着读了几天的点。
class _Reads extends QueryInterceptor {
  int days = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
      QueryExecutor executor, String statement, List<Object?> args) {
    if (statement.startsWith('SELECT layer_id, time, lat, lng')) days++;
    return super.runSelect(executor, statement, args);
  }
}

void main() {
  late AppDb db;
  late _Reads reads;
  late int walks, rides;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    reads = _Reads();
    db = AppDb.forTesting(NativeDatabase.memory().interceptWith(reads));
    Future<int> layer(String name) => db.insertLayer(
        TrackLayersCompanion.insert(
            name: name, colorValue: 0xFF26A69A, createdAt: DateTime(2026)));
    walks = await layer('走路');
    rides = await layer('骑车');
  });
  tearDown(() => db.close());

  Future<void> add(List<(double, double, DateTime)> points,
          {int? layer, int flags = 0}) =>
      db.batch((b) => b.insertAll(db.trackPoints, [
            for (final (lat, lng, at) in points)
              TrackPointsCompanion.insert(
                  lat: lat,
                  lng: lng,
                  time: at,
                  layerId: layer ?? walks,
                  flags: Value(flags)),
          ]));

  /// 从 [at] 起每分钟往北走约 100 米，走 [n] 步。
  Future<void> walk(DateTime at, [int n = 10, int? layer]) => add([
        for (var i = 0; i <= n; i++)
          (30 + 0.0009 * i, 104.0, at.add(Duration(minutes: i)))
      ], layer: layer);

  Future<FootprintSummary> measure() => FootprintSummary.measure(db);

  test('什么都没有', () async {
    final s = await measure();
    expect(s.totalMeters, 0);
    expect(s.recordedDays, 0);
    expect(s.currentStreak(DateTime(2026, 8, 27)), 0);
    expect(s.longestStreakDays, 0);
    expect(s.firstDay, isNull);
    expect(s.longestDay, isNull);
    expect(await FootprintSummary.saved(), isNull);
  });

  test('走一公里就是一公里，记在当天、当时', () async {
    await walk(DateTime(2026, 8, 20, 9));
    final s = await measure();
    expect(s.totalMeters, closeTo(1000, 15));
    expect(s.dailyMeters.keys, ['2026-08-20']);
    expect(s.hourly[9], 600, reason: '走了十分钟');
    expect(s.metersInYear(2026), closeTo(1000, 15));
    expect(s.metersInMonth(2026, 8), closeTo(1000, 15));
    expect(s.metersInMonth(2026, 7), 0);
    expect(s.firstDay, DateTime(2026, 8, 20));
  });

  test('隔了半小时以上、快得离谱的、标成飞点的都不算', () async {
    final day = DateTime(2026, 8, 20, 9);
    await add([
      (30.0, 104.0, day),
      (30.5, 104.0, day.add(const Duration(minutes: 60))),
      (30.5, 104.0, day.add(const Duration(minutes: 61))),
      (31.5, 104.0, day.add(const Duration(minutes: 62))),
    ]);
    await add([(30.501, 104.0, day.add(const Duration(seconds: 3630)))],
        flags: PointFlags.anomaly);
    final s = await measure();
    expect(s.totalMeters, 0);
    expect(s.recordedDays, 1);
    expect(s.hourly.every((v) => v == 0), isTrue);
  });

  test('屋里靠基站定位，一晚上来回跳：地图不画的点，里程也不算', () async {
    final night = DateTime(2026, 8, 20, 22);
    await db.batch((b) => b.insertAll(db.trackPoints, [
          for (var i = 0; i < 60; i++)
            TrackPointsCompanion.insert(
                lat: i.isEven ? 30.0 : 30.004,
                lng: 104,
                time: night.add(Duration(minutes: i)),
                layerId: walks,
                accuracy: Value(i.isEven ? 20 : 300)),
        ]));
    final s = await measure();
    expect(s.totalMeters, 0);
    expect(s.hourly[22], 0, reason: '停着不动时隔一阵记的点，不算在走');
    expect(pathDistanceMeters(await db.cleanPoints([walks])), 0);

    await db.update(db.trackPoints).write(
        const TrackPointsCompanion(accuracy: Value(300)));
    expect((await measure()).recordedDays, 1, reason: '在家待一天也算记了一天');
  });

  test('两个图层之间不连线；先后走的加在一起，同一趟记了两份的只算一份', () async {
    await add([(30.0, 104.0, DateTime(2026, 8, 20, 9))]);
    await add([(30.009, 104.0, DateTime(2026, 8, 20, 9, 5))], layer: rides);
    expect((await measure()).totalMeters, 0);
    await walk(DateTime(2026, 8, 21, 9));
    await walk(DateTime(2026, 8, 21, 15), 10, rides);
    await walk(DateTime(2026, 8, 22, 9));
    await walk(DateTime(2026, 8, 22, 9), 10, rides);
    final s = await measure();
    expect(s.dailyMeters['2026-08-21'], closeTo(2000, 30));
    expect(s.dailyMeters['2026-08-22'], closeTo(1000, 15));
    expect(s.hourly[9], 1200);
  });

  test('手机和车机都在录、记进同一个图层：里程和时长都按一台算', () async {
    // 二十分钟，车机每秒一个点，手机两秒一个、慢一秒、偏六米，中间等三次红灯。
    double along(int s) =>
        16.7 * (s - [for (var i = 300; i < s; i++) if (i % 400 >= 300 && i % 400 < 360) 1].length);
    final from = DateTime(2026, 8, 20, 9);
    Future<void> rec(int source, int every, int lag, double east) =>
        db.insertPoints([
          for (var s = 0; s <= 1200; s += every)
            TrackPointsCompanion.insert(
                lat: 30 + along(s - lag) / 111320,
                lng: 104 + east / 96400,
                time: from.add(Duration(seconds: s)),
                layerId: walks,
                flags: Value(PointFlags.ofSource(source))),
        ]);
    await rec(99, 1, 0, 0);
    final alone = await measure();
    await rec(77, 2, 1, 6);
    final both = await measure();
    expect(alone.totalMeters, closeTo(along(1200), 60));
    expect(both.totalMeters, closeTo(alone.totalMeters, 1));
    expect(alone.hourly[9], 1200 - 3 * 60, reason: '等红灯的三分钟不算在走');
    expect(both.hourly[9], closeTo(alone.hourly[9], 10));
    expect(pathDistanceMeters(await db.cleanPoints([walks])),
        closeTo(alone.totalMeters, 1));
  });

  test('跨过半夜那一步算在走到的那天，跨月也接得上', () async {
    final eve = DateTime(2026, 8, 31, 23, 50);
    await walk(eve, 20);
    final s = await measure();
    expect(s.dailyMeters['2026-08-31'], closeTo(900, 15));
    expect(s.dailyMeters['2026-09-01'], closeTo(1100, 15));
    // 和时间轴上按同样规矩加出来的是同一个数。
    expect(s.totalMeters,
        closeTo(pathDistanceMeters(await db.cleanPoints([walks])), 1e-6));
  });

  test('连着几天', () async {
    for (final d in [10, 11, 12, 15, 16, 17, 18]) {
      await add([(30.0, 104.0, DateTime(2026, 8, d, 9))]);
    }
    final s = await measure();
    expect(s.recordedDays, 7);
    expect(s.longestStreakDays, 4);
    // 今天是 19 号，还没出门，不算断。
    expect(s.currentStreak(DateTime(2026, 8, 19, 12)), 4);
    expect(s.currentStreak(DateTime(2026, 8, 18, 12)), 4);
    expect(s.currentStreak(DateTime(2026, 8, 21, 12)), 0);
  });

  test('再打开时先给上次的结果，只重算变过的月份', () async {
    for (var m = 1; m <= 6; m++) {
      await walk(DateTime(2026, m, 20, 9), m);
    }
    final first = await measure();
    expect(reads.days, 181);
    final saved = (await FootprintSummary.saved())!;
    expect(saved.dailyMeters, first.dailyMeters);
    expect(saved.hourly, first.hourly);
    expect(first.longestDay!.key, '2026-06-20');

    reads.days = 0;
    expect((await measure()).dailyMeters, first.dailyMeters);
    expect(reads.days, 0, reason: '一个点都没变，不该再读');

    await walk(DateTime(2026, 6, 21, 9), 5);
    final more = await measure();
    expect(reads.days, 30, reason: '只有六月变了');
    expect(more.dailyMeters['2026-06-21'], closeTo(500, 10));
    expect(more.dailyMeters['2026-01-20'], first.dailyMeters['2026-01-20']);
  });

  test('删掉的、挪到别的图层的，那个月都会重算', () async {
    await walk(DateTime(2026, 3, 1, 9));
    await walk(DateTime(2026, 4, 1, 9));
    await measure();
    await (db.delete(db.trackPoints)
          ..where((t) => t.time.isSmallerThanValue(DateTime(2026, 4))))
        .go();
    await db.update(db.trackPoints).write(
        TrackPointsCompanion(layerId: Value(rides)));
    final s = await measure();
    expect(s.dailyMeters.keys, ['2026-04-01']);
    expect(s.totalMeters, closeTo(1000, 15));
  });

  test('旧版本存下的、写坏了的，当作没有', () async {
    for (final junk in ['{"daily":{"2026-08-20":12}}', '{"2026-8":', '[]']) {
      SharedPreferences.setMockInitialValues({'footprint_stats_v2': junk});
      expect(await FootprintSummary.saved(), isNull, reason: junk);
    }
    await walk(DateTime(2026, 8, 20, 9));
    expect((await measure()).totalMeters, closeTo(1000, 15));
  });

  group('各国几天', () {
    LitRegion box(String country, double lat, double lng) => LitRegion(
          name: country,
          country: country,
          // 切掉一角的方块：外框里、边界外的点不能算。
          rings: [
            [
              LatLng(lat, lng),
              LatLng(lat, lng + 2),
              LatLng(lat + 2, lng),
            ]
          ],
          center: LatLng(lat, lng),
          bounds: (
            minLat: lat,
            minLng: lng,
            maxLat: lat + 2,
            maxLng: lng + 2
          ),
        );
    final lit = [box('中国', 30, 104), box('泰国', 13, 100)];

    test('那天到过就算，一天可以算两国；没点亮的地方不算', () async {
      await add([
        (30.5, 104.5, DateTime(2026, 8, 20, 9)),
        (13.5, 100.5, DateTime(2026, 8, 20, 21)),
        (13.5, 100.5, DateTime(2026, 8, 21, 8)),
        (0.0, -160.0, DateTime(2026, 8, 22, 8)),
        (31.9, 105.9, DateTime(2026, 8, 23, 8)),
      ]);
      expect(await countryDays(db, lit), {
        '中国': {'2026-08-20'},
        '泰国': {'2026-08-20', '2026-08-21'},
      });
      expect(await countryDays(db, const []), isEmpty);
    });

    test('国内的边界是国测局坐标，走过的点先换过去再比', () async {
      // 换成国测局坐标是东经 113.003 度。
      await add([(22.5, 112.998, DateTime(2026, 8, 20, 9))]);
      expect(await countryDays(db, [box('泰国', 22, 113), box('澳门', 22, 113)]),
          {'澳门': {'2026-08-20'}});
    });

    test('每个图层都看；飞点不算', () async {
      await add([(30.5, 104.5, DateTime(2026, 8, 20, 8))]);
      await add([(13.5, 100.5, DateTime(2026, 8, 20, 8, 10))], layer: rides);
      await add([(13.5, 100.5, DateTime(2026, 8, 25))],
          flags: PointFlags.anomaly);
      expect(await countryDays(db, lit), {
        '中国': {'2026-08-20'},
        '泰国': {'2026-08-20'},
      });
    });
  });
}
