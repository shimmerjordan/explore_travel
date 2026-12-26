import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/geo_math.dart' as geo;
import 'fog_cells.dart';

/// 把旧版本撑粗的迷雾还原成一格宽的线。
///
/// 旧版本往库里写的是「线 ⊕ 圆盘」：录制的每个点、导入的每个格子都撑成半径 = 画笔（米）
/// ÷ 该纬度每格米数的实心圆。圆盘膨胀的最佳逆运算是用**同一个半径**做腐蚀 —— 只留「以它
/// 为圆心的圆盘整个落在亮区里」的格子，单独一条路腐蚀完正好是原来那条线。几条路挨得太
/// 近、走廊糊成一片的地方，原来的线无从分辨：外沿一定走过，照留；里面每隔三格留一条，
/// 画出来仍是一整块，面积也与真的走过差不多。
///
/// 半径必须对：偏大会把细走廊整条腐蚀没，偏小会剩下一条粗带子。画笔粗细用户调过，所以
/// 从数据里量（[_Pens.measure]），不写死 50 m。量不出画笔的部分一格不动。
abstract final class FogThinner {
  /// [known] 是确实走过的线（用轨迹点重画的，或本机已有的细线）：[fat] 里能由它解释的
  /// 部分不再产出，免得同一条路出现两条并排的线；返回值不含 [known] 本身。
  ///
  /// 本来就是细线的输入原样返回。整层一起给，别拆开分批：画笔是从整批数据里量的。
  /// 纯计算，可以整个丢进 `compute`。
  static FogCells thin(FogCells fat, {FogCells? known}) {
    var cells = fat;
    // 占比太小的画笔要等大头还原完才量得出来，所以量到没有为止。每一轮亮格都严格变少，
    // 必定收敛；对自己的输出再跑一遍也因此什么都不变。
    for (var pens = _Pens.measure(cells, known);
        pens != null;
        pens = _Pens.measure(cells, known)) {
      final out = FogCells();
      final sheets = _Sheet.keysOf(cells);
      final sheet = _Sheet.forRadius(pens.widestOver(sheets));
      for (final key in sheets) {
        sheet
          ..load(key, cells, known)
          ..thin(pens, out)
          ..clear();
      }
      cells = out;
    }
    return known == null ? cells : _minus(cells, known);
  }

  /// [cells] 里量得出来的最粗画笔（米）；本来就是细线时返回 null。
  static double? widestPen(FogCells cells, {FogCells? known}) {
    final pens = _Pens.measure(cells, known);
    return pens == null || pens.wider.isEmpty ? pens?.main : pens.wider.first;
  }

  static FogCells _minus(FogCells a, FogCells b) {
    final out = FogCells();
    for (final MapEntry(:key, value: bits) in a.blocks.entries) {
      final cut = b.blocks[key];
      if (cut == null) {
        out.blocks[key] = bits;
        continue;
      }
      final left = Uint8List(FogCells.blockBytes);
      var any = 0;
      for (var i = 0; i < left.length; i++) {
        any |= left[i] = bits[i] & ~cut[i];
      }
      if (any != 0) out.blocks[key] = left;
    }
    return out;
  }
}

/// 算到的最大画笔半径（格）。更粗的只可能是手动补的大圆点，当成走满的一片即可。
const int _maxRadius = 30;

/// 量出来的旧画笔（米）。
class _Pens {
  const _Pens(this.main, {required this.wider, required this.thinnest});

  /// 糊成一片的地方按这一支收边：占比够大的里面最细的一支。
  final double main;

  /// 比 [main] 粗的，粗的在前。只认单独一条的线。
  final List<double> wider;

  /// 量得出来的最细一支，没有更细的就是 [main]。
  final double thinnest;

  /// 与旧版本同一条公式：按块中心纬度折算成格数。
  static int radius(double meters, int blockY) {
    final lat = geo.worldYToLat((blockY * 64 + 32) / FogCells.perAxis);
    final perCell =
        40075016.686 * math.cos(lat * math.pi / 180.0) / FogCells.perAxis;
    return (meters / perCell).ceil().clamp(1, _maxRadius);
  }

  int widestOver(List<int> sheets) {
    final pen = wider.isEmpty ? main : wider.first;
    var r = 1;
    for (final key in sheets) {
      final top = (key >> 16) * _Sheet.core;
      r = math.max(r, radius(pen, top));
      r = math.max(r, radius(pen, top + _Sheet.core - 1));
    }
    return r;
  }

