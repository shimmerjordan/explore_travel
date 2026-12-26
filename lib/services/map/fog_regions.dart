import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/drift.dart' show QueryRow;
import 'package:flutter/foundation.dart' show VoidCallback, debugPrint;

import '../../data/db/database.dart';
import '../fog/fog_cells.dart';
import '../fog/fog_engine.dart';
import 'fog_raster.dart';
import 'fog_tile_baker.dart';
import 'fog_tile_worker.dart';

/// 按需把迷雾块从库里搬给后台画手：看到哪里装哪里。
///
/// 导入过世界迷雾的库有四万多行、二十多兆，开图时全读一遍要等半秒以上，而城市级别
/// 的一屏通常只用得到其中一两百行。一次装一个世界迷雾瓦片（128×128 块）那么大的区域。
class FogRegions {
  FogRegions(this._db, this._layers, this._worker, this._onLoaded) {
    _listRegions();
  }

  final AppDb _db;
  final List<int> _layers;
  final FogTileWorker _worker;

  /// 又装好了一批，等着这些块的瓦片可以画了。
  final VoidCallback _onLoaded;

  /// 画手那边的位图总量上限（约 32 MB）。超出后最久没用到的区域只留缩略图，拉近时
  /// 再读一次。
  static const int _maxRows = 64 * 1024;

  Set<int>? _known; // 有数据的区域；null = 还没查到
  bool _listing = false;
  final Map<int, int> _rows = {}; // 已装好的区域 → 行数，最近用过的排在后面
  final Set<int> _thumbsOnly = {};
  final Set<int> _wanted = {}, _loading = {};
  final List<FogTile> _late = []; // 正在读的区域里、读的同时又变了的行
  bool _closed = false;

  void close() => _closed = true;

  String get _where => 'WHERE layer_id IN (${_layers.join(',')}) '
      'AND zoom = ${FogEngine.tileZoom}';

  Future<void> _listRegions() async {
    final found = <int>{};
    if (_layers.isNotEmpty) {
      _listing = true;
      final rows = await _read(
          'SELECT DISTINCT (tile_y >> 7) * 512 + (tile_x >> 7) AS region '
          'FROM fog_tiles $_where');
      _listing = false;
      if (rows == null) return;
      found.addAll(rows.map((r) => r.read<int>('region')));
    }
    if (_closed) return;
    // 查询途中录下的新区域已经在 _late 里，别被旧结果盖掉。
    _known = found..addAll(_late.map(_regionOf));
    _late.removeWhere((t) => !_loading.contains(_regionOf(t)));
    _onLoaded();
  }

  /// 读不出来时返回 null：那几处先盖着雾，下次要用到时再读。
  Future<List<QueryRow>?> _read(String sql) async {
    try {
      return await _db.customSelect(sql).get();
    } catch (e) {
      debugPrint('[FOG] $e');
      return null;
    }
  }

  static int _regionOf(FogTile t) =>
      FogRows.regionOf(FogCells.keyOf(t.tileX, t.tileY));

