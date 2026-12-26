import 'package:explore_journal/ui/common/format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('fmtBytes', () {
    test('四档单位，KB/MB 一位小数，GB 两位', () {
      expect(fmtBytes(0), '0 B');
      expect(fmtBytes(1023), '1023 B');
      expect(fmtBytes(1024), '1.0 KB');
      expect(fmtBytes(1536), '1.5 KB');
      expect(fmtBytes(1024 * 1024), '1.0 MB');
      expect(fmtBytes(5 * 1024 * 1024 + 512 * 1024), '5.5 MB');
      expect(fmtBytes(1024 * 1024 * 1024), '1.00 GB');
      expect(fmtBytes(3 * 1024 * 1024 * 1024 + 256 * 1024 * 1024), '3.25 GB');
    });
  });

  test('多远：一公里内说米，十公里内留一位小数', () {
    expect(fmtDistance(0), '0 m');
    expect(fmtDistance(349.6), '350 m');
    expect(fmtDistance(3240), '3.2 km');
    expect(fmtDistance(128400), '128 km');
  });

  test('多长时间：最多说两截，跨天的换成天', () {
    expect(fmtDuration(const Duration(seconds: 45)), '45 秒');
    expect(fmtDuration(const Duration(minutes: 4, seconds: 59)), '4 分钟');
    expect(fmtDuration(const Duration(minutes: 80)), '1 小时 20 分');
    expect(fmtDuration(const Duration(minutes: 120)), '2 小时');
    expect(fmtDuration(const Duration(hours: 51)), '2 天 3 小时');
    expect(fmtDuration(const Duration(hours: 48, minutes: 30)), '2 天');
  });

  group('fmtRelativeTime', () {
    final now = DateTime(2026, 9, 3, 12, 0, 0);

    test('一分钟内是「刚刚」', () {
      expect(fmtRelativeTime(now, now: now), '刚刚');
      expect(fmtRelativeTime(now.subtract(const Duration(seconds: 59)), now: now),
          '刚刚');
    });

    test('分钟 / 小时 / 天三档', () {
      expect(fmtRelativeTime(now.subtract(const Duration(minutes: 1)), now: now),
          '1 分钟前');
      expect(
          fmtRelativeTime(now.subtract(const Duration(minutes: 59)), now: now),
          '59 分钟前');
      expect(fmtRelativeTime(now.subtract(const Duration(hours: 1)), now: now),
          '1 小时前');
      expect(fmtRelativeTime(now.subtract(const Duration(hours: 23)), now: now),
          '23 小时前');
      expect(fmtRelativeTime(now.subtract(const Duration(days: 1)), now: now),
          '1 天前');
      expect(fmtRelativeTime(now.subtract(const Duration(days: 6)), now: now),
          '6 天前');
    });

    test('一周以上落回日期', () {
      expect(fmtRelativeTime(now.subtract(const Duration(days: 7)), now: now),
          '2026-08-27');
      expect(fmtRelativeTime(DateTime(2025, 1, 5), now: now), '2025-01-05');
    });

    test('未来时间不会变成负数', () {
      expect(fmtRelativeTime(now.add(const Duration(minutes: 5)), now: now),
          '刚刚');
    });
  });

  test('fmtClock：当天只写钟点，跨天带日期，跨年带年份', () {
    final now = DateTime(2026, 12, 25, 9, 30);
    expect(fmtClock(DateTime(2026, 12, 25, 8, 5), now: now), '8:05');
    expect(fmtClock(DateTime(2026, 12, 24, 23, 59), now: now), '12月24日 23:59');
    expect(fmtClock(DateTime(2025, 12, 25, 8, 5), now: now), '2025年12月25日 8:05');
  });

  test('fmtArea：小面积用 m²，满 100 km² 不带小数', () {
    expect(fmtArea(0), '0 m²');
    expect(fmtArea(0.0369), '36900 m²');
    expect(fmtArea(0.1), '0.10 km²');
    expect(fmtArea(2.345), '2.35 km²');
    expect(fmtArea(180.6), '181 km²');
  });

  test('fmtPercent：1% 以上两位小数，更小的写到看得出不是零', () {
    expect(fmtPercent(0), '0%');
    expect(fmtPercent(0.1234567), '12.35%');
    expect(fmtPercent(1), '100.00%');
    expect(fmtPercent(0.0123), '1.23%');
    expect(fmtPercent(0.0005), '0.05%');
    expect(fmtPercent(0.00004), '0.004%');
    expect(fmtPercent(0.0000034), '0.0003%');
    expect(fmtPercent(0.0000001), '<0.0001%');
  });
}