  /// 从数据里量画笔；本来就是细线时返回 null。
  ///
  /// 只看「几乎每一格都被整个亮着的圆盘盖住」的块 —— 画笔撑出来的块都这样，细线的块一千
  /// 个里不到一个。在这些块里取走廊的中轴，数中轴上每格能放下多大的圆盘：同一支画笔撑
  /// 出来的走廊处处相同，在直方图上是一根尖峰。
  static _Pens? measure(FogCells cells, FogCells? known) {
    final sheets = _Sheet.keysOf(cells);
    final sheet = _Sheet(1);
    final rows = <int, Uint32List>{};
    // 隔一段看一片，看够几十片画笔撑出来的就停；一直没有，就把每一片都看到。
    final step = math.max(1, (sheets.length / 48).ceil());
    var looked = 0, brushed = 0;
    for (var first = 0; first < step && brushed < 48; first++) {
      for (var i = first; i < sheets.length && brushed < 48; i += step) {
        looked += sheet.load(sheets[i], cells, known);
        if (sheet.countAxis(rows)) brushed++;
        sheet.clear();
      }
    }
    if (brushed == 0) return null;

    // 真实细线（4.6 万块）里凑出来的中轴格不到这个门槛的十分之一。路网最密的地方 5 格宽
    // 的实心块要多一些，所以半径 2 格的画笔得多见 25 倍才算数。
    final enough = 1 + math.max(math.min(looked ~/ 5, 500), looked ~/ 200);
    if (rows.values.fold(0, (n, axis) => n + axis[2]) < enough * 25) {
      for (final axis in rows.values) {
        axis[2] = 0;
      }
    }

    // 一支画笔在不同纬度折算成不同的格数，合起来只有很窄的一段米数说得通。
    final radii = {
      for (final by in rows.keys)
        by: [for (var m = 0; m <= 250; m++) radius(m.toDouble(), by)]
    };
    final rest = {
      for (final MapEntry(:key, :value) in rows.entries)
        key: Uint32List.fromList(value)
    };
    final pens = <(double, int)>[];
    while (pens.length < 3) {
      var best = 0, lo = 0, hi = 0;
      for (var m = 1; m <= 250; m++) {
        var n = 0, below = 0;
        for (final MapEntry(key: by, value: axis) in rows.entries) {
          final r = radii[by]![m];
          n += rest[by]![r];
          below += axis[r - 1];
        }
        // 糊成一片的地方也放得下更大的圆盘，但那是从画笔的半径往上慢慢变少；真有另一支
        // 画笔才会忽然冒尖。
        if (n < below * 3) continue;
        if (n > best) {
          best = n;
          lo = hi = m;
        } else if (n == best && hi == m - 1) {
          hi = m;
        }
      }
      if (best < (pens.isEmpty ? enough : pens.first.$2 ~/ 10)) break;
      // 一段米数得分相同：默认的 50 m 在里面就是它，否则取里面最大的整五（设置里的档位）。
      // 宁大勿小 —— 大了一格，[_Sheet.thin] 里小一格的那一档会接住。
      final five = hi ~/ 5 * 5;
      final pen = lo <= 50 && 50 <= hi ? 50 : (five >= lo ? five : hi);
      pens.add((pen.toDouble(), best));
      for (final MapEntry(key: by, value: axis) in rest.entries) {
        final r = radii[by]![pen];
        axis.fillRange(r - 1, math.min(r + 2, axis.length), 0);
      }
    }
    if (pens.isEmpty) return null;

    final most = pens.first.$2;
    pens.sort((a, b) => b.$1.compareTo(a.$1));
    final at = pens.lastIndexWhere((p) => p.$2 * 4 >= most);
    final main = pens[at].$1;
    var thinnest = main;
    for (var m = 1; m < main; m++) {
      var n = 0;
      for (final MapEntry(key: by, value: axis) in rows.entries) {
        final r = radii[by]![m];
        if (r < radius(main, by) - 1) n += axis[r];
      }
      if (n >= math.max(enough, most ~/ 50)) {
        thinnest = m.toDouble();
        break;
      }
    }
    return _Pens(main,
        wider: [for (final p in pens.take(at)) p.$1], thinnest: thinnest);
  }
}

