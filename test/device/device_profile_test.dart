import 'dart:convert';

import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/services/device/device_report.dart';
import 'package:flutter_test/flutter_test.dart';

DeviceFacts _facts(int w, int h,
        {String maker = '', bool automotive = false, bool tv = false}) =>
    DeviceFacts(
        widthPx: w, heightPx: h, maker: maker, automotive: automotive, tv: tv);

void main() {
  group('是不是车机', () {
    test('天生横着又长又扁的屏是车机', () {
      expect(looksLikeCar(_facts(2880, 1080)), isTrue); // 坦克 400
      expect(looksLikeCar(_facts(1920, 720)), isTrue); // 哈弗 H6
    });
    test('手机再长也不是：自然方向是竖的', () {
      expect(looksLikeCar(_facts(1080, 2400)), isFalse);
      expect(looksLikeCar(_facts(1440, 3200, maker: 'Xiaomi')), isFalse);
    });
    test('平板、折叠屏、电视不是', () {
      expect(looksLikeCar(_facts(2560, 1600, maker: 'Lenovo')), isFalse);
      expect(looksLikeCar(_facts(2176, 1812, maker: 'samsung')), isFalse);
      expect(looksLikeCar(_facts(1920, 1080, tv: true)), isFalse);
      expect(looksLikeCar(_facts(2560, 1080, tv: true)), isFalse);
    });
    test('16:9 的中控屏靠厂商名认', () {
      expect(looksLikeCar(_facts(1920, 1080, maker: 'AUTOLINK')), isTrue);
      expect(looksLikeCar(_facts(1920, 1080, maker: 'google')), isFalse);
    });
    test('系统自称车载版就是；什么都不知道时当手机', () {
      expect(looksLikeCar(_facts(1080, 1920, automotive: true)), isTrue);
      expect(looksLikeCar(const DeviceFacts()), isFalse);
    });
  });

  group('启动参数', () {
    test('认得原生交过来的设备情况与本机设置', () {
      final r = DeviceProfile.parse([
        jsonEncode({
          'widthPx': 2880,
          'heightPx': 1080,
          'systemDpi': 160,
          'sdk': 28,
          'abis': ['arm64-v8a'],
          'uiPercent': 115,
          'gcj02': true,
          'car': false,
        })
      ]);
      expect(r.profile.isCar, isTrue);
      expect(r.nativeCar, isFalse, reason: '首次启动：原生还不知道，需要重开一次');
      expect(r.profile.uiSize, UiSize.large);
      expect(r.profile.textScale, 1.25);
      expect(r.profile.autoRecord, isTrue, reason: '车机默认开机自动记录');
      expect(r.profile.gpsIsGcj02, isTrue);
    });
    test('没有参数、参数坏了都当普通手机', () {
      for (final args in [
        const <String>[],
        ['{坏的'],
        ['[]'],
        ['a', 'b']
      ]) {
        final r = DeviceProfile.parse(args);
        expect(r.profile.isCar, isFalse);
        expect(r.nativeCar, isFalse);
        expect(r.profile.textScale, 1);
        expect(r.profile.autoRecord, isFalse);
      }
    });
    test('用户指定的设备类型说了算', () {
      DeviceProfile at(String type, int w, int h) => DeviceProfile.parse([
            jsonEncode({'widthPx': w, 'heightPx': h, 'type': type})
          ]).profile;
      expect(at('phone', 2880, 1080).isCar, isFalse);
      expect(at('car', 1080, 2400).isCar, isTrue);
      final back = at('phone', 2880, 1080).copyWith(carChoice: () => null);
      expect(back.isCar, isTrue, reason: '改回自动');
    });
  });

  group('设备信息', () {
    const window = (
      width: 1368.0,
      height: 540.0,
      pixelRatio: 2.0,
      textScale: 1.25,
      top: 12.0,
      bottom: 0.0,
      left: 0.0,
      right: 0.0,
    );
    final now = DateTime(2026, 12, 25, 8, 30);
    String text(Map<String, dynamic> info, Map<String, dynamic>? recorder) =>
        deviceReport(
          profile: DeviceProfile(facts: _facts(2880, 1080)),
          window: window,
          info: info,
          recorder: recorder,
          now: now,
        ).expand((s) => s.rows).map((r) => '${r.$1}：${r.$2}').join('\n');

    test('什么都问不到时也不出错，不拿「未知」凑数', () {
      final t = text(const {}, null);
      expect(t, contains('车机（自动判断）'));
      expect(t, contains('没有在记录'));
      expect(t, isNot(contains('null')));
    });

    test('在记录时说清楚星数、误差、系统钟差多少', () {
      final ms = now.millisecondsSinceEpoch;
      final t = text({
        'gms': false,
        'providers': ['gps', 'passive'],
        'enabledProviders': <String>[],
        'elapsedMs': 3 * 86400000,
        'sleptMs': 2 * 3600000,
        'bootCount': 7,
      }, {
        'runningMs': 95 * 1000,
        'source': 'GPS 直读，每秒一次',
        'fixes': 95,
        'written': 20,
        'lastFixMs': ms - 1000,
        'satellites': 14,
        'accuracy': 3.4,
        'hasSpeed': true,
        'hasHeading': false,
        'clockSkewMs': -41 * 86400000,
        'sleeps': 2,
        'rejected': 5,
        'parked': false,
      });
      expect(t, contains('已打开：无'));
      expect(t, contains('3 天 0 小时，其中睡眠 2 小时 0 分'));
      expect(t, contains('已 1 分 35 秒'));
      expect(t, contains('1 秒前，14 颗星，误差 3.4 米'));
      expect(t, contains('比卫星时间慢 41 天'));
      expect(t, isNot(contains('null')));
    });
  });
}
