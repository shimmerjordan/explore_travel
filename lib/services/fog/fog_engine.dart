import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute;
import '../../core/geo_math.dart' as geo;
import '../../data/db/database.dart';
import '../location/track_link.dart';
import 'fog_cells.dart';

/// Fog of war engine — **Fog of World compatible**.
///
/// Coordinate system uses Web Mercator identical to FOW:
///   - 512 × 512  tile grid
///   - 128 × 128  block grid per tile
///   - 64  × 64   pixel bitmap per block  (512 bytes, MSB-first)
///
/// Total global pixels: 512 * 128 * 64 = 2^22 = 4 194 304  per axis.
/// At the equator each pixel ≈ 9.55 m.
class FogEngine {
  static const int mapWidth = 512;
  static const int tileWidth = 128;
  static const int bitmapWidth = 64;
  static const int full = mapWidth * tileWidth * bitmapWidth; // 2^22

  static const int bitmapBytes = bitmapWidth * bitmapWidth ~/ 8; // 512

  /// Zoom level that matches FOW tile grid.
  /// FOW uses mapWidth=512 tiles which corresponds to OSM zoom 9
  /// (2^9 = 512 tiles per axis).
  /// But each tile has 128*64 = 8192 pixels, so the effective resolution
  /// is zoom 9 + 13 bits = zoom 22 total pixel bits.
  /// For DB storage we use tileZoom=9 with blocks encoded in the bitmap.
  ///
  /// HOWEVER — to keep backward compat with the DB schema that stores
  /// (tileX, tileY, zoom, layerId, bitmap), we store one row per
  /// FOW **block** (128×128 blocks per tile). Each row's bitmap is
  /// 512 bytes (64×64 bits). The zoom field stores a sentinel value
  /// to distinguish from old data.
  static const int tileZoom = 100; // sentinel, not a real zoom

  final AppDb db;
  FogEngine(this.db);

  /// Rows written by the interactive reveal/erase paths, emitted as they
  /// land. The map's fog layer merges these into its in-memory snapshot
  /// instead of re-reading the whole fog_tiles table (which can be ~45k rows
  /// after a FOW import) on every recording tick. Bulk import does NOT emit —
  /// importers bump the global fog refresh once at the end instead.
  final _changes = StreamController<List<FogTile>>.broadcast();

  /// Stored once: a broadcast controller's `.stream` getter returns a NEW
  /// wrapper object on every read, so consumers comparing streams by
  /// identity (FogTileLayer.didUpdateWidget) re-subscribed on every parent
  /// rebuild and dropped any delta that landed between cancel and listen.
  late final Stream<List<FogTile>> changes = _changes.stream;

  void _emitChanged(List<FogTile> rows) {
    if (rows.isNotEmpty && _changes.hasListener) _changes.add(rows);
  }

  // ─── Web Mercator projection (matches FOW exactly; math in core/geo_math) ───

  /// Longitude → global pixel X  (0 .. FULL-1).
  static int lngToGlobalX(double lng) =>
      (geo.lngToWorldX(lng) * full).floor().clamp(0, full - 1);

  /// Latitude → global pixel Y  (0 .. FULL-1).
  static int latToGlobalY(double lat) =>
      (geo.latToWorldY(lat) * full).floor().clamp(0, full - 1);

  /// Global pixel X → longitude.
  static double globalXToLng(int gx) => geo.worldXToLng(gx / full);

  /// Global pixel Y → latitude.
  static double globalYToLat(int gy) => geo.worldYToLat(gy / full);

  /// 地图去哪儿能看到刚导入的 [cells]：足迹最密的那一片。
  static ({double lat, double lng, double zoom})? focusOn(FogCells cells) =>
      switch (cells.densest) {
        (final x, final y) => (
            lat: globalYToLat(y),
            lng: globalXToLng(x),
            zoom: 11
          ),
        null => null,
      };

