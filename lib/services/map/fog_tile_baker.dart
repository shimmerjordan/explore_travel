import 'dart:typed_data';

import '../fog/fog_cells.dart';
import 'fog_raster.dart';

/// 一批迷雾块，平行数组：第 i 行是图层 [layers]`[i]` 里键为 [keys]`[i]` 的块（见
/// [FogCells.keyOf]），位图是 [bits] 里第 i 段 512 字节。
///
/// 整批搬进后台 isolate 时只是三段内存，不必逐行造对象。
class FogRows {
  final Uint32List keys;
  final Int32List layers;
  final Uint8List bits;
  const FogRows(this.keys, this.layers, this.bits);

  int get length => keys.length;

  /// 块键 → 它所属的世界迷雾瓦片（128×128 块）。块按瓦片整批装载、整批丢弃。
  static int regionOf(int key) =>
      (FogCells.blockYOf(key) >> 7) * 512 + (FogCells.blockXOf(key) >> 7);
}

/// 迷雾瓦片长什么样。换了其中任何一项，所有瓦片都要重画。
class FogTileStyle {
  /// 迷雾颜色（ARGB，含浓度）。
  final int veil;

  /// 着色的图层 → 颜色（ARGB，含透明度）。没列出的图层只擦掉迷雾，露出底图。
  final Map<int, int> tints;

  /// 粗细档，见 [TrailWidth.levels]。
  final int level;

  /// 底图是火星坐标。
  final bool gcj02;

  const FogTileStyle(
      {required this.veil,
      this.tints = const {},
      this.level = 2,
      this.gcj02 = false});

  @override
  bool operator ==(Object other) =>
      other is FogTileStyle &&
      other.veil == veil &&
      other.level == level &&
      other.gcj02 == gcj02 &&
      other.tints.length == tints.length &&
      tints.entries.every((e) => other.tints[e.key] == e.value);

  @override
  int get hashCode => Object.hash(veil, level, gcj02, tints.length);
}

/// 画一张瓦片的要求，参数含义见 [FogWindow.tile]。
typedef FogTileJob = ({int z, int x, int y, int tilePx, double magnify});

/// 画好的一张图：[pixels] 是预乘 RGBA；整张一个颜色时（全是雾、全都走过）为 null，
/// 颜色在 [flat] 里（同样是预乘 RGBA，低字节是红）。
typedef FogPicture = ({Uint8List? pixels, int width, int height, int flat});

/// 持有地图上用到的迷雾块，把它们画成一张张瓦片。
///
/// 不依赖 Flutter：手机上整个住在后台 isolate 里（位图只此一份，界面线程不再存），
/// 网页没有 isolate，就在界面线程里直接用。
class FogTileBaker {
  FogTileStyle style = const FogTileStyle(veil: 0);
  final Map<int, _Region> _regions = {};
  final FogRaster _raster = FogRaster();

  /// 装入一整个区域，顶掉它原来的内容。
  void putRegion(int region, FogRows rows) =>
      _regions[region] = _Region.of(rows);

  /// 装入一组现成的格子，都算作图层 [layer]（设置里的示意图用）。
  void putCells(FogCells cells, {int layer = 0}) {
    cells.keysByTile().forEach((region, keys) {
      final bits = Uint8List(keys.length * FogCells.blockBytes);
      for (final (i, k) in keys.indexed) {
        bits.setAll(i * FogCells.blockBytes, cells.blocks[k]!);
      }
      putRegion(
          region,
          FogRows(Uint32List.fromList(keys),
              Int32List(keys.length)..fillRange(0, keys.length, layer), bits));
    });
  }

  /// 用新内容替换个别块。没装载的区域忽略：以后装载时从库里读到的就是新的。
  void patch(FogRows rows) {
    for (var i = 0; i < rows.length; i++) {
      _regions[FogRows.regionOf(rows.keys[i])]?.put(rows, i);
    }
  }

  /// 只留缩略图，位图还给系统。缩得很小时用缩略图就够了。
  void dropBitmaps(int region) => _regions[region]?.bits = null;

  void clear() => _regions.clear();

  FogPicture bake(FogTileJob job) => paint(FogWindow.tile(job.z, job.x, job.y,
      tilePx: job.tilePx,
      level: style.level,
      magnify: job.magnify,
      gcj02: style.gcj02));

  FogPicture paint(FogWindow w) {
    final tints = style.tints;
    var clear = _render(w, (layer) => !tints.containsKey(layer));
    final coloured = <(int, Uint8List)>[];
    // 按图层先后叠，重叠处谁在上面是固定的。
    for (final layer in tints.keys.toList()..sort()) {
      final c = _render(w, (l) => l == layer);
      if (c == null) continue;
      coloured.add((tints[layer]!, c));
      clear = clear == null ? c : _max(clear, c);
    }
    final fog = _premultiplied(style.veil);
    if (clear == null) {
      return (pixels: null, width: w.width, height: w.height, flat: fog[255]);
    }

    final out = Uint32List(clear.length);
    for (var i = 0; i < out.length; i++) {
      out[i] = fog[255 - clear[i]];
    }
    for (final (argb, c) in coloured) {
      final ink = _premultiplied(argb);
      for (var i = 0; i < out.length; i++) {
        if (c[i] != 0) out[i] = _over(ink[c[i]], out[i]);
      }
    }
    final flat = out.every((p) => p == out[0]);
    return (
      pixels: flat ? null : out.buffer.asUint8List(),
      width: w.width,
      height: w.height,
      flat: out[0],
    );
  }