/// 圆盘 dx² + dy² ≤ [r2] 在每个 |dy| 上的半宽。
Uint8List _halves(int r2) => _halvesCache[r2] ??= Uint8List.fromList([
      for (var dy = 0; dy * dy <= r2; dy++)
        math.sqrt((r2 - dy * dy).toDouble()).floor()
    ]);
final _halvesCache = <int, Uint8List>{};

/// 一片工作区：[core] 个块见方，四周再带几个块的边。边上只参与计算、不产出，所以相邻
/// 两片各算各的，拼起来与一次算完整张图相同。
///
/// 位图摊成若干个「平面」，每行按 32 格一个字存（高位在左），所有运算都是整字的移位与/或。
/// 迷雾是稀疏的线，而每个平面都只在粗迷雾亮着的地方才可能有值，所以只走 [_words] 里
/// 那些有亮格的字，其余恒为 0。
class _Sheet {
  static const int core = 32;

  /// 糊成一片的地方最多往里画这么多圈。圈数有限，结果才只取决于有限远处的输入。
  static const int _rings = 5;

  static List<int> keysOf(FogCells cells) => {
        for (final k in cells.blocks.keys)
          ((FogCells.blockYOf(k) ~/ core) << 16) | (FogCells.blockXOf(k) ~/ core)
      }.toList()
        ..sort();

  _Sheet(this._margin);

  /// 一格的结果最远取决于：腐蚀、认领、再腐蚀各一圈半径，或者一圈半径加上里面几圈线。
  _Sheet.forRadius(int r)
      : _margin = (math.max(3 * r + 8, r + 3 * _rings + 8) + 63) ~/ 64;

  final int _margin;
  late final int _side = core + 2 * _margin;
  late final int _stride = _side * 2 + 2;

  /// 上下各垫几行全零，圆盘伸出去时不用判断边界。
  static const int _pad = _maxRadius + 3;

  /// 有亮格的块（片内位置 = 行 × [_side] + 列）与它的字在 [_words] 里的起点。
  late final Int32List _blocks = Int32List(_side * _side);
  late final Int32List _start = Int32List(_side * _side + 1);
  late final Int32List _words = Int32List(_side * _side * 128);
  int _blockCount = 0, _wordCount = 0;

  late final Uint32List _fat = _plane();
  late final Uint32List _known = _plane();
  late final Uint8List _radius = Uint8List(_side);
  final _runs = List<Uint32List?>.filled(_maxRadius + 1, null);
  final _spare = <Uint32List>[];
  final _l = Uint32List(_maxRadius + 3);
  final _m = Uint32List(_maxRadius + 3);
  final _r = Uint32List(_maxRadius + 3);
  int _sx = 0, _sy = 0;
  bool _hasKnown = false;

  Uint32List _plane() => Uint32List((_side * 64 + 2 * _pad) * _stride);
  Uint32List _take() => _spare.isEmpty ? _plane() : _spare.removeLast();
  void _give(Uint32List plane) {
    _wipe(plane);
    _spare.add(plane);
  }

  void _wipe(Uint32List plane) {
    for (var n = 0; n < _wordCount; n++) {
      plane[_words[n]] = 0;
    }
  }

  int _wordAt(int by, int bx, int slot) =>
      (_pad + by * 64 + (slot >> 1)) * _stride + 1 + bx * 2 + (slot & 1);

  bool _inCore(int block) {
    final by = block ~/ _side, bx = block % _side;
    return by >= _margin &&
        by < _margin + core &&
        bx >= _margin &&
        bx < _margin + core;
  }

  /// 装入第 [key] 片，返回产出范围内有几个块。
  int load(int key, FogCells cells, FogCells? known) {
    _sx = (key & 0xFFFF) * core - _margin;
    _sy = (key >> 16) * core - _margin;
    _blockCount = _wordCount = 0;
    _hasKnown = false;
    var inCore = 0;
    for (var by = 0; by < _side; by++) {
      final gy = _sy + by;
      if (gy < 0 || gy > 0xFFFF) continue;
      for (var bx = 0; bx < _side; bx++) {
        final id = FogCells.keyOf((_sx + bx) & 0xFFFF, gy);
        final bits = cells.blocks[id];
        if (bits == null) continue;
        final line = known?.blocks[id];
        final block = by * _side + bx;
        if (_inCore(block)) inCore++;
        _blocks[_blockCount] = block;
        _start[_blockCount++] = _wordCount;
        for (var slot = 0; slot < 128; slot++) {
          final v = _read(bits, slot);
          if (v == 0) continue;
          final i = _wordAt(by, bx, slot);
          _fat[_words[_wordCount++] = i] = v;
          if (line == null) continue;
          final k = _read(line, slot) & v;
          if (k == 0) continue;
          _known[i] = k;
          _hasKnown = true;
        }
      }
    }
    _start[_blockCount] = _wordCount;
    return inCore;
  }