  /// Decompose a global pixel coordinate into (tile, block, pixel).
  static ({int tile, int block, int pixel}) decompose(int global) {
    final tile = global >> 13;   // / (128*64)
    final block = (global >> 6) & 0x7F; // / 64, mod 128
    final pixel = global & 0x3F; // mod 64
    return (tile: tile, block: block, pixel: pixel);
  }

  /// Compose (tile, block, pixel) → global pixel coordinate.
  static int compose(int tile, int block, int pixel) =>
      (tile << 13) | (block << 6) | pixel;

  // ─── Bitmap access (matches FOW bit ordering: MSB-first) ───

  /// Test if pixel (px, py) is set in a 512-byte bitmap.
  static bool isSet(Uint8List bitmap, int px, int py) {
    final byteIdx = (px >> 3) + py * 8;
    final bit = 7 - (px & 7);
    return (bitmap[byteIdx] >> bit) & 1 == 1;
  }

  /// Set pixel (px, py) in a 512-byte bitmap.
  static void setBit(Uint8List bitmap, int px, int py) {
    final byteIdx = (px >> 3) + py * 8;
    final bit = 7 - (px & 7);
    bitmap[byteIdx] |= (1 << bit);
  }

  /// Clear pixel (px, py) in a 512-byte bitmap.
  static void clearBit(Uint8List bitmap, int px, int py) {
    final byteIdx = (px >> 3) + py * 8;
    final bit = 7 - (px & 7);
    bitmap[byteIdx] &= ~(1 << bit);
  }

  // ─── 写入：录制 / 导入 / 手动编辑 ───
  //
  // 数据与世界迷雾同一语义：走过的路是**一格宽的线**，看上去有多粗只由渲染决定。
  // 以前录制和导入都按 50 m 画笔把线膨胀成走廊再落库，于是导给世界迷雾的是一条条
  // 粗带子，导出再导入还会越滚越粗。

  /// 录制时点亮一截：前后两个点连成的一格宽的直线，或者连不上的那一格。要不要连由调用方按
  /// `TrackLink` 判断。
  Future<void> revealPath(Iterable<(double lat, double lng)> path,
      {required int layerId}) {
    final cells = FogCells();
    tracePath(cells, path);
    return _reveal(cells, layerId);
  }

  /// 把一段连续的路画进 [cells]：相邻点连成一格宽的直线，隔得太远的断开。录制、导入、用
  /// 历史轨迹重建迷雾都走这里，画出来逐格相同。
  static void tracePath(FogCells cells, Iterable<(double lat, double lng)> path) {
    (double, double)? prev;
    var px = 0, py = 0;
    for (final p in path) {
      final x = lngToGlobalX(p.$2), y = latToGlobalY(p.$1);
      if (prev != null &&
          geo.haversineMeters(prev.$1, prev.$2, p.$1, p.$2) <=
              TrackLink.maxGapMeters) {
        cells.addLine(px, py, x, y);
      } else {
        cells.add(x, y);
      }
      prev = p;
      px = x;
      py = y;
    }
  }

  /// 手动补画：点亮一个实心圆。
  Future<void> revealDisc({
    required double lat,
    required double lng,
    required double radiusMeters,
    required int layerId,
  }) =>
      _reveal(_disc(lat, lng, radiusMeters), layerId);

  static FogCells _disc(double lat, double lng, double radiusMeters) =>
      FogCells()
        ..addDisc(lngToGlobalX(lng), latToGlobalY(lat),
            (radiusMeters / metersPerPixelAt(lat)).ceil());

  Future<void> _reveal(FogCells cells, int layerId) async {
    _emitChanged(await mergeCells(cells, layerId));
  }

