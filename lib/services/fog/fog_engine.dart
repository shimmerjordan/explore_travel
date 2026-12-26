import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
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

  /// Meters per global pixel at given latitude.
  static double metersPerPixelAt(double lat) {
    const earthCircumference = 40075016.686;
    return earthCircumference * math.cos(lat * math.pi / 180.0) / full;
  }
}
