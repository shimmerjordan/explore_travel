import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/visits/distinct_visits.dart';
import 'package:flutter_test/flutter_test.dart';

final _day = DateTime(2026, 8, 20);
var _id = 0;

/// 第 [layer] 个图层里，从 [from] 点待到 [to] 点。
Visit visit(double from, double to,
        {int layer = 1, int status = 0, double lat = 30}) =>
    Visit(
      id: ++_id,
      uuid: '$_id',
      placeId: 1,
      layerId: layer,
      startedAt: _day.add(Duration(seconds: (from * 3600).round())),
      endedAt: _day.add(Duration(seconds: (to * 3600).round())),
      lat: lat,
      lng: 104,
      radius: 50,
      pointCount: 20,
      bridgedSec: 0,
      status: status,
      confidence: 80,
      confidenceJson: '',
      detectionVersion: 1,
      createdAt: _day,
    );

void main() {
  test('同一次停留在几个图层里都有，只算一次，留待得最久的', () {
    final phone = visit(8, 10), car = visit(8.1, 9.9, layer: 2);
    final copy = visit(8, 9.5, layer: 3);
    final out = distinctVisits([car, copy, phone]);
    expect(out.single.visit, phone);
    expect(out.single.twins, unorderedEquals([car, copy]));
  });

  test('确认过的优先，哪怕它比另一份短得多', () {
    final sure = visit(9, 10, status: 1), long = visit(8, 14, layer: 2);
    final out = distinctVisits([long, sure]);
    expect(out.single.visit, sure);
    expect(out.single.twins, [long]);
  });

  test('手机一直在家，车出去又回来：两次都并进在家那一次', () {
    final home = visit(6, 20);
    final out = distinctVisits(
        [home, visit(7, 8, layer: 2), visit(12, 13, layer: 2)]);
    expect(out.single.visit, home);
    expect(out.single.twins, hasLength(2));
  });

  test('同一时刻在两个地方、同一个图层里的、前后脚的，各算各的', () {
    expect(distinctVisits([visit(8, 9), visit(8, 9, layer: 2, lat: 30.01)]),
        hasLength(2),
        reason: '手机没带在身上');
    expect(distinctVisits([visit(8, 9), visit(8.5, 9.5)]), hasLength(2));
    expect(distinctVisits([visit(8, 9), visit(9, 10, layer: 2)]), hasLength(2));
  });

  test('按开始时间排好', () {
    final out = distinctVisits([
      visit(18, 19, layer: 2),
      visit(6, 12),
      visit(7, 8, layer: 2, lat: 30.2),
    ]);
    expect([for (final s in out) s.visit.startedAt.hour], [6, 7, 18]);
  });

  test('几个图层、几年的到访：一眨眼就好', () {
    final all = [
      for (var layer = 1; layer <= 4; layer++)
        for (var h = 0; h < 8000; h++) visit(h * 3.0, h * 3.0 + 1, layer: layer)
    ];
    final clock = Stopwatch()..start();
    expect(distinctVisits(all), hasLength(8000));
    expect(clock.elapsedMilliseconds, lessThan(2000));
  });
}
