import 'dart:math' show Random;

import 'package:flutter_test/flutter_test.dart';
import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/trail.dart';

void main() {
  const t0 = 1700000000000;
  PointSample at(double lat, double lng, int dtSec, {double? acc}) =>
      PointSample(lat, lng, t0 + dtSec * 1000, accuracy: acc);

  group('drop', () {
    test('Null Island is dropped', () {
      expect(PointFilter.judge(at(0.001, -0.002, 0)), PointVerdict.drop);
    });
    test('out-of-range coordinates are dropped', () {
      expect(PointFilter.judge(at(91, 0, 0)), PointVerdict.drop);
      expect(PointFilter.judge(at(0, 181, 0)), PointVerdict.drop);
      expect(PointFilter.judge(at(double.nan, 10, 0)), PointVerdict.drop);
    });
    test('accuracy above 500 m is dropped, at/below is kept', () {
      expect(PointFilter.judge(at(30, 104, 0, acc: 501)), PointVerdict.drop);
      expect(PointFilter.judge(at(30, 104, 0, acc: 500)), PointVerdict.keep);
      expect(PointFilter.judge(at(30, 104, 0)), PointVerdict.keep);
    });
  });

  group('anomaly', () {
    test('first sample has nothing to compare against → keep', () {
      expect(PointFilter.judge(at(30, 104, 0)), PointVerdict.keep);
    });
    test('walking speed is kept', () {
      final prev = at(30.0, 104.0, 0);
      // ~111 m north in 60 s ≈ 1.85 m/s
      expect(PointFilter.judge(at(30.001, 104.0, 60), prev: prev),
          PointVerdict.keep);
    });
    test('a 100 km jump in 10 s is an anomaly', () {
      final prev = at(30.0, 104.0, 0);
      expect(PointFilter.judge(at(30.9, 104.0, 10), prev: prev),
          PointVerdict.anomaly);
    });
    test('a fast train (80 m/s) is NOT an anomaly', () {
      final prev = at(30.0, 104.0, 0);
      // 0.0072° ≈ 800 m in 10 s
      expect(PointFilter.judge(at(30.0072, 104.0, 10), prev: prev),
          PointVerdict.keep);
    });
    test('same timestamp: >1 km displacement is an anomaly, less is kept', () {
      final prev = at(30.0, 104.0, 0);
      expect(PointFilter.judge(at(30.02, 104.0, 0), prev: prev),
          PointVerdict.anomaly);
      expect(PointFilter.judge(at(30.005, 104.0, 0), prev: prev),
          PointVerdict.keep);
    });
    test('speed check is skipped when the previous sample is >1 h old', () {
      final prev = at(30.0, 104.0, 0);
      // 1000 km after 2 h would be 139 m/s — under the cap anyway, but a
      // 5000 km hop after 2 h (694 m/s) must still be KEPT: it's a flight
      // we simply weren't recording during.
      expect(PointFilter.judge(at(75.0, 104.0, 7200), prev: prev),
          PointVerdict.keep);
    });
  });

  group('NoiseGate', () {
    PointSample at(int sec, double lat, {double lng = 100, double? acc}) =>
        PointSample(lat, lng, sec * 1000, accuracy: acc);

    test('头一个点歪到别的城市：后面的路过两个点就算数，不是全作废', () {
      final gate = NoiseGate();
      expect(gate.next(at(0, 39.9)), 0);
      final flags = [
        for (var i = 1; i < 60; i++) gate.next(at(i * 5, 30 + i * 0.0005)),
      ];
      expect(flags.take(3), [
        PointFlags.anomaly,
        PointFlags.anomaly,
        PointFlags.segmentStart, // 从这里重新开始，不和歪点连线
      ]);
      expect(flags.skip(3).toSet(), {0});
    });

    test('路走得好好的，中途一阵子全歪：歪多久都不信', () {
      final gate = NoiseGate();
      for (var i = 0; i < 200; i++) {
        expect(gate.next(at(i * 5, 30 + i * 0.0005)), 0);
      }
      for (var i = 0; i < 100; i++) {
        expect(gate.next(at(1000 + i * 5, 39.9)), PointFlags.anomaly);
      }
      expect(gate.next(at(1500, 30.12)), 0);
    });

    test('走了很久、停了两小时，再出来头一个点歪了：过两个点就算数', () {
      final gate = NoiseGate();
      for (var i = 0; i < 200; i++) {
        expect(gate.next(at(i * 5, 30 + i * 0.0005)), 0);
      }
      expect(gate.next(at(8200, 39.9)), 0, reason: '隔这么久没法判');
      final flags = [
        for (var i = 1; i < 30; i++)
          gate.next(at(8200 + i * 5, 30.1 + i * 0.0005)),
      ];
      expect(flags.take(3), [
        PointFlags.anomaly,
        PointFlags.anomaly,
        PointFlags.segmentStart,
      ]);
      expect(flags.skip(3).toSet(), {0});
    });

    test('断开的那个点自己不能用：断开记到下一个能用的点上', () {
      final gate = NoiseGate();
      expect(gate.next(at(0, 30)), 0);
      gate.interrupt();
      expect(gate.next(at(60, 30.001, acc: 900)), isNull);
      expect(gate.cut, isTrue);
      expect(gate.next(at(61, 30.001)), PointFlags.segmentStart);
      expect(gate.next(at(62, 30.001)), 0);
    });

    test('照库里的结论接上：接着判的和一口气判下来的一样', () {
      final r = Random(1);
      for (var round = 0; round < 300; round++) {
        final whole = NoiseGate(), before = <(PointSample, int)>[];
        final cutAt = 5 + r.nextInt(30);
        var lat = 30.0, away = 0;
        for (var i = 0; i < 60; i++) {
          if (i == cutAt) break;
          lat += 0.0005;
          if (r.nextInt(12) == 0) away = 1 + r.nextInt(5);
          final p = at(i * 5, away-- > 0 ? 39.9 : lat);
          if (r.nextInt(15) == 0 && away < 0) whole.interrupt();
          before.add((p, whole.next(p)!));
        }
        final again = NoiseGate();
        for (final (p, flags) in before) {
          again.resume(p, flags);
        }
        for (var i = cutAt; i < cutAt + 30; i++) {
          final p = at(i * 5, r.nextInt(3) == 0 ? 39.9 : lat);
          final want = whole.next(p);
          expect(again.next(p), want, reason: '第 $round 轮，第 $i 个点');
        }
      }
    });
  });

  test('haversine sanity: 1° of latitude ≈ 111.2 km', () {
    final d = PointFilter.haversineMeters(0, 0, 1, 0);
    expect(d, closeTo(111195, 200));
  });
}