  Uint8List? _render(FogWindow w, bool Function(int layer) wanted) =>
      _raster.render(w, (blocks, visitor) {
        for (var ry = blocks.y0 >> 7; ry <= blocks.y1 >> 7; ry++) {
          for (var rx = blocks.x0 >> 7; rx <= blocks.x1 >> 7; rx++) {
            _regions[ry * 512 + rx]?.visit(blocks, wanted, visitor);
          }
        }
      });

  /// 逐像素取大：几个图层都走过的地方，雾只擦一次。
  static Uint8List _max(Uint8List a, Uint8List b) {
    final out = Uint8List(a.length);
    for (var i = 0; i < out.length; i++) {
      out[i] = a[i] > b[i] ? a[i] : b[i];
    }
    return out;
  }

  /// 整片都是 [argb] 时的 [FogPicture.flat]。
  static int flatOf(int argb) => _premultiplied(argb)[255];

  /// 颜色 [argb] 在 0–255 各档覆盖度下的预乘 RGBA（低字节是红）。
  static Uint32List _premultiplied(int argb) {
    final a = argb >>> 24, r = (argb >> 16) & 0xFF;
    final g = (argb >> 8) & 0xFF, b = argb & 0xFF;
    final out = Uint32List(256);
    for (var c = 0; c < 256; c++) {
      final alpha = a * c / (255 * 255);
      out[c] = (a * c / 255).round() << 24 |
          (b * alpha).round() << 16 |
          (g * alpha).round() << 8 |
          (r * alpha).round();
    }
    return out;
  }

  /// 预乘颜色 [src] 盖在 [dst] 上。两个通道一组并行算，每组中间值不超过 32 位。
  static int _over(int src, int dst) {
    final keep = 255 - (src >>> 24);
    if (keep == 0) return src;
    int scale(int two) {
      final v = two * keep + 0x800080;
      return ((v + ((v >>> 8) & 0xFF00FF)) >>> 8) & 0xFF00FF;
    }

    return src + scale(dst & 0xFF00FF) + (scale((dst >>> 8) & 0xFF00FF) << 8);
  }
}

/// 一个世界迷雾瓦片范围内的块。
class _Region {
  int n;
  Uint32List keys;
  Int32List layers;
  Uint8List thumbs;

  /// 为 null 时只剩缩略图，见 [FogTileBaker.dropBitmaps]。
  Uint8List? bits;

  _Region(this.n, this.keys, this.layers, this.bits, this.thumbs);

  factory _Region.of(FogRows rows) {
    final n = rows.length;
    final thumbs = Uint8List(n * 8);
    for (var i = 0; i < n; i++) {
      _thumb(rows.bits, i * FogCells.blockBytes, thumbs, i * 8);
    }
    return _Region(n, rows.keys, rows.layers, rows.bits, thumbs);
  }

  void put(FogRows rows, int row) {
    final key = rows.keys[row], layer = rows.layers[row];
    var i = 0;
    while (i < n && (keys[i] != key || layers[i] != layer)) {
      i++;
    }
    if (i == n) {
      if (n == keys.length) _grow(n + 16);
      keys[i] = key;
      layers[i] = layer;
      n++;
    }
    const size = FogCells.blockBytes;
    bits?.setRange(i * size, (i + 1) * size, rows.bits, row * size);
    _thumb(rows.bits, row * size, thumbs, i * 8);
  }

  void _grow(int capacity) {
    keys = Uint32List(capacity)..setRange(0, n, keys);
    layers = Int32List(capacity)..setRange(0, n, layers);
    thumbs = Uint8List(capacity * 8)..setRange(0, n * 8, thumbs);
    final old = bits;
    if (old != null) {
      const size = FogCells.blockBytes;
      bits = Uint8List(capacity * size)..setRange(0, n * size, old);
    }
  }

  void visit(FogRange blocks, bool Function(int layer) wanted,
      FogBlockVisitor visitor) {
    var layer = -1;
    var use = false;
    for (var i = 0; i < n; i++) {
      final x = FogCells.blockXOf(keys[i]), y = FogCells.blockYOf(keys[i]);
      if (x < blocks.x0 || x > blocks.x1 || y < blocks.y0 || y > blocks.y1) {
        continue;
      }
      if (layers[i] != layer) use = wanted(layer = layers[i]);
      if (use) visitor(x, y, bits, i * FogCells.blockBytes, thumbs, i * 8);
    }
  }

  /// 8×8 缩略图：每一位代表 8×8 格里有没有亮的。按 32 位一次并四个字节。
  static void _thumb(Uint8List bits, int at, Uint8List thumbs, int to) {
    final words = Uint32List.sublistView(bits, at, at + FogCells.blockBytes);
    final sum = Uint32List(2);
    final bytes = sum.buffer.asUint8List();
    for (var sy = 0; sy < 8; sy++) {
      var l = 0, r = 0;
      for (var i = sy * 16; i < sy * 16 + 16; i += 2) {
        l |= words[i];
        r |= words[i + 1];
      }
      sum[0] = l;
      sum[1] = r;
      var row = 0;
      for (var sx = 0; sx < 8; sx++) {
        if (bytes[sx] != 0) row |= 0x80 >> sx;
      }
      thumbs[to + sy] = row;
    }
  }
}
