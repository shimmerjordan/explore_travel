import 'dart:io';
import 'dart:math' as math;

import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_thinner.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fog_compare.dart';
import '../support/legacy_fog.dart';

final int _x0 = FogEngine.lngToGlobalX(123.4);
int _y(double lat) => FogEngine.latToGlobalY(lat);

FogCells _path(List<(int, int)> points, {double lat = 41.8, FogCells? into}) {
  final out = into ?? FogCells(), y0 = _y(lat);
  for (var i = 1; i < points.length; i++) {
    out.addLine(_x0 + points[i - 1].$1, y0 + points[i - 1].$2,
        _x0 + points[i].$1, y0 + points[i].$2);
  }
  return out;
}

/// 一片路网：疏密不均的干道加短支路。
FogCells _roads({int seed = 5, double lat = 41.8, int span = 2400}) {
  final rnd = math.Random(seed), out = FogCells();
  for (var i = 0; i < 14; i++) {
    final points = [(rnd.nextInt(span), rnd.nextInt(span))];
    var dir = rnd.nextDouble() * 6.28;
    for (var k = 0; k < 12; k++) {
      dir += (rnd.nextDouble() - .5) * .9;
      final len = 60 + rnd.nextInt(180);
      points.add((
        points.last.$1 + (len * math.cos(dir)).round(),
        points.last.$2 + (len * math.sin(dir)).round(),
      ));
    }
    _path(points, lat: lat, into: out);
  }
  return out;
}

FogCells _shifted(FogCells cells, int blocks) {
  final out = FogCells();
  for (final MapEntry(:key, value: bits) in cells.blocks.entries) {
    out.addBlock((FogCells.blockXOf(key) + blocks) & 0xFFFF,
        FogCells.blockYOf(key), bits);
  }
  return out;
}

void _erase(FogCells cells, int dx, int dy, int radius) {
  final hole = FogCells()..addDisc(_x0 + dx, _y(41.8) + dy, radius);
  for (final MapEntry(:key, value: bits) in hole.blocks.entries) {
    final own = cells.blocks[key];
    for (var i = 0; own != null && i < own.length; i++) {
      own[i] &= ~bits[i];
    }
  }
}

/// 一趟带抖动、转弯、停留、中途断过一次的录制。
List<({double lat, double lng, int tMs})> _ride(double lat0) {
  final rnd = math.Random(7), out = <({double lat, double lng, int tMs})>[];
  var lat = lat0, lng = 123.4, dir = .3, t = 0;
  for (var i = 0; i < 600; i++) {
    dir += (rnd.nextDouble() - .5) * .5 + (i % 97 == 0 ? 1.6 : 0);
    final step = i % 100 > 88 ? 3.0 : 12.0;
    lat += step * math.sin(dir) / 111320;
    lng += step * math.cos(dir) / (111320 * math.cos(lat * math.pi / 180));
    if (i == 300) (lat, lng) = (lat0 + .001, 123.401);
    t += i == 300 ? 3000000 : 1000;
    out.add((
      lat: lat + (rnd.nextDouble() - .5) * 6 / 111320,
      lng: lng + (rnd.nextDouble() - .5) * 6 / 83000,
      tMs: t,
    ));
  }
  return out;
}

/// 新规则重画：只在中途断过的地方断开。
FogCells _redrawn(List<({double lat, double lng, int tMs})> fixes) {
  final out = FogCells();
  for (final part in [fixes.take(300), fixes.skip(300)]) {
    FogEngine.tracePath(out, part.map((p) => (p.lat, p.lng)));
  }
  return out;
}

