import 'package:latlong2/latlong.dart';

import '../../data/db/database.dart';
import '../geo/admin_regions.dart';
import '../geo/coord_converter.dart';
import 'footprint_summary.dart';
import 'off_main.dart';
import 'sample_points.dart';

/// 国家 → 在那儿的是哪几天（yyyy-mm-dd），那天到过就算。[lit] 之外的地方不算。
///
/// 每个钟头看一个点就够，几百万个点也只查两三万次。
Future<Map<String, Set<String>>> countryDays(
        AppDb db, List<LitRegion> lit) async =>
    lit.isEmpty ? const {} : offMain(db, _job(lit));

Future<Map<String, Set<String>>> Function(AppDb) _job(List<LitRegion> lit) =>
    (db) async {
      final out = <String, Set<String>>{};
      LitRegion? here;
      for (final layer in await db.allLayers()) {
        await for (final rows in samplePoints(db, layer.id, 3600)) {
          for (final r in rows) {
            final gps =
                LatLng(r.data['lat'] as double, r.data['lng'] as double);
            final at = CoordConverter.wgs84ToGcj02(gps.latitude, gps.longitude);
            final gcj = LatLng(at.lat, at.lng);
            bool holds(LitRegion r) =>
                _inside(r, _gcj.contains(r.country) ? gcj : gps);
            // 多半还在刚才那个市里，先看它。
            if (here == null || !holds(here)) {
              here = lit.where(holds).firstOrNull;
            }
            if (here == null) continue;
            (out[here.country] ??= {}).add(FootprintSummary.dayKey(
                DateTime.fromMillisecondsSinceEpoch(
                    (r.data['time'] as int) * 1000)));
          }
        }
      }
      return out;
    };

/// 这几处的边界是国测局坐标，不换过去，在口岸这边走走也算去了对面。
const _gcj = {'中国', '香港', '澳门', '台湾'};

bool _inside(LitRegion r, LatLng at) {
  final LatLng(latitude: lat, longitude: lng) = at;
  final b = r.bounds;
  return lat >= b.minLat &&
      lat <= b.maxLat &&
      lng >= b.minLng &&
      lng <= b.maxLng &&
      r.rings.any((ring) => _inRing(ring, lat, lng));
}

/// 往东画一条线，穿过边界奇数次就在里面。
bool _inRing(List<LatLng> ring, double lat, double lng) {
  var inside = false;
  var a = ring.last;
  for (final b in ring) {
    if ((a.latitude > lat) != (b.latitude > lat) &&
        lng <
            (b.longitude - a.longitude) *
                    (lat - a.latitude) /
                    (b.latitude - a.latitude) +
                a.longitude) {
      inside = !inside;
    }
    a = b;
  }
  return inside;
}
