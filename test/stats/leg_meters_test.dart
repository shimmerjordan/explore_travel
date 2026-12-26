import 'package:explore_journal/core/geo_math.dart';
import 'package:explore_journal/services/stats/footprint_stats.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  /// 往北 [km] 公里，花了 [sec] 秒。
  double leg(double km, double sec) =>
      legMeters(30, 120, 30 + km / 111.195, 120, (sec * 1000).round());

  test('高铁 350、飞机 850 都算里程', () {
    expect(leg(350 / 3600, 1), closeTo(97.2, .1));
    expect(leg(850 / 60, 60), closeTo(14167, 5));
  });

  test('一下跳出几千公里的是定位跳了，不算', () {
    expect(leg(3000, 1), 0);
    expect(haversineMeters(39.2, -123.1, 30.6, 104.0), greaterThan(1e7));
    expect(legMeters(39.2, -123.1, 30.6, 104.0, 5 * 60 * 1000), 0);
  });

  test('隔了半小时以上、或者时间倒着走的两个点之间不算', () {
    expect(leg(5, 31 * 60), 0);
    expect(leg(1, 0), 0);
    expect(leg(1, -5), 0);
  });
}
