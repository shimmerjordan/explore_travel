import 'package:explore_journal/services/playback/replay_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

void main() {
  /// 从 [from] 秒起，每十秒往北一格。
  ReplayRun run(int from, int n) => ReplayRun(
      [for (var i = 0; i < n; i++) LatLng(i.toDouble(), 0)],
      [for (var i = 0; i < n; i++) (from + i * 10) * 1000]);

  test('线头按时间插值，踩在点上不重复加一个点', () {
    final r = run(0, 4);
    expect(r.headAt(-1).latitude, 0);
    expect(r.headAt(15000).latitude, 1.5);
    expect(r.headAt(99000).latitude, 3);
    expect(r.until(15000), hasLength(3));
    expect(r.until(10000), hasLength(2));
    expect(r.until(99000), hasLength(4));
  });

  test('时间轴去掉空档，同时在走的一起放', () {
    final t = ReplayTimeline.of([
      (9000000, 9010000), // 另一天
      (0, 60000),
      (30000, 90000), // 和上一段重叠
      (5, 5), // 只有一个点
    ]);
    expect(t.segments, [(0, 90000), (9000000, 9010000)]);
    expect(t.total, const Duration(seconds: 100));
    expect(t.locate(Duration.zero).at, 0);
    expect(t.locate(Duration.zero).skipped, 0);
    expect(t.locate(const Duration(seconds: 90)).at, 90000);
    final next = t.locate(const Duration(seconds: 92));
    expect((next.at, next.skipped, next.since),
        (9002000, 8910000, const Duration(seconds: 2)));
    expect(t.locate(const Duration(hours: 1)).at, 9010000);
  });

  test('走完的线记个数就行：拖回去也认得出是哪些', () {
    final r = Replay([
      ReplayTrack([run(0, 4), run(100, 4)], layerId: 1),
      ReplayTrack([run(20, 4)], layerId: 2),
    ], const [], ReplayTimeline.of([(0, 130000)]), 0);
    for (final (ms, done, walking) in [
      (0, 0, 0),
      (25000, 0, 2),
      (30000, 1, 1),
      (60000, 2, 0),
      (110000, 2, 1),
      (130000, 3, 0),
    ]) {
      expect(r.finishedAt(ms), done, reason: '$ms');
      expect(r.walking(ms), hasLength(walking), reason: '$ms');
      expect(r.finished(done).every((e) => e.run.end <= ms), isTrue);
    }
  });

  test('线头只在这次记录进行时才有', () {
    final t = ReplayTrack([run(0, 4), run(100, 4)], layerId: 1);
    expect(t.headAt(-1), isNull);
    expect(t.headAt(50000)!.latitude, 3); // 断开的时候停在原地
    expect(t.headAt(105000)!.latitude, .5);
    expect(t.headAt(130001), isNull);
  });
}
