import 'dart:io';

import 'package:dio/dio.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/geo/china_outlines.dart';
import 'package:explore_journal/services/geo/geocoding_service.dart';
import 'package:explore_journal/services/geo/learned_regions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/admin_maps.dart';

class _Geocoder extends GeocodingService {
  _Geocoder(ChinaOutlines outlines)
      : super(const AppSettings(), LearnedRegionsStore(), outlines);

  int asked = 0;
  bool offline = false;

  @override
  Future<GeocodeResult?> lookupOnline(double lat, double lng) async {
    asked++;
    if (offline) return null;
    return const GeocodeResult(
        country: '日本', province: '东京都', city: '涩谷区', source: 'system');
  }
}

/// 照边界认一个坐标在哪个市。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AdminMaps site;
  late Directory docs;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    docs = useTempDocuments();
    site = AdminMaps();
  });

  ChinaOutlines open() =>
      ChinaOutlines(OutlineFiles(Dio()..httpClientAdapter = site));

  Future<String?> at(ChinaOutlines o, String place) async {
    final [lat, lng] = AdminMaps.inside(place);
    final r = await o.find(lat, lng);
    return r == null ? null : '${r.country}|${r.province}|${r.city}';
  }

  test('市、直辖市、港澳台都认得，国外的不管', () async {
    final o = open();
    expect(await at(o, '成都市'), '中国|四川省|成都市');
    expect(await at(o, '绵阳市'), '中国|四川省|绵阳市');
    expect(await at(o, '北京市'), '中国|北京市|北京市');
    expect(await at(o, '香港特别行政区'), '香港|香港特别行政区|香港特别行政区');
    expect(await o.find(-33.9, 151.2), isNull);
    expect(await at(o, 'Shibuya'), isNull);
    expect(site.asked, ['100000_full.json', '510000_full.json'],
        reason: '每份只下载一次');
  });

  test('下载过一次，断网重开也认得', () async {
    await at(open(), '成都市');
    site.broken.add('');
    expect(await at(open(), '绵阳市'), '中国|四川省|绵阳市');
  });

  test('断网时认不出来，也不每个点都等一遍；已经有的不受影响', () async {
    await at(open(), '北京市');
    site.broken.add('510000');
    final o = open();
    for (var i = 0; i < 5; i++) {
      expect(await at(o, '成都市'), isNull);
    }
    expect(site.asked.where((f) => f == '510000_full.json'), hasLength(1));
    expect(await at(o, '北京市'), '中国|北京市|北京市');
  });

  test('存到一半断了电：重新下载', () async {
    await at(open(), '成都市');
    final f = File('${docs.path}/admin_regions/510000_full.json');
    f.writeAsStringSync(f.readAsStringSync().substring(0, 200));
    expect(await at(open(), '成都市'), '中国|四川省|成都市');
    expect(site.asked.where((f) => f == '510000_full.json'), hasLength(2));
  });

  test('下载站回了一句报错：不当成边界存下来，好了以后接着认', () async {
    site.refused.add('510000');
    expect(await at(open(), '成都市'), isNull);
    site.refused.clear();
    expect(await at(open(), '成都市'), '中国|四川省|成都市');
  });

  test('几处同时要同一份：只下载一次，都认得', () async {
    expect(await Future.wait([for (var i = 0; i < 4; i++) at(open(), '成都市')]),
        everyElement('中国|四川省|成都市'));
    expect(site.asked, hasLength(2));
  });

  test('落在两个市之间画漏的缝里，算近的那个', () async {
    // 四川省两度见方，左下是成都，右上是绵阳，左上那块谁都没画。
    final r = await open().find(31.2, 103.3);
    expect(r?.city, '成都市');
  });

  test('海边的路画在省界外面：没处可问就算最近的市，再远只猜得出国家', () async {
    // 四川的西边是东经 103 度，当它是海岸线。
    final g = GeocodingService(
        const AppSettings(), LearnedRegionsStore(), open());
    final pier = await g.resolve(30.5, 102.97);
    expect((pier.country, pier.city, pier.guessed), ('中国', '成都市', false));
    final sea = await g.resolve(30.5, 102.9);
    expect((sea.city, sea.guessed), ('', true));

    // 有地方可问，只是这回没问成：先这么画，下次还问。
    final phone = _Geocoder(open())..offline = true;
    final guess = await phone.resolve(30.5, 102.97);
    expect((guess.city, guess.guessed, phone.asked), ('成都市', true, 1));
  });

  test('地名服务：国内不去问，国外才问；下载不下来时国内也照旧去问', () async {
    final g = _Geocoder(open());
    final [lat, lng] = AdminMaps.inside('成都市');
    final home = await g.resolve(lat, lng);
    expect((home.city, home.source, g.asked), ('成都市', 'outline', 0));
    final [lat2, lng2] = AdminMaps.inside('Shibuya');
    expect((await g.resolve(lat2, lng2)).city, '涩谷区');
    expect(g.asked, 1);

    docs.listSync().forEach((f) => f.deleteSync(recursive: true));
    site.broken.add('');
    final cut = _Geocoder(open());
    await cut.resolve(lat, lng);
    expect(cut.asked, 1);
  });
}