  /// 把 [cells] 并进图层，返回真正变了的行。
  ///
  /// 位图没有新增格子的块直接跳过：不写库、不刷 `updatedAt`。重复走同一条路、
  /// 重复导入同一份世界迷雾数据都不会让整片迷雾看起来「刚更新过」——否则云同步会
  /// 把几万个毫无变化的块重新传一遍，擦除掩码也会因为时间戳变新而失效。
  ///
  /// 按世界迷雾瓦片分批读，一条范围查询最多盖 128×128 个块。
  Future<List<FogTile>> mergeCells(FogCells cells, int layerId) async {
    if (cells.isEmpty) return const [];
    _bumpRev();
    final now = DateTime.now();
    final changed = <FogTile>[];
    // 读出旧位图再写回并集，必须和别的写入互斥：录制与导入同时改一个块时，不包事务
    // 就会有一方的格子被另一方的旧副本盖掉。
    await db.transaction(() async {
      for (final keys in cells.keysByTile().values) {
        final existing = await _existingBlocks(keys, layerId);
        final batch = <FogTile>[];
        for (final key in keys) {
          final add = cells.blocks[key]!;
          final prev = existing[key]?.bitmap;
          final bytes = Uint8List(bitmapBytes);
          var fresh = 0;
          for (var i = 0; i < bitmapBytes; i++) {
            final old = prev == null || i >= prev.length ? 0 : prev[i];
            bytes[i] = old | add[i];
            fresh |= add[i] & ~old;
          }
          if (fresh != 0) batch.add(_row(key, layerId, bytes, now));
        }
        if (batch.isEmpty) continue;
        await db.batchUpsertFogTiles(
            batch.map((r) => r.toCompanion(false)).toList(growable: false));
        changed.addAll(batch);
      }
    });
    return changed;
  }

  /// 旧的云同步、备份和导入还按块写，等它们换掉再删。返回改了几块。
  Future<int> importBlocks({
    required int layerId,
    required List<
            ({
              int tileX,
              int tileY,
              int blockX,
              int blockY,
              Uint8List bitmap
            })>
        blocks,
  }) async {
    final cells = FogCells();
    for (final b in blocks) {
      cells.addBlock(b.tileX * tileWidth + b.blockX,
          b.tileY * tileWidth + b.blockY, b.bitmap);
    }
    return (await mergeCells(cells, layerId)).length;
  }

  static FogTile _row(
          int key, int layerId, Uint8List bitmap, DateTime updatedAt) =>
      FogTile(
        tileX: FogCells.blockXOf(key),
        tileY: FogCells.blockYOf(key),
        zoom: tileZoom,
        layerId: layerId,
        bitmap: bitmap,
        updatedAt: updatedAt,
      );

  /// [keys] 这些块在图层里的现有行。走 (layer, zoom, x, y) 索引的一条范围查询，
  /// 调用方保证这些块同属一个瓦片，所以范围很小。
  Future<Map<int, FogTile>> _existingBlocks(List<int> keys, int layerId) async {
    var minX = 1 << 30, maxX = -1, minY = 1 << 30, maxY = -1;
    for (final k in keys) {
      final x = FogCells.blockXOf(k), y = FogCells.blockYOf(k);
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }
    final rows =
        await db.fogTilesInRange([layerId], tileZoom, minX, maxX, minY, maxY);
    return {for (final r in rows) FogCells.keyOf(r.tileX, r.tileY): r};
  }

  /// Erase fog around a point.
  Future<void> erase({
    required double lat,
    required double lng,
    required double radiusMeters,
    required int layerId,
  }) async {
    final cells = _disc(lat, lng, radiusMeters);
    if (cells.isEmpty) return;
    _bumpRev();
    final now = DateTime.now();
    final changed = <FogTile>[];
    final gone = <int, Uint8List>{};
    // 掩码记录与位图更新放同一个事务：要么一起落盘，要么都不。
    await db.transaction(() async {
      for (final keys in cells.keysByTile().values) {
        final existing = await _existingBlocks(keys, layerId);
        for (final key in keys) {
          final mask = cells.blocks[key]!;
          // Record the full swept mask (not just locally-lit pixels): the
          // erase must clear these pixels on other devices too, whose copies
          // may hold bits this device never had.
          await db.recordFogErase(FogCells.blockXOf(key), FogCells.blockYOf(key),
              tileZoom, layerId, mask);
          final prev = existing[key];
          if (prev == null) continue;
          final bytes = Uint8List.fromList(prev.bitmap);
          final lost = Uint8List(bitmapBytes);
          var dirty = 0;
          for (var i = 0; i < bytes.length && i < mask.length; i++) {
            dirty |= lost[i] = bytes[i] & mask[i];
            bytes[i] &= ~mask[i];
          }
          if (dirty == 0) continue;
          changed.add(_row(key, layerId, bytes, now));
          gone[key] = lost;
        }
      }
      await noteErased(db, gone);
      if (changed.isNotEmpty) {
        await db.batchUpsertFogTiles(
            changed.map((r) => r.toCompanion(false)).toList(growable: false));
      }
    });
    _emitChanged(changed);
  }

