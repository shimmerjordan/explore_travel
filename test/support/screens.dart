import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

/// 每个页面都要过的几种屏。
const screens = {
  '车机全屏': Size(1368, 540),
  '车机分屏': Size(950, 540),
  '车机去掉系统栏': Size(1052, 415),
  '车机分屏大': Size(681, 540),
  '车机分屏特大': Size(524, 415),
  '手机竖屏': Size(393, 852),
  '手机竖屏特大': Size(302, 671),
};

/// 在 [size] 大的屏上打开 [page]，文字放大 1.25 倍。任何溢出都会让测试失败。
///
/// 页面压在一个空首页上面，返回键和「去地图」都走得通。
Future<ProviderContainer> openPage(
  WidgetTester tester,
  Size size,
  Widget page, {
  required AppDb db,
  List<Override> overrides = const [],
  double textScale = 1.25,
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearAllTestValues);
  final router = GoRouter(initialLocation: '/page', routes: [
    GoRoute(
        path: '/',
        builder: (_, __) => const Scaffold(body: Text('地图')),
        routes: [GoRoute(path: 'page', builder: (_, __) => page)]),
  ]);
  addTearDown(router.dispose);
  await tester.pumpWidget(ProviderScope(
    overrides: [dbProvider.overrideWithValue(db), ...overrides],
    child: MaterialApp.router(
        theme: buildAppTheme(Brightness.dark), routerConfig: router),
  ));
  await settle(tester);
  return ProviderScope.containerOf(tester.element(find.byType(Scaffold).first));
}

/// 页面里常有转圈和停不下来的动画，不能用 pumpAndSettle。
Future<void> settle(WidgetTester tester, [int rounds = 10]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
