import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/ui/journal/journal_page.dart';
import 'package:explore_journal/ui/timeline/timeline_screen.dart';

const _screens = {
  '车机全屏': Size(1368, 540),
  '车机分屏': Size(950, 540),
  '车机分屏大': Size(681, 540),
  '车机分屏特大': Size(524, 415),
  '手机竖屏': Size(360, 740),
};

/// 收尾时拆掉页面，等数据库的监听停下来。
void screenTest(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      await body(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

/// 读到访时出一次错。
class _FlakyDb extends AppDb {
  _FlakyDb() : super.forTesting(NativeDatabase.memory());
  bool broken = false;

  @override
  Future<List<Visit>> visitsBetween(DateTime from, DateTime to,
          {bool includeDeleted = false, List<int>? layerIds}) =>
      broken
          ? Future.error(StateError('坏了'))
          : super.visitsBetween(from, to,
              includeDeleted: includeDeleted, layerIds: layerIds);
}

void main() {
  late _FlakyDb db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = _FlakyDb();
  });
  tearDown(() => db.close());

  Future<ProviderContainer> pump(WidgetTester tester,
      {Size size = const Size(360, 740), bool readOnly = false}) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    final router = GoRouter(initialLocation: '/timeline', routes: [
      GoRoute(path: '/', builder: (_, __) => const Scaffold(body: Text('地图页'))),
      GoRoute(path: '/timeline', builder: (_, __) => const TimelineScreen()),
    ]);
    await tester.pumpWidget(ProviderScope(overrides: [
      dbProvider.overrideWithValue(db),
      viewOnlyProvider.overrideWith((_) => readOnly),
    ], child: MaterialApp.router(routerConfig: router)));
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
        tester.element(find.byType(TimelineScreen)));
  }

  Future<void> tap(WidgetTester tester, Finder f) async {
    await tester.ensureVisible(f);
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  DateTime at(int day, int hour, [int minute = 0]) =>
      DateTime(2026, 8, day, hour, minute);

  /// 从 [from] 起一分钟一个点往东走，每步约 96 米。
  Future<void> walk(DateTime from, int minutes, {int layer = 1}) =>
      db.insertPoints([
        for (var m = 0; m <= minutes; m++)
          TrackPointsCompanion.insert(
            lat: 30,
            lng: 104 + m * 0.001,
            time: from.add(Duration(minutes: m)),
            layerId: layer,
          ),
      ]);

  Future<int> place(String name,
          {double lat = 30, int source = 0, String? city}) =>
      db.insertPlace(PlacesCompanion.insert(
          name: name,
          lat: lat,
          lng: 104,
          source: Value(source),
          city: Value(city),
          createdAt: at(1, 0)));

  Future<void> visit(DateTime from, DateTime to,
          {int? place, int layer = 1, int confidence = 80, double lat = 30}) =>
      db.insertVisits([
        VisitsCompanion.insert(
          placeId: Value(place),
          layerId: layer,
          startedAt: from,
          endedAt: to,
          lat: lat,
          lng: 104,
          radius: 50,
          pointCount: 20,
          confidence: Value(confidence),
          createdAt: at(1, 0),
        ),
      ]);

  Future<int> layer(String name) => db.insertLayer(TrackLayersCompanion.insert(
      name: name, colorValue: 0, createdAt: at(1, 0)));

  Future<void> note(String title, DateTime time) =>
      db.insertJournal(JournalEntriesCompanion.insert(
          time: time,
          lat: 30,
          lng: 104,
          title: title,
          richContent: const Value(''),
          layerId: 1));

  screenTest('打开就是最近有记录的那天，往回滑、点日期换一天', (tester) async {
    await walk(at(20, 9), 20);
    await note('只写了手账', at(18, 9));
    await pump(tester);
    expect(find.textContaining('8月20日 周四'), findsOneWidget);
    expect(find.text('1.9 km'), findsOneWidget);
    await tap(tester, find.bySemanticsLabel('8月18日 周二，有记录'));
    expect(find.textContaining('8月18日 周二'), findsOneWidget);
    expect(find.textContaining('只写了手账'), findsOneWidget);
    await tap(tester, find.bySemanticsLabel('8月19日 周三'));
    expect(find.text('这一天没有记录'), findsOneWidget);
  });

  screenTest('手机和车机各录一份：路程不清零也不翻倍，同一次停留只写一条', (tester) async {
    final car = await layer('自驾');
    final home = await place('家', source: 1);
    await visit(at(20, 6), at(20, 8), place: home);
    await visit(at(20, 6, 10), at(20, 7, 50), place: home, layer: car);
    await walk(at(20, 8), 30);
    await walk(at(20, 8, 0).add(const Duration(seconds: 30)), 29, layer: car);
    await pump(tester);
    expect(find.text('家'), findsOneWidget);
    expect(find.text('2.9 km'), findsOneWidget);
    expect(find.text('步行 2.9 km · 30 分钟'), findsOneWidget);

    // 删掉显示的那条，另一份不能又冒出来
    await tap(tester, find.text('家'));
    await tap(tester, find.text('删除，以后不再提'));
    expect(find.text('家'), findsNothing);
    await tap(tester, find.text('撤销'));
    expect(find.text('家'), findsOneWidget);
  });

  screenTest('隔几天的停留写日期，不写成当天的钟点', (tester) async {
    await visit(at(21, 19), at(24, 8, 3), place: await place('家'));
    await walk(at(22, 9), 1);
    await pump(tester);
    expect(find.text('8/21'), findsOneWidget);
    expect(find.text('8/24'), findsOneWidget);
    await tap(tester, find.text('家'));
    expect(find.text('8月21日 19:00 到 8月24日 08:03'), findsOneWidget);
  });

  screenTest('起名、归到别的地点', (tester) async {
    await visit(at(20, 8), at(20, 9), place: await place('未命名地点'));
    await visit(at(20, 12), at(20, 13),
        place: await place('人民南路', lat: 30.1), lat: 30.1);
    await place('没人去过', lat: 30.2);
    await walk(at(20, 9), 5);
    await pump(tester);

    await tap(tester, find.text('未命名地点'));
    await tap(tester, find.text('给地点起名'));
    await tester.enterText(find.byType(TextField), ' 家 ');
    await tap(tester, find.text('保存'));
    expect(find.text('家'), findsOneWidget);
    expect((await db.allPlaces()).first.source, 1);

    await tap(tester, find.text('人民南路'));
    await tap(tester, find.text('归到别的地点'));
    expect(find.text('没人去过'), findsNothing);
    await tap(tester, find.widgetWithText(ListTile, '家'));
    expect(find.text('家'), findsNWidgets(2));
    expect(find.text('人民南路'), findsNothing);
  });

  screenTest('手账点得开', (tester) async {
    await note('外滩夜景', at(20, 20));
    await pump(tester);
    await tap(tester, find.textContaining('外滩夜景'));
    expect(find.byType(JournalPage), findsOneWidget);
  });

  screenTest('不太确定的收在最后；确认过就不再收着', (tester) async {
    await visit(at(20, 8), at(20, 9), place: await place('路口'), confidence: 30);
    await walk(at(20, 9), 1);
    await pump(tester);
    expect(find.text('路口'), findsNothing);
    await tap(tester, find.text('还有 1 处像是停留，不太确定'));
    await tap(tester, find.text('路口'));
    await tap(tester, find.text('确认来过这里'));
    expect(find.textContaining('不太确定'), findsNothing);
    expect(find.text('路口'), findsOneWidget);
  });

  screenTest('读不出来说清楚，能重试', (tester) async {
    await walk(at(20, 9), 20);
    db.broken = true;
    await pump(tester);
    expect(find.textContaining('读取时间轴'), findsOneWidget);
    db.broken = false;
    await tap(tester, find.text('重试'));
    expect(find.textContaining('8月20日'), findsOneWidget);
  });

  screenTest('网页版只能看：点停留直接上地图', (tester) async {
    await visit(at(20, 8), at(20, 9), place: await place('家'));
    await walk(at(20, 9), 1);
    final box = await pump(tester, readOnly: true);
    expect(find.byTooltip('重新识别这一天去过的地方'), findsNothing);
    await tap(tester, find.text('家'));
    expect(find.text('地图页'), findsOneWidget);
    expect(box.read(mapFocusProvider)?.lat, 30);
  });

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    screenTest('$name：放得下，每个操作都够得着', (tester) async {
      final home = await place('一个名字特别特别特别特别长的地点', city: '成都市');
      for (var h = 0; h < 20; h += 2) {
        await visit(at(20, h), at(20, h, 40), place: home);
        await walk(at(20, h, 45), 30);
        await note('第 $h 点写的一篇标题很长很长很长很长很长很长的手账', at(20, h, 50));
      }
      await pump(tester, size: size);
      await tester.drag(find.byType(ListView).last, const Offset(0, -600));
      await tester.pumpAndSettle();
      await tap(tester, find.textContaining('特别长的地点').last);
      await tap(tester, find.text('给地点起名'));
      // 键盘占掉一多半屏，正在填的那一格还得看得见
      final left = size.height * 0.43;
      tester.view.viewInsets = FakeViewPadding(bottom: size.height - left);
      await tester.pumpAndSettle();
      final box = tester.getRect(find.byType(TextField));
      expect((box.top >= 0, box.bottom <= left), (true, true), reason: '$box');
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      await tap(tester, find.text('取消'));

      final wide = size.width >= 840;
      if (!wide) await tap(tester, find.byTooltip('选择日期'));
      expect(find.byType(CalendarDatePicker), findsOneWidget);
      // 没记录的日子点不动
      await tap(tester, find.text('19').last);
      expect(tester.takeException(), isNull);
      if (!wide) await tap(tester, find.text('Cancel'));

      await tap(tester, find.textContaining('特别长的地点').last);
      await tap(tester, find.text('删除，以后不再提'));
      expect(await db.visitsBetween(at(20, 0), at(21, 0)), hasLength(9));
      expect(tester.takeException(), isNull);
    });
  }
}
