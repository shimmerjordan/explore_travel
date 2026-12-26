import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:latlong2/latlong.dart';

import 'china_outlines.dart';
import 'coord_converter.dart';
import 'flag_emoji.dart' show countryNameFor;
import 'learned_regions.dart';

/// Administrative-region boundaries + lit-region matching for the
/// "点亮地图" tab.
///
/// Boundaries come from Alibaba's DataV GeoAtlas (GCJ-02, same datum as the
/// Amap base tiles, so polygons sit exactly on the map):
///   https://geo.datav.aliyun.com/areas_v3/bound/{adcode}_full.json
///
/// A region is LIT when any fog block centre (i.e. 足迹/路径经过的地方) falls
/// inside its polygon. The geocoder's confirmed visits only union in as a
/// fallback: they cover nothing but places visited while online.
///
/// Storage (documents/admin_regions/): index.json with the lit set, plus one
/// {adcode}.json boundary per LIT region only — "没有去过的国家、地区不存数据".
/// [AdminRegionStore.update] re-matches the fog and fetches the boundaries.
class LitRegion {
  final String name;

  /// 属于哪国（港澳台单列）、哪省。国名用 `kContinents` 里的写法，不知道哪省时是空的。
  final String country, province;
  final List<List<LatLng>> rings;
  final LatLng center;
  final ({double minLat, double minLng, double maxLat, double maxLng}) bounds;
  const LitRegion({
    required this.name,
    required this.country,
    this.province = '',
    required this.rings,
    required this.center,
    required this.bounds,
  });

  /// Rough bbox area (deg²) — label declutter shows big regions first.
  double get areaScore =>
      (bounds.maxLat - bounds.minLat) * (bounds.maxLng - bounds.minLng);
}

class AdminMapData {
  final List<LitRegion> lit;

  /// 去过的国家和地区，写法同 [LitRegion.country]。全 App 说「去过几个国家」都数它。
  final Set<String> countries;
  final int provinceCount;
  final int cityCount;
  final DateTime? updatedAt;
  const AdminMapData({
    required this.lit,
    required this.countries,
    required this.provinceCount,
    required this.cityCount,
    required this.updatedAt,
  });

  bool get hasIndex => updatedAt != null;

  /// 要写给人看的几个数，和各是什么。
  List<(int, String)> get counts => [
        (countries.length, '国家和地区'),
        (provinceCount, '省'),
        (cityCount, '市'),
      ];
}

/// Isolate entry: match [points] (lat,lng pairs) against every feature in
/// every GeoJSON document, returning the features containing ≥[minHits]
/// points (default 1). bbox pre-filter first, exact ray-casting on the
/// survivors, early-stop at minHits. Country-level callers pass minHits > 1
/// so a single stray fog block (FOW imports carry the odd bogus cell — a
/// lone block in Brazil) can't light a whole country and trigger a
/// multi-megabyte boundary download.
///
/// 点都是 GPS 坐标；[docs] 是国内的边界（国测局坐标）时带上 [gcj]，不然贴着市界几百米的地方
/// 会算到隔壁市去。
Map<String, List<Map<String, Object>>> matchLitRegions(
    Map<String, Object> args) {
  final gps = args['points'] as Float64List;
  final docs = (args['docs'] as Map).cast<String, String>();
  final minHits = (args['minHits'] as int?) ?? 1;
  final out = <String, List<Map<String, Object>>>{};

  final pts = args['gcj'] == true ? Float64List(gps.length) : gps;
  if (!identical(pts, gps)) {
    for (var i = 0; i < gps.length; i += 2) {
      final at = CoordConverter.wgs84ToGcj02(gps[i], gps[i + 1]);
      pts[i] = at.lat;
      pts[i + 1] = at.lng;
    }
  }

  for (final entry in docs.entries) {
    final lit = <Map<String, Object>>[];
    final geo = jsonDecode(entry.value) as Map<String, dynamic>;
    for (final f in (geo['features'] as List? ?? const [])) {
      final props = ((f as Map)['properties'] as Map?) ?? const {};
      // Attribute compatibility: DataV uses name; GADM uses NAME_2/NAME_1;
      // world-countries GeoJSON uses name + a string feature.id (ISO3).
      final name = (props['name'] ??
              props['NAME_2'] ??
              props['NAME_1'] ??
              props['shapeName'])
          ?.toString() ??
          '';
      // DataV features carry a numeric properties.adcode (plus one aggregate
      // feature whose adcode is the STRING "100000_JD" — a hard `as num?`
      // cast on it crashed the whole update); GADM carries GID_2/GID_1.
      final ac = props['adcode'];
      final id = ac is num
          ? '${ac.toInt()}'
          : (props['GID_2'] ?? props['GID_1'] ?? f['id'])?.toString() ?? '';
      final geom = f['geometry'] as Map?;
      if (name.isEmpty || id.isEmpty || geom == null) continue;

      final type = geom['type'];
      if (type != 'Polygon' && type != 'MultiPolygon') continue;
      final coords = geom['coordinates'] as List? ?? const [];
      final polygons = [
        for (final rings in type == 'Polygon' ? [coords] : coords)
          [for (final ring in rings as List) flatRing(ring as List)],
      ];

      var minLat = 90.0, maxLat = -90.0, minLng = 180.0, maxLng = -180.0;
      for (final ring in polygons.expand((rings) => rings)) {
        for (var i = 0; i < ring.length; i += 2) {
          final lng = ring[i], lat = ring[i + 1];
          if (lat < minLat) minLat = lat;
          if (lat > maxLat) maxLat = lat;
          if (lng < minLng) minLng = lng;
          if (lng > maxLng) maxLng = lng;
        }
      }

      var hits = 0;
      for (var i = 0; i < pts.length && hits < minHits; i += 2) {
        final lat = pts[i], lng = pts[i + 1];
        if (lat < minLat || lat > maxLat || lng < minLng || lng > maxLng) {
          continue;
        }
        if (polygons.any((rings) => ringsHold(rings, lat, lng))) hits++;
      }
      if (hits >= minHits) lit.add({'name': name, 'id': id});
    }
    out[entry.key] = lit;
  }
  return out;
}

