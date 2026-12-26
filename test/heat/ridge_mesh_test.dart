import 'dart:math' as math;
import 'dart:typed_data';

import 'package:explore_journal/services/heat/heat_field.dart';
import 'package:explore_journal/services/heat/heat_palette.dart';
import 'package:explore_journal/services/heat/ridge_mesh.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一条斜着穿过的路，外加右下角一处走了很多趟的地方。
RidgeMesh mesh({double width = 600, double height = 900}) =>
    RidgeMesh(buildHeatField(
      width: width,
      height: height,
      strokePx: 4,
      input: HeatFieldInput(
        lines: Float32List.fromList([
          30, 60, width - 40, height - 90, //
          for (var i = 0; i < 30; i++) ...[
            width - 120, height - 150, width - 60, height - 150 //
          ],
        ]),
        dots: Float32List(0),
        fogPts: Float32List(0),
        fogW: Float32List(0),
        fogBlockPx: 1,
      ),
    ));

void main() {
  /// 每个三角形对里第一个顶点就是格子的左上角。
  Iterable<(int x, int y)> cells(RidgeMesh m, RidgeBand b) sync* {
    for (var i = 0; i < b.indices.length; i += 6) {
      final v = b.indices[i];
      yield (v % m.w, b.row0 + v ~/ m.w);
    }
  }

  test('有高度的格子一个不漏、一个不重', () {
    final m = mesh();
    final gw = m.field.gw;
    final lit = {
      for (var y = 0; y < m.field.gh; y++)
        for (var x = 0; x < gw; x++)
          if ([0, 1, m.w, m.w + 1]
              .any((d) => m.heights[y * m.w + x + d] > 0.005))
            (x, y)
    };
    expect(lit, isNotEmpty);
    for (final yaw in [0.0, 37.0, 90.0, 200.0, -45.0]) {
      final drawn = [for (final b in m.bands(yaw)) ...cells(m, b)];
      expect(drawn.length, lit.length);
      expect(drawn.toSet(), lit);
    }
  });

  test('由远到近画，近的才盖得住远的', () {
    // 又高又宽：顶点多到一批装不下。
    final m = mesh(width: 1260, height: 1500);
    for (final yaw in [0.0, 30.0, 135.0, 270.0]) {
      final r = yaw * math.pi / 180;
      final bands = m.bands(yaw);
      expect(bands.length, greaterThan(1));
      for (final b in bands) {
        expect((b.rows * m.w), lessThan(65536), reason: '顶点编号只有 16 位');
        var last = double.negativeInfinity;
        for (final (x, y) in cells(m, b)) {
          final depth = x * math.sin(r) + y * math.cos(r);
          expect(depth, greaterThan(last - 0.3), reason: '$yaw°');
          last = math.max(last, depth);
        }
      }
      final first = bands.first.row0 < bands.last.row0;
      if (math.cos(r).abs() > 0.1) expect(first, math.cos(r) > 0);
    }
  });

  test('越高越亮，平地透明', () {
    final m = mesh();
    final colors = m.colors(HeatPalette.byIndex(0), 10);
    var top = 0;
    for (var k = 0; k < colors.length; k++) {
      if (m.heights[k] > m.heights[top]) top = k;
      if (m.heights[k] <= 0.005) expect(colors[k], 0);
    }
    expect(colors[top] >> 24 & 0xFF, 255);
  });
}