  static int _read(Uint8List bits, int slot) {
    final o = slot << 2;
    return (bits[o] << 24) |
        (bits[o + 1] << 16) |
        (bits[o + 2] << 8) |
        bits[o + 3];
  }

  void clear() {
    for (final plane in _runs) {
      if (plane != null) _wipe(plane);
    }
    if (_hasKnown) _wipe(_known);
    _wipe(_fat);
  }

  void _copyOut(Uint32List plane, FogCells out) {
    for (var b = 0; b < _blockCount; b++) {
      if (!_inCore(_blocks[b])) continue;
      final by = _blocks[b] ~/ _side, bx = _blocks[b] % _side;
      Uint8List? bits;
      for (var slot = 0; slot < 128; slot++) {
        final v = plane[_wordAt(by, bx, slot)];
        if (v == 0) continue;
        bits ??= out.blocks[FogCells.keyOf((_sx + bx) & 0xFFFF, _sy + by)] =
            Uint8List(FogCells.blockBytes);
        final o = slot << 2;
        bits[o] = v >> 24;
        bits[o + 1] = v >> 16;
        bits[o + 2] = v >> 8;
        bits[o + 3] = v;
      }
    }
  }

  // ─── 量画笔 ───

  /// 数走廊中轴上各种半径的格子（见 [_Pens.measure]），按块行累加进 [rows]。返回这一片
  /// 里有没有画笔撑出来的块。
  bool countAxis(Map<int, Uint32List> rows) {
    var fit = _take(), next = _take();
    final axis = _take(), brushed = <int>[];
    _radius.fillRange(0, _side, 2);
    if (_erode(_fat, fit)) {
      _cover(fit, next, 4);
      for (var b = 0; b < _blockCount; b++) {
        if (!_inCore(_blocks[b])) continue;
        var all = 0, covered = 0;
        for (var n = _start[b]; n < _start[b + 1]; n++) {
          all += _popcount(_fat[_words[n]]);
          covered += _popcount(next[_words[n]]);
        }
        if (all >= 24 && covered * 10 >= all * 9) brushed.add(b);
      }
      _wipe(next);
    }
    for (var k = 2; brushed.isNotEmpty && k <= _maxRadius; k++) {
      var more = false;
      if (k < _maxRadius) {
        _radius.fillRange(0, _side, k + 1);
        more = _erode(_fat, next);
      }
      // 四周（八邻）没有哪格能放下更大的圆盘，就是中轴。
      for (var n = 0; n < _wordCount; n++) {
        final i = _words[n];
        axis[i] = fit[i] == 0 ? 0 : fit[i] & ~_near1(next, i);
      }
      for (final b in brushed) {
        var count = 0;
        for (var n = _start[b]; n < _start[b + 1]; n++) {
          final i = _words[n], v = axis[i];
          // 走廊的中轴是连着的。孤零零一格是一个单独的圆：圆心正好走过，是定位点之间隔得
          // 太远没连上的画笔；否则是手动点出来的，不算。
          if (v != 0) count += _popcount(v & (_beside(axis, i) | _known[i]));
        }
        if (count > 0) {
          (rows[_sy + _blocks[b] ~/ _side] ??=
              Uint32List(_maxRadius + 1))[k] += count;
        }
      }
      if (!more) break;
      (fit, next) = (next, fit);
    }
    _give(fit);
    _give(next);
    _give(axis);
    return brushed.isNotEmpty;
  }

  // ─── 还原 ───

