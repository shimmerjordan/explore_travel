import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:explore_journal/services/heat/heat_source.dart';

HeatBuildInput input(List<(double lat, double lng, int tSec, int layer)> pts,
    {bool gcj = false,
    List<(int bx, int by, int pop)> fog = const []}) {
  return HeatBuildInput(
    lat: Float64List.fromList([for (final p in pts) p.$1]),
    lng: Float64List.fromList([for (final p in pts) p.$2]),
    timeMs: Int64List.fromList([for (final p in pts) p.$3 * 1000]),
    layer: Int32List.fromList([for (final p in pts) p.$4]),
    gcj02: gcj,
    fogBx: Int32List.fromList([for (final f in fog) f.$1]),
    fogBy: Int32List.fromList([for (final f in fog) f.$2]),
    fogPop: Int32List.fromList([for (final f in fog) f.$3]),
  );
}

void main() {
  test('consecutive close fixes become segments; big gaps break them', () {
    final idx = buildHeatIndex(input([
      (30.000, 104.000, 0, 1),
      (30.001, 104.000, 10, 1), // linked
      (30.002, 104.000, 20, 1), // linked
      (30.002, 104.000, 20 + 11 * 60, 1), // 11 min later → new run (dot)
      (31.000, 104.000, 20 + 11 * 60 + 10, 1), // 111 km hop → dot
    ]));
    // 2 segments + 2 dots.
    expect(idx.count, 4);
    var dots = 0, lines = 0;
    for (var i = 0; i < idx.count; i++) {
      final o = i << 2;
      if (idx.segs[o] == idx.segs[o + 2] && idx.segs[o + 1] == idx.segs[o + 3]) {
        dots++;
      } else {
        lines++;
      }
    }
    expect(lines, 2);
    expect(dots, 2);
  });

  test('different layers never connect', () {
    final idx = buildHeatIndex(input([
      (30.000, 104.000, 0, 1),
      (30.001, 104.000, 10, 2),
    ]));
    expect(idx.count, 2); // two dots
  });

  test('fog blocks join as weighted dots', () {
    // 整块点亮、五条街、一条街穿过
    final idx = buildHeatIndex(input(const [],
        fog: [(100, 200, 4096), (101, 200, 320), (102, 200, 64)]));
    expect(idx.count, 3);
    expect(idx.kinds, everyElement(1));
    expect(idx.weights[0], closeTo(1.0, 1e-6));
    expect(idx.weights[1], closeTo(1.0, 1e-6));
    expect(idx.weights[2], closeTo(0.2, 1e-6));
  });

  test('forEachIn returns only segments intersecting the window', () {
    final idx = buildHeatIndex(input([
      (30.000, 104.000, 0, 1),
      (30.001, 104.000, 10, 1),
      (40.000, 116.000, 1000, 1), // Beijing-ish, isolated
    ]));
    final x = HeatIndex.lngToWorldX(104.0005);
    final y = HeatIndex.latToWorldY(30.0005);
    final hit = <int>[];
    idx.forEachIn(x - 1e-5, y - 1e-5, x + 1e-5, y + 1e-5, hit.add);
    expect(hit.length, 1);
    final far = <int>[];
    final bx = HeatIndex.lngToWorldX(116.0), by = HeatIndex.latToWorldY(40.0);
    idx.forEachIn(bx - 1e-5, by - 1e-5, bx + 1e-5, by + 1e-5, far.add);
    expect(far.length, 1);
    expect(far.single, isNot(hit.single));
  });

  test('a segment crossing a z12 bucket edge is found from either side, once',
      () {
    // Bucket edge in world x at k/4096. Pick lng so that x straddles one.
    const per = 4096;
    final edgeX = 2500 / per;
    final lngA = HeatIndex.worldXToLng(edgeX - 4e-6);
    final lngB = HeatIndex.worldXToLng(edgeX + 4e-6);
    final idx = buildHeatIndex(input([
      (30.0, lngA, 0, 1),
      (30.0, lngB, 5, 1),
    ]));
    expect(idx.count, 1);
    final y = HeatIndex.latToWorldY(30.0);
    final hits = <int>[];
    idx.forEachIn(edgeX - 1e-4, y - 1e-4, edgeX + 1e-4, y + 1e-4, hits.add);
    expect(hits, [0]); // once, not twice
    final left = <int>[];
    // Window entirely left of the bucket edge but overlapping the segment.
    idx.forEachIn(edgeX - 1e-4, y - 1e-4, edgeX - 1e-6, y + 1e-4, left.add);
    expect(left, [0]);
  });

  test('projection round-trips', () {
    for (final (lat, lng) in [(0.0, 0.0), (30.5, 104.1), (-45.0, -170.0), (80.0, 179.0)]) {
      expect(HeatIndex.worldXToLng(HeatIndex.lngToWorldX(lng)), closeTo(lng, 1e-9));
      expect(HeatIndex.worldYToLat(HeatIndex.latToWorldY(lat)), closeTo(lat, 1e-7));
    }
  });

  test('gcj02 shifts mainland coordinates, leaves the index otherwise equal', () {
    final a = buildHeatIndex(input([(30.0, 104.0, 0, 1)]));
    final b = buildHeatIndex(input([(30.0, 104.0, 0, 1)], gcj: true));
    expect(a.count, b.count);
    expect(a.segs[0], isNot(closeTo(b.segs[0], 1e-9)));
  });

  test('fog blocks follow the shifted base map together with the tracks', () {
    const lat = 30.0, lng = 104.0;
    final bx = (HeatIndex.lngToWorldX(lng) * 65536).floor();
    final by = (HeatIndex.latToWorldY(lat) * 65536).floor();
    HeatIndex at(bool gcj) => buildHeatIndex(
        input([(lat, lng, 0, 1)], gcj: gcj, fog: [(bx, by, 4096)]));
    final wgs = at(false).segs, gcj = at(true).segs;
    const block = 1 / 65536;
    for (var axis = 0; axis < 2; axis++) {
      final moved = gcj[axis] - wgs[axis]; // 轨迹点挪了多少
      expect(moved.abs(), greaterThan(block / 4));
      expect(gcj[4 + axis] - wgs[4 + axis], closeTo(moved, block / 100));
    }
  });

  test('empty input yields the empty index', () {
    expect(buildHeatIndex(input(const [])).isEmpty, isTrue);
  });

  test('缩小了看：同一条路走多少趟都只占一份，趟数记在上面', () {
    // 每秒一个点、每步约 11 米，走一公里多，走 [times] 趟。
    HeatIndex walk(int times) => buildHeatIndex(input([
          for (var n = 0; n < times; n++)
            for (var i = 0; i < 100; i++)
              (30 + i * 1e-4, 104.0, n * 100000 + i, 1),
        ]));
    double passes(HeatIndex x) => x.weights.fold(0, (a, b) => a + b);

    final one = walk(1).at(12), many = walk(50).at(12);
    expect(many.count, one.count);
    expect(one.count, inInclusiveRange(32, 40), reason: '1.1 公里合三十几个像素');
    expect(passes(one), 99);
    expect(passes(many), 99 * 50);
    // 再缩小就更少，趟数不丢。
    final far = walk(50).at(5);
    expect(far.count, lessThan(3));
    expect(passes(far), 99 * 50);
    // 放大到街道级别还是一段一段的。
    expect(walk(50).at(12.1).count, 99 * 50);
  });

  test('缩小了看：迷雾块照样垫底', () {
    final idx = buildHeatIndex(HeatBuildInput(
        lat: Float64List(0),
        lng: Float64List(0),
        timeMs: const [],
        layer: Int32List(0),
        gcj02: false,
        fogBx: Int32List.fromList([10]),
        fogBy: Int32List.fromList([20]),
        fogPop: Int32List.fromList([160])));
    for (final z in [3.0, 8.0, 12.0, 14.0]) {
      expect(idx.at(z).kinds, [1]);
      expect(idx.at(z).weights.single, closeTo(0.5, 1e-6));
    }
  });
}
