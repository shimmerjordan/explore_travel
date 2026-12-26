import 'dart:io';

import 'package:drift/native.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/export/track_export.dart';
import 'package:explore_journal/services/export/track_import.dart';
import 'package:explore_journal/services/geo/admin_regions.dart';
import 'package:explore_journal/services/geo/geocoding_service.dart';
import 'package:explore_journal/services/geo/learned_regions.dart';
import 'package:explore_journal/services/geo/region_cloud_source.dart';
import 'package:explore_journal/services/heat/globe_lights.dart';
import 'package:explore_journal/services/heat/heat_loader.dart';
import 'package:explore_journal/services/playback/replay_source.dart';
import 'package:explore_journal/services/stats/country_days.dart';
import 'package:explore_journal/services/stats/explored_area.dart';
import 'package:explore_journal/services/stats/footprint_summary.dart';
import 'package:explore_journal/services/stats/record_spans.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 真机上库开在另一个 isolate 里，费时的统计整个送到后台去做；别的测试把库开在当前这个
/// 里面，送不送得过去它们看不出来。这里两种开法各做一遍，结果要一样。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp.createTempSync('ej_off_main_');
  tearDownAll(() => tmp.deleteSync(recursive: true));

  final sichuan = LitRegion(
    name: '成都市',
    country: '中国',
    province: '四川省',
    rings: const [
      [LatLng(30, 104), LatLng(31, 104), LatLng(31, 105), LatLng(30, 105)]
    ],
    center: const LatLng(30.5, 104.5),
    bounds: (minLat: 30, minLng: 104, maxLat: 31, maxLng: 105),
  );

  /// 走一趟五千步的路，写进库里，再把各样统计都算一遍。
  Future<Map<String, Object?>> everything(AppDb db, String name) async {
    SharedPreferences.setMockInitialValues({});
    final layer = await db.insertLayer(TrackLayersCompanion.insert(
        name: '走路', colorValue: 0xFF26A69A, createdAt: DateTime(2026)));
    final track = TrackBuilder();
    for (var i = 0; i < 5000; i++) {
      track.add(30.6 + i * 2e-5, 104.0 + i * 1e-5,
          time: DateTime.utc(2026, 9, 1).add(Duration(seconds: i * 5)));
    }
    final progress = <int>[];
    final wrote = await TrackImport.ingest(db, track.build('t'), layer,
        onProgress: progress.add);

    final file = File('${tmp.path}/$name.gpx');
    final walk = (await db.allLayers()).firstWhere((l) => l.id == layer);
    final exported = await exportTrack(db, walk, file, kml: false);

    final area = await litArea(db, [layer], boxes: [sichuan.bounds]);
    final heat = await loadHeatIndex(db, [layer], gcj02: true, fog: true);
    final spans = await recordedSpans(db);
    final replay = await loadReplay(db, spans, gcj: true);
    final cloud = RegionCloudSource(
        db: db,
        geocoder: GeocodingService(const AppSettings(), LearnedRegionsStore()));
    await cloud.load(layerIds: [layer], name: false);
    return {
      '写入': wrote,
      '进度': name == '后台' ? progress : [1999, 3999],
      '导出': (exported, await file.readAsString()),
      '面积': (area.total, area.boxes.single),
      '亮着的块': await litBlocks(db),
      '足迹': (await FootprintSummary.measure(db)).dailyMeters,
      '国家': await countryDays(db, [sichuan]),
      '热图': (heat.segs, heat.weights),
      '地球': (await GlobeLights.load(db)).heat,
      '里程': await measureSpans(db, spans),
      '回放': (replay.meters, replay.timeline.total),
      '区域': [for (final c in cloud.cells) (c.key, c.days.length, c.lat)],
    };
  }

  test('后台算的和就地算的一样', () async {
    final here = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(here.close);
    final there = AppDb.attached(NativeDatabase.createBackgroundConnection(
        File('${tmp.path}/db.sqlite'),
        setup: (db) => db.execute('PRAGMA journal_mode = WAL')));
    addTearDown(there.close);
    expect(await there.inBackground, isTrue);

    final want = await everything(here, '就地'), got = await everything(there, '后台');
    for (final MapEntry(:key, :value) in want.entries) {
      if (value is (Object?, Object?)) {
        final (a, b) = value;
        final (c, d) = got[key]! as (Object?, Object?);
        expect(c, a, reason: key);
        expect(d, b, reason: key);
      } else {
        expect(got[key], value, reason: key);
      }
    }
    expect((want['写入']! as IngestResult).inserted, 5000);
    expect((want['面积']! as (double, double)).$2, greaterThan(0));
    expect((want['区域']! as List).length, 2);
  });
}
