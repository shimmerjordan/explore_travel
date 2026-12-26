import 'dart:math' as math;

import 'package:explore_journal/core/geo_math.dart' as geo;
import 'package:explore_journal/services/geo/coord_converter.dart';
import 'package:explore_journal/services/location/car_track.dart';
import 'package:explore_journal/services/location/gps_fix.dart';
import 'package:flutter_test/flutter_test.dart';

/// 虚构的一段路，以米为单位从原点往东、往北走。
const _lat0 = 30.0, _lng0 = 100.0;
final _boot = DateTime.utc(2026, 12, 25, 8).millisecondsSinceEpoch;

GpsFix _fix(
  double sec, {
  double east = 0,
  double north = 0,
  double? speed,
  double? heading,
  double? accuracy = 5,
  int? boot,
  int? systemBoot,
  int sleptMs = 0,
  int upMs = 3600 * 1000, // 开始记的时候已经开机多久
}) =>
    GpsFix(
      lat: _lat0 + north / 111320,
      lng: _lng0 + east / (111320 * math.cos(_lat0 * math.pi / 180)),
      timeMs: (boot ?? _boot) + (sec * 1000).round(),
      elapsedMs: upMs + (sec * 1000).round(),
      systemBootMs: (systemBoot ?? _boot) - upMs,
      sleptMs: sleptMs,
      accuracy: accuracy,
      speed: speed,
      heading: heading,
    );

double _mileage(List<Map<String, dynamic>> pts) {
  var sum = 0.0;
  for (var i = 1; i < pts.length; i++) {
    if (pts[i]['brk'] == true) continue;
    sum += geo.haversineMeters(pts[i - 1]['lat'] as double,
        pts[i - 1]['lng'] as double, pts[i]['lat'] as double, pts[i]['lng'] as double);
  }
  return sum;
}

Map<String, dynamic> _asMap(
        ({double lat, double lng, double? accuracy, int timeMs}) p) =>
    {'lat': p.lat, 'lng': p.lng};

double _east(Map<String, dynamic> p) =>
    ((p['lng'] as double) - _lng0) * 111320 * math.cos(_lat0 * math.pi / 180);