  void thin(_Pens pens, FogCells out) {
    final claimed = _take(), lines = _take();
    var left = true;
    for (final pen in pens.wider) {
      for (var less = 0; left && less < 2; less++) {
        for (var by = 0; by < _side; by++) {
          _radius[by] = _Pens.radius(pen, _sy + by) - less;
        }
        left = _pass(claimed, lines, singleLines: true);
      }
    }
    // 从主画笔起一格一格往下，细支路才接得回主干。多降一格：录制按两点的平均纬度折算
    // 半径，与按块折算的可能差一格。比最细那支还细的，只让走过的线来认领。
    for (var less = 0; left; less++) {
      var widest = 0, draw = false;
      for (var by = 0; by < _side; by++) {
        final r = _Pens.radius(pens.main, _sy + by) - less;
        _radius[by] = r < 2 ? 0 : r;
        widest = math.max(widest, _radius[by]);
        draw |= r >= _Pens.radius(pens.thinnest, _sy + by) - 1;
      }
      if (widest == 0 || !draw && !_hasKnown) break;
      left = _pass(claimed, lines, draw: draw);
    }
    // 哪支画笔都解释不了的，本来就是细线（或者擦剩的边角），原样留下。
    if (left) {
      for (var n = 0; n < _wordCount; n++) {
        final i = _words[n];
        lines[i] |= _fat[i] & ~claimed[i];
      }
    }
    _copyOut(lines, out);
    _give(claimed);
    _give(lines);
  }

  /// 按当前的 [_radius] 找一遍圆心：走过的线先认领，剩下的画成线并进 [lines]。[claimed] 是
  /// 已经解释掉的部分，返回还有没有没解释掉的。
  bool _pass(Uint32List claimed, Uint32List lines,
      {bool singleLines = false, bool draw = true}) {
    final centers = _take();
    if (_erode(_fat, centers)) {
      if (singleLines) _keepSingleLines(centers);
      if (_hasKnown) _claimKnown(centers, claimed);
      if (draw) {
        final done = _take();
        _erode(claimed, done);
        _draw(centers, done, lines);
        _give(done);
        _cover(centers, claimed, null);
      }
    }
    _give(centers);
    return _settle(claimed);
  }

  /// 更粗的画笔只认单独一条的线：主画笔的几条路糊在一起时也放得下更大的圆盘，那不算。
  void _keepSingleLines(Uint32List centers) {
    final keep = Uint8List.fromList(_radius);
    final solid = _take(), opened = _take();
    _radius.fillRange(0, _side, 2);
    if (_erode(centers, solid)) {
      _cover(solid, opened, 4);
      for (var n = 0; n < _wordCount; n++) {
        centers[_words[n]] &= ~opened[_words[n]];
      }
    }
    _radius.setAll(0, keep);
    _give(solid);
    _give(opened);
  }

  /// 走过的线认领自己那条走廊：线要落在圆心上（容一格），认领的圆盘比画笔宽一格半 ——
  /// 旧版画线的取整与现在的差不到一格半，同一条路要认得出来。
  void _claimKnown(Uint32List centers, Uint32List claimed) {
    final seeds = _take();
    for (var n = 0; n < _wordCount; n++) {
      final i = _words[n];
      if (_known[i] != 0) seeds[i] = _known[i] & _near1(centers, i);
    }
    _cover(seeds, claimed, null, slack: true);
    _give(seeds);
  }

  /// 把圆心画成线，并进 [lines]：外沿一圈，往里每隔三格一圈，再往里改成每三行一条横线
  /// （行号按全球对齐，片与片接得上）。已经解释掉的（[done]）和走过的线当作画过，只用来
  /// 定间距。
  void _draw(Uint32List centers, Uint32List done, Uint32List lines) {
    final left = _take(), rim = _take();
    for (var n = 0; n < _wordCount; n++) {
      left[_words[n]] = centers[_words[n]];
    }
    var any = 1;
    for (var ring = 0; any != 0; ring++) {
      for (var n = 0; n < _wordCount; n++) {
        final i = _words[n], v = left[i];
        if (v == 0) {
          rim[i] = 0;
        } else if (ring == _rings) {
          rim[i] = (_sy * 64 + i ~/ _stride - _pad) % 3 == 0 ? v : 0;
        } else {
          rim[i] = v &
              ~(left[i - _stride] &
                  left[i + _stride] &
                  ((v << 1) | (left[i + 1] >> 31)) &
                  ((v >> 1) | (left[i - 1] << 31)));
        }
        lines[i] |= rim[i] & ~done[i];
      }
      if (ring == _rings) break;
      if (ring == 0 && _hasKnown) {
        for (var n = 0; n < _wordCount; n++) {
          rim[_words[n]] |= _known[_words[n]] & centers[_words[n]];
        }
      }
      any = 0;
      for (var n = 0; n < _wordCount; n++) {
        final i = _words[n];
        if (left[i] != 0) any |= left[i] &= ~_near2(rim, i);
      }
    }
    _give(left);
    _give(rim);
  }

