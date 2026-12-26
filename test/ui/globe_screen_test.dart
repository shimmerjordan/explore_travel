import 'dart:async';
import 'dart:ui' as ui;

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/ui/globe/globe_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/screens.dart';

/// 读迷雾时先等着，等放行。
class _Slow extends QueryInterceptor {
  Completer<void>? hold;

  @override
  Future<List<Map<String, Object?>>> runSelect(
      QueryExecutor executor, String statement, List<Object?> args) async {
    if (statement.contains('fog_tiles')) await hold?.future;
    return executor.runSelect(statement, args);
  }
}

void main() {
  late AppDb db;
  late _Slow slow;
  late List<ui.Image> pictures;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    slow = _Slow();
    db = AppDb.forTesting(NativeDatabase.memory().interceptWith(slow));
    pictures = [];
    ui.Image.onCreate = pictures.add;
  });
  tearDown(() async {
    ui.Image.onCreate = null;
    await db.close();
  });

  Future<void> walk() async {
    final id = (await db.allLayers()).first.id;
    await db.insertPoints([
      for (var i = 0; i < 50; i++)
        TrackPointsCompanion.insert(
            layerId: id,
            lat: 30 + i * 1e-3,
            lng: 104,
            time: DateTime(2026, 8, 1, 8, i))
    ]);
  }

  /// 解贴图是真的在跑，光拨假时钟等不到。
  Future<void> until(WidgetTester t, bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  bool shows(String text) => find.text(text).evaluate().isNotEmpty;
  bool spinning() =>
      find.byType(CircularProgressIndicator).evaluate().isNotEmpty;

  for (final MapEntry(key: name, value: size) in screens.entries) {
    testWidgets('地球（$name）：贴图好了就能看，光点后到；离开时贴图都放掉', (t) async {
      await walk();
      slow.hold = Completer();
      await openPage(t, size, const GlobeScreen(), db: db);
      await until(t, () => !spinning());
      expect(shows('正在点亮走过的地方…'), isTrue, reason: '轨迹还没读完，地球已经在了');
      for (final button in [
        find.widgetWithIcon(IconButton, Icons.close_rounded),
        find.byTooltip('定位当前位置'),
      ]) {
        final r = t.getRect(button);
        expect(r.shortestSide, greaterThanOrEqualTo(48));
        expect((Offset.zero & size).contains(r.bottomRight), isTrue);
      }

      slow.hold!.complete();
      await until(t, () => shows('越常去的地方越亮'));
      await t.drag(find.byType(CustomPaint).first, const Offset(80, 20));
      await settle(t);

      // 白天、夜里、光点。
      await until(t, () => pictures.where((p) => !p.debugDisposed).length == 3);
      GoRouter.of(t.element(find.byType(GlobeScreen))).go('/');
      await settle(t, 20);
      expect(find.byType(GlobeScreen), findsNothing);
      expect(pictures.where((p) => !p.debugDisposed), isEmpty);
    });
  }

  testWidgets('贴图还没解完就走了：解出来也马上放掉，不报错', (t) async {
    await openPage(t, screens['手机竖屏']!, const GlobeScreen(), db: db);
    GoRouter.of(t.element(find.byType(GlobeScreen))).go('/');
    await settle(t);
    await t.runAsync(() => Future.delayed(const Duration(seconds: 2)));
    await settle(t);
    expect(pictures.where((p) => !p.debugDisposed), isEmpty);
  });

  testWidgets('哪儿都没去过：说一声该怎么办', (t) async {
    await openPage(t, screens['车机全屏']!, const GlobeScreen(), db: db);
    await until(t, () => find.textContaining('还没有任何足迹').evaluate().isNotEmpty);
    await until(t, () => !spinning());
  });
}
