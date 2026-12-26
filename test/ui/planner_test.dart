import 'dart:convert';

import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/ai/ai_service.dart';
import 'package:explore_journal/services/ai/trip_plan.dart';
import 'package:explore_journal/services/geo/geocoding_service.dart';
import 'package:explore_journal/services/geo/learned_regions.dart';
import 'package:explore_journal/services/location/location_service.dart';
import 'package:explore_journal/ui/ai_planner/ai_planner_screen.dart';
import 'package:explore_journal/ui/ai_planner/trip_card.dart';
import 'package:explore_journal/ui/companion/chat_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/fake_ai.dart';
import '../support/screens.dart';

class _Here extends LocationService {
  _Here(this.delay) : super(isGcj02: () => false);
  final Duration delay;
  @override
  Future<Position?> currentOnce({bool ask = true}) async {
    await Future<void>.delayed(delay);
    return Position(
        latitude: 30.66,
        longitude: 104.06,
        timestamp: DateTime(2026),
        accuracy: 5,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 0,
        speedAccuracy: 0);
  }
}

class _Names extends GeocodingService {
  _Names() : super(const AppSettings(), LearnedRegionsStore());
  @override
  Future<GeocodeResult> resolve(double lat, double lng,
          {bool ask = true}) async =>
      const GeocodeResult(
          country: '中国', province: '四川', city: '成都', source: 'cache');
}

const _screens = {...screens, '手机横屏': Size(852, 393)};

/// 正文够长，逼着列表滚动；后面跟着要画的路线。
final _plan = '${[
  for (final h in ['目的地', '行程概览', '逐日安排', '预算拆解'])
    '## $h\n${'都江堰和青城山，早去早回，人少好拍照。' * 6}\n\n- 南桥\n- 青城后山\n',
].join('\n')}\n```json\n${jsonEncode({
      'destination': '都江堰',
      'origin': {'name': '成都', 'lat': 30.657, 'lng': 104.066},
      'days': [
        {
          'pois': [
            {'name': '南桥', 'lat': 30.998, 'lng': 103.617, 'type': '景点'},
            {'name': '钟鸭子', 'lat': 30.991, 'lng': 103.622, 'type': '餐饮'},
          ]
        }
      ],
      'totalKm': 150,
      'walkingKm': 9.5,
    })}\n```';