/// 点亮了哪些地方，代码（国内是行政区划代码，国外是 GADM 编号）对名字。
typedef _Lit = ({
  Map<int, String> provinces,
  Map<int, String> cities,
  Map<String, String> countries,
  Map<String, String> foreign,
  DateTime? updated,
});
const _Lit _nothing =
    (provinces: {}, cities: {}, countries: {}, foreign: {}, updated: null);

class AdminRegionStore {
  /// World country outlines (WGS-84) — DataV only covers China, so foreign
  /// footprints light up at COUNTRY granularity from this set. jsDelivr
  /// mirror: reachable from mainland China without a proxy.
  static const _worldUrl =
      'https://cdn.jsdelivr.net/gh/johan/world.geo.json@master/countries.geo.json';

  AdminRegionStore([Dio? dio]) : _files = OutlineFiles(dio);

  final OutlineFiles _files;
  late final _china = ChinaOutlines(_files);

  /// Fuzzy CN admin-name match (geocoder spellings vs DataV names).
  int? _match(String name, Map<String, int> table) {
    if (name.isEmpty) return null;
    final hit = table[name];
    if (hit != null) return hit;
    String strip(String s) => s.replaceAll(
        RegExp(r'(市|省|自治区|自治州|特别行政区|地区|盟|区|县)$'), '');
    final ns = strip(name);
    if (ns.isEmpty) return null;
    for (final e in table.entries) {
      if (strip(e.key) == ns) return e.value;
    }
    for (final e in table.entries) {
      if (e.key.startsWith(ns) || ns.startsWith(strip(e.key))) return e.value;
    }
    return null;
  }

