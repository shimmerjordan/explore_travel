import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/geo/china_outlines.dart';
import 'package:explore_journal/services/geo/geocoding_service.dart';
import 'package:explore_journal/services/geo/learned_regions.dart';
import 'package:explore_journal/services/geo/region_cloud_source.dart';
import 'package:explore_journal/services/geo/region_stats.dart';

import '../support/admin_maps.dart';

const _key = 'region_cell_names_v2';
const _oldKey = 'region_cell_names_v1';

class _Geocoder extends GeocodingService {
  _Geocoder([ChinaOutlines? outlines])
      : super(const AppSettings(), LearnedRegionsStore(),
            outlines ?? NoOutlines());

  bool offline = false;
  int asked = 0;

  @override
  Future<GeocodeResult?> lookupOnline(double lat, double lng) async {
    asked++;
    if (offline) return null;
    if (lat < 10) return GeocodeResult.nowhere;
    return const GeocodeResult(
        country: '中国', province: '四川省', city: '成都市', source: 'amap');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDb db;
  late _Geocoder geocoder;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
    geocoder = _Geocoder();
  });
  tearDown(() => db.close());

  /// [n] 个互不相邻的格子，每格一个点。
  Future<void> cells(int n, {double lat = 30.01}) => db.insertPoints([
        for (var i = 0; i < n; i++)
          TrackPointsCompanion.insert(
            lat: lat + i * 0.2,
            lng: 104.01,
            time: DateTime(2026, 8, 1, 8, i),
            layerId: 1,
            accuracy: const Value(8),
          ),
      ]);

  /// 打开一次页面，等名字查完再关掉。
  Future<List<String>> visit() async {
    final source = RegionCloudSource(db: db, geocoder: geocoder);
    await source.load(layerIds: [1]);
    if (source.naming) {
      // naming 变成 false 以后还要存名字、重新归并，最后通知的那一次才是真的好了。
      final done = Completer<void>();
      source.addListener(() {
        if (!source.naming && !done.isCompleted) done.complete();
      });
      await done.future;
    }
    final names = [
      for (final r in source.regions) '${r.country}|${r.province}|${r.city}'
    ];
    source.dispose();
    return names;
  }

  Future<Map<String, dynamic>> saved() async => jsonDecode(
      (await SharedPreferences.getInstance()).getString(_key) ?? '{}');

  test('断网时先画出国家，但不当成答案存下来，有网了还会再问', () async {
    await cells(6);
    geocoder.offline = true;
    expect(await visit(), ['中国||']);
    expect(await saved(), isEmpty);
    expect(geocoder.asked, 3, reason: '接连三个没问成就不再一个个去等');

    geocoder.offline = false;
    expect(await visit(), ['中国|四川省|成都市']);
    expect((await saved()).length, 6);
  });

  test('旧版本断网时存下的国家不算数，带省市的留着', () async {
    await cells(2);
    SharedPreferences.setMockInitialValues({
      _oldKey: jsonEncode({'600,2080': '中国||', '604,2080': '中国|四川省|绵阳市'}),
    });
    expect((await visit()).toSet(), {'中国|四川省|成都市', '中国|四川省|绵阳市'});
    expect(geocoder.asked, 1);
    expect((await SharedPreferences.getInstance()).containsKey(_oldKey), isFalse);
  });

  test('问到了没有名字的地方记下来，不每次都问', () async {
    await cells(2, lat: 5.01);
    await visit();
    await visit();
    expect(geocoder.asked, 2);
  });

  test('国内照边界认：不联网问，几百格一次认完', () async {
    useTempDocuments();
    final site = AdminMaps();
    geocoder = _Geocoder(
        ChinaOutlines(OutlineFiles(Dio()..httpClientAdapter = site)));
    await db.insertPoints([
      for (var i = 0; i < 300; i++)
        TrackPointsCompanion.insert(
          lat: 30.02 + i % 18 * 0.05,
          lng: 103.02 + i ~/ 18 * 0.05,
          time: DateTime(2026, 8, 1, 8, i),
          layerId: 1,
          accuracy: const Value(8),
        ),
    ]);
    final sw = Stopwatch()..start();
    expect(await visit(), ['中国|四川省|成都市']);
    expect(sw.elapsedMilliseconds, lessThan(3000));
    expect(geocoder.asked, 0);
    expect((await saved()).length, 300);
    expect(site.asked, hasLength(2));
  });

  test('认的当口换了时间范围：以后选的为准，多出来的接着认', () async {
    await cells(30);
    final source = RegionCloudSource(db: db, geocoder: geocoder);
    await source.load(layerIds: [1], to: DateTime(2026, 8, 1, 8, 5));
    expect(source.cells, hasLength(6));
    expect(source.naming, isTrue);
    final slow = source.load(layerIds: [1], to: DateTime(2026, 8, 1, 8, 2));
    await source.load(layerIds: [1]);
    await slow;
    expect(source.cells, hasLength(30));
    // 两轮之间存一下名字，那会儿 naming 已经是 false 了。
    while (source.naming || source.pending > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(source.pending, 0);
    source.dispose();
  });

  test('港澳台不管地名服务怎么写，都单列', () {
    final cell = CellAgg(
        qLat: 1, qLng: 1, days: {1}, points: 1, lat: 22.3, lng: 114.2);
    for (final raw in [
      '中国|香港特别行政区|香港特别行政区',
      '香港|香港特别行政区|香港特别行政区',
      '中国香港特别行政区||',
    ]) {
      expect(foldRegions([cell], {cell.key: raw}).single.country, '香港');
    }
    expect(foldRegions([cell], {cell.key: '中国|内蒙古自治区|包头市'}).single.country,
        '中国');
  });
}