void main() {
  group('本来就细的不动', () {
    test('一格宽的路网、新版录制的抖动小团，原样返回同一个对象', () {
      for (final thin in [_roads(), _redrawn(_ride(41.8)), FogCells()]) {
        expect(FogThinner.thin(thin), same(thin));
        expect(FogThinner.widestPen(thin), isNull);
      }
    });

    test('手动补的实心圆孤零零一个，不是画笔扫出来的路', () {
      final disc = FogCells()..addDisc(_x0 + 300, _y(41.8), 7);
      final both = unionOf([_roads(), disc]);
      expect(FogThinner.thin(both), same(both));
    });

    test('细线与粗走廊混在一层：细的那片逐格不变', () {
      final thin = _shifted(_roads(seed: 9), 200), fat = LegacyFog.expand(_roads());
      final got = FogThinner.thin(unionOf([thin, fat]));
      final kept = FogCells()
        ..blocks.addAll({
          for (final key in thin.blocks.keys)
            if (got.blocks[key] case final bits?) key: bits,
        });
      expect(sameCells(kept, thin), isTrue);
      expect(got.count, lessThan(fat.count ~/ 5));
    });
  });

  group('粗走廊还原成线', () {
    for (final (lat, pen) in [
      (41.8, 50.0),
      (22.3, 50.0),
      (60.2, 50.0),
      (41.8, 20.0),
      (41.8, 100.0),
    ]) {
      test('单独一条路逐格还原（北纬 $lat°，画笔 $pen 米）', () {
        final road = _path([(20, 40), (260, 40), (520, 120), (760, 300)], lat: lat);
        final fat = LegacyFog.expand(road, pen: pen);
        expect(FogThinner.widestPen(fat), isNotNull);
        final got = FogThinner.thin(fat);
        final match = matchWithinOne(road, got);
        expect(match.recall, 1);
        expect(match.precision, greaterThan(.98));
        expect(got.count / road.count, closeTo(1, .03));
      });
    }

    test('整片路网：查全查准都在 97% 以上，再细化一次不变', () {
      final roads = _roads();
      final got = FogThinner.thin(LegacyFog.expand(roads));
      final match = matchWithinOne(roads, got);
      expect(match.recall, greaterThan(.97));
      expect(match.precision, greaterThan(.97));
      expect(FogThinner.thin(got), same(got));
    });

    test('三支不同的画笔交汇，各自还原', () {
      final wide = _path([(330, 10), (350, 230)]);
      final main = _path([(20, 60), (380, 60)]);
      _path([(100, 20), (140, 220)], into: main);
      _path([(20, 90), (380, 150)], into: main);
      final fine = _path([(200, 60), (230, 200), (300, 130), (300, 62)]);
      final match = matchWithinOne(
          unionOf([wide, main, fine]),
          FogThinner.thin(unionOf([
            LegacyFog.expand(wide, pen: 120),
            LegacyFog.expand(main),
            LegacyFog.expand(fine, pen: 15),
          ])));
      // 总共才一千多格，路口处被更粗的走廊盖住的几格、圆角上多出的几格就占到百分之几。
      expect(match.recall, greaterThan(.9));
      expect(match.precision, greaterThan(.9));
    });

    test('擦出来的缺口保持空着，两侧不留碎屑', () {
      final roads = _path([(20, 40), (380, 40)]);
      _path([(20, 120), (380, 180)], into: roads);
      final fat = LegacyFog.expand(roads);
      _erase(fat, 120, 40, 8);
      _erase(fat, 250, 43, 15);
      _erase(fat, 200, 150, 15);
      final got = FogThinner.thin(fat);
      expect(commonCells(got, fat), got.count, reason: '只能比原来少，不能多出格子');
      expect(matchWithinOne(roads, got).precision, 1);
    });

    test('同一份迷雾挪到别处，结果只是跟着挪；跨 ±180° 也一样', () {
      final fat = LegacyFog.expand(_roads());
      final got = FogThinner.thin(fat);
      final toEdge = 0x10000 - (_x0 >> 6) - 12;
      for (final blocks in [1, 13, 31, toEdge]) {
        expect(sameCells(FogThinner.thin(_shifted(fat, blocks)),
            _shifted(got, blocks)), isTrue, reason: '挪 $blocks 块');
      }
    });
  });

  group('known：确实走过的线', () {
    for (final lat in [41.8, 41.62, 29.2, 49.05]) {
      test('旧版录制的走廊由重画的轨迹完全解释，什么都不多出（北纬 $lat°）', () {
        final ride = _ride(lat), fat = FogCells();
        LegacyFog.record(fat, ride);
        expect(FogThinner.thin(fat, known: _redrawn(ride)).isEmpty, isTrue);
      });
    }

    test('已经有的那一半不再产出，另一半照样还原', () {
      final roads = _roads(), extra = _roads(seed: 21);
      final fat = LegacyFog.expand(unionOf([roads, extra]));
      final rest = FogThinner.thin(fat, known: roads);
      expect(commonCells(rest, roads), 0);
      final match = matchWithinOne(unionOf([roads, extra]), unionOf([roads, rest]));
      expect(match.recall, greaterThan(.97));
      expect(match.precision, greaterThan(.93));
    });

    test('known 就是自己细化出来的线，不再多出一格', () {
      final fat = LegacyFog.expand(_roads());
      expect(FogThinner.thin(fat, known: FogThinner.thin(fat)).isEmpty, isTrue);
    });
  });

  final realZip = Platform.environment['FOW_SYNC_ZIP'] ?? '';
  test('真实世界迷雾数据：撑成 50 米再还原，查全查准都在 97% 以上', () {
    final real = parseFowInputs(
        [(name: 'Sync.zip', bytes: File(realZip).readAsBytesSync())]).cells;
    expect(FogThinner.thin(real), same(real));
    final fat = LegacyFog.expand(real);
    final got = FogThinner.thin(fat);
    final match = matchWithinOne(real, got);
    // ignore: avoid_print
    print('原始 ${real.count} 格，撑粗 ${fat.count} 格，还原 ${got.count} 格；$match');
    expect(match.recall, greaterThan(.97));
    expect(match.precision, greaterThan(.97));
    expect(got.count / real.count, closeTo(1, .06));
    expect(FogThinner.thin(got), same(got));
  }, skip: realZip.isEmpty ? '设置 FOW_SYNC_ZIP 指向真实 Sync.zip 后运行' : false);
}
