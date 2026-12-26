import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_merge.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:explore_journal/services/fog/fow_link.dart';
import 'package:explore_journal/ui/backup/fow_sync_section.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「世界迷雾互通」这一块界面：没开、开了、设置，手机竖屏和车机横屏都不溢出。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDb db;
  late ProviderContainer app;
  FowLinkService links() => app.read(fowLinkServiceProvider);

  /// 文件读写和后台计算是真的，要让真时钟也走一走。
  Future<void> tick(WidgetTester t) async {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 100));
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await tick(t);
    }
  }

  /// 做完 [body]。数据库的活儿都得和界面在同一个假时钟里：放进 runAsync，它会等一把
  /// 界面那边正拿着、又没人去推进的锁，永远等不到。
  Future<T> done<T>(WidgetTester t, Future<T> Function() body) async {
    T? out;
    var finished = false;
    body().then((v) {
      out = v;
      finished = true;
    });
    for (var i = 0; i < 200 && !finished; i++) {
      await tick(t);
    }
    expect(finished, isTrue, reason: '没有做完');
    return out as T;
  }

  /// 等 [text] 出现。
  Future<void> shows(WidgetTester t, String text) async {
    for (var i = 0; i < 200 && find.textContaining(text).evaluate().isEmpty; i++) {
      await tick(t);
    }
    expect(find.textContaining(text), findsOneWidget,
        reason: '${t.widgetList<Text>(find.byType(Text)).map((w) => w.data)}');
  }

  Future<void> open(WidgetTester t, Size size) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(t.view.reset);
    await t.pumpWidget(UncontrolledProviderScope(
      container: app,
      child: MaterialApp(
        theme: buildAppTheme(Brightness.dark),
        home: const Scaffold(
            body: SingleChildScrollView(child: FowSyncSection())),
      ),
    ));
    await settle(t);
  }

  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label).last;
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await settle(t);
  }

  void prepare() {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
    app = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await settle(t);
    app.dispose();
    await done(t, db.close);
    await settle(t);
  }

  for (final (name, size) in [
    ('手机竖屏', const Size(360, 780)),
    ('车机横屏', const Size(1368, 540)),
  ]) {
    testWidgets('$name：从没开到同步完，再停用', (t) async {
      prepare();
      final dir = (await t.runAsync(() async {
        final dir = await Directory.systemTemp.createTemp('fow');
        for (var i = 0; i < 3; i++) {
          final id = 210 * 512 + 400 + i;
          await File('${dir.path}/${tileIdToFilename(id)}').writeAsBytes(
              encodeFogTile(id,
                  FogCells()..add((400 + i) * 8192 + 5, 210 * 8192 + 1)));
        }
        return dir;
      }))!;

      await open(t, size);
      expect(find.text('立即同步'), findsNothing);
      await tap(t, '与世界迷雾互通');
      // 没填 WebDAV 账号就不能选，要说明为什么。
      expect(find.textContaining('还没有填 WebDAV'), findsOneWidget);
      expect(
          t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
      await tap(t, '这台设备的文件夹');
      expect(find.text('选择世界迷雾的 Sync 文件夹'), findsOneWidget);
      expect(find.text('单独建一个「世界迷雾」图层'), findsOneWidget);
      // 关掉面板：什么都没存。
      Navigator.of(t.element(find.byType(FilledButton))).pop();
      await settle(t);
      expect(find.text('立即同步'), findsNothing);

      // 选文件夹走的是系统界面，这里直接把结果存进去。
      await done(
          t,
          () async => links().save(FowLink(
                place: FowPlace.folder,
                path: dir.path,
                layers: {kDefaultLayerUuid},
                landing: await links().ensureLayer(),
              )));
      await settle(t);
      expect(find.text('还没有同步过'), findsOneWidget);
      expect(find.textContaining('在这里擦掉的足迹，世界迷雾里还在'), findsOneWidget);
      expect(find.text('这台设备的文件夹 · 2 个图层参与 · 新足迹放进「世界迷雾」'), findsOneWidget);
      await tap(t, '立即同步');
      await shows(t, '从世界迷雾带来 3 格新足迹 · 刚刚');

      await tap(t, '打开应用时自动同步');
      expect((await done(t, links().load))!.auto, isFalse);

      await tap(t, '互通设置');
      expect(find.text(dir.path), findsOneWidget);
      expect(find.text('新足迹放在这里，一定参与'), findsOneWidget);
      await tap(t, '保存并同步');
      await shows(t, '两边已经一样，没有新足迹 · 刚刚');
      final saved = (await done(t, links().load))!;
      expect((saved.auto, saved.path), (false, dir.path));

      // 文件夹没了：原因写在面板里，设置不动。
      await t.runAsync(() => dir.delete(recursive: true));
      await tap(t, '互通设置');
      await tap(t, '保存并同步');
      await shows(t, '这个文件夹，核对一下');
      await tap(t, '停用');
      expect(find.text('立即同步'), findsNothing);
      expect(find.text('与世界迷雾互通'), findsOneWidget);
      await close(t);
    });
  }
}
