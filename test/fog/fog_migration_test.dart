import 'dart:io';
import 'dart:math' as math;

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:explore_journal/core/geo_math.dart' as geo;
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_migration.dart';
import 'package:explore_journal/services/fog/fog_thinner.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/location/track_link.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fog_compare.dart';
import '../support/legacy_fog.dart';

typedef Fix = ({double lat, double lng, int tMs});

final _recently = DateTime.now().subtract(const Duration(days: 9));
final _longAgo = DateTime(2024, 5, 1, 8);

/// 每 [everySec] 秒一个点、每步 [meters] 米，缓缓拐弯，带一点定位抖动。
List<Fix> _ride(
  DateTime start, {
  int count = 300,
  int everySec = 5,
  double meters = 60,
  double lat = 41.8,
  double lng = 123.4,
  double heading = .3,
}) {
  final rnd = math.Random(count), out = <Fix>[];
  for (var i = 0; i < count; i++) {
    out.add((
      lat: lat + (rnd.nextDouble() - .5) * 6 / 111320,
      lng: lng + (rnd.nextDouble() - .5) * 6 / 83000,
      tMs: start.millisecondsSinceEpoch + i * everySec * 1000,
    ));
    heading += (rnd.nextDouble() - .45) * .12;
    lat += meters * math.sin(heading) / 111320;
    lng += meters * math.cos(heading) / (111320 * math.cos(lat * math.pi / 180));
  }
  return out;
}

FogCells _recorded(List<Fix> fixes, {double pen = 50}) {
  final out = FogCells();
  LegacyFog.record(out, fixes, pen: pen);
  return out;
}

/// 新版本录同一段路会画出来的线。
FogCells _traced(List<Fix> fixes) {
  final out = FogCells();
  for (final run in TrackLink.runs(fixes,
      (f) => (lat: f.lat, lng: f.lng, tMs: f.tMs, flags: 0, accuracy: null))) {
    FogEngine.tracePath(out, run.map((f) => (f.lat, f.lng)));
  }
  return out;
}

FogCells _discAt(double lat, double lng, double meters) => FogCells()
  ..addDisc(FogEngine.lngToGlobalX(lng), FogEngine.latToGlobalY(lat),
      (meters / FogEngine.metersPerPixelAt(lat)).ceil());

/// 迁移读完旧迷雾、正要开始算的时候停下来做点别的（录制、擦除……）。
class _Midway extends QueryInterceptor {
  Future<void> Function()? action;