  /// [b] 范围里有数据的区域；清单还没查到时，全都当作可能有。
  Iterable<int> _within(FogRange b) sync* {
    final x0 = b.x0 >> 7, y0 = b.y0 >> 7, x1 = b.x1 >> 7, y1 = b.y1 >> 7;
    final known = _known;
    if (known != null && known.length < (x1 - x0 + 1) * (y1 - y0 + 1)) {
      for (final r in known) {
        final x = r % 512, y = r ~/ 512;
        if (x >= x0 && x <= x1 && y >= y0 && y <= y1) yield r;
      }
      return;
    }
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        final r = y * 512 + x;
        if (known == null || known.contains(r)) yield r;
      }
    }
  }

  /// 这一片确定什么都没有。
  bool isEmpty(FogRange blocks) =>
      _known != null && _within(blocks).isEmpty;

  /// [blocks] 是否都已经在画手那边。缺的记下来，[flush] 时一起去读。[bitmaps] 为
  /// false 表示缩略图就够用。
  bool ready(FogRange blocks, {required bool bitmaps}) {
    var missing = 0;
    for (final r in _within(blocks)) {
      if (_rows.containsKey(r) && !(bitmaps && _thumbsOnly.contains(r))) {
        continue;
      }
      // 还不知道哪些区域有数据时，先读眼前这几个；缩得很小要用到成百上千个，等清单。
      if (++missing > 4 && _known == null) break;
      _wanted.add(r);
    }
    if (missing > 0) return false;
    for (final r in _within(blocks)) {
      _rows[r] = _rows.remove(r)!; // 挪到最近用过的一端
    }
    return true;
  }

  /// 去读 [ready] 记下的那些区域。同一列的合成一次查询。
  void flush() {
    if (_known == null && !_listing) _listRegions(); // 上次没读出来
    final columns = <int, List<int>>{};
    for (final r in _wanted) {
      if (_loading.add(r)) (columns[r % 512] ??= []).add(r);
    }
    _wanted.clear();
    columns.forEach(_load);
  }

  Future<void> _load(int column, List<int> regions) async {
    final top = regions.reduce(math.min) ~/ 512;
    final bottom = regions.reduce(math.max) ~/ 512;
    final found = await _read('SELECT tile_x, tile_y, layer_id, bitmap '
        'FROM fog_tiles $_where '
        'AND tile_x BETWEEN ${column << 7} AND ${(column << 7) + 127} '
        'AND tile_y BETWEEN ${top << 7} AND ${(bottom << 7) + 127}');
    if (_closed) return;
    if (found == null) {
      _loading.removeAll(regions);
      return;
    }
    final byRegion = <int, List<Map<String, Object?>>>{
      for (final r in regions) r: [],
    };
    for (final row in found) {
      final y = row.data['tile_y'] as int;
      byRegion[(y >> 7) * 512 + column]?.add(row.data);
    }
    byRegion.forEach((r, rows) {
      _worker.putRegion(
          r,
          _pack(
              rows.length,
              (i) => (
                    rows[i]['tile_x'] as int,
                    rows[i]['tile_y'] as int,
                    rows[i]['layer_id'] as int,
                    rows[i]['bitmap'] as Uint8List,
                  )));
      _rows.remove(r);
      _rows[r] = rows.length;
      _thumbsOnly.remove(r);
      _loading.remove(r);
    });
    final late = [
      for (final t in _late)
        if (byRegion.containsKey(_regionOf(t))) t,
    ];
    if (late.isNotEmpty) {
      _patch(late);
      _late.removeWhere(late.contains);
    }
    _trim();
    _onLoaded();
  }

  /// 库里这些行刚变过：转告画手。没装载的区域不用管，用到时读的就是新的。
  void changed(List<FogTile> rows) {
    final loaded = <FogTile>[];
    for (final t in rows) {
      final r = _regionOf(t);
      _known?.add(r);
      if (_known == null || _loading.contains(r)) _late.add(t);
      if (_rows.containsKey(r)) loaded.add(t);
    }
    if (loaded.isNotEmpty) _patch(loaded);
  }

  void _trim() {
    var total = 0;
    for (final e in _rows.entries) {
      if (!_thumbsOnly.contains(e.key)) total += e.value;
    }
    // 从最久没用的开始丢。眼前用着的排在最后，除非一屏就超过上限，否则轮不到。
    for (final r in _rows.keys.toList()) {
      if (total <= _maxRows) break;
      if (!_thumbsOnly.add(r)) continue;
      total -= _rows[r]!;
      _worker.dropBitmaps(r);
    }
  }

  void _patch(List<FogTile> rows) => _worker.patch(_pack(
      rows.length,
      (i) =>
          (rows[i].tileX, rows[i].tileY, rows[i].layerId, rows[i].bitmap)));

  static FogRows _pack(int n, (int, int, int, Uint8List) Function(int) row) {
    const size = FogCells.blockBytes;
    final keys = Uint32List(n), layers = Int32List(n);
    final bits = Uint8List(n * size);
    for (var i = 0; i < n; i++) {
      final (x, y, layer, bitmap) = row(i);
      keys[i] = FogCells.keyOf(x, y);
      layers[i] = layer;
      bits.setRange(i * size, i * size + math.min(size, bitmap.length), bitmap);
    }
    return FogRows(keys, layers, bits);
  }
}
