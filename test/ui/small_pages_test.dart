import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/debug/log_buffer.dart';
import 'package:explore_journal/ui/about/about_screen.dart';
import 'package:explore_journal/ui/auth/login_screen.dart';
import 'package:explore_journal/ui/debug/debug_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/screens.dart';

/// 关于、调试、网页登录这几个小页面：几种屏都放得下，点了有回应。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // 上一条用例里读到一半的资源留在缓存里，这一条的时钟等不到它。
    rootBundle.clear();
    // 没有浏览器的系统：叫它打开网址，它说没打开。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/url_launcher'),
            (_) async => false);
  });

  void testPage(String what,
          Future<void> Function(WidgetTester t, AppDb db) body) =>
      testWidgets(what, (t) async {
        final db = AppDb.forTesting(NativeDatabase.memory());
        await body(t, db);
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(seconds: 1));
        await db.close();
      });

  screens.forEach((name, size) {
    testPage('$name：关于页连点版本号开调试；没有浏览器时把网址亮出来', (t, db) async {
      final app = await openPage(t, size, const AboutScreen(), db: db);
      for (var i = 1; i < 10; i++) {
        await t.tap(find.text('Explore Journal'));
        await t.pump();
        expect(find.textContaining('$i / 10'), findsOneWidget);
      }
      expect(app.read(settingsProvider).debugMode, isFalse);
      await t.tap(find.text('Explore Journal'));
      await settle(t, 2);
      expect(app.read(settingsProvider).debugMode, isTrue);
      expect(find.textContaining('调试模式开着'), findsOneWidget);

      await t.tap(find.text('源代码'));
      await settle(t, 4);
      expect(find.text('这台设备打不开网页'), findsOneWidget);
      expect(find.textContaining('https://github.com/'), findsOneWidget);
      await t.tap(find.text('知道了'));
      await settle(t, 4);

      await t.tap(find.text('自己架服务器'));
      await settle(t);
      expect(find.byTooltip('复制全文'), findsOneWidget);
    });

    testPage('$name：调试页看得到日志，数得出图层；不能往图层里写假的点', (t, db) async {
      await openPage(t, size, const DebugScreen(), db: db);
      LogBuffer.install();
      debugPrint('第一行');
      debugPrint('另一行');
      LogBuffer.uninstall();
      addTearDown(LogBuffer.clear);
      await settle(t, 6);
      final page = find.byType(Scrollable).first;
      await t.scrollUntilVisible(find.textContaining('另一行'), 100,
          scrollable: page);
      await t.scrollUntilVisible(find.text('数一数各图层的迷雾'), -100,
          scrollable: page);
      await t.tap(find.text('数一数各图层的迷雾'));
      await settle(t, 6);
      expect(find.textContaining('块，亮 0 格'), findsOneWidget);
      expect(find.textContaining('测试点'), findsNothing);

      await t.scrollUntilVisible(find.byType(TextField), 100,
          scrollable: page);
      await t.enterText(find.byType(TextField), '第一');
      await settle(t, 2);
      expect(find.textContaining('显示 1 条'), findsOneWidget);
    });

    testPage('$name：网页登录页不写默认口令，空着密码不发请求', (t, db) async {
      await openPage(t, size, const LoginScreen(), db: db);
      expect(find.textContaining('admin / admin'), findsNothing);
      await t.ensureVisible(find.text('登录'));
      await t.tap(find.text('登录'));
      await settle(t, 2);
      expect(find.text('请填写密码'), findsOneWidget);
    });
  });
}