void main() {
  late AppDb db;
  late ScriptedAi ai;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
    ai = ScriptedAi();
  });
  tearDown(() => db.close());

  Future<ProviderContainer> open(WidgetTester tester, Size size,
      {Duration locating = Duration.zero}) async {
    FlutterSecureStorage.setMockInitialValues({});
    final container = await openPage(tester, size, const AiPlannerScreen(),
        db: db,
        overrides: [
          aiServiceProvider.overrideWithValue(ai),
          locationServiceProvider.overrideWithValue(_Here(locating)),
          geocodingServiceProvider.overrideWithValue(_Names()),
        ]);
    await container
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(aiApiKey: 'k'));
    await settle(tester, 3);
    return container;
  }

  Future<void> start(WidgetTester tester) async {
    await tester.tap(find.text('生成方案'));
    await settle(tester, 3);
  }

  Finder bubble(String text) => find.descendant(
      of: find.byType(ChatView), matching: find.textContaining(text));

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    testWidgets('$name：条件、写到一半、写好、历史都不溢出，按钮够大', (tester) async {
      final container = await open(tester, size);
      final book = container.read(tripBookProvider);
      Future<void> bigEnough() =>
          expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      expect(find.text('成都'), findsOneWidget, reason: '出发地填好了现在的城市');
      expect(find.text('生成方案'), findsOneWidget);
      await bigEnough();

      await start(tester);
      expect(ai.asked.single.last['content'], contains('从成都出发'));
      ai.say(_plan.substring(0, _plan.indexOf('```') + 30));
      await settle(tester);
      expect(find.textContaining('正在把路线画到地图上'), findsOneWidget);
      expect(find.textContaining('destination'), findsNothing);

      ai.say(_plan.substring(_plan.indexOf('```') + 30));
      await ai.done();
      await settle(tester);
      expect(find.byType(TripCard), findsOneWidget);
      expect(find.textContaining('全程约 150 km'), findsOneWidget);
      expect(find.textContaining('destination'), findsNothing);
      await bigEnough();
      expect(book.active.title, '都江堰 · 成都出发 · 3 天 · 2 人');

      await tester.tap(find.byTooltip('以前的规划'));
      await settle(tester);
      expect(find.text(book.active.title), findsOneWidget);
      await bigEnough();
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });

    testWidgets('$name：弹出键盘还看得见输入框和「生成方案」', (tester) async {
      await open(tester, size);
      tester.view.viewInsets = FakeViewPadding(bottom: size.height * .5);
      addTearDown(tester.view.resetViewInsets);
      await settle(tester);
      expect(tester.getRect(find.text('生成方案')).bottom,
          lessThanOrEqualTo(size.height * .5));
      await start(tester);
      ai.say('好');
      await settle(tester);
      expect(tester.getRect(find.byType(ChatInput)).bottom,
          lessThanOrEqualTo(size.height * .5));
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });
  }

  testWidgets('生成中离开：接着写，写完存好；回来就在，还能接着问', (tester) async {
    final container = await open(tester, const Size(1368, 540));
    final book = container.read(tripBookProvider);
    await start(tester);
    ai.say('## 目的地\n都江');
    await settle(tester);
    await tester.pageBack();
    await settle(tester);
    expect(find.byType(AiPlannerScreen), findsNothing);
    expect(book.busy, isTrue);
    ai.say(_plan.substring('## 目的地\n都江'.length));
    await ai.done();
    await settle(tester);

    final stored = await container.read(plannerHistoryProvider).load();
    expect(stored.single.title, startsWith('都江堰'));
    expect(stored.single.messages.last.text, contains('walkingKm'));
    expect(stored.single.messages.last.problem, isNull);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  testWidgets('生成中点开以前的：正在写的停下、写了多少留多少，不会写进别的方案', (tester) async {
    SharedPreferences.setMockInitialValues({
      'planner_history_v1': jsonEncode([
        {
          'id': 'old',
          'updatedAt':
              DateTime.now().subtract(const Duration(days: 2)).toIso8601String(),
          'title': '去年秋天',
          'messages': [
            {'role': 'system', 'content': '格式要求'},
            {'role': 'user', 'content': '去哪'},
            {'role': 'assistant', 'content': '去九寨沟'},
          ],
        }
      ]),
    });
    final container = await open(tester, const Size(1368, 540));
    final book = container.read(tripBookProvider);
    expect(bubble('去九寨沟'), findsOneWidget, reason: '打开就接着上回');

    await start(tester);
    final writing = book.active;
    expect(writing.id, isNot('old'));
    ai.say('## 都江');
    await settle(tester);
    await tester.tap(find.byTooltip('以前的规划'));
    await settle(tester);
    await tester.tap(find.text('去年秋天'));
    await settle(tester);

    expect(book.active.id, 'old');
    expect(bubble('去九寨沟'), findsOneWidget);
    expect(bubble('都江'), findsNothing);
    expect(writing.busy, isFalse);
    expect(writing.messages.last.text, '## 都江');
    expect(writing.messages.last.problem, '已停止');
    final stored = {
      for (final s in await container.read(plannerHistoryProvider).load())
        s.id: s.messages.length
    };
    expect(stored, {'old': 2, writing.id: 2});
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  testWidgets('停下再生成：旧的那份留在历史里，新的另起一份', (tester) async {
    final container = await open(tester, const Size(1368, 540));
    final book = container.read(tripBookProvider);
    await start(tester);
    ai.say('第一份');
    await settle(tester);
    expect(find.text('生成方案'), findsNothing, reason: '正在写，先停下才能再来');
    await tester.tap(find.text('停下'));
    await settle(tester);
    expect(bubble('已停止'), findsOneWidget);
    expect(find.text('接着说'), findsOneWidget);

    await start(tester);
    ai.say('第二份');
    await ai.done();
    await settle(tester);
    expect(bubble('第二份'), findsOneWidget);
    expect(bubble('第一份'), findsNothing);
    expect([for (final s in book.sessions) s.messages.last.text],
        ['第二份', '第一份']);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  testWidgets('窄屏一次看一样：写好的方案、换条件、再回来', (tester) async {
    await open(tester, const Size(393, 852));
    expect(find.byType(ChatView), findsNothing);
    await start(tester);
    ai.say('去海边');
    await ai.done();
    await settle(tester);
    expect(find.byType(TripForm), findsNothing);
    await tester.tap(find.byTooltip('换个条件，再写一份'));
    await settle(tester);
    expect(find.byType(TripForm), findsOneWidget);
    expect(find.byType(ChatView), findsNothing);
    await tester.tap(find.text('看方案'));
    await settle(tester);
    expect(bubble('去海边'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  testWidgets('出错说清原因、能重试；没填密钥先带去设置', (tester) async {
    final container = await open(tester, const Size(1368, 540));
    await start(tester);
    await ai.done(const AiException('账户余额不足，或者免费额度用完了'));
    // 取消一条流要等一下真的事件循环，假时钟推不动它。
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await settle(tester);
    expect(bubble('账户余额不足'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await settle(tester, 3);
    ai.say('这回好了');
    await ai.done();
    await settle(tester);
    expect(bubble('这回好了'), findsOneWidget);
    expect(bubble('账户余额不足'), findsNothing);

    await container
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(aiApiKey: ''));
    await settle(tester, 3);
    expect(find.text('先去配置 AI 服务'), findsOneWidget);
    expect(find.text('生成方案'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  testWidgets('定位慢：等的时候自己填了出发地，定到了也不盖掉', (tester) async {
    final container = await open(tester, const Size(1368, 540),
        locating: const Duration(seconds: 5));
    expect(find.text('正在定位…'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, '从哪出发'), '重庆');
    await settle(tester, 60);
    expect(find.text('重庆'), findsOneWidget);
    expect(container.read(tripBookProvider).request.origin, '重庆');
    // 点了定位就是要换成现在的。
    await tester.tap(find.byTooltip('用现在的位置'));
    await settle(tester, 60);
    expect(find.text('成都'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  test('条件关掉页面还在', () {
    final book = TripBook(
        ai: ScriptedAi(),
        settingsOf: () => const AppSettings(),
        history: MemoryHistory());
    book.request.days = '5';
    expect(book.request.prompt, contains('5 天'));
    book.dispose();
  });
}
