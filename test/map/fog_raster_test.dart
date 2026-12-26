import 'dart:math' as math;
import 'dart:typed_data';

import 'package:explore_journal/core/geo_math.dart' as geo;
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/geo/coord_converter.dart';
import 'package:explore_journal/services/map/fog_raster.dart';
import 'package:explore_journal/services/map/fog_tile_baker.dart';
import 'package:flutter_test/flutter_test.dart';

/// 走廊的几何：宽度、羽化、转角、接缝。数值依据是世界迷雾 3.8 的官方截图。
void main() {
  // 成都附近的一格；火星坐标偏移在这里不为零。
  final ox = (geo.lngToWorldX(104.0648) * FogCells.perAxis).floor();
  final oy = (geo.latToWorldY(30.6586) * FogCells.perAxis).floor();

  /// 一张大图里每个像素被走廊盖住多少。用不透明的雾画，剩下的雾就是没盖住的部分。
  Uint8List coverage(FogCells cells, FogWindow w) {
    final baker = FogTileBaker()
      ..style = const FogTileStyle(veil: 0xFF000000)
      ..putCells(cells);
    final p = baker.paint(w);
    final n = w.width * w.height;
    final pixels = p.pixels;
    if (pixels == null) {
      return Uint8List(n)..fillRange(0, n, 255 - (p.flat >>> 24));
    }
    return Uint8List.fromList([for (var i = 0; i < n; i++) 255 - pixels[i * 4 + 3]]);
  }

  /// 以格坐标 ([cx], [cy]) 为中心的窗口。
  FogWindow around(num cx, num cy, int zoom, int tilePx, int size,
      {int level = 2, bool gcj02 = false}) {
    final perCell = tilePx * math.pow(2.0, zoom - 22);
    return FogWindow(
        zoom: zoom,
        tilePx: tilePx,
        x: (cx * perCell).floor() - size ~/ 2,
        y: (cy * perCell).floor() - size ~/ 2,
        width: size,
        height: size,
        level: level,
        gcj02: gcj02);
  }

  /// 一团乱走的路：横竖斜都有，还有孤立点和一片实心。
  FogCells tangle(int spread) {
    final rnd = math.Random(7), c = FogCells();
    var x = ox, y = oy;
    for (var i = 0; i < 60; i++) {
      final nx = ox + rnd.nextInt(spread * 2) - spread;
      final ny = oy + rnd.nextInt(spread * 2) - spread;
      if (i % 9 == 0) {
        c.add(nx, ny);
      } else {
        c.addLine(x, y, nx, ny);
      }
      x = nx;
      y = ny;
    }
    return c..addDisc(ox + spread ~/ 3, oy, math.max(2, spread ~/ 12));
  }

  group('接缝：各画各的瓦片，拼起来与一次画完逐像素相同', () {
    for (final (zoom, px) in [
      (6, 512), (9, 512), (10, 256), (11, 512), (12, 384), (13, 512), //
      (14, 512), (14, 384), (16, 256), (17, 128), (19, 32),
    ]) {
      for (final gcj in [false, true]) {
        test('z$zoom ${px}px${gcj ? ' 火星坐标' : ''}', () {
          final tileCells = 1 << (22 - zoom);
          final cells = tangle(math.min(math.max(tileCells, 60), 6000));
          // 中心附近的 2×2 张瓦片，连同它们四周多画的一圈。成都的火星坐标偏移约
          // (+39, +32) 格，级别高时比一张瓦片还大，得跟着挪过去。
          final tx = ((ox + (gcj ? 39 : 0) - tileCells / 2) / tileCells).floor();
          final ty = ((oy + (gcj ? 32 : 0) - tileCells / 2) / tileCells).floor();
          final whole = FogWindow(
              zoom: zoom,
              tilePx: px,
              x: tx * px - 1,
              y: ty * px - 1,
              width: 2 * px + 2,
              height: 2 * px + 2,
              gcj02: gcj);
          final big = coverage(cells, whole);
          expect(big.any((v) => v > 0), isTrue);
          for (var j = 0; j < 2; j++) {
            for (var i = 0; i < 2; i++) {
              final w = FogWindow.tile(zoom, tx + i, ty + j,
                  tilePx: px, gcj02: gcj);
              final tile = coverage(cells, w);
              for (var y = 0; y < w.height; y++) {
                final at = (y + j * px) * whole.width + i * px;
                expect(tile.sublist(y * w.width, (y + 1) * w.width),
                    big.sublist(at, at + w.width),
                    reason: '瓦片 ($i,$j) 第 $y 行');
              }
            }
          }
        });
      }
    }
  });

  /// 竖直单线横着量一刀：半高宽（盖住一半的地方算边），单位逻辑像素。
  double widthOf(int zoom, int level) {
    final cells = FogCells()..addLine(ox, oy - 3000, ox, oy + 3000);
    final px = math.min(512, 4 << (22 - zoom)), size = 200;
    final c = coverage(cells, around(ox + .5, oy, zoom, px, size, level: level));
    var sum = 0.0;
    for (var x = 0; x < size; x++) {
      sum += c[size ~/ 2 * size + x] / 255;
    }
    return sum * 256 / px;
  }

  test('线宽随缩放连续变化，与 TrailWidth 一致，五档按比例', () {
    for (var z = 13; z <= 19; z++) {
      for (var level = 0; level < 5; level++) {
        final want = 2 * TrailWidth.radiusAt(z.toDouble(), level: level);
        expect(widthOf(z, level), closeTo(want, math.max(0.25, want * 0.03)),
            reason: 'z$z 第 $level 档');
      }
    }
    // 官方截图：17 级走廊总宽 44 个逻辑像素。
    expect(widthOf(17, 2), closeTo(44, 1));
  });

  test('缩小到底，细路仍有约 1.8 个逻辑像素宽，也不会更粗', () {
    for (final z in [5, 7, 9, 10, 11, 12]) {
      expect(widthOf(z, 2), closeTo(2 * TrailWidth.minRadius, 0.35),
          reason: 'z$z');
    }
  });

  test('一大片走过的地方随地图按比例缩小', () {
    // 1024 格见方的实心一片：缩小一级，屏幕上正好窄一半，只在四边各多半条路宽。
    final cells = FogCells();
    for (var y = 0; y < 1024; y++) {
      cells.addLine(ox, oy + y, ox + 1023, oy + y);
    }
    for (var z = 9; z <= 14; z++) {
      final w = around(ox + 512, oy + 512, z, 512, 3000);
      final c = coverage(cells, w), row = 1500 * 3000;
      var sum = 0.0;
      for (var x = 0; x < 3000; x++) {
        sum += c[row + x] / 255;
      }
      expect(sum, closeTo(1024 / w.cellsPerPx + 2 * w.radius, 6), reason: 'z$z');
    }
  });

  test('magnify：瓦片被放大上屏时，细路在屏幕上仍是同样粗', () {
    final cells = FogCells()..addLine(ox, oy - 60000, ox, oy + 60000);
    double onScreen(double magnify) {
      final tile = 1 << 12;
      final w = FogWindow.tile(10, ox ~/ tile, oy ~/ tile,
          tilePx: 512, magnify: magnify);
      final c = coverage(cells, w), row = w.width * 256;
      var sum = 0.0;
      for (var x = 0; x < w.width; x++) {
        sum += c[row + x] / 255;
      }
      return sum / 2 * magnify;
    }

    expect(onScreen(1.41), closeTo(onScreen(1), 0.3));
    expect(onScreen(0.71), closeTo(onScreen(1), 0.3));
  });

  test('孤立的一格是个小圆点', () {
    const size = 120;
    final cells = FogCells()..add(ox, oy);
    final w = around(ox + .5, oy + .5, 16, 256, size);
    final c = coverage(cells, w);
    final perCell = 1 / w.cellsPerPx;
    final cx = (ox + .5) * perCell - w.x, cy = (oy + .5) * perCell - w.y;
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        final d = math.sqrt(
            math.pow(x + .5 - cx, 2) + math.pow(y + .5 - cy, 2));
        final v = c[y * size + x];
        if (d < w.radius - w.feather / 2 - 0.1) expect(v, 255);
        if (d > w.radius + w.feather / 2 + 0.1) expect(v, 0);
        if ((d - w.radius).abs() < 0.05) expect(v, closeTo(128, 12));
      }
    }
  });

  test('斜线不断、边缘平直，没有一格一格的锯齿', () {
    // 官方截图里斜率 0.38 的那条路，边缘起伏是 0.095 格；直接画圆盘会有 0.17。很缓的
    // 斜线一个台阶跨七八格，起伏略大一点。
    for (final (dx, dy, wobble) in [
      (300, 111, 0.11), (300, 300, 0.03), (300, 40, 0.15), (90, 300, 0.11), //
    ]) {
      final cells = FogCells()..addLine(ox, oy, ox + dx, oy + dy);
      const px = 128, size = 700; // 17 级，一格 4 像素
      final w = around(ox + dx / 2, oy + dy / 2, 17, px, size);
      final c = coverage(cells, w);
      final perCell = 1 / w.cellsPerPx, len = math.sqrt(dx * dx + dy * dy);
      final nx = -dy / len, ny = dx / len; // 法线
      double at(double x, double y) {
        final fx = x - .5, fy = y - .5, i = fx.floor(), j = fy.floor();
        double v(int a, int b) => c[b * size + a].toDouble();
        return (v(i, j) * (i + 1 - fx) + v(i + 1, j) * (fx - i)) * (j + 1 - fy) +
            (v(i, j + 1) * (i + 1 - fx) + v(i + 1, j + 1) * (fx - i)) * (fy - j);
      }

      final edge = <double>[];
      for (var s = 40.0; s < len - 40; s += 0.25) {
        final mx = (ox + .5 + dx * s / len) * perCell - w.x;
        final my = (oy + .5 + dy * s / len) * perCell - w.y;
        if (mx < 60 || my < 60 || mx > size - 60 || my > size - 60) continue;
        expect(at(mx, my), 255, reason: '($dx,$dy) 中线处断了');
        // 沿法线往外找盖住一半的位置。
        var d = 0.0;
        while (at(mx + nx * d, my + ny * d) > 127.5) {
          d += 0.05;
        }
        edge.add(d / 4); // 单位：格
      }
      expect(edge.length, greaterThan(200));
      final mean = edge.reduce((a, b) => a + b) / edge.length;
      final rms = math.sqrt(
          edge.map((e) => math.pow(e - mean, 2)).reduce((a, b) => a + b) /
              edge.length);
      expect(rms, lessThan(wobble), reason: '($dx,$dy)');
      expect(mean, closeTo(TrailWidth.radiusAt(17) / 8, 0.15),
          reason: '($dx,$dy) 斜线与横竖线一样粗');
    }
  });

  test('交叉口的内角是尖的，不被抹圆', () {
    final cells = FogCells()
      ..addLine(ox - 60, oy, ox + 60, oy)
      ..addLine(ox, oy - 60, ox, oy + 60);
    const size = 200;
    final w = around(ox + .5, oy + .5, 17, 128, size);
    final c = coverage(cells, w), r = w.radius;
    final cx = (ox + .5) / w.cellsPerPx - w.x, cy = (oy + .5) / w.cellsPerPx - w.y;
    int v(double x, double y) => c[(cy + y).floor() * size + (cx + x).floor()];
    // 两条路的边线交点往外一格还是雾：抹圆的话这里会先清掉。
    expect(v(r + 5, r + 5), lessThan(20));
    expect(v(r - 4, r - 4), greaterThan(200));
  });

  test('火星坐标：走廊画在底图上那条路的位置', () {
    for (final (lat, lng) in [
      (30.6586, 104.0648), (39.9087, 116.3975), (22.5431, 114.0579),
    ]) {
      final gx = (geo.lngToWorldX(lng) * FogCells.perAxis).floor();
      final gy = (geo.latToWorldY(lat) * FogCells.perAxis).floor();
      final cells = FogCells()..add(gx, gy);
      final p = CoordConverter.wgs84ToGcj02(
          geo.worldYToLat((gy + .5) / FogCells.perAxis),
          geo.worldXToLng((gx + .5) / FogCells.perAxis));
      final wx = geo.lngToWorldX(p.lng) * FogCells.perAxis;
      final wy = geo.latToWorldY(p.lat) * FogCells.perAxis;
      expect((wx - gx).abs() + (wy - gy).abs(), greaterThan(20));
      const size = 160;
      final w = around(wx, wy, 17, 128, size, gcj02: true);
      final c = coverage(cells, w);
      var sx = 0.0, sy = 0.0, s = 0.0;
      for (var y = 0; y < size; y++) {
        for (var x = 0; x < size; x++) {
          final v = c[y * size + x];
          s += v;
          sx += v * (x + .5);
          sy += v * (y + .5);
        }
      }
      expect(s, greaterThan(0));
      // 误差不到 0.1 格（一米以内）。
      expect(sx / s + w.x, closeTo(wx / w.cellsPerPx, 0.4));
      expect(sy / s + w.y, closeTo(wy / w.cellsPerPx, 0.4));
    }
  });

  test('世界边缘与空窗口不出错', () {
    final cells = FogCells()
      ..addLine(-3, 5, 40, 90) // 跨 180° 经线，绕到另一侧
      ..add(FogCells.perAxis - 1, FogCells.perAxis - 1);
    for (final z in [0, 3, 14, 19, 22]) {
      final last = (1 << z) - 1, px = math.min(512, 4 << (22 - z));
      for (final t in {0, last}) {
        final c = coverage(cells, FogWindow.tile(z, t, t, tilePx: px));
        // 22 级一张瓦片才一格，左上角那张附近没有路。
        expect(c.any((v) => v > 0), z < 22 || t == last, reason: 'z$z 瓦片 $t');
      }
    }
    final empty = coverage(cells, FogWindow.tile(14, 8000, 8000, tilePx: 512));
    expect(empty.every((v) => v == 0), isTrue);
  });
}