  /// Extract feature [adcode] from a `_full` document and store it as that
  /// region's standalone boundary file.
  Future<bool> _storeFeature(String rawFull, int adcode) async {
    try {
      final geo = jsonDecode(rawFull) as Map<String, dynamic>;
      for (final f in (geo['features'] as List? ?? const [])) {
        final props = ((f as Map)['properties'] as Map?) ?? const {};
        final ac = props['adcode'];
        if (ac is! num || ac.toInt() != adcode) continue;
        await _files.write('$adcode.json',
            jsonEncode({'type': 'FeatureCollection', 'features': [f]}));
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// Re-download the index, geometrically match the fog against province and
  /// city polygons, union the geocoder-learned regions, and store the lit
  /// set + boundaries. [fogPoints] is (lat,lng) pairs of explored fog block
  /// centres — the "足迹经过" ground truth.
  ///
  /// 返回没下载下来的几处叫什么。那几处沿用上次的结果，免得网不好时更新一下，去过的省
  /// 和国家反而变少。
  Future<List<String>> update({
    required List<LearnedRegion> learned,
    required Float64List fogPoints,
    void Function(String phase)? onPhase,
  }) async {
    final before = await _stored();
    final missing = <String>[];
    onPhase?.call('下载省界…');
    final provRaw = await _china.json();
    final provinceTable = <String, int>{};
    {
      final geo = jsonDecode(provRaw) as Map<String, dynamic>;
      for (final f in (geo['features'] as List? ?? const [])) {
        final p = ((f as Map)['properties'] as Map?) ?? const {};
        final n = p['name']?.toString() ?? '';
        final a = p['adcode'];
        if (n.isNotEmpty && a is num) provinceTable[n] = a.toInt();
      }
    }

    onPhase?.call('看看去过哪些省…');
    final provMatch = await compute(
        matchLitRegions,
        {'points': fogPoints, 'docs': {'p': provRaw}, 'gcj': true});
    final litProvinces = <int, String>{
      for (final m in provMatch['p'] ?? const [])
        int.parse('${m['id']}'): m['name'] as String,
    };
    // Geocoder-learned provinces union in (visited but fog too sparse).
    for (final r in learned) {
      if (r.province.isEmpty) continue;
      final a = _match(r.province, provinceTable);
      if (a != null) {
        litProvinces.putIfAbsent(
            a, () => provinceTable.entries.firstWhere((e) => e.value == a).key);
      }
    }

    // Cities: one _full fetch per lit province, matched in one isolate run.
    final litCities = <int, String>{};
    final cityTable = <String, int>{};
    final cityDocs = <String, String>{};
    for (final e in litProvinces.entries) {
      if (ChinaOutlines.municipalities.contains(e.key)) continue; // city == itself
      onPhase?.call('下载${e.value}的市界…');
      try {
        final raw = await _china.json(e.key);
        cityDocs['${e.key}'] = raw;
        final geo = jsonDecode(raw) as Map<String, dynamic>;
        for (final f in (geo['features'] as List? ?? const [])) {
          final p = ((f as Map)['properties'] as Map?) ?? const {};
          final n = p['name']?.toString() ?? '';
          final a = p['adcode'];
          if (n.isNotEmpty && a is num) cityTable[n] = a.toInt();
        }
      } catch (_) {
        missing.add(e.value);
        litCities.addAll({
          for (final c in before.cities.entries)
            if (ChinaOutlines.provinceOf(c.key) == e.key) c.key: c.value,
        });
      }
    }

    onPhase?.call('看看去过哪些市…');
    if (cityDocs.isNotEmpty) {
      final cityMatch = await compute(
          matchLitRegions,
          {'points': fogPoints, 'docs': cityDocs, 'gcj': true});
      for (final list in cityMatch.values) {
        for (final m in list) {
          litCities[int.parse('${m['id']}')] = m['name'] as String;
        }
      }
    }
    // Municipalities are lit as "cities" via their province polygon.
    for (final e in litProvinces.entries) {
      if (ChinaOutlines.municipalities.contains(e.key)) litCities[e.key] = e.value;
    }
    // Geocoder-learned cities union in.
    for (final r in learned) {
      if (r.city.isEmpty) continue;
      final a = _match(r.city, cityTable);
      if (a != null && !litCities.containsKey(a)) {
        litCities[a] =
            cityTable.entries.firstWhere((e) => e.value == a).key;
      }
    }

    // Store each lit city's boundary (from the already-fetched province
    // docs — no extra requests). Municipalities extract from the country doc.
    for (final e in litCities.entries) {
      final raw = ChinaOutlines.municipalities.contains(e.key)
          ? provRaw
          : cityDocs['${ChinaOutlines.provinceOf(e.key)}'];
      if (raw != null) await _storeFeature(raw, e.key);
    }

    // Foreign footprints (DataV has no data outside China): the coarse world
    // set only SELECTS which countries to inspect; the actual lighting is
    // city-level (GADM ADM2, falling back to ADM1, then to the coarse
    // country outline) — visiting one city must NOT light the whole country.
    final litCountries = <String, String>{};
    final litForeign = <String, String>{};
    try {
      onPhase?.call('下载国界…');
      final worldRaw = await _files.fetch('countries.geo.json', _worldUrl);
      onPhase?.call('看看去过哪些国家…');
      // minHits 3: a country must contain ≥3 explored blocks to count —
      // FOW imports can carry a lone bogus cell on another continent.
      final worldMatch = await compute(matchLitRegions,
          {'points': fogPoints, 'docs': {'w': worldRaw}, 'minHits': 3});
      for (final m in worldMatch['w'] ?? const []) {
        final id = '${m['id']}';
        // 台湾在上面的省界里算过了。
        if (id == 'CHN' || id == 'TWN') continue;
        litCountries[id] = m['name'] as String;
      }

      for (final e in litCountries.entries) {
        final iso3 = e.key;
        var stored = false;
        for (final level in const [2, 1]) {
          try {
            // The phone reaches the GADM host at ~15-50 KB/s — cache the
            // per-country file forever so only the FIRST update pays for it.
            final cacheName = 'gadm_${iso3}_$level.json';
            var raw = await _files.read(cacheName);
            if (raw == null) {
              final country = countryNameFor(e.value);
              onPhase?.call('下载$country的地图…');
              final url =
                  'https://geodata.ucdavis.edu/gadm/gadm4.1/json/gadm41_${iso3}_$level.json';
              // Size guard: at these speeds anything past a few MB feels
              // like a hang (and huge files would OOM the JSON parse
              // anyway) — drop a level instead.
              final head = await _files.dio.head(url);
              final len = int.tryParse(
                      head.headers.value('content-length') ?? '') ??
                  0;
              if (len > 6 * 1024 * 1024) continue;
              final resp = await _files.dio.get<String>(
                url,
                options: Options(
                  responseType: ResponseType.plain,
                  receiveTimeout: const Duration(minutes: 4),
                ),
                onReceiveProgress: (got, total) {
                  if (total > 0) {
                    onPhase?.call(
                        '下载$country的地图 ${(got * 100 / total).round()}%');
                  }
                },
              );
              raw = await _files.keep(cacheName, resp.data ?? '');
            }
            onPhase?.call('看看去过${countryNameFor(e.value)}的哪些地方…');
            final match = await compute(
                matchLitRegions, {'points': fogPoints, 'docs': {'g': raw}});
            final hits = match['g'] ?? const [];
            if (hits.isEmpty) break; // country matched but no subdivision —
            // coastline mismatch; fall through to the outline below.
            final geo = jsonDecode(raw) as Map<String, dynamic>;
            final wanted = {for (final m in hits) '${m['id']}': m['name']};
            for (final f in (geo['features'] as List? ?? const [])) {
              final props = ((f as Map)['properties'] as Map?) ?? const {};
              final gid =
                  (props['GID_2'] ?? props['GID_1'])?.toString() ?? '';
              final hitName = wanted[gid];
              if (hitName == null) continue;
              final key = gid.replaceAll(RegExp(r'[^A-Za-z0-9]'), '_');
              await _files.write('foreign_$key.json',
                  jsonEncode({'type': 'FeatureCollection', 'features': [f]}));
              litForeign[key] = '$hitName';
            }
            stored = true;
            break;
          } catch (_) {
            // 404 (no such level) / timeout — try the next fallback.
          }
        }
        if (!stored) {
          // Last resort: the coarse country outline, so the visit still shows.
          final worldGeo = jsonDecode(worldRaw) as Map<String, dynamic>;
          for (final f in (worldGeo['features'] as List? ?? const [])) {
            if ((f as Map)['id']?.toString() != iso3) continue;
            await _files.write('foreign_$iso3.json',
                jsonEncode({'type': 'FeatureCollection', 'features': [f]}));
            litForeign[iso3] = e.value;
          }
        }
      }
    } catch (_) {
      // Offline / mirror down — keep whatever the previous run stored.
      missing.add('国外的地方');
      litCountries
        ..clear()
        ..addAll(before.countries);
      litForeign
        ..clear()
        ..addAll(before.foreign);
    }

    await _files.write(
        'index.json',
        jsonEncode({
          'updated': DateTime.now().toIso8601String(),
          'litProvinces':
              litProvinces.map((k, v) => MapEntry('$k', v)),
          'litCities': litCities.map((k, v) => MapEntry('$k', v)),
          'litCountries': litCountries,
          'litForeign': litForeign,
        }));
    return missing;
  }

  /// 上次更新存下的结果。没更新过，或者存到一半断了电，就当什么都没有。
  Future<_Lit> _stored() async {
    try {
      final j = jsonDecode((await _files.read('index.json'))!) as Map;
      Map<String, String> names(String key) =>
          (j[key] as Map).map((k, v) => MapEntry('$k', '$v'));
      Map<int, String> coded(String key) =>
          names(key).map((k, v) => MapEntry(int.parse(k), v));
      return (
        provinces: coded('litProvinces'),
        cities: coded('litCities'),
        countries: names('litCountries'),
        foreign: names('litForeign'),
        updated: DateTime.parse(j['updated'] as String),
      );
    } catch (_) {
      return _nothing;
    }
  }

  /// Assemble the lit map purely from local files (no network).
  Future<AdminMapData> load(List<LearnedRegion> learned) async {
    final stored = await _stored();
    final lit = <LitRegion>[];
    Future<void> add(String file, String name, String country,
        [String province = '']) async {
      final raw = await _files.read(file);
      if (raw == null) return;
      try {
        final region =
            _parseOutline(name, country, province, jsonDecode(raw) as Map);
        if (region != null) lit.add(region);
      } on FormatException {
        // 存到一半断了电，下次更新会重新存。
      }
    }

    for (final MapEntry(key: code, value: name) in stored.cities.entries) {
      await add('$code.json', name, ChinaOutlines.countryOf(code),
          stored.provinces[ChinaOutlines.provinceOf(code)] ?? '');
    }
    // Foreign lit subdivisions (GADM city/state level, or the coarse
    // country outline when GADM had nothing). 编号以三位国家代码打头。
    for (final MapEntry(key: id, value: name) in stored.foreign.entries) {
      await add('foreign_$id.json', name,
          countryNameFor(stored.countries[id.split('_').first] ?? ''));
    }
    return AdminMapData(
      lit: lit,
      countries: {
        // Any lit fog inside China implies the country is visited even when
        // the geocoder never confirmed it.
        if (stored.cities.isNotEmpty) '中国',
        ...stored.cities.keys.map(ChinaOutlines.countryOf),
        ...stored.countries.values.map(countryNameFor),
        for (final r in learned)
          if (r.country.isNotEmpty) countryNameFor(r.country),
      },
      provinceCount: stored.provinces.length,
      cityCount: stored.cities.length + stored.foreign.length,
      updatedAt: stored.updated,
    );
  }

  /// Parse a boundary document into simplified rings + a label point.
  LitRegion? _parseOutline(
      String name, String country, String province, Map geo) {
    final features = geo['features'] as List? ?? const [];
    if (features.isEmpty) return null;
    final f = features.first as Map;
    final props = (f['properties'] as Map?) ?? const {};
    final geom = f['geometry'] as Map?;
    if (geom == null) return null;

    List<List<LatLng>> rings;
    final type = geom['type'];
    final coords = geom['coordinates'] as List? ?? const [];
    if (type == 'Polygon') {
      rings = [_ring(coords.isEmpty ? const [] : coords.first as List)];
    } else if (type == 'MultiPolygon') {
      rings = [
        for (final poly in coords)
          _ring((poly as List).isEmpty ? const [] : poly.first as List),
      ];
    } else {
      return null;
    }
    rings = [
      for (final r in rings)
        if (r.length >= 4) r
    ];
    if (rings.isEmpty) return null;

    LatLng center;
    final c = props['center'] ?? props['centroid'];
    if (c is List && c.length >= 2) {
      center = LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble());
    } else {
      var lat = 0.0, lng = 0.0, n = 0;
      for (final p in rings.first) {
        lat += p.latitude;
        lng += p.longitude;
        n++;
      }
      center = LatLng(lat / n, lng / n);
    }

    var minLat = 90.0, maxLat = -90.0, minLng = 180.0, maxLng = -180.0;
    for (final ring in rings) {
      for (final p in ring) {
        if (p.latitude < minLat) minLat = p.latitude;
        if (p.latitude > maxLat) maxLat = p.latitude;
        if (p.longitude < minLng) minLng = p.longitude;
        if (p.longitude > maxLng) maxLng = p.longitude;
      }
    }
    return LitRegion(
      name: name,
      country: country,
      province: province.isEmpty ? '${props['NAME_1'] ?? ''}' : province,
      rings: rings,
      center: center,
      bounds: (minLat: minLat, minLng: minLng, maxLat: maxLat, maxLng: maxLng),
    );
  }

  /// GeoJSON ring → LatLng list. Points are snapped to a ~110 m grid and
  /// consecutive duplicates dropped. Quantisation is the ONLY reduction that
  /// keeps neighbouring regions' SHARED borders vertex-identical — the old
  /// every-Nth decimation thinned each ring on its own phase, so adjacent
  /// cities showed slivers of overlap and gaps along their common edge.
  List<LatLng> _ring(List raw) {
    const q = 0.001; // ° — ~110 m, invisible at city scale
    final out = <LatLng>[];
    double? plat, plng;
    for (final p in raw) {
      if (p is! List || p.length < 2) continue;
      final lat = ((p[1] as num) / q).round() * q;
      final lng = ((p[0] as num) / q).round() * q;
      if (lat == plat && lng == plng) continue;
      out.add(LatLng(lat, lng));
      plat = lat;
      plng = lng;
    }
    return out;
  }
}