  /// 把没解释掉的部分里的碎屑也算作已解释，返回还有没有剩下的。
  ///
  /// 擦除会在走廊上咬出缺口，缺口两侧剩下放不进整个圆盘的小尖角，它们不是路。认法：挨着
  /// 已解释的走廊，面积不到半径的平方，而且是一小坨（平均每格连同自己有五格相连）；
  /// 细线每格只有三格相连，除非短得还没有走廊半边宽，否则都留着。
  bool _settle(Uint32List claimed) {
    final left = _take();
    var any = 0;
    for (var n = 0; n < _wordCount; n++) {
      final i = _words[n];
      any |= left[i] = _fat[i] & ~claimed[i];
    }
    if (any != 0) {
      final crumbs = _take(), row = _stride * 32, piece = <int>[];
      for (var b = 0; b < _blockCount; b++) {
        final r = _radius[_blocks[b] ~/ _side];
        for (var n = _start[b]; n < _start[b + 1]; n++) {
          final i = _words[n];
          if (left[i] == 0) continue;
          var edge = left[i] & _near1(claimed, i);
          while (edge != 0) {
            final bit = edge.bitLength - 1;
            edge ^= 1 << bit;
            if ((left[i] >> bit) & 1 == 0) continue;
            // 从这一格起把连成一片的摘下来；不是碎屑就原样放回。
            left[i] ^= 1 << bit;
            piece
              ..clear()
              ..add(i * 32 + 31 - bit);
            var links = 0;
            for (var p = 0; p < piece.length && piece.length <= r * r; p++) {
              final at = piece[p];
              for (var dy = -row; dy <= row; dy += row) {
                for (var to = at + dy - 1; to <= at + dy + 1; to++) {
                  final w = to >> 5, mask = 0x80000000 >> (to & 31);
                  if (_fat[w] & ~claimed[w] & mask == 0) continue;
                  links++;
                  if (left[w] & mask == 0) continue;
                  left[w] ^= mask;
                  piece.add(to);
                }
              }
            }
            final crumb = piece.length <= r ||
                piece.length <= r * r && links >= piece.length * 5;
            for (final at in piece) {
              (crumb ? crumbs : left)[at >> 5] |= 0x80000000 >> (at & 31);
            }
          }
        }
      }
      any = 0;
      for (var n = 0; n < _wordCount; n++) {
        claimed[_words[n]] |= crumbs[_words[n]];
        any |= left[_words[n]];
      }
      _give(crumbs);
    }
    _give(left);
    return any != 0;
  }

  // ─── 整字运算 ───

  /// [dst] = 圆心：以它为圆心、半径 [_radius]（按块行取，0 = 这一行没有）的圆盘整个落在
  /// [src] 里的格子。返回有没有。
  bool _erode(Uint32List src, Uint32List dst) {
    var any = 0;
    for (var n = 0; n < _wordCount; n++) {
      any |= src[_words[n]];
    }
    if (any == 0) {
      _wipe(dst);
      return false;
    }
    // 圆盘的每一行就是「左右各 h 格都亮」，先把用得到的几种 h 算好。
    final widths = <int>{
      for (final r in _radius.toSet())
        if (r > 0) ..._halves(r * r)
    }.toList()
      ..sort();
    var prev = src, have = 0;
    for (final w in widths) {
      while (have < w) {
        // 已知「各 a 格都亮」，左右平移 b ≤ 2a+1 再求交就是「各 a+b 格都亮」。
        final b = math.min(w - have, 2 * have + 1), inv = 32 - b;
        have += b;
        final run = _runs[have] ??= _plane();
        for (var n = 0; n < _wordCount; n++) {
          final i = _words[n], v = prev[i];
          run[i] = v == 0
              ? 0
              : v &
                  ((v << b) | (prev[i + 1] >> inv)) &
                  ((v >> b) | (prev[i - 1] << inv));
        }
        prev = run;
      }
    }
    any = 0;
    for (var b = 0; b < _blockCount; b++) {
      final r = _radius[_blocks[b] ~/ _side];
      final half = _halves(r * r);
      for (var n = _start[b]; n < _start[b + 1]; n++) {
        final i = _words[n];
        var v = r == 0 ? 0 : src[i] & _runs[r]![i];
        for (var dy = r, o = r * _stride; dy > 0 && v != 0; dy--, o -= _stride) {
          final run = half[dy] == 0 ? src : _runs[half[dy]]!;
          v &= run[i - o] & run[i + o];
        }
        dst[i] = v;
        any |= v;
      }
    }
    return any != 0;
  }