  /// [FogSyncBases] 里属于世界迷雾互通的两样：对到哪儿了（后面接文件夹的标识）；本机
  /// 擦掉的亮格（一块一行，名字是块键），见 [noteErased]。
  static const fowTarget = 'fow:', erasedTarget = 'fow-erased';

  /// 本来亮着的格子被擦掉了，给世界迷雾互通留个底：两个应用常常同时录着，同一格它那边
  /// 也有，下次带过来时不能让刚擦掉的又亮起来。[gone] 是块键 → 擦掉的格子。
  ///
  /// 擦除记录（[FogErases]）代替不了它：那里连扫过的暗处也算，照着它去挡会漏掉在世界迷雾
  /// 里新走的路。没开互通就不记。
  static Future<void> noteErased(AppDb db, Map<int, Uint8List> gone) async {
    if (gone.isEmpty) return;
    final linked = await db
        .customSelect("SELECT 1 FROM fog_sync_bases "
            "WHERE target LIKE '$fowTarget%' LIMIT 1")
        .get();
    if (linked.isEmpty) return;
    for (final MapEntry(:key, value: bits) in gone.entries) {
      final prev = await (db.select(db.fogSyncBases)
            ..where((b) => b.target.equals(erasedTarget))
            ..where((b) => b.name.equals('$key')))
          .getSingleOrNull();
      await db.into(db.fogSyncBases).insertOnConflictUpdate(
          FogSyncBasesCompanion.insert(
              target: erasedTarget,
              name: '$key',
              content: Uint8List.fromList([
                for (var i = 0; i < bits.length; i++)
                  bits[i] | (prev?.content[i] ?? 0),
              ])));
    }
  }

  /// Globally explored fraction of Earth's surface (incl. oceans).
  /// Single source of truth — both the home stats card and the explore
  /// screen's top "全球（含海洋）" number call this, so they always agree.
  ///
  /// Definition: total revealed area in km² (Mercator-corrected per
  /// latitude) divided by Earth's total surface (510 072 000 km², UN).
  Future<double> globalExplorationPercent(List<int> layerIds) async {
    const earthSurfaceKm2 = 510072000.0;
    final agg = await computeAggregates(layerIds);
    return (agg.globalKm2 / earthSurfaceKm2).clamp(0.0, 1.0);
  }

  /// Meters per global pixel at given latitude.
  static double metersPerPixelAt(double lat) {
    const earthCircumference = 40075016.686;
    return earthCircumference * math.cos(lat * math.pi / 180.0) / full;
  }

  // ─── Aggregates: one fetch, one background isolate, cached ──────────────
  //
  // The fog table can hold ~45k rows × 512-byte bitmaps after a FOW import.
  // The old per-caller walks (global %, per-region attribution, per-learned-
  // region bbox — each a full fetch + Dart pixel loops ON THE MAIN ISOLATE)
  // froze the UI for seconds (ANR). Now every caller funnels through
  // [computeAggregates]: rows are fetched once, packed into flat typed
  // arrays, and popcount/attribution run inside `compute()`. Results are
  // memoized against a cheap (rev, COUNT, MAX(rowid)) probe so reopening
  // the explore page or profile sheet is instant until fog data changes.

  /// Bumped by every engine write; part of the aggregate cache key.
  int _dataRev = 0;
  void _bumpRev() => _dataRev++;

  final _aggCache = <String, FogAggregates>{};

