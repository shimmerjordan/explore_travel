import 'dart:typed_data';

import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/map/fog_raster.dart';
import 'package:explore_journal/services/map/fog_tile_baker.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一张瓦片的颜色怎么来：雾、着色图层、几个图层叠在一起、数据变了之后。
void main() {
  // 世界中部某个区域的左上角。
  const ox = 200 * 8192, oy = 100 * 8192;
  const veil = 0x8C0B0B0B, orange = 0xB3FF7043;

  FogCells line(int x0, int y0, int x1, int y1) =>
      FogCells()..addLine(ox + x0, oy + y0, ox + x1, oy + y1);

  /// 16 级、左上角对着 (ox, oy) 的那张瓦片，一格 4 像素。
  const job = (z: 16, x: ox ~/ 64, y: oy ~/ 64, tilePx: 256, magnify: 1.0);
  const w = 258;
  int at(double cx, double cy) =>
      ((cy * 4).floor() + 1) * w + (cx * 4).floor() + 1;

  List<int> px(FogPicture p, int i) => p.pixels!.sublist(i * 4, i * 4 + 4);

  FogRows rowsOf(FogCells c, int layer) {
    final keys = c.blocks.keys.toList();
    return FogRows(
        Uint32List.fromList(keys),
        Int32List(keys.length)..fillRange(0, keys.length, layer),
        Uint8List.fromList([for (final k in keys) ...c.blocks[k]!]));
  }

  test('走过的地方全透明，没走过的是整片的雾，之间按盖住多少过渡', () {
    final b = FogTileBaker()
      ..style = const FogTileStyle(veil: veil)
      ..putCells(line(32, -50, 32, 120));
    final p = b.bake(job);
    expect((p.width, p.height), (w, w));
    expect(px(p, at(32.5, 30)), [0, 0, 0, 0]);
    expect(px(p, at(60, 30)), [6, 6, 6, 0x8C]); // 11 × 0.55，预乘
    final alphas = {for (var x = 0; x < w; x++) px(p, 100 * w + x)[3]};
    expect(alphas.length, greaterThan(4), reason: '边缘有过渡，不是硬切');
    for (var i = 0; i < w * w; i++) {
      final [r, g, b2, a] = px(p, i);
      expect(r <= a && g <= a && b2 <= a, isTrue, reason: '预乘颜色不能超过透明度');
    }
  });

  test('着色图层与露底图层形状逐像素相同，只是多一层颜色', () {
    final cells = line(5, 5, 60, 40);
    final plain = (FogTileBaker()
          ..style = const FogTileStyle(veil: 0xFF000000)
          ..putCells(cells, layer: 3))
        .bake(job);
    final tinted = (FogTileBaker()
          ..style = const FogTileStyle(veil: 0xFF000000, tints: {3: orange})
          ..putCells(cells, layer: 3))
        .bake(job);
    for (var i = 0; i < w * w; i++) {
      final c = 255 - px(plain, i)[3]; // 盖住多少
      final a = 0xB3 * c / 255; // 颜色层在这里的透明度
      final got = px(tinted, i);
      expect(got[3], closeTo(a + (255 - c) * (1 - a / 255), 1.6), reason: '$i');
      expect(got[0], closeTo(0xFF * a / 255, 1.6), reason: '$i');
      expect(got[1], closeTo(0x70 * a / 255, 1.6), reason: '$i');
      expect(got[2], closeTo(0x43 * a / 255, 1.6), reason: '$i');
    }
  });

  test('两个图层：雾只擦一次，颜色只染自己走过的', () {
    final b = FogTileBaker()
      ..style = const FogTileStyle(veil: veil, tints: {2: orange})
      ..putRegion(
          FogRows.regionOf(FogCells.keyOf(ox >> 6, oy >> 6)),
          () {
            final one = rowsOf(line(10, 0, 10, 63), 1);
            final two = rowsOf(line(0, 40, 63, 40), 2);
            return FogRows(
                Uint32List.fromList([...one.keys, ...two.keys]),
                Int32List.fromList([...one.layers, ...two.layers]),
                Uint8List.fromList([...one.bits, ...two.bits]));
          }());
    final p = b.bake(job);
    expect(px(p, at(10.5, 10)), [0, 0, 0, 0]);
    final own = px(p, at(40, 40.5)), cross = px(p, at(10.5, 40.5));
    expect(own[3], 0xB3);
    expect(cross, own, reason: '交叉处颜色不加深');
  });

  test('整张一个颜色时不给图，只给颜色', () {
    final b = FogTileBaker()..style = const FogTileStyle(veil: veil);
    final fog = b.bake(job);
    expect(fog.pixels, isNull);
    expect(fog.flat, 0x8C060606);
    expect(FogTileBaker.flatOf(veil), fog.flat);
    b.putCells(FogCells()..addDisc(ox + 32, oy + 32, 60));
    final clear = b.bake(job);
    expect((clear.pixels, clear.flat), (null, 0));
  });

  test('画面只取决于格子：图层编号、行的先后、分几批装都不影响', () {
    final cells = line(5, 5, 60, 40)..addLine(ox, oy + 63, ox + 90, oy);
    Uint8List draw(int layer, bool reversed, int z) {
      final rows = rowsOf(cells, layer), n = rows.length;
      final order = [for (var i = 0; i < n; i++) reversed ? n - 1 - i : i];
      final b = FogTileBaker()
        ..style = const FogTileStyle(veil: veil)
        ..putRegion(
            FogRows.regionOf(rows.keys[0]),
            FogRows(
                Uint32List.fromList([for (final i in order) rows.keys[i]]),
                rows.layers,
                Uint8List.fromList([
                  for (final i in order)
                    ...rows.bits.sublist(i * 512, i * 512 + 512)
                ])));
      final s = 22 - z;
      return b
          .bake((z: z, x: ox >> s, y: oy >> s, tilePx: 256, magnify: 1.0))
          .pixels!;
    }

    for (final z in [9, 11, 13, 14, 16]) {
      expect(draw(7, true, z), draw(1, false, z), reason: 'z$z');
    }
  });

  group('数据变了', () {
    FogPicture baked(FogTileBaker b, [FogTileJob j = job]) => b.bake(j);
    const far = (z: 9, x: ox >> 13, y: oy >> 13, tilePx: 512, magnify: 1.0);

    test('改几块 = 整个重装，多出来的新块、擦空的块也算', () {
      final before = line(5, 5, 60, 5);
      final after = line(5, 40, 1300, 90); // 比原来多出二十来块
      after.blocks.putIfAbsent(
          before.blocks.keys.first, () => Uint8List(512)); // 原来那块擦空
      final patched = FogTileBaker()
        ..style = const FogTileStyle(veil: veil)
        ..putCells(before, layer: 1)
        ..patch(rowsOf(after, 1));
      final fresh = FogTileBaker()
        ..style = const FogTileStyle(veil: veil)
        ..putCells(after, layer: 1);
      expect(baked(patched).pixels, baked(fresh).pixels);
      expect(baked(patched, far).pixels, baked(fresh, far).pixels);
    });

    test('没装载的区域收到改动不留半份数据', () {
      final b = FogTileBaker()
        ..style = const FogTileStyle(veil: veil)
        ..patch(rowsOf(line(5, 5, 60, 5), 1));
      expect(baked(b).pixels, isNull);
    });

    test('只留缩略图：缩小时的画面不变，之后的改动照样反映', () {
      final cells = line(5, 5, 4000, 2500), more = line(100, 4000, 5000, 4000);
      final full = FogTileBaker()
        ..style = const FogTileStyle(veil: veil)
        ..putCells(cells);
      final region = FogRows.regionOf(cells.blocks.keys.first);
      final light = FogTileBaker()
        ..style = const FogTileStyle(veil: veil)
        ..putCells(cells)
        ..dropBitmaps(region);
      expect(baked(light, far).pixels, baked(full, far).pixels);
      full.patch(rowsOf(more, 0));
      light.patch(rowsOf(more, 0));
      expect(baked(light, far).pixels, baked(full, far).pixels);
    });
  });

  test('一条路跨过两个区域，中间不断', () {
    final b = FogTileBaker()
      ..style = const FogTileStyle(veil: 0xFF000000)
      ..putCells(line(-40, 30, 40, 34));
    final w = FogWindow(
        zoom: 16,
        tilePx: 256,
        x: (ox - 32) * 4,
        y: oy * 4,
        width: 256,
        height: 256);
    final p = b.paint(w);
    for (var x = 0; x < 256; x++) {
      final cy = 32.5 + (x / 4 - 32) * 4 / 80;
      expect(p.pixels![((cy * 4).floor() * 256 + x) * 4 + 3], 0, reason: '$x');
    }
  });
}
