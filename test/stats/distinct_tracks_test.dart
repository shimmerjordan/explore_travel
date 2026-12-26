import 'dart:math' as math;

import 'package:explore_journal/services/location/point_filter.dart';
import 'package:explore_journal/services/location/track_link.dart';
import 'package:explore_journal/services/stats/distinct_tracks.dart';
import 'package:flutter_test/flutter_test.dart';

/// 手机和车机都带着、或者同一趟记进两个图层时，路只算一份；不是同一趟的一段都不能少。
void main() {
  const phone = 77, car = 99;
  final noise = math.Random(5);

  /// 从第 [from] 秒到第 [to] 秒每 [every] 秒一个点，一路往北；[east] 是往东偏多少米。
  List<TrackFix> drive(int source, int from, int to,
          {int every = 1, double speed = 15, double east = 0}) =>
      [
        for (var s = from; s <= to; s += every)
          (
            lat: 30 + (s * speed + noise.nextDouble() * 3) / 111320,
            lng: 104 + (east + noise.nextDouble() * 3) / 96400,
            tMs: s * 1000,
            flags: PointFlags.ofSource(source),
            accuracy: null,
          )
      ];

  /// 同步过后两路点混在一起，按时间排着。
  List<TrackFix> mixed(List<List<TrackFix>> tracks) =>
      tracks.expand((t) => t).toList()
        ..sort((a, b) => a.tMs.compareTo(b.tMs));

  List<List<TrackFix>> once(List<List<TrackFix>> tracks) {
    final all = mixed(tracks), known = all.toSet();
    final out = distinctTracks(all, (p) => p);
    for (final piece in out) {
      expect(piece.map((p) => p.flags).toSet(), hasLength(1),
          reason: '一截里只有一路');
      expect([for (final p in piece) p.tMs],
          [for (final p in piece) p.tMs]..sort());
      expect(known.containsAll(piece), isTrue);
    }
    expect(out.expand((p) => p).length,
        out.expand((p) => p).toSet().length, reason: '没有重复的点');
    return out;
  }

  double total(List<List<TrackFix>> pieces) =>
      pieces.fold(0, (sum, p) => sum + metersAlong(p));
  Set<int> sources(List<List<TrackFix>> pieces) =>
      {for (final p in pieces) PointFlags.sourceOf(p.first.flags)};

  test('只有一路：原样给回来；没有点就是空的', () {
    final one = drive(phone, 0, 600);
    expect(distinctTracks(one, (p) => p).single, same(one));
    expect(distinctTracks(<TrackFix>[], (p) => p), isEmpty);
  });

  test('两台一起录：只算一份，前后差的几秒不留零头', () {
    for (final (every, lag) in [(1, 0), (2, 1), (5, 20), (30, 7)]) {
      final a = drive(car, 0, 1800);
      final b = drive(phone, lag, 1800 + lag, every: every, east: 12);
      final out = once([a, b]);
      expect(out, hasLength(1), reason: '$every 秒一个点，晚开始 $lag 秒');
      expect(total(out), closeTo(1800 * 15, 900));
    }
  });

  test('一台录到一半，另一台接着录：整条都在，接头不重', () {
    // 手机从家走到车上、又跟着开了十分钟才没电；车机上车后一直录到头。
    final a = drive(phone, 0, 1500);
    final b = drive(car, 900, 3600, east: 8);
    final out = once([a, b]);
    expect(sources(out), {phone, car});
    expect(total(out), closeTo(3600 * 15, 1200));
  });

  test('走得远的断了一刻钟，另一台补上，断口那条直线不再算', () {
    final whole = drive(car, 0, 3600);
    final broken = [
      for (final p in whole)
        if (p.tMs < 1200000 || p.tMs > 2160000) p
    ];
    // 只有断断续续的一台时，断口按直线算。
    expect(total(once([broken])), closeTo(3600 * 15, 600));
    final other = drive(phone, 600, 2700, every: 3, east: 10);
    final out = once([broken, other]);
    expect(sources(out), {phone, car});
    expect(total(out), closeTo(3600 * 15, 1200));
  });

  test('同一时刻不在一处的都留着：手机搁在家里，车开出去了', () {
    final out = once([
      drive(car, 0, 1800),
      drive(phone, 0, 1800, every: 120, speed: 0, east: -9000),
    ]);
    expect(sources(out), {phone, car});
    expect(out, hasLength(2));
    expect(total(out), closeTo(1800 * 15, 900));
  });

  test('一起走了一程又分开：分开以后各算各的', () {
    final a = drive(car, 0, 3000);
    final b = [
      ...drive(phone, 0, 1500, east: 10),
      // 下车往东走
      for (var s = 1501; s <= 3000; s++)
        (
          lat: 30 + 1500 * 15 / 111320,
          lng: 104 + (10 + (s - 1500) * 1.4) / 96400,
          tMs: s * 1000,
          flags: PointFlags.ofSource(phone),
          accuracy: null,
        ),
    ];
    final out = once([a, b]);
    expect(total(out), closeTo(3000 * 15 + 1500 * 1.4, 1300));
  });

  test('手机进隧道断了线，车机没断：只补断的那截，里程不重', () {
    final patchy = [
      for (final p in drive(phone, 0, 3600, speed: 15.2))
        if (p.tMs < 1200000 || p.tMs > 1400000) p
    ];
    final out = once([patchy, drive(car, 0, 3600, speed: 15.2, east: 9)]);
    expect(sources(out), {phone, car});
    expect(total(out), closeTo(3600 * 15.2, 1200));
    final filled = [
      for (final p in out)
        if (PointFlags.sourceOf(p.first.flags) == car) p
    ];
    expect(filled, anyOf(hasLength(1), hasLength(2)));
    expect(filled.expand((p) => p).map((p) => p.tMs),
        everyElement(inInclusiveRange(0, 3600000)));
  });

  test('省电档半分钟一个点、转弯抄了近路：还是同一趟', () {
    TrackFix at(int s, {required int source, double off = 0}) {
      // 三百米见方的街区，一格一格往东北走
      final d = s * 12.0, n = d ~/ 300, r = d % 300;
      final north = (n + 1) ~/ 2 * 300 + (n.isEven ? r : 0);
      final east = n ~/ 2 * 300 + (n.isOdd ? r : 0);
      return (
        lat: 30 + north / 111320,
        lng: 104 + (east + off) / 96400,
        tMs: s * 1000,
        flags: PointFlags.ofSource(source),
        accuracy: null
      );
    }

    final out = once([
      [for (var s = 0; s <= 1800; s++) at(s, source: car)],
      [for (var s = 0; s <= 1800; s += 30) at(s, source: phone, off: 15)],
    ]);
    expect(out, hasLength(1));
    expect(total(out), closeTo(1800 * 12, 60));
  });

  test('同一趟记进两个图层，来源都是旧版本录的：按图层分', () {
    final rows = [
      for (final (layer, side) in [(1, 0.0), (2, 9.0)])
        for (final p in drive(0, 0, 900, east: side)) (layer: layer, fix: p)
    ];
    final out =
        distinctTracks(rows, (r) => r.fix, layer: (r) => r.layer);
    expect(out, hasLength(1));
    expect(out.single.map((r) => r.layer).toSet(), hasLength(1));
  });

  test('几百条导进来的轨迹、几万个点：一眨眼就好', () {
    final tracks = [
      for (var i = 0; i < 400; i++) drive(1000 + i, i * 2000, i * 2000 + 100),
      drive(phone, 0, 40000),
    ];
    final all = mixed(tracks);
    final clock = Stopwatch()..start();
    final out = distinctTracks(all, (p) => p);
    expect(clock.elapsedMilliseconds, lessThan(2000));
    expect(total(out), closeTo(40000 * 15 + 380 * 1500, 40000));
  });
}
