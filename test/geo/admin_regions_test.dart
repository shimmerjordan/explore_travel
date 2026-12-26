import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:explore_journal/services/geo/admin_regions.dart';
import 'package:explore_journal/services/geo/learned_regions.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/admin_maps.dart';

/// 「去过哪里」：下载边界、和走过的迷雾比对、存下来再读回来。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AdminMaps site;
  late AdminRegionStore store;
  late Directory docs;
  setUp(() {
    docs = useTempDocuments();
    site = AdminMaps();
    store = AdminRegionStore(Dio()..httpClientAdapter = site);
  });

  LearnedRegion met(String country) => LearnedRegion(
      country: country,
      province: '',
      city: '',
      minLat: 0,
      maxLat: 0,
      minLng: 0,
      maxLng: 0,
      pointCount: 1,
      lastSeen: DateTime(2026));

  /// 走过成都、香港、涩谷。国外要有三块以上才算去过。
  final walked = Float64List.fromList([
    ...AdminMaps.inside('成都市'),
    ...AdminMaps.inside('香港特别行政区'),
    for (var i = 0; i < 3; i++) ...AdminMaps.inside('Shibuya'),
  ]);

  test('走过的市亮起来，每块都知道属于哪国哪省', () async {
    expect((await store.load(const [])).hasIndex, isFalse);
    expect(await store.update(learned: const [], fogPoints: walked), isEmpty);
    final places = await store.load(const []);
    expect(places.hasIndex, isTrue);
    expect([for (final r in places.lit) (r.country, r.province, r.name)], [
      ('中国', '四川省', '成都市'),
      ('香港', '香港特别行政区', '香港特别行政区'),
      ('日本', 'Tokyo', 'Shibuya'),
    ]);
    expect(places.countries, {'中国', '香港', '日本'});
    expect(places.provinceCount, 2);
    expect(places.cityCount, 3);
    expect(places.lit.first.bounds,
        (minLat: 30.0, minLng: 103.0, maxLat: 31.0, maxLng: 104.0));
  });

  test('地名服务说的「日本」和国界数据里的 Japan 是同一个，不重复数', () async {
    await store.update(learned: const [], fogPoints: walked);
    final places = await store.load([met('日本'), met('中国'), met('法国')]);
    expect(places.countries, {'中国', '香港', '日本', '法国'});
  });

  /// 旧版本更新完不留下载的边界，只留结果。
  void forgetDownloads() {
    for (final f in Directory('${docs.path}/admin_regions').listSync()) {
      if (f.path.endsWith('_full.json') || f.path.contains('countries.geo')) {
        f.deleteSync();
      }
    }
  }

  test('边界只下载一次，第二次更新断着网也行，新走的地方照样亮', () async {
    await store.update(learned: const [], fogPoints: walked);
    site.asked.clear();
    site.broken.add('');
    final more = Float64List.fromList([...walked, ...AdminMaps.inside('绵阳市')]);
    expect(await store.update(learned: const [], fogPoints: more), isEmpty);
    expect((await store.load(const [])).cityCount, 4);
    expect(site.asked, isEmpty);
  });

  test('网不好时更新：没下载下来的沿用上次的，说得出是哪几处', () async {
    await store.update(learned: const [], fogPoints: walked);
    final before = await store.load(const []);
    forgetDownloads();
    site.broken.addAll(['510000_full', 'countries.geo']);
    expect(await store.update(learned: const [], fogPoints: walked),
        ['四川省', '国外的地方']);
    final after = await store.load(const []);
    expect(after.countries, before.countries);
    expect(after.cityCount, before.cityCount);
    expect([for (final r in after.lit) r.name],
        unorderedEquals([for (final r in before.lit) r.name]));
  });

  test('一开始就断网：报错，上次的结果一点没动', () async {
    await store.update(learned: const [], fogPoints: walked);
    forgetDownloads();
    site.broken.add('');
    await expectLater(
        store.update(learned: const [], fogPoints: walked), throwsA(anything));
    expect((await store.load(const [])).cityCount, 3);
  });

  test('下载站回了一句报错：和没下载下来一样，不会把去过的省市清空', () async {
    await store.update(learned: const [], fogPoints: walked);
    forgetDownloads();
    site.refused.add('510000_full');
    expect(await store.update(learned: const [], fogPoints: walked), ['四川省']);
    expect((await store.load(const [])).cityCount, 3);
    forgetDownloads();
    site.refused.add('100000_full');
    await expectLater(
        store.update(learned: const [], fogPoints: walked), throwsA(anything));
    expect((await store.load(const [])).cityCount, 3);
    site.refused.clear();
    expect(await store.update(learned: const [], fogPoints: walked), isEmpty);
  });

  test('国内的边界是国测局坐标：先把走过的点换过去再比对', () async {
    // 绵阳的西边是东经 104 度，这一点换成国测局坐标是 104.0014 度，已经进去了。
    await store.update(
        learned: const [], fogPoints: Float64List.fromList([31.5, 103.999]));
    expect((await store.load(const [])).lit.map((r) => r.name), ['绵阳市']);
  });

  test('城里走过，外面围着它的那个县不算走过', () {
    List<List<int>> square(int from, int to) => [
          [from, from], [to, from], [to, to], [from, to], [from, from] //
        ];
    final doc = jsonEncode({
      'features': [
        for (final (name, rings) in [
          ('县', [square(0, 9), square(3, 6)]),
          ('城', [square(3, 6)]),
        ])
          {
            'properties': {'NAME_2': name, 'GID_2': name},
            'geometry': {'type': 'Polygon', 'coordinates': rings},
          }
      ]
    });
    List<Object?> at(double lat, double lng) => [
          for (final r in matchLitRegions({
            'points': Float64List.fromList([lat, lng]),
            'docs': {'g': doc}
          })['g']!)
            r['name']
        ];
    expect(at(4.5, 4.5), ['城']);
    expect(at(1.5, 1.5), ['县']);
  });

  test('存到一半断了电：坏的那份跳过，别的照样能看', () async {
    await store.update(learned: const [], fogPoints: walked);
    final dir = Directory('${docs.path}/admin_regions');
    File('${dir.path}/510100.json').writeAsStringSync('{"features":[{"geom');
    expect([for (final r in (await store.load(const [])).lit) r.name],
        ['香港特别行政区', 'Shibuya']);
    File('${dir.path}/index.json').writeAsStringSync('{"updated":"2026');
    expect((await store.load(const [])).hasIndex, isFalse);
  });
}