  /// [regions] and [regions2] are two INDEPENDENT attribution passes (e.g.
  /// country-level and province-level dedup) computed in the same isolate
  /// run over one fetch — callers that need both should pass both instead
  /// of calling twice.
  Future<FogAggregates> computeAggregates(
    List<int> layerIds, {
    Map<String, ({double minLat, double minLng, double maxLat, double maxLng})>?
        regions,
    Map<String, ({double minLat, double minLng, double maxLat, double maxLng})>?
        regions2,
    Map<String, ({double minLat, double minLng, double maxLat, double maxLng})>?
        bboxes,
  }) async {
    FogAggregates empty() => FogAggregates(
          globalKm2: 0,
          regions: {for (final k in (regions ?? const {}).keys) k: 0.0},
          regions2: {for (final k in (regions2 ?? const {}).keys) k: 0.0},
          bboxes: {for (final k in (bboxes ?? const {}).keys) k: 0.0},
        );
    if (layerIds.isEmpty) return empty();

    // Cheap staleness probe: catches external bulk writes (backup restore,
    // FOW import via batchUpsertFogTiles) that don't go through the engine.
    final probe = await db.customSelect(
      'SELECT COUNT(*) AS c, IFNULL(MAX(rowid), 0) AS m FROM fog_tiles',
    ).getSingle();
    final probeKey = '${probe.read<int>('c')}_${probe.read<int>('m')}';

    String bboxSig(
            Map<String, ({double minLat, double minLng, double maxLat, double maxLng})>?
                m) =>
        m == null
            ? ''
            : (m.entries
                    .map((e) =>
                        '${e.key}:${e.value.minLat},${e.value.minLng},${e.value.maxLat},${e.value.maxLng}')
                    .toList()
                  ..sort())
                .join(';');

    final key = '${layerIds.join(",")}|$_dataRev|$probeKey'
        '|${bboxSig(regions).hashCode}|${bboxSig(regions2).hashCode}'
        '|${bboxSig(bboxes).hashCode}';
    final hit = _aggCache[key];
    if (hit != null) return hit;

    final sw = Stopwatch()..start();
    // Lean fetch: only the three columns the aggregation needs. The full
    // drift row (id/zoom/layerId/updatedAt) costs measurably more to
    // deserialize at ~46k rows.
    final rows = await db.customSelect(
      'SELECT tile_x, tile_y, bitmap FROM fog_tiles '
      'WHERE zoom = $tileZoom AND layer_id IN (${layerIds.join(",")})',
    ).get();
    final fetchMs = sw.elapsedMilliseconds;

    final FogAggregates result;
    if (rows.isEmpty) {
      result = empty();
    } else {
      // Pack rows into flat arrays: cheap to message-pass to the isolate.
      final n = rows.length;
      final xs = Int32List(n);
      final ys = Int32List(n);
      final blob = Uint8List(n * bitmapBytes);
      for (var i = 0; i < n; i++) {
        final r = rows[i];
        xs[i] = r.read<int>('tile_x');
        ys[i] = r.read<int>('tile_y');
        final bm = r.read<Uint8List>('bitmap');
        blob.setRange(i * bitmapBytes,
            i * bitmapBytes + math.min(bitmapBytes, bm.length), bm);
      }
      List<double> flat(
              ({double minLat, double minLng, double maxLat, double maxLng})
                  b) =>
          [b.minLat, b.minLng, b.maxLat, b.maxLng];
      final raw = await compute(_aggregateFog, <String, dynamic>{
        'xs': xs,
        'ys': ys,
        'blob': blob,
        'regions': {
          for (final e in (regions ?? const {}).entries) e.key: flat(e.value)
        },
        'regions2': {
          for (final e in (regions2 ?? const {}).entries) e.key: flat(e.value)
        },
        'bboxes': {
          for (final e in (bboxes ?? const {}).entries) e.key: flat(e.value)
        },
      });
      result = FogAggregates(
        globalKm2: raw['global'] as double,
        regions: (raw['regions'] as Map).cast<String, double>(),
        regions2: (raw['regions2'] as Map).cast<String, double>(),
        bboxes: (raw['bboxes'] as Map).cast<String, double>(),
      );
    }
    assert(() {
      // ignore: avoid_print
      print('[FogAgg] rows=${rows.length} fetch=${fetchMs}ms '
          'total=${sw.elapsedMilliseconds}ms '
          'r1=${regions?.length ?? 0} r2=${regions2?.length ?? 0} '
          'bb=${bboxes?.length ?? 0}');
      return true;
    }());

    // Tiny LRU: aggregates are small, but don't let keys pile up forever.
    if (_aggCache.length >= 6) _aggCache.remove(_aggCache.keys.first);
    _aggCache[key] = result;
    return result;
  }

