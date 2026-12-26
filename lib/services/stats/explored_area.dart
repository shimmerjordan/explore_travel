import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Variable;
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/db/database.dart';
import '../fog/fog_cells.dart';
import '../fog/fog_engine.dart';
import '../fog/fog_migration.dart';
import '../geo/admin_regions.dart';
import 'off_main.dart';

/// 点亮了多大一片，单位都是 km²。
class ExploredArea {
  const ExploredArea(this.total, this.places);

  final double total;

  /// 国家 → 省（国外是州、府，不知道时是空的）→ 多大。只有 [LitRegion] 里有的地方。
  final Map<String, Map<String, double>> places;

  static const _key = 'explore_snapshot_v2';

  /// 上次算出来的。几万块迷雾要算上一秒，先拿它显示。
  static Future<ExploredArea?> saved() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final j = jsonDecode(prefs.getString(_key)!) as Map;
      return ExploredArea((j['total'] as num).toDouble(), {
        for (final MapEntry(key: country, value: provinces)
            in (j['places'] as Map).entries)
          '$country': {
            for (final e in (provinces as Map).entries)
              '${e.key}': (e.value as num).toDouble()
          }
      });
    } catch (_) {
      return null;
    }
  }

  /// 重算一遍并存下。只算看得见的图层，和地图上亮着的是同一片。
  ///
  /// 各处分到多少是按点亮的市的外框归的，不用国界的外框：中国的外框压着半个日本海，日本
  /// 的又盖住整个东北，沈阳走过的路会算到日本头上。
  static Future<ExploredArea> measure(AppDb db, List<LitRegion> lit) async {
    final sums = await litArea(db, await visibleLayers(db),
        boxes: [for (final r in lit) r.bounds]);
    final places = <String, Map<String, double>>{};
    for (final (i, r) in lit.indexed) {
      final provinces = places[r.country] ??= {};
      provinces[r.province] = (provinces[r.province] ?? 0) + sums.boxes[i];
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key, jsonEncode({'total': sums.total, 'places': places}));
    return ExploredArea(sums.total, places);
  }
}

typedef GeoBox = ({double minLat, double minLng, double maxLat, double maxLng});

/// 单位都是 km²，[boxes] 和传进去的框一一对应。
typedef LitArea = ({double total, List<double> boxes});

/// [layers] 合在一起点亮了多大一片，[boxes] 里各分到多少。一格只归一个框，几个框都盖着它
/// 时归最小的那个。
Future<LitArea> litArea(AppDb db, List<int> layers,
    {List<GeoBox> boxes = const []}) async {
  // 旧迷雾的面积比改细以后大十几倍：等级和榜单会先冲上去再掉下来。
  await FogMigration.settled(db);
  return offMain(db, _areaJob(layers, boxes));
}

Future<LitArea> Function(AppDb) _areaJob(List<int> layers, List<GeoBox> boxes) =>
    (db) async {
      const w = FogEngine.bitmapWidth;
      double size(GeoBox b) => (b.maxLat - b.minLat) * (b.maxLng - b.minLng);
      final order = [for (var i = 0; i < boxes.length; i++) i]
        ..sort((a, b) => size(boxes[a]).compareTo(size(boxes[b])));
      final shares = List.filled(boxes.length, 0.0);
      var total = 0.0;
      await _eachBlock(db, layers, (x, y, bits) {
        final north = FogEngine.globalYToLat(y * w);
        final south = FogEngine.globalYToLat((y + 1) * w);
        final west = FogEngine.globalXToLng(x * w);
        final east = FogEngine.globalXToLng((x + 1) * w);
        final side = FogEngine.metersPerPixelAt((north + south) / 2) / 1000;
        final cell = side * side;
        final lit = FogCells.popcount(bits) * cell;
        total += lit;
        final near = [
          for (final i in order)
            if (boxes[i] case final b
                when south <= b.maxLat &&
                    north >= b.minLat &&
                    west <= b.maxLng &&
                    east >= b.minLng)
              i
        ];
        if (near.isEmpty) return;
        final first = boxes[near.first];
        if (south >= first.minLat &&
            north <= first.maxLat &&
            west >= first.minLng &&
            east <= first.maxLng) {
          shares[near.first] += lit;
          return;
        }
        // 压着边的块一格一格地分。
        for (var py = 0; py < w; py++) {
          final lat = FogEngine.globalYToLat(y * w + py);
          for (var px = 0; px < w; px++) {
            if (!FogEngine.isSet(bits, px, py)) continue;
            final lng = FogEngine.globalXToLng(x * w + px);
            for (final i in near) {
              final b = boxes[i];
              if (lat < b.minLat ||
                  lat > b.maxLat ||
                  lng < b.minLng ||
                  lng > b.maxLng) {
                continue;
              }
              shares[i] += cell;
              break;
            }
          }
        }
      });
      return (total: total, boxes: shares);
    };

/// 把 [layers] 叠在一起，亮着的块一块一块过一遍。
Future<void> _eachBlock(AppDb db, List<int> layers,
    void Function(int x, int y, Uint8List bits) visit) async {
  const zoom = FogEngine.tileZoom, page = 4000;
  Uint8List? bits;
  var x = -1, y = -1, layer = -1;
  while (true) {
    // 照主键的顺序翻页，同一块在各图层里的几行是挨着的。
    final rows = await db.customSelect(
        'SELECT tile_x, tile_y, layer_id, bitmap FROM fog_tiles '
        'WHERE zoom = $zoom AND layer_id IN (${layers.join(',')}) '
        'AND (tile_x, tile_y, zoom, layer_id) > (?, ?, $zoom, ?) '
        'ORDER BY tile_x, tile_y, zoom, layer_id LIMIT $page',
        variables: [for (final v in [x, y, layer]) Variable(v)]).get();
    for (final r in rows) {
      final nx = r.data['tile_x'] as int, ny = r.data['tile_y'] as int;
      final more = r.data['bitmap'] as Uint8List;
      final had = bits;
      if (had != null && nx == x && ny == y) {
        for (var i = 0; i < had.length; i++) {
          had[i] |= more[i];
        }
      } else {
        if (had != null) visit(x, y, had);
        bits = Uint8List.fromList(more);
      }
      x = nx;
      y = ny;
      layer = r.data['layer_id'] as int;
    }
    if (rows.length < page) break;
  }
  if (bits != null) visit(x, y, bits);
}

/// 走过的每一块迷雾的中心，纬度、经度挨着放，[AdminRegionStore.update] 拿去比对边界。
Future<Float64List> litBlocks(AppDb db) => offMain(db, _litBlocks);

Future<Float64List> _litBlocks(AppDb db) async {
  final rows = await db
      .customSelect('SELECT DISTINCT tile_x, tile_y FROM fog_tiles '
          'WHERE zoom = ${FogEngine.tileZoom} '
          'AND layer_id IN (${(await visibleLayers(db)).join(',')})')
      .get();
  const w = FogEngine.bitmapWidth;
  final out = Float64List(rows.length * 2);
  for (final (i, r) in rows.indexed) {
    out[i * 2] =
        FogEngine.globalYToLat((r.data['tile_y'] as int) * w + w ~/ 2);
    out[i * 2 + 1] =
        FogEngine.globalXToLng((r.data['tile_x'] as int) * w + w ~/ 2);
  }
  return out;
}

Future<List<int>> visibleLayers(AppDb db) async => [
      for (final l in await db.allLayers())
        if (l.visible) l.id
    ];