  /// [dst] |= [seeds] 的每一格撑成圆盘，只留落在粗迷雾里的部分。圆盘大小是 [r2]（半径的
  /// 平方），不给就按 [_radius]，[slack] 再放宽一格半。
  void _cover(Uint32List seeds, Uint32List dst, int? r2, {bool slack = false}) {
    for (var b = 0; b < _blockCount; b++) {
      final r = _radius[_blocks[b] ~/ _side];
      if (r == 0) continue;
      final half = _halves(r2 ?? (slack ? r * r + 3 * r + 2 : r * r));
      final widest = half[0], tall = half.length - 1;
      for (var n = _start[b]; n < _start[b + 1]; n++) {
        final i = _words[n], v = seeds[i];
        if (v == 0) continue;
        // 左右各伸 w 格：最多溢到相邻两个字，三个字一起逐格递推。
        var l = 0, m = v, r = 0;
        _l[0] = _r[0] = 0;
        _m[0] = v;
        for (var w = 1; w <= widest; w++) {
          _l[w] = l = (l | (l << 1) | (m >> 31)) & 0xFFFFFFFF;
          _r[w] = r = (r | (r >> 1) | (m << 31)) & 0xFFFFFFFF;
          _m[w] = m = (m | (m << 1) | (m >> 1)) & 0xFFFFFFFF;
        }
        for (var dy = 0, o = 0; dy <= tall; dy++, o += _stride) {
          final h = half[dy], up = i - o, down = i + o;
          if (_l[h] != 0) {
            dst[up - 1] |= _l[h] & _fat[up - 1];
            dst[down - 1] |= _l[h] & _fat[down - 1];
          }
          dst[up] |= _m[h] & _fat[up];
          dst[down] |= _m[h] & _fat[down];
          if (_r[h] != 0) {
            dst[up + 1] |= _r[h] & _fat[up + 1];
            dst[down + 1] |= _r[h] & _fat[down + 1];
          }
        }
      }
    }
  }

  /// 字 [i] 里八邻（不含自己）有亮格的位置。
  int _beside(Uint32List p, int i) {
    final s = _stride, v = p[i];
    final m = p[i - s] | p[i + s];
    return m |
        ((m | v) << 1) |
        ((m | v) >> 1) |
        ((p[i - s - 1] | p[i - 1] | p[i + s - 1]) << 31) |
        ((p[i - s + 1] | p[i + 1] | p[i + s + 1]) >> 31);
  }

  /// 字 [i] 里八邻（含自己）有亮格的位置。
  int _near1(Uint32List p, int i) {
    final s = _stride;
    final m = p[i - s] | p[i] | p[i + s];
    final l = p[i - s - 1] | p[i - 1] | p[i + s - 1];
    final r = p[i - s + 1] | p[i + 1] | p[i + s + 1];
    return (m | (m << 1) | (m >> 1) | (l << 31) | (r >> 31)) & 0xFFFFFFFF;
  }

  /// 同上，范围放大到两格（去掉四个角）。
  int _near2(Uint32List p, int i) {
    final s = _stride, t = 2 * _stride;
    final m = p[i - s] | p[i] | p[i + s];
    final l = p[i - s - 1] | p[i - 1] | p[i + s - 1];
    final r = p[i - s + 1] | p[i + 1] | p[i + s + 1];
    final tall = m | p[i - t] | p[i + t];
    return tall |
        (tall << 1) |
        (tall >> 1) |
        ((l | p[i - t - 1] | p[i + t - 1]) << 31) |
        ((r | p[i - t + 1] | p[i + t + 1]) >> 31) |
        (m << 2) |
        (m >> 2) |
        (l << 30) |
        (r >> 30);
  }
}

int _popcount(int x) {
  var v = x - ((x >> 1) & 0x55555555);
  v = (v & 0x33333333) + ((v >> 2) & 0x33333333);
  v = (v + (v >> 4)) & 0x0F0F0F0F;
  v += v >> 8;
  return (v + (v >> 16)) & 0x3F;
}