  /// Approximate area of a lat/lng bbox in km². Mercator-flat approximation
  /// — good enough for the bbox-as-denominator case (provinces / learned
  /// regions). Not for use as a region's "true" area; for countries use the
  /// known constants in `iso_country_areas.dart`.
  static double bboxAreaKm2(
      double minLat, double minLng, double maxLat, double maxLng) {
    const kmPerDegLat = 111.32;
    final centerLat = (minLat + maxLat) / 2;
    final kmPerDegLng =
        kmPerDegLat * math.cos(centerLat * math.pi / 180.0).abs();
    final dLat = (maxLat - minLat).abs();
    final dLng = (maxLng - minLng).abs();
    return dLat * kmPerDegLat * dLng * kmPerDegLng;
  }
}

/// Result bundle from [FogEngine.computeAggregates].
class FogAggregates {
  /// Total revealed area on Earth, km² (Mercator-corrected).
  final double globalKm2;

  /// Revealed km² per region key — each pixel attributed to exactly ONE
  /// region of the group (the smallest containing bbox).
  final Map<String, double> regions;

  /// Second independent attribution group (e.g. provinces alongside
  /// countries) — computed in the same pass.
  final Map<String, double> regions2;

  /// Revealed km² per bbox key — pixels may count in several overlapping
  /// bboxes (no exclusive attribution).
  final Map<String, double> bboxes;

  const FogAggregates({
    required this.globalKm2,
    required this.regions,
    this.regions2 = const {},
    required this.bboxes,
  });
}

/// One attribution group's flattened state inside the isolate.
class _RegionGroup {
  final List<String> keys;
  final List<List<double>> boxes; // [minLat,minLng,maxLat,maxLng]
  final List<double> areas; // deg² — for smallest-wins tie-breaking
  final List<double> out;
  // Reused per block:
  final List<int> candidates = [];
  bool perPixel = false; // does THIS block need the pixel loop?
  int fastIdx = -1; // block-level winner when !perPixel

  _RegionGroup(Map<String, List<double>> src)
      : keys = src.keys.toList(growable: false),
        boxes = src.values.toList(growable: false),
        areas = src.values
            .map((b) => (b[2] - b[0]) * (b[3] - b[1]))
            .toList(growable: false),
        out = List<double>.filled(src.length, 0);

