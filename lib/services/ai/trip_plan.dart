import 'dart:convert';

import 'package:latlong2/latlong.dart';

import 'chat_book.dart';

/// 规划的条件。
class TripRequest {
  String budget = '3000', days = '3', people = '2';
  String origin = '';
  String company = '朋友', stamina = '一般';
  String wishes = '自然风景，人少，能拍照';

  static const companies = ['一个人', '情侣', '带孩子', '带父母', '朋友'];
  static const staminas = ['很好', '一般', '容易累、有伤病'];

  String get title => [
        if (origin.isNotEmpty) '$origin出发',
        if (days.isNotEmpty) '$days 天',
        if (people.isNotEmpty) '$people 人',
      ].join(' · ');

  String get prompt => [
        '${[
          budget.isEmpty ? '预算不限' : '预算 $budget 元',
          if (origin.isNotEmpty) '从$origin出发',
          days.isEmpty ? '天数你来定' : '$days 天',
          people.isEmpty ? company : '$people 人（$company）',
          '体力：$stamina',
        ].join('，')}。',
        if (wishes.isNotEmpty) '想法：$wishes。',
        '请推荐一个目的地，给出详细方案。',
      ].join('\n');
}

/// 行程规划的对话。与旅伴分开一摞：规划随备份和同步走、只留 30 天，旅伴的闲聊只在本机。
class TripBook extends ChatBook {
  TripBook(
      {required super.ai, required super.settingsOf, required super.history})
      // 正文六百字加上每个地点的坐标，两三千字才写得完。
      : super(maxTokens: 4096);

  /// 上次填的条件，关掉页面再开不用重填。
  final request = TripRequest();

  /// 按 [request] 写一份方案。每次另起一段，以前的留在历史里。
  Future<void> plan() async {
    open();
    final session = active, title = request.title;
    final reply = await send(request.prompt, title: title);
    final to = splitTripReply(reply?.text ?? '').plan?.destination ?? '';
    if (to.isEmpty) return;
    // 去哪是写完才知道的，历史里先看见它。
    session.title = '$to · $title';
    await save(session);
  }

  @override
  String systemPrompt() => '''
你是旅行规划助手。根据用户给的条件，写一份具体可行的中文 Markdown 旅行方案。

要求：
- 用 ## 二级标题分成「目的地」「行程概览」「逐日安排」「预算拆解」四部分
- 整体 600 字左右，简洁、能照着走
- 不寒暄、不重复用户的条件、不插图片

正文写完后，结尾必须附一段 ```json 代码块：
```json
{
  "destination": "目的地",
  "origin": {"name": "出发地", "lat": 30.65, "lng": 104.07},
  "days": [
    {"day": 1, "pois": [
      {"name": "景点 A", "lat": 30.66, "lng": 104.06, "type": "景点"},
      {"name": "餐馆 B", "lat": 30.67, "lng": 104.08, "type": "餐饮"}
    ]}
  ],
  "totalKm": 35.2,
  "walkingKm": 8.5
}
```
- 每个地点都给经纬度，近似值就行，小数点后 3 位
- type 只能是：景点 / 餐饮 / 住宿 / 交通
- totalKm 是全程，walkingKm 是其中走路的部分
- JSON 里不写注释

用户追问时只说变了的部分；只要有任何地点变动，就在结尾重新附上完整的 JSON。''';
}

