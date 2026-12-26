import 'package:explore_journal/services/stats/summary_card_data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

void main() {
  List<SummaryShapePoint> shapeOf(List<List<(double, double)>> runs) =>
      SummaryCardData.buildShape([
        for (final r in runs) [for (final (lat, lng) in r) LatLng(lat, lng)]
      ]);

  group('SummaryRange.year', () {
    test('覆盖整年，不多一微秒也不少一微秒', () {
      final r = SummaryRange.year(2026);
      expect(r.title, '2026 年');
      expect(r.contains(DateTime(2026)), isTrue);
      expect(r.contains(DateTime(2026, 12, 31, 23, 59, 59)), isTrue);
      expect(r.contains(DateTime(2025, 12, 31, 23, 59, 59)), isFalse);
      expect(r.contains(DateTime(2027)), isFalse);
    });
  });

  group('buildShape', () {
    test('没有点、只有一个点、原地不动，都没有形状', () {
      expect(shapeOf([]), isEmpty);
      expect(shapeOf([[(31, 121)]]), isEmpty);
      expect(shapeOf([[for (var i = 0; i < 10; i++) (31, 121)]]), isEmpty);
    });

    test('归一化进 0..1，且等比不变形', () {
      // 一条正南北的线：x 应该全在中线上，y 铺满 0..1。
      final shape = shapeOf([[for (var i = 0; i < 5; i++) (31 + i * 0.01, 121)]]);
      expect(shape.length, 5);
      for (final s in shape) {
        expect(s.x, closeTo(0.5, 1e-9), reason: '经度没变，x 该在中线');
        expect(s.y, inInclusiveRange(0, 1));
      }
      // 上北：纬度最大的点 y 最小。
      expect(shape.first.y, closeTo(1.0, 1e-9));
      expect(shape.last.y, closeTo(0.0, 1e-9));
    });

    test('高纬度不会被横向拉扁：同样的经纬跨度，形状仍等比', () {
      List<SummaryShapePoint> at(double lat) => shapeOf([
            [(lat, 0), (lat + 0.02, 0), (lat, 0.02)]
          ]);
      // 赤道附近经度不收缩，高纬度收缩——收缩后 x 跨度应当明显更小。
      final eq = at(0.0), north = at(60.0);
      double xSpan(List<SummaryShapePoint> s) =>
          s.map((e) => e.x).reduce((a, b) => a > b ? a : b) -
          s.map((e) => e.x).reduce((a, b) => a < b ? a : b);
      expect(xSpan(north), lessThan(xSpan(eq)));
      // 但两者都仍落在 0..1 内。
      for (final s in [...eq, ...north]) {
        expect(s.x, inInclusiveRange(0, 1));
        expect(s.y, inInclusiveRange(0, 1));
      }
    });

    test('地图上断开的地方，卡片上也断开', () {
      final shape = shapeOf([
        [(31, 121), (31.01, 121.01)],
        [(39.9, 116.4), (39.91, 116.41)],
      ]);
      expect([for (final s in shape) s.connected], [false, true, false, true]);
    });
  });

  group('normalizeHourly', () {
    test('按峰值归一', () {
      final n = SummaryCardData.normalizeHourly(
          [for (var i = 0; i < 24; i++) i == 8 ? 50 : 10]);
      expect(n[8], 1.0);
      expect(n[0], closeTo(0.2, 1e-9));
    });

    test('全零与长度不对都返回 24 个零，不会除零', () {
      expect(SummaryCardData.normalizeHourly(List.filled(24, 0)),
          List.filled(24, 0.0));
      expect(SummaryCardData.normalizeHourly(const []), List.filled(24, 0.0));
    });
  });

  group('isEmpty', () {
    SummaryCardData make({double meters = 0, int days = 0, List<SummaryShapePoint> shape = const []}) =>
        SummaryCardData(
          range: SummaryRange.year(2026),
          totalMeters: meters,
          recordedDays: days,
          longestStreakDays: 0,
          countries: const [],
          hourly: List.filled(24, 0),
          places: const [],
          shape: shape,
        );

    test('这段范围什么都没有时说得出来', () {
      expect(make().isEmpty, isTrue);
      expect(make(meters: 1200).isEmpty, isFalse);
      expect(make(days: 3).isEmpty, isFalse);
    });

    test('只有一个点也不算有形状', () {
      expect(make(shape: const [SummaryShapePoint(0.5, 0.5, connected: false)]).hasShape,
          isFalse);
    });
  });
}
