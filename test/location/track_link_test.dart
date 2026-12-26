import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/track_link.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _P = ({double lat, double lng, int tMs, int flags, double? accuracy});

void main() {
  const t0 = 1700000000000;
  bool link(double dLat, int dtMs) =>
      TrackLink.connects(30, 104, t0, 30 + dLat, 104, t0 + dtMs);

  group('connects', () {
    test('省电档 30 秒一个点、高速 120 km/h（约 1 km）也连得上', () {
      expect(link(0.009, 30000), isTrue);
    });
    test('超过 1.9 km 断开：世界迷雾也只连 2 km 以内的相邻点', () {
      expect(link(0.0169, 60000), isTrue); // ≈1.88 km
      expect(link(0.0173, 60000), isFalse); // ≈1.92 km
    });
    test('停顿超过 10 分钟断开', () {
      expect(link(0.001, 600000), isTrue);
      expect(link(0.001, 601000), isFalse);
    });
    test('时间倒流不连（补进来的旧点）', () {
      expect(link(0.0001, -1000), isFalse);
    });
    test('快过飞机的位移不连；同一秒内只允许定位抖动', () {
      expect(link(0.0108, 4000), isFalse); // 1.2 km / 4 s = 300 m/s
      expect(link(0.0108, 5000), isTrue); // 240 m/s
      expect(link(0.0008, 0), isTrue); // 89 m
      expect(link(0.001, 0), isFalse); // 111 m
    });
    test('按整秒判断：毫秒部分丢掉之后结论不变', () {
      // 库里只存到秒。录制时 t=…000.900 → …005.100（4.2 s），入库后是 5 s。
      const a = t0 + 900, b = t0 + 5100;
      final live = TrackLink.connects(30, 104, a, 30.0108, 104, b);
      final stored = TrackLink.connects(
          30, 104, a ~/ 1000 * 1000, 30.0108, 104, b ~/ 1000 * 1000);
      expect(live, stored);
    });
  });

  test('drawable：瞬移点和精度差于 100 m 的点不画，没有精度的照画', () {
    expect(TrackLink.drawable(flags: 0, accuracy: null), isTrue);
    expect(TrackLink.drawable(flags: 0, accuracy: 100), isTrue);
    expect(TrackLink.drawable(flags: 0, accuracy: 101), isFalse);
    expect(TrackLink.drawable(flags: PointFlags.anomaly, accuracy: 5), isFalse);
  });

  test('runs 跳过画不了的点，前后仍能接上', () {
    _P p(double lat, int s, {int flags = 0, double? acc}) =>
        (lat: lat, lng: 104, tMs: t0 + s * 1000, flags: flags, accuracy: acc);
    final pts = [
      p(30.000, 0),
      p(30.001, 30),
      p(30.500, 40, flags: PointFlags.anomaly),
      p(30.003, 50, acc: 400),
      p(30.002, 60),
      p(30.300, 900), // 隔了 33 km、14 分钟：新的一段
      p(30.301, 930),
    ];
    final runs = TrackLink.runs<_P>(pts, (e) => e);
    expect(runs.map((r) => r.map((e) => e.lat).toList()).toList(), [
      [30.000, 30.001, 30.002],
      [30.300, 30.301],
    ]);
    expect(TrackLink.runs<_P>(const [], (e) => e), isEmpty);
  });

  test('断开标记落在画不了的点上（刚睡醒误差上百米）也算数', () {
    final pts = [
      (lat: 30.0, lng: 100.0, tMs: 0, flags: 0, accuracy: 5.0),
      (
        lat: 30.01,
        lng: 100.0,
        tMs: 60000,
        flags: PointFlags.segmentStart,
        accuracy: 180.0
      ),
      (lat: 30.0101, lng: 100.0, tMs: 65000, flags: 0, accuracy: 5.0),
    ];
    expect(TrackLink.runs(pts, (p) => p).map((r) => r.length), [1, 1]);
  });

  test('runs 在断开标记处另起一段，标记的点本身照画', () {
    _P p(double lat, int s, [int flags = 0]) =>
        (lat: lat, lng: 104, tMs: t0 + s * 1000, flags: flags, accuracy: null);
    final runs = TrackLink.runs<_P>([
      p(30.000, 0),
      p(30.001, 10),
      p(30.002, 20, PointFlags.segmentStart),
      p(30.003, 30),
    ], (e) => e);
    expect(runs.map((r) => r.length), [2, 2]);
  });
}