  @override
  Future<List<Map<String, Object?>>> runSelect(
      QueryExecutor executor, String statement, List<Object?> args) async {
    if (statement.contains('FROM fog_erases')) {
      final run = action;
      action = null;
      await run?.call();
    }
    return super.runSelect(executor, statement, args);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDb db;
  late _Midway midway;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('ej_thin_');
    FogMigration.backupRoot = () async => tmp;
    midway = _Midway();
    db = AppDb.forTesting(NativeDatabase.memory().interceptWith(midway));
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<void> putFog(AppDb db, FogCells cells, int layerId,
          {DateTime? updatedAt}) =>
      db.batchUpsertFogTiles([
        for (final MapEntry(:key, value: bits) in cells.blocks.entries)
          FogTilesCompanion.insert(
            tileX: FogCells.blockXOf(key),
            tileY: FogCells.blockYOf(key),
            zoom: FogEngine.tileZoom,
            layerId: layerId,
            bitmap: bits,
            updatedAt: updatedAt ?? _longAgo,
          ),
      ]);

  Future<void> putPoints(AppDb db, List<Fix> fixes, int layerId,
          {bool imported = false}) =>
      db.insertPoints([
        for (final f in fixes)
          TrackPointsCompanion.insert(
            lat: f.lat,
            lng: f.lng,
            time: DateTime.fromMillisecondsSinceEpoch(f.tMs),
            layerId: layerId,
            accuracy: Value(imported ? null : 8),
            altitude: Value(imported ? null : 50),
            speed: Value(imported ? null : 10),
            width: const Value(14),
          ),
      ]);

  /// 旧版本录完一趟之后库里的样子。
  Future<void> recordLegacy(List<Fix> fixes, {int layerId = 1}) async {
    await putPoints(db, fixes, layerId);
    await putFog(db, unionOf([await fogCellsOfLayers(FogEngine(db), [layerId]), _recorded(fixes)]), layerId);
  }

  /// 旧版本的擦除：迷雾、范围里的轨迹点一起没，并留下擦除记录。
  Future<void> erase(double lat, double lng, double meters) async {
    await db.erasePointsAround(lat, lng, meters);
    await FogEngine(db)
        .erase(lat: lat, lng: lng, radiusMeters: meters, layerId: 1);
  }

  Future<FogCells> fogOf(AppDb db, [int layerId = 1]) =>
      fogCellsOfLayers(FogEngine(db), [layerId]);

  /// 每一行的内容（摘要）与更新时间，用来断定有没有被动过。
  Future<Map<int, (int, DateTime)>> rowsOf(int layerId) async => {
        for (final r
            in await db.fogTilesForLayers([layerId], FogEngine.tileZoom))
          FogCells.keyOf(r.tileX, r.tileY): (
            Object.hashAll(r.bitmap),
            r.updatedAt
          ),
      };

  Future<int> newLayer(String name) => db.insertLayer(
      TrackLayersCompanion.insert(
          name: name, colorValue: 0xFF1188EE, createdAt: _longAgo));

  List<File> backups() => Directory('${tmp.path}/旧迷雾备份').existsSync()
      ? Directory('${tmp.path}/旧迷雾备份').listSync().cast<File>()
      : const [];

  group('改写', () {
    test('旧版录的一趟，迁移后与新版录出来的逐格相同；再调用一次什么都不做', () async {
      final ride = _ride(_recently);
      await recordLegacy(ride);
      expect(await FogMigration.ensureThin(db), isTrue);
      expect(sameCells(await fogOf(db), _traced(ride)), isTrue);

      final rows = await rowsOf(1);
      expect(await FogMigration.ensureThin(db), isFalse);
      expect(await rowsOf(1), rows);
      expect((await db.select(db.localMeta).get()).map((m) => m.key),
          ['fog_thin']);
    });

    test('没有轨迹点的（导入的世界迷雾），按外形还原', () async {
      final roads = _traced(_ride(_recently, count: 500));
      final fat = LegacyFog.expand(roads);
      await putFog(db, fat, 1);
      expect(await FogMigration.ensureThin(db), isTrue);
      final got = await fogOf(db);
      expect(sameCells(got, FogThinner.thin(fat)), isTrue);
      expect(matchWithinOne(roads, got).recall, greaterThan(.99));
    });

    test('更新时间不变，变空的块整行删掉', () async {
      final ride = _ride(_recently);
      await recordLegacy(ride);
      final before = await rowsOf(1);
      await FogMigration.ensureThin(db);
      final after = await rowsOf(1);
      expect(after.length, lessThan(before.length));
      expect(before.keys, containsAll(after.keys));
      expect({for (final row in after.values) row.$2}, {_longAgo});
      for (final bits in (await fogOf(db)).blocks.values) {
        expect(FogCells.popcount(bits), greaterThan(0));
      }
    });

    test('本来就是细线的图层一格不动，也不留备份', () async {
      final ride = _ride(_recently, everySec: 20, meters: 400);
      await putPoints(db, ride, 1);
      // 中间缺着一截：点能连上，但那是用户自己的数据，不归迁移补。
      final thin = _traced(ride.take(100).toList());
      await putFog(db, thin, 1);
      final before = await rowsOf(1);
      expect(await FogMigration.ensureThin(db), isFalse);
      expect(await rowsOf(1), before);
      expect(backups(), isEmpty);
      expect(await db.readMeta('fog_thin'), isNotNull);
    });

    test('全新安装直接标记完成', () async {
      expect(await FogMigration.ensureThin(db), isFalse);
      expect(await db.readMeta('fog_thin'), isNotNull);
    });

    test('没有图层行的迷雾也照样改写；坏掉的点跳过', () async {
      final ride = _ride(_recently);
      await recordLegacy(ride, layerId: 77);
      await db.insertPoint(TrackPointsCompanion.insert(
          lat: double.infinity, lng: 1, time: _recently, layerId: 77));
      expect(await FogMigration.ensureThin(db), isTrue);
      expect(sameCells(await fogOf(db, 77), _traced(ride)), isTrue);
    });
  });

  group('补上旧版本没连的空档', () {
    test('高速上的一串圆点连成线：最近的、几年前的都一样', () async {
      for (final (layer, start) in [(1, _recently), (2, _longAgo)]) {
        final ride = _ride(start, count: 60, everySec: 10, meters: 330);
        await recordLegacy(ride, layerId: layer);
        await FogMigration.ensureThin(db);
        expect(sameCells(await fogOf(db, layer), _traced(ride)), isTrue);
        await db.writeMeta('fog_thin', null);
      }
    });

    test('停了十分钟以上、一步跨出两公里的不连', () async {
      final a = _ride(_recently, count: 60);
      final later = DateTime.fromMillisecondsSinceEpoch(a.last.tMs)
          .add(const Duration(minutes: 11));
      final b = _ride(later, count: 60, lat: a.last.lat + .005, lng: a.last.lng);
      await recordLegacy([...a, ...b]);
      await FogMigration.ensureThin(db);
      expect(sameCells(await fogOf(db), unionOf([_traced(a), _traced(b)])),
          isTrue);
    });

    test('补到原来没有迷雾的块，更新时间是走过那里的时间', () async {
      final ride = _ride(_recently, count: 40, everySec: 20, meters: 1500);
      await recordLegacy(ride);
      final before = await rowsOf(1);
      await FogMigration.ensureThin(db);
      final born = [
        for (final MapEntry(:key, :value) in (await rowsOf(1)).entries)
          if (!before.containsKey(key)) value.$2.millisecondsSinceEpoch,
      ];
      expect(born, isNotEmpty);
      for (final ms in born) {
        expect(ms, inInclusiveRange(ride.first.tMs - 1000, ride.last.tMs));
      }
    });
  });

  group('几条线的点在时间上交错', () {
    test('连着导入几份没有时间的文件，旧版本补的时间会重叠：各走各的', () async {
      final files = [
        _ride(_recently, count: 200, everySec: 1, meters: 120),
        _ride(_recently.add(const Duration(seconds: 40)),
            count: 210, everySec: 1, meters: 90, lat: 41.77),
        _ride(_recently.add(const Duration(seconds: 75)),
            count: 190, everySec: 1, meters: 200, lat: 41.72),
      ];
      for (final f in files) {
        await putPoints(db, f, 1, imported: true);
      }
      await putFog(db, unionOf(files.map(_recorded)), 1);
      await FogMigration.ensureThin(db);
      expect(sameCells(await fogOf(db), unionOf(files.map(_traced))), isTrue);
    });

    test('两台设备同时在录，一台停着、一台在八百米外走：中间不拉线', () async {
      final walk = _ride(_recently, meters: 25);
      final parked = _ride(_recently.add(const Duration(seconds: 2)),
          count: 299, meters: 0, lat: 41.793);
      await recordLegacy(walk);
      await recordLegacy(parked);
      await FogMigration.ensureThin(db);
      expect(
          sameCells(await fogOf(db), unionOf([_traced(walk), _traced(parked)])),
          isTrue);
    });
  });

  group('用户擦掉的不复活', () {
    test('擦过一段路：缺口保持空着，别处照常', () async {
      final ride = _ride(_recently);
      await recordLegacy(ride);
      final hole = ride[150];
      await erase(hole.lat, hole.lng, 120);
      await FogMigration.ensureThin(db);
      final got = await fogOf(db);
      final erased = _discAt(hole.lat, hole.lng, 120);
      expect(commonCells(got, erased), 0);
      expect(matchWithinOne(_traced(ride), got).precision, 1);
      // 除了被擦的一段，线都还在。
      final lost = _traced(ride).count - got.count;
      expect(lost, inInclusiveRange(20, 40));
    });

    test('擦掉整整一个路口那么大一片，点没了、空档能连，也不连过去', () async {
      final ride = _ride(_recently);
      await recordLegacy(ride);
      final hole = ride[150];
      await erase(hole.lat, hole.lng, 500);
      await FogMigration.ensureThin(db);
      expect(commonCells(await fogOf(db), _discAt(hole.lat, hole.lng, 500)), 0);
    });

    test('半年以前擦的，擦除记录已经清理，靠点的间隔认出来', () async {
      final ride = _ride(_longAgo);
      await recordLegacy(ride);
      final hole = ride[150];
      await erase(hole.lat, hole.lng, 300);
      await db.delete(db.fogErases).go();
      await FogMigration.ensureThin(db);
      expect(commonCells(await fogOf(db), _discAt(hole.lat, hole.lng, 300)), 0);
    });

    test('擦完之后又走过一遍，照样连上', () async {
      final ride = _ride(_recently, count: 60, everySec: 10, meters: 330);
      await putPoints(db, ride, 1);
      await putFog(db, _recorded(ride), 1);
      final mid = ride[30];
      for (final MapEntry(:key, value: mask)
          in _discAt(mid.lat, mid.lng, 2000).blocks.entries) {
        await db.recordFogErase(FogCells.blockXOf(key), FogCells.blockYOf(key),
            FogEngine.tileZoom, 1, mask,
            at: _recently.subtract(const Duration(days: 1)));
      }
      await FogMigration.ensureThin(db);
      expect(sameCells(await fogOf(db), _traced(ride)), isTrue);
    });

    test('迷雾清空了但轨迹点还在：不会按轨迹点重新点亮', () async {
      final kept = _ride(_recently);
      final cleared = _ride(_recently.add(const Duration(days: 1)), lat: 41.95);
      await recordLegacy(kept);
      await putPoints(db, cleared, 1);
      await FogMigration.ensureThin(db);
      expect(sameCells(await fogOf(db), _traced(kept)), isTrue);
    });
  });

  test('手动补的实心圆原样保留，不与走过的路连线', () async {
    final ride = _ride(_recently, count: 200);
    final fog = _recorded(ride), discs = <FogCells>[];
    for (var i = 0; i < 3; i++) {
      final lat = ride[60].lat + .01 + i * .004, lng = ride[60].lng;
      final disc = _discAt(lat, lng, 50);
      discs.add(disc);
      await db.into(db.trackPoints).insert(TrackPointsCompanion.insert(
          uuid: Value('m$i'),
          lat: lat,
          lng: lng,
          time: DateTime.fromMillisecondsSinceEpoch(ride[60 + i].tMs + 2000),
          layerId: 1,
          width: const Value(100)));
    }
    await putPoints(db, ride, 1);
    await putFog(db, unionOf([fog, ...discs]), 1);
    await FogMigration.ensureThin(db);
    expect(sameCells(await fogOf(db), unionOf([_traced(ride), ...discs])),
        isTrue);
  });

  group('备份', () {
    test('每个改写的图层存一份世界迷雾格式的旧迷雾，内容逐格一致', () async {
      final ride = _ride(_recently);
      final id = await newLayer('自驾/2024: 东北');
      await recordLegacy(ride, layerId: id);
      await FogMigration.ensureThin(db);
      expect(backups().map((f) => f.uri.pathSegments.last),
          ['自驾_2024_ 东北-$id.zip']);
      final saved = parseFowInputs([
        (name: 'a.zip', bytes: backups().single.readAsBytesSync()),
      ]);
      expect(sameCells(saved.cells, _recorded(ride)), isTrue);
    });

    test('存不下就不改写，说清原因；腾出空间后再来一次就好', () async {
      final ride = _ride(_recently);
      await recordLegacy(ride);
      final before = await rowsOf(1);
      // 目录的位置上摆着一个文件：建不了目录，和写满了一样是文件系统错误。
      final blocker = File('${tmp.path}/旧迷雾备份')..writeAsStringSync('x');
      await expectLater(FogMigration.ensureThin(db),
          throwsA(isA<FogMigrationException>()));
      expect(await rowsOf(1), before);
      expect(await db.select(db.localMeta).get(), isEmpty);

      blocker.deleteSync();
      expect(await FogMigration.ensureThin(db), isTrue);
      expect(sameCells(await fogOf(db), _traced(ride)), isTrue);
    });
  });

  group('中断与重试', () {
    test('第二个图层写到一半失败：第一个已完成，第二个原样，重试只做第二个', () async {
      final second = await newLayer('第二个');
      final a = _ride(_recently), b = _ride(_recently, lat: 40.1, count: 200);
      await recordLegacy(a);
      await recordLegacy(b, layerId: second);
      final before = await rowsOf(second);
      await db.customStatement('CREATE TABLE writes(layer INTEGER)');
      await db.customStatement('CREATE TRIGGER log AFTER INSERT ON fog_tiles '
          'BEGIN INSERT INTO writes VALUES (NEW.layer_id); END');
      await db.customStatement('CREATE TRIGGER full AFTER INSERT ON fog_tiles '
          'WHEN NEW.layer_id = $second AND '
          '(SELECT COUNT(*) FROM writes WHERE layer = $second) > 5 BEGIN '
          "SELECT RAISE(ABORT, 'database or disk is full'); END");

      await expectLater(FogMigration.ensureThin(db),
          throwsA(isA<FogMigrationException>()));
      expect(sameCells(await fogOf(db), _traced(a)), isTrue);
      expect(await rowsOf(second), before);
      expect(await db.readMeta('fog_thin'), isNull);

      await db.customStatement('DROP TRIGGER full');
      await db.customStatement('DELETE FROM writes');
      expect(await FogMigration.ensureThin(db), isTrue);
      expect(sameCells(await fogOf(db, second), _traced(b)), isTrue);
      final layers = await db
          .customSelect('SELECT DISTINCT layer AS l FROM writes')
          .get();
      expect(layers.map((r) => r.read<int>('l')), [second]);
    });

    test('写到一半断电：重新打开还是旧的，接着能做完', () async {
      final live = File('${tmp.path}/live.sqlite');
      final cut = File('${tmp.path}/cut.sqlite');
      var writes = 0;
      final db = AppDb.forTesting(NativeDatabase(live, setup: (raw) {
        // 缓存只留几页，事务没提交就会往库文件里写，断电时库文件是半新半旧的。
        raw.execute('PRAGMA cache_size = 4');
        raw.createFunction(
          functionName: 'power_cut',
          function: (_) {
            if (++writes == 40) {
              live.copySync(cut.path);
              File('${live.path}-journal').copySync('${cut.path}-journal');
            }
            return null;
          },
        );
      }));
      final ride = _ride(_recently, count: 900);
      await putPoints(db, ride, 1);
      await putFog(db, _recorded(ride), 1);
      final fat = live.readAsBytesSync();
      await db.customStatement('CREATE TEMP TRIGGER cut AFTER INSERT '
          'ON fog_tiles BEGIN SELECT power_cut(); END');
      expect(await FogMigration.ensureThin(db), isTrue);
      await db.close();
      expect(writes, greaterThan(40));
      expect(cut.readAsBytesSync(), isNot(fat), reason: '停在写了一半的时候');

      final reopened = AppDb.forTesting(NativeDatabase(cut));
      expect(sameCells(await fogOf(reopened), _recorded(ride)), isTrue);
      expect(await reopened.readMeta('fog_thin:1'), isNull);
      expect(await FogMigration.ensureThin(reopened), isTrue);
      expect(sameCells(await fogOf(reopened), _traced(ride)), isTrue);
      await reopened.close();
    });

    test('几处同时调用，共用同一次执行', () async {
      await recordLegacy(_ride(_recently));
      var runs = 0;
      midway.action = () async => runs++;
      final calls = [for (var i = 0; i < 3; i++) FogMigration.ensureThin(db)];
      expect(calls.toSet(), hasLength(1));
      expect(await Future.wait(calls), [true, true, true]);
      expect(runs, 1);
    });
  });

  group('一边迁移一边用', () {
    late List<Fix> ride;
    setUp(() async {
      ride = _ride(_recently);
      await recordLegacy(ride);
    });

    Future<void> record(List<Fix> fixes) async {
      await putPoints(db, fixes, 1);
      await FogEngine(db).mergeCells(_traced(fixes), 1);
    }

    test('新录的路留着，落在旧走廊里的也留着', () async {
      final fresh = _ride(DateTime.now(), count: 80, lat: 41.75);
      // 贴着旧路走，偏开 30 米：迷雾早就亮着，只有轨迹点知道走过。
      final beside = [
        for (final f in ride.skip(100).take(60))
          (
            lat: f.lat + 30 / 111320,
            lng: f.lng,
            tMs: DateTime.now().millisecondsSinceEpoch + f.tMs - ride.first.tMs
          ),
      ];
      midway.action = () async {
        await record(fresh);
        await record(beside);
      };
      await FogMigration.ensureThin(db);
      final got = await fogOf(db);
      for (final want in [_traced(ride), _traced(fresh), _traced(beside)]) {
        expect(commonCells(got, want), want.count);
      }
    });

    test('正在擦的不会被写回去：迷雾里的、正要补的空档里的都一样', () async {
      final sparse = _ride(_recently.add(const Duration(days: 1)),
          count: 60, everySec: 10, meters: 330, lat: 41.6);
      await recordLegacy(sparse);
      final a = ride[150];
      final gap = (
        lat: (sparse[30].lat + sparse[31].lat) / 2,
        lng: (sparse[30].lng + sparse[31].lng) / 2,
      );
      midway.action = () async {
        await erase(a.lat, a.lng, 200);
        await erase(gap.lat, gap.lng, 60);
      };
      await FogMigration.ensureThin(db);
      final got = await fogOf(db);
      expect(commonCells(got, _discAt(a.lat, a.lng, 200)), 0);
      expect(commonCells(got, _discAt(gap.lat, gap.lng, 60)), 0);
      expect(got.count, greaterThan(1500));
    });

    test('图层被清空，不会再冒出来', () async {
      midway.action = () => db.delete(db.fogTiles).go();
      expect(await FogMigration.ensureThin(db), isFalse);
      expect(await rowsOf(1), isEmpty);
    });

    test('图层被并到还没改的图层里，跟过去接着改', () async {
      final other = await newLayer('另一个');
      midway.action = () => db.mergeLayers([1], other);
      expect(await FogMigration.ensureThin(db), isTrue);
      expect(sameCells(await fogOf(db, other), _traced(ride)), isTrue);
      expect(await rowsOf(1), isEmpty);
    });

    test('图层被并到已经改完的图层里，那个图层再改一遍', () async {
      final other = await newLayer('另一个');
      final its = _ride(_recently, lat: 41.75, count: 200);
      await recordLegacy(its, layerId: other);
      // 每个图层查两次擦除记录：重画之前、写回的时候。第三次是轮到第二个图层了。
      var asked = 0;
      Future<void> merge() async {
        if (++asked == 3) return db.mergeLayers([other], 1);
        midway.action = merge;
      }

      midway.action = merge;
      expect(await FogMigration.ensureThin(db), isTrue);
      expect(sameCells(await fogOf(db), unionOf([_traced(ride), _traced(its)])),
          isTrue);
    });
  });

  test('改写过才作废云同步的比对底稿', () async {
    Future<int> bases() async => (await db.select(db.fogSyncBases).get()).length;
    Future<void> seed() => db.into(db.fogSyncBases).insert(
        FogSyncBasesCompanion.insert(
            target: 't', name: 'n', content: Uint8List(1)));
    await seed();
    await putFog(db, _traced(_ride(_recently)), 1);
    await FogMigration.ensureThin(db);
    expect(await bases(), 1);

    await db.writeMeta('fog_thin', null);
    await recordLegacy(_ride(_recently, lat: 41.9));
    await FogMigration.ensureThin(db);
    expect(await bases(), 0);
  });

  test('几百块以上在后台做：真实的库文件，界面这边照常录制', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => tmp.path);
    final db = AppDb();
    final ride = _ride(_recently, count: 4000, meters: 90);
    await putPoints(db, ride, 1);
    await putFog(db, _recorded(ride), 1);
    expect(await db.fogTiles.count().getSingle(), greaterThan(512));
    var refreshed = false;
    final sub = db
        .tableUpdates(TableUpdateQuery.onTable(db.fogTiles))
        .listen((_) => refreshed = true);

    final fresh = _ride(DateTime.now(), count: 300, lat: 41.3);
    final engine = FogEngine(db);
    var done = false, recorded = 0;
    final migrating = FogMigration.ensureThin(db)
        .whenComplete(() => done = true);
    await db.insertPoint(TrackPointsCompanion.insert(
        lat: fresh.first.lat,
        lng: fresh.first.lng,
        time: DateTime.fromMillisecondsSinceEpoch(fresh.first.tMs),
        layerId: 1,
        accuracy: const Value(8)));
    while (!done && recorded + 1 < fresh.length) {
      final a = fresh[recorded], b = fresh[++recorded];
      await db.insertPoint(TrackPointsCompanion.insert(
          lat: b.lat,
          lng: b.lng,
          time: DateTime.fromMillisecondsSinceEpoch(b.tMs),
          layerId: 1,
          accuracy: const Value(8)));
      await engine
          .revealPath([(a.lat, a.lng), (b.lat, b.lng)], layerId: 1);
    }
    expect(await migrating, isTrue);
    await pumpEventQueue();
    expect(refreshed, isTrue);
    expect(recorded, greaterThan(1));
    expect(
        sameCells(await fogOf(db),
            unionOf([_traced(ride), _traced(fresh.take(recorded + 1).toList())])),
        isTrue);
    await sub.cancel();
    await db.close();
  });

  test('夹具核对：旧规则 250 米以内才连，330 米一个点画出来互不相连', () {
    final ride = _ride(_recently, count: 10, everySec: 10, meters: 330);
    final gap = geo.haversineMeters(
        ride[0].lat, ride[0].lng, ride[1].lat, ride[1].lng);
    expect(gap, greaterThan(300));
    expect(FogThinner.widestPen(_recorded(ride)), isNull);
  });
}