  /// Classify this block: fill [candidates], decide fast path vs per-pixel.
  ///
  /// Fast path: if some candidate FULLY CONTAINS the block, and no candidate
  /// with a SMALLER area partially overlaps it, then every set pixel in the
  /// block picks that same containing region — attribute popcount×area in one
  /// go. This covers the vast majority of blocks (a 64px block is ~600 m; the
  /// bboxes are provinces/countries), leaving the per-pixel loop only for
  /// blocks crossing a bbox edge.
  void classify(double blockLatN, double blockLatS, double blockLngW,
      double blockLngE) {
    candidates.clear();
    perPixel = false;
    fastIdx = -1;
    for (var i = 0; i < boxes.length; i++) {
      final b = boxes[i];
      if (blockLatS > b[2] || blockLatN < b[0]) continue;
      if (blockLngE < b[1] || blockLngW > b[3]) continue;
      candidates.add(i);
    }
    if (candidates.isEmpty) return;
    var bestFull = -1;
    var bestFullArea = double.infinity;
    for (final i in candidates) {
      final b = boxes[i];
      final full = blockLatS >= b[0] &&
          blockLatN <= b[2] &&
          blockLngW >= b[1] &&
          blockLngE <= b[3];
      if (full && areas[i] < bestFullArea) {
        bestFullArea = areas[i];
        bestFull = i;
      }
    }
    if (bestFull < 0) {
      perPixel = true;
      return;
    }
    // A partial candidate smaller than the full winner could steal pixels.
    for (final i in candidates) {
      if (i == bestFull) continue;
      if (areas[i] < bestFullArea) {
        final b = boxes[i];
        final full = blockLatS >= b[0] &&
            blockLatN <= b[2] &&
            blockLngW >= b[1] &&
            blockLngE <= b[3];
        if (!full) {
          perPixel = true;
          return;
        }
        // Fully-containing and smaller → it IS the better winner.
        bestFull = i;
        bestFullArea = areas[i];
      }
    }
    fastIdx = bestFull;
  }

  /// Per-pixel attribution for one set pixel (only when [perPixel]).
  void attributePixel(double lat, double lng, double cellAreaM2) {
    var best = -1;
    var bestArea = double.infinity;
    for (final i in candidates) {
      final b = boxes[i];
      if (lat < b[0] || lat > b[2]) continue;
      if (lng < b[1] || lng > b[3]) continue;
      if (areas[i] < bestArea) {
        bestArea = areas[i];
        best = i;
      }
    }
    if (best >= 0) out[best] += cellAreaM2;
  }

  Map<String, double> toKm2() =>
      {for (var i = 0; i < keys.length; i++) keys[i]: out[i] / 1e6};
}

