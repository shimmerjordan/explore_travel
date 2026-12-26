import 'package:explore_journal/services/ai/trip_plan.dart';
import 'package:flutter_test/flutter_test.dart';

const _json = '''
{
  "destination": "都江堰",
  "origin": {"name": "成都", "lat": 30.657, "lng": 104.066},
  "days": [
    {"day": 1, "pois": [
      {"name": "南桥", "lat": 30.998, "lng": 103.617, "type": "景点"},
      {"name": "钟鸭子", "lat": 30.991, "lng": 103.622, "type": "餐饮"}
    ]},
    {"day": 2, "pois": [
      {"name": "青城山", "lat": 30.906, "lng": 103.571, "type": "景点"}
    ]}
  ],
  "totalKm": 150,
  "walkingKm": 9.5
}''';
const _text = '## 目的地\n去都江堰。\n\n```json\n$_json\n```\n玩得开心';

void main() {
  test('正文给人看，JSON 变成行程，出发地排第一', () {
    final (:prose, :plan, :drawing) = splitTripReply(_text);
    expect(prose, '## 目的地\n去都江堰。\n\n\n玩得开心');
    expect(drawing, isFalse);
    expect(plan!.destination, '都江堰');
    expect([for (final s in plan.stops) s.name], ['成都', '南桥', '钟鸭子', '青城山']);
    expect(plan.stops.first.type, '出发地');
    expect((plan.totalKm, plan.walkingKm), (150.0, 9.5));
  });

  test('写到任何一个字都不露出 JSON，也不报错', () {
    final fence = _text.indexOf('```');
    for (var i = 0; i <= _text.length; i++) {
      final got = splitTripReply(_text.substring(0, i), streaming: true);
      expect(got.prose, isNot(contains('"')), reason: '写到第 $i 个字');
      expect(got.prose, isNot(contains('{')), reason: '写到第 $i 个字');
      if (i > fence + 3 && i < _text.lastIndexOf('```')) {
        expect(got.drawing, isTrue, reason: '写到第 $i 个字');
      }
    }
  });

  test('断在半路：正文照常，救回写完整的那几个地点', () {
    final cut = _text.substring(0, _text.indexOf('"name": "青城山"') + 20);
    final (:prose, :plan, :drawing) = splitTripReply(cut);
    expect(prose, '## 目的地\n去都江堰。');
    expect(drawing, isFalse);
    expect([for (final s in plan!.stops) s.name], ['成都', '南桥', '钟鸭子']);
    expect(plan.totalKm, 0);
  });

  test('断在哪都不抛错；一个地点都没写完就当没有行程', () {
    for (var i = 0; i <= _text.length; i++) {
      splitTripReply(_text.substring(0, i));
    }
    expect(
        splitTripReply(_text.substring(0, _text.indexOf('"days"'))).plan, isNull);
  });

  test('多写的逗号、缺坐标、坐标超出范围', () {
    final plan = TripPlan.parse('''
{"destination": "X", "days": [{"pois": [
  {"name": "没有坐标"},
  {"name": "坐标离谱", "lat": 300, "lng": 1},
  {"name": "零零", "lat": 0, "lng": 0},
  {"name": "好的", "lat": 30, "lng": 104,},
],}]}''');
    expect([for (final s in plan!.stops) s.name], ['好的']);
    expect(plan.stops.single.type, '景点');
  });

  test('没有代码块、不是 JSON、别的语言的代码块', () {
    expect(splitTripReply('随便聊聊').plan, isNull);
    expect(splitTripReply('随便聊聊').prose, '随便聊聊');
    expect(splitTripReply('```json\n{坏的\n```').plan, isNull);
    expect(splitTripReply('```\n打包清单\n```').prose, contains('打包清单'));
    expect(TripPlan.parse('[1, 2]'), isNull);
    expect(TripPlan.parse('{"days": "没有"}'), isNull);
  });

  test('条件空着也说得通', () {
    final r = TripRequest();
    expect(r.title, '3 天 · 2 人');
    expect(r.prompt, startsWith('预算 3000 元，3 天，2 人（朋友），体力：一般。\n想法：'));
    r
      ..origin = '成都'
      ..budget = ''
      ..days = ''
      ..people = ''
      ..wishes = '';
    expect(r.title, '成都出发');
    expect(r.prompt, startsWith('预算不限，从成都出发，天数你来定，朋友，体力：一般。\n请推荐'));
  });

  test('走路十公里：两小时、约 1.3 万步', () {
    final w = walkingEffort(10);
    expect((w.time, w.steps), (const Duration(hours: 2), 13160));
    expect(w.kcal, closeTo(478, 5));
  });
}