void main() {
  group('开车', () {
    test('一秒一个点，直路上约五秒存一个，里程不丢', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 300; s++)
          ...t.add(_fix(s.toDouble(), east: s * 10.0, speed: 10, heading: 90)),
      ];
      expect(out.length, inInclusiveRange(55, 70));
      expect(_mileage(out), closeTo(3000, 60));
      expect(out.any((p) => p['brk'] == true), isFalse);
      expect(out.first['heading'], 90);
      expect(t.rejected, 0);
    });

    test('两小时高速（144 km/h）从头到尾不断、不挡', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 7200; s++)
          ...t.add(_fix(s.toDouble(), east: s * 40.0, speed: 40, heading: 90)),
      ];
      expect(_mileage(out), closeTo(288000, 500));
      expect(t.rejected, 0);
    });

    test('拐弯时加密', () {
      final t = CarTrack();
      final out = <Map<String, dynamic>>[];
      // 半径 20 米的 90 度弯，每秒 8 米：约 4 秒转完。
      for (var s = 0; s <= 10; s++) {
        out.addAll(t.add(_fix(s.toDouble(), east: s * 8.0, speed: 8, heading: 90)));
      }
      final before = out.length;
      for (var i = 1; i <= 4; i++) {
        final a = i * math.pi / 8;
        out.addAll(t.add(_fix(10.0 + i,
            east: 80 + 20 * math.sin(a),
            north: 20 * (1 - math.cos(a)),
            speed: 8,
            heading: 90 - a * 180 / math.pi)));
      }
      // 同样四秒，直路上一个都不会多存。
      expect(out.length - before, greaterThanOrEqualTo(2));
    });

    test('设备不给速度和方向，由相邻点推算', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 60; s++)
          ...t.add(_fix(s.toDouble(), north: s * 15.0)),
      ];
      expect(out.last['speed'] as double, closeTo(15, 0.5));
      expect(out.last['heading'] as double, closeTo(0, 1));
      expect(_mileage(out), closeTo(900, 80));
    });

    test('设备一直报速度 0，明明在动也不会当成停车', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 60; s++)
          ...t.add(_fix(s.toDouble(), east: s * 15.0, speed: 0, heading: 0)),
      ];
      expect(t.parked, isFalse);
      expect(out.last['speed'] as double, closeTo(15, 0.5));
      expect(_mileage(out), closeTo(900, 80));
    });

    test('只在刚定上位时报过一次速度、之后一直报零：开起来不会当成停着', () {
      final t = CarTrack()..add(_fix(0, speed: 29));
      for (var s = 1; s <= 30; s++) {
        t.add(_fix(s.toDouble(), speed: 0));
      }
      expect(t.parked, isTrue);
      final out = <Map<String, dynamic>>[];
      for (var s = 31; s <= 90; s++) {
        out.addAll(t.add(_fix(s.toDouble(), east: (s - 30) * 15.0, speed: 0)));
        if (s > 36) expect(t.parked, isFalse, reason: '第 $s 秒');
      }
      expect(out.last['speed'], closeTo(15, 1));
      expect(_mileage(out), greaterThan(800));
    });
  });

  group('跳点', () {
    test('飞出去几秒又回来：一个都不记', () {
      final t = CarTrack();
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 60; s++) {
        final jump = s >= 30 && s < 36;
        out.addAll(t.add(_fix(s.toDouble(),
            east: s * 10.0, north: jump ? 3000 : 0, speed: 10, heading: 90)));
      }
      expect(out.every((p) => ((p['lat'] as double) - _lat0).abs() < 1e-4), isTrue);
      expect(t.rejected, 6);
      expect(_mileage(out), closeTo(600, 60));
    });

    test('精度永远报 1 米也照样挡得住', () {
      final t = CarTrack();
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 40; s++) {
        out.addAll(t.add(_fix(s.toDouble(),
            east: s == 25 ? 2000 : s * 10.0,
            speed: 10,
            heading: 90,
            accuracy: 1)));
      }
      expect(out.map(_east).reduce(math.max), lessThan(420));
      expect(out.last['accuracy'], isNull, reason: '一字不差的精度当没说');
    });

    test('精度永远报 9999 也不会把点全扔了', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 60; s++)
          ...t.add(_fix(s.toDouble(), east: s * 10.0, speed: 10, heading: 90, accuracy: 9999)),
      ];
      expect(out.where((p) => p['accuracy'] == null).length, greaterThan(8));
    });

    test('真的换了地方（十秒都这么说）：从新位置接着记，但不连线', () {
      final t = CarTrack();
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 80; s++) {
        out.addAll(t.add(_fix(s.toDouble(),
            east: s * 10.0 + (s >= 40 ? 5000 : 0), speed: 10, heading: 90)));
      }
      final cuts = [for (final p in out) if (p['brk'] == true) p];
      expect(cuts, hasLength(1));
      expect(_east(cuts.single), greaterThan(5000));
      expect(_mileage(out), lessThan(900));
    });
  });

  test('隧道里没有点，出来后接着记，头一个歪点不算', () {
    final t = CarTrack();
    final out = <Map<String, dynamic>>[];
    for (var s = 0; s <= 30; s++) {
      out.addAll(t.add(_fix(s.toDouble(), east: s * 20.0, speed: 20, heading: 90)));
    }
    final before = out.length;
    // 隧道 60 秒，出口第一个点歪了 800 米。
    out.addAll(t.add(_fix(90, east: 1800, north: 800, speed: 20, heading: 90)));
    for (var s = 91; s <= 120; s++) {
      out.addAll(t.add(_fix(s.toDouble(), east: s * 20.0, speed: 20, heading: 90)));
    }
    final after = out.sublist(before);
    expect(after, isNotEmpty);
    expect(after.every((p) => ((p['lat'] as double) - _lat0).abs() < 1e-4), isTrue);
    expect(after.first['brk'], isNull, reason: '开得到的距离，要不要连由统一的断开规则定');
  });

  group('停车', () {
    test('十分钟抖动不长里程，但隔一会儿仍报原地', () {
      final t = CarTrack();
      final rnd = math.Random(7);
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 30; s++) {
        out.addAll(t.add(_fix(s.toDouble(), east: s * 10.0, speed: 10, heading: 90)));
      }
      final driven = _mileage(out);
      for (var s = 31; s <= 630; s++) {
        out.addAll(t.add(_fix(s.toDouble(),
            east: 300 + rnd.nextDouble() * 16 - 8,
            north: rnd.nextDouble() * 16 - 8,
            speed: s.isEven ? 0 : 0.1)));
      }
      expect(t.parked, isTrue);
      expect(_mileage(out) - driven, lessThan(40));
      final idle = out.where((p) => (p['timeMs'] as int) > _boot + 60000).toList();
      expect(idle.length, inInclusiveRange(8, 11));
      // 起步后马上接着记。
      for (var s = 631; s <= 640; s++) {
        out.addAll(t.add(_fix(s.toDouble(),
            east: 300 + (s - 630) * 6.0, speed: 6, heading: 90)));
      }
      expect(t.parked, isFalse);
      expect(_east(out.last), greaterThan(330));
    });

    test('设备不给速度、位置每秒乱跳六七米，抖动同样不长里程', () {
      final t = CarTrack();
      final rnd = math.Random(3);
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 600; s++) {
        out.addAll(t.add(_fix(s.toDouble(),
            east: rnd.nextDouble() * 14 - 7, north: rnd.nextDouble() * 14 - 7)));
      }
      expect(_mileage(out), lessThan(80));
    });
  });

  group('睡眠与时间', () {
    test('睡醒后重新起一段', () {
      final t = CarTrack();
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 30; s++) {
        out.addAll(t.add(_fix(s.toDouble(), east: s * 10.0, speed: 10, heading: 90)));
      }
      // 睡了五分钟，醒来在 400 米外。
      for (var s = 330; s <= 360; s++) {
        out.addAll(t.add(_fix(s.toDouble(),
            east: 700 + (s - 330) * 10.0, speed: 10, heading: 90, sleptMs: 298000)));
      }
      expect(t.sleeps, 1);
      final cuts = [for (final p in out) if (p['brk'] == true) p];
      expect(cuts, hasLength(1));
      expect(_east(cuts.single), closeTo(700, 1));
    });

    test('睡前最后那个定位睡醒才送到，或者又送来一遍：它还算睡前的，断在它后面', () {
      for (final late in [31, 30]) {
        final t = CarTrack();
        List<Map<String, dynamic>> at(int s, double east, {int sleptMs = 0}) =>
            t.add(_fix(s.toDouble(),
                east: east, speed: 10, heading: 90, sleptMs: sleptMs));
        final out = [
          for (var s = 0; s <= 30; s++) ...at(s, s * 10.0),
          ...at(late, late * 10.0, sleptMs: 298000),
          for (var s = 330; s <= 360; s++)
            ...at(s, 700 + (s - 330) * 10.0, sleptMs: 298000),
        ];
        final cuts = [for (final p in out) if (p['brk'] == true) p];
        expect(cuts, hasLength(1), reason: '第 $late 秒的');
        expect(_east(cuts.single), closeTo(700, 1), reason: '第 $late 秒的');
      }
    });

    test('熄火断电又上电：刚开机的头一个点不和断电前连成直线', () {
      List<Map<String, dynamic>> drive(int upMs) {
        final t = CarTrack();
        return [
          for (var s = 0; s <= 20; s++)
            ...t.add(_fix(s.toDouble(),
                east: s * 10.0, speed: 10, heading: 90, upMs: upMs)),
        ];
      }

      final out = drive(70 * 1000); // 开机七十秒才定上位
      expect(out.first['brk'], isTrue);
      expect(out.skip(1).any((p) => p['brk'] == true), isFalse);
      // 开机很久了，只是录制服务重启：该接上就接上。
      expect(drive(3600 * 1000).any((p) => p['brk'] == true), isFalse);
    });

    test('开机计时走久了比卫星慢几秒：跟上它，不断开', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 120; s++)
          ...t.add(_fix(s.toDouble(),
              east: s * 10.0,
              speed: 10,
              heading: 90,
              boot: s < 60 ? _boot : _boot + 2500)),
      ];
      expect(out.any((p) => p['brk'] == true), isFalse);
      expect(out.last['timeMs'], greaterThan(_boot + 118000));
      expect(_mileage(out), closeTo(1200, 60));
    });

    test('系统钟还没校、定位时间拿它充数：校好以后把前面的点补成正确时间', () {
      final t = CarTrack();
      final old = DateTime.utc(2019).millisecondsSinceEpoch;
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 60; s++) {
        final b = s < 20 ? old : _boot;
        out.addAll(t.add(_fix(s.toDouble(),
            east: s * 10.0, speed: 10, heading: 90, boot: b, systemBoot: b)));
        if (s < 20) expect(out, isEmpty, reason: '时间没定下来之前先留着');
      }
      expect(out.first['timeMs'], _boot);
      expect(_mileage(out), closeTo(600, 60), reason: '头二十秒的路没丢');
    });

    test('系统钟不对但卫星时间是对的：听卫星的', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 60; s++)
          ...t.add(_fix(s.toDouble(),
              east: s * 10.0,
              speed: 10,
              heading: 90,
              systemBoot: _boot - const Duration(days: 40).inMilliseconds)),
      ];
      expect(out.first['timeMs'], _boot);
      expect(out.last['timeMs'], greaterThan(_boot + 50000));
    });

    test('卫星时间早了二十年（周数翻转）：用系统钟', () {
      final t = CarTrack();
      final out = [
        for (var s = 0; s <= 60; s++)
          ...t.add(_fix(s.toDouble(),
              east: s * 10.0,
              speed: 10,
              heading: 90,
              boot: _boot - const Duration(days: 7 * 1024).inMilliseconds)),
      ];
      expect(out.first['timeMs'], _boot);
    });

    test('途中校时往回拨了 90 秒：时间不倒流，也不断开', () {
      final t = CarTrack();
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 120; s++) {
        final b = s < 60 ? _boot + 90000 : _boot;
        out.addAll(t.add(_fix(s.toDouble(),
            east: s * 10.0, speed: 10, heading: 90, boot: b, systemBoot: b)));
      }
      for (var i = 1; i < out.length; i++) {
        expect(out[i]['timeMs'] as int, greaterThan(out[i - 1]['timeMs'] as int));
      }
      expect(out.any((p) => p['brk'] == true), isFalse);
      expect(_mileage(out), closeTo(1200, 60));
    });

    test('日期错了好几天后被校正：换到正确日期并断开', () {
      final t = CarTrack();
      final wrong = _boot + const Duration(days: 9).inMilliseconds;
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 120; s++) {
        final b = s < 60 ? wrong : _boot;
        out.addAll(t.add(_fix(s.toDouble(),
            east: s * 10.0, speed: 10, heading: 90, boot: b, systemBoot: b)));
      }
      expect(out.last['timeMs'], inInclusiveRange(_boot, _boot + 121000));
      expect(out.where((p) => p['brk'] == true), hasLength(1));
    });

    test('定位时间一直是 0：靠系统钟，不会记到 1970 年', () {
      final t = CarTrack();
      final out = <Map<String, dynamic>>[];
      for (var s = 0; s <= 90; s++) {
        out.addAll(t.add(_fix(s.toDouble(),
            east: s * 10.0, speed: 10, heading: 90, boot: -s * 1000)));
      }
      expect(out, isNotEmpty);
      expect(out.every((p) => (p['timeMs'] as int) >= _boot), isTrue);
    });

    test('同一个点重复送来、乱序送来都不算', () {
      final t = CarTrack();
      for (var s = 0; s <= 10; s++) {
        t.add(_fix(s.toDouble(), east: s * 10.0, speed: 10, heading: 90));
      }
      expect(t.add(_fix(10, east: 100, speed: 10, heading: 90)), isEmpty);
      expect(t.add(_fix(4, east: 40, speed: 10, heading: 90)), isEmpty);
    });
  });

  test('没记下来的点也说得出车在哪儿：直路跟着走，停车不抖，跳点不给', () {
    final t = CarTrack();
    var recorded = 0;
    for (var s = 0; s <= 20; s++) {
      final f = _fix(s.toDouble(), east: s * 15.0, speed: 15, heading: 90);
      recorded += t.add(f).length;
      if (s >= 3) expect(_east(_asMap(t.placed(f)!)), closeTo(s * 15.0, 0.5));
      if (s == 20) {
        expect(t.placed(f)!.accuracy, 5, reason: '精度一字不差时不信它，但不能显示成没信号');
      }
    }
    expect(recorded, lessThan(8));

    final jump = _fix(21, east: 315, north: 3000, speed: 15, heading: 90);
    t.add(jump);
    expect(t.placed(jump), isNull);

    for (var s = 22; s <= 40; s++) {
      t.add(_fix(s.toDouble(), east: 315, speed: 0));
    }
    final still = _fix(41, east: 321, north: 6, speed: 0);
    t.add(still);
    expect(_east(_asMap(t.placed(still)!)), closeTo(315, 0.5));
  });

  test('设备给的是火星坐标时换算回来', () {
    final g = CoordConverter.wgs84ToGcj02(39.9, 116.4);
    final t = CarTrack(gcj02: true);
    final out = [
      for (var s = 0; s < 5; s++)
        ...t.add(GpsFix(
            lat: g.lat,
            lng: g.lng,
            timeMs: _boot + s * 1000,
            elapsedMs: s * 1000,
            systemBootMs: _boot)),
    ];
    expect(out.first['lat'] as double, closeTo(39.9, 1e-5));
    expect(out.first['lng'] as double, closeTo(116.4, 1e-5));
  });
}