/// Background-isolate entry point for [FogEngine.computeAggregates].
/// Everything here is pure CPU over flat arrays — no DB, no Flutter.
Map<String, dynamic> _aggregateFog(Map<String, dynamic> args) {
  final xs = args['xs'] as Int32List;
  final ys = args['ys'] as Int32List;
  final blob = args['blob'] as Uint8List;
  final g1 = _RegionGroup((args['regions'] as Map).cast<String, List<double>>());
  final g2 =
      _RegionGroup((args['regions2'] as Map).cast<String, List<double>>());
  final bboxesIn = (args['bboxes'] as Map).cast<String, List<double>>();
  const bytesPerBlock = FogEngine.bitmapBytes;
  const bmw = FogEngine.bitmapWidth;

  // 256-entry popcount table.
  final pop = Uint8List(256);
  for (var i = 0; i < 256; i++) {
    pop[i] = (i & 1) + pop[i >> 1];
  }

  // Merge duplicate (x,y) blocks across layers into views over the blob;
  // only copy when a duplicate actually needs OR-merging.
  final mergedIdx = <int, int>{}; // key → first row index
  final mergedOwn = <int, Uint8List>{}; // key → merged copy (dup case only)
  for (var i = 0; i < xs.length; i++) {
    final key = xs[i] * 131072 + ys[i];
    final first = mergedIdx[key];
    if (first == null) {
      mergedIdx[key] = i;
    } else {
      final own = mergedOwn.putIfAbsent(
        key,
        () => Uint8List.fromList(Uint8List.sublistView(
            blob, first * bytesPerBlock, (first + 1) * bytesPerBlock)),
      );
      final off = i * bytesPerBlock;
      for (var b = 0; b < bytesPerBlock; b++) {
        own[b] |= blob[off + b];
      }
    }
  }

  final bboxKeys = bboxesIn.keys.toList(growable: false);
  final bboxBoxes = bboxKeys.map((k) => bboxesIn[k]!).toList(growable: false);
  final bboxOut = List<double>.filled(bboxKeys.length, 0);

  double globalM2 = 0;

  for (final entry in mergedIdx.entries) {
    final key = entry.key;
    final tileX = key ~/ 131072;
    final tileY = key % 131072;
    final bm = mergedOwn[key] ??
        Uint8List.sublistView(blob, entry.value * bytesPerBlock,
            (entry.value + 1) * bytesPerBlock);

    final blockLngW = FogEngine.globalXToLng(tileX * 64);
    final blockLngE = FogEngine.globalXToLng((tileX + 1) * 64);
    final blockLatN = FogEngine.globalYToLat(tileY * 64);
    final blockLatS = FogEngine.globalYToLat((tileY + 1) * 64);
    final centerLat = (blockLatN + blockLatS) / 2;
    final mpp = FogEngine.metersPerPixelAt(centerLat);
    final cellAreaM2 = mpp * mpp;

    // Popcount once per block — powers the global number, the fully-inside
    // bbox case and the region fast path.
    var bits = 0;
    for (var b = 0; b < bytesPerBlock; b++) {
      bits += pop[bm[b]];
    }
    if (bits == 0) continue;
    globalM2 += bits * cellAreaM2;

    // Per-bbox accumulation (fully-inside → popcount, partial → per-pixel).
    var bboxNeedsPixels = false;
    for (var bi = 0; bi < bboxBoxes.length; bi++) {
      final b = bboxBoxes[bi];
      if (blockLatS > b[2] || blockLatN < b[0]) continue;
      if (blockLngE < b[1] || blockLngW > b[3]) continue;
      final fullyInside = blockLatS >= b[0] &&
          blockLatN <= b[2] &&
          blockLngW >= b[1] &&
          blockLngE <= b[3];
      if (fullyInside) {
        bboxOut[bi] += bits * cellAreaM2;
      } else {
        bboxNeedsPixels = true;
      }
    }

    // Region groups: block-level classification, fast-path attribution.
    g1.classify(blockLatN, blockLatS, blockLngW, blockLngE);
    if (g1.fastIdx >= 0) g1.out[g1.fastIdx] += bits * cellAreaM2;
    g2.classify(blockLatN, blockLatS, blockLngW, blockLngE);
    if (g2.fastIdx >= 0) g2.out[g2.fastIdx] += bits * cellAreaM2;

    if (!bboxNeedsPixels && !g1.perPixel && !g2.perPixel) continue;

    // ONE pixel loop shared by everything that needs per-pixel work on
    // this (edge) block.
    for (var py = 0; py < bmw; py++) {
      final rowOff = py * 8;
      var any = false;
      for (var b8 = 0; b8 < 8; b8++) {
        if (bm[rowOff + b8] != 0) {
          any = true;
          break;
        }
      }
      if (!any) continue;
      final pxLat = FogEngine.globalYToLat(tileY * 64 + py);
      for (var px = 0; px < bmw; px++) {
        if ((bm[rowOff + (px >> 3)] >> (7 - (px & 7))) & 1 == 0) continue;
        final pxLng = FogEngine.globalXToLng(tileX * 64 + px);
        if (g1.perPixel) g1.attributePixel(pxLat, pxLng, cellAreaM2);
        if (g2.perPixel) g2.attributePixel(pxLat, pxLng, cellAreaM2);
        if (bboxNeedsPixels) {
          for (var bi = 0; bi < bboxBoxes.length; bi++) {
            final b = bboxBoxes[bi];
            if (blockLatS > b[2] || blockLatN < b[0]) continue;
            if (blockLngE < b[1] || blockLngW > b[3]) continue;
            final fullyInside = blockLatS >= b[0] &&
                blockLatN <= b[2] &&
                blockLngW >= b[1] &&
                blockLngE <= b[3];
            if (fullyInside) continue; // already counted via popcount
            if (pxLat < b[0] || pxLat > b[2]) continue;
            if (pxLng < b[1] || pxLng > b[3]) continue;
            bboxOut[bi] += cellAreaM2;
          }
        }
      }
    }
  }

  return <String, dynamic>{
    'global': globalM2 / 1e6,
    'regions': g1.toKm2(),
    'regions2': g2.toKm2(),
    'bboxes': {
      for (var i = 0; i < bboxKeys.length; i++) bboxKeys[i]: bboxOut[i] / 1e6,
    },
  };
}
