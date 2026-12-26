import 'dart:math' as math;

import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/stats/explore_level.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/legacy_fog.dart';

void main() {
  test('没走过是 1 级，走几公里就升一级，往后一级比一级难', () {
    final start = ExploreLevel.forArea(0);
    expect((start.level, start.progress), (1, 0));
    expect(ExploreLevel.forArea(-1).level, 1);

    // 上海一带三公里新路，一格宽约 8.2 米。
    expect(ExploreLevel.forArea(3 * .0082).level, 2);

    var area = 1e-9, step = 0.0;
    for (var level = 1; level < 200; level++) {
      final now = ExploreLevel.forArea(area);
      expect(now.level, level);
      expect(now.progress, closeTo(0, 1e-6));
      expect(now.remaining, greaterThan(step));
      step = now.remaining;
      expect(ExploreLevel.forArea(area + step / 2).progress, closeTo(.5, 1e-6));
      area += step + 1e-9;
    }
  });

  test('迷雾改细以后谁都不掉级', () {
    // 改细之前同样的公式，基数是 0.5 km²。
    int before(double km2) => ((1 + math.sqrt(1 + 16 * km2)) / 2).floor();

    for (final lat in [0.0, 22.5, 31.2, 39.9, 45.8, 53.0]) {
      final mpp = FogEngine.metersPerPixelAt(lat);
      double km2(FogCells cells) => cells.count * mpp * mpp / 1e6;
      final x = FogEngine.lngToGlobalX(110), y = FogEngine.latToGlobalY(lat);

      void check(String what, FogCells thin) {
        final old = before(km2(LegacyFog.expand(thin)));
        expect(ExploreLevel.forArea(km2(thin)).level, greaterThanOrEqualTo(old),
            reason: '$what，北纬 $lat 度');
      }

      // 孤零零一条路最吃亏，斜着走尤其；街区密了，粗线之间互相重叠，反而占便宜。
      for (final km in [1, 5, 20, 80]) {
        for (var deg = 0; deg <= 90; deg += 15) {
          final cells = km * 1000 / mpp, a = deg * math.pi / 180;
          check(
              '$deg 度方向 $km 公里',
              FogCells()
                ..addLine(x, y, x + (cells * math.cos(a)).round(),
                    y + (cells * math.sin(a)).round()));
        }
      }
      final blocks = FogCells();
      for (var i = 0; i <= 30; i++) {
        blocks
          ..addLine(x, y + i * 20, x + 600, y + i * 20)
          ..addLine(x + i * 20, y, x + i * 20, y + 600);
      }
      check('一片街区', blocks);
    }
  });
}