/// 回复拆成给人看的正文，和画在地图上的行程。
///
/// JSON 永远不给人看：还在写的时候也不露出来，写坏了、没写完就当没有，能救回几天是几天。
({String prose, TripPlan? plan, bool drawing}) splitTripReply(String text,
    {bool streaming = false}) {
  final fence = RegExp(r'```(?:json)?\s*\{').firstMatch(text);
  if (fence == null) {
    // 围栏刚写出来，花括号还没跟上。
    final start = streaming ? RegExp(r'```(?:j\w*)?\s*$').firstMatch(text) : null;
    return (
      prose: (start == null ? text : text.substring(0, start.start)).trim(),
      plan: null,
      drawing: start != null,
    );
  }
  final open = fence.end - 1;
  final close = text.indexOf('```', open);
  final prose = '${text.substring(0, fence.start)}'
      '${close < 0 ? '' : text.substring(close + 3)}';
  if (close < 0 && streaming) {
    return (prose: prose.trim(), plan: null, drawing: true);
  }
  final json = text.substring(open, close < 0 ? text.length : close);
  return (prose: prose.trim(), plan: TripPlan.parse(json), drawing: false);
}

class TripPlan {
  TripPlan({
    required this.destination,
    required this.stops,
    required this.totalKm,
    required this.walkingKm,
  });

  final String destination;

  /// 按先后排好的地点，有出发地的话它排第一。
  final List<TripStop> stops;

  /// 全程、其中步行的公里数，都是模型估的。
  final double totalKm, walkingKm;

  /// 除了出发地一个地点都没有，就当没有行程。
  static TripPlan? parse(String json) {
    Object? data;
    try {
      data = jsonDecode(json);
    } on FormatException {
      try {
        data = jsonDecode(_mended(json));
      } on FormatException {
        return null;
      }
    }
    if (data is! Map) return null;
    final origin = TripStop.parse(data['origin'], '出发地');
    final stops = [
      if (origin != null) origin,
      if (data['days'] case final List days)
        for (final day in days)
          if (day case {'pois': final List pois})
            for (final poi in pois)
              if (TripStop.parse(poi, '景点') case final stop?) stop,
    ];
    if (stops.length == (origin == null ? 0 : 1)) return null;
    double km(Object? v) => v is num ? v.toDouble() : 0;
    return TripPlan(
      destination: '${data['destination'] ?? ''}',
      stops: stops,
      totalKm: km(data['totalKm']),
      walkingKm: km(data['walkingKm']),
    );
  }

  /// 写到一半的 JSON：退回到最后一个写完整的地点，把没合上的括号补齐；多写的逗号去掉。
  static String _mended(String json) {
    final end = json.lastIndexOf('}') + 1;
    final open = <String>[];
    var quoted = false;
    for (var i = 0; i < end; i++) {
      final c = json[i];
      if (c == '"' && (i == 0 || json[i - 1] != r'\')) quoted = !quoted;
      if (quoted) continue;
      if (c == '{') open.add('}');
      if (c == '[') open.add(']');
      if ((c == '}' || c == ']') && open.isNotEmpty) open.removeLast();
    }
    return '${json.substring(0, end)}${open.reversed.join()}'
        .replaceAllMapped(RegExp(r',(\s*[\]}])'), (m) => m[1]!);
  }
}

class TripStop {
  const TripStop(this.name, this.at, this.type);

  final String name;
  final LatLng at;

  /// 景点 / 餐饮 / 住宿 / 交通 / 出发地。
  final String type;

  /// 模型给的坐标可能缺、可能超出范围，都不要。
  static TripStop? parse(Object? data, String type) {
    if (data case {'lat': final num lat, 'lng': final num lng}
        when lat.abs() <= 90 && lng.abs() <= 180 && (lat != 0 || lng != 0)) {
      return TripStop('${data['name'] ?? ''}',
          LatLng(lat.toDouble(), lng.toDouble()), '${data['type'] ?? type}');
    }
    return null;
  }
}

/// 按中等步速（每小时 5 公里、步幅 0.76 米、体重 65 公斤）估走路的消耗。
({int kcal, int steps, Duration time}) walkingEffort(double km) {
  final minutes = km / 5 * 60;
  return (
    kcal: (3.5 * 3.5 * 65 / 200 * minutes).round(),
    steps: (km * 1316).round(),
    time: Duration(minutes: minutes.round()),
  );
}
