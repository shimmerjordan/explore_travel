import 'dart:convert';
import 'dart:io';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/imghost/imghost_service.dart';
import 'package:explore_journal/services/imghost/upload_queue.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/common/setting_field.dart';
import 'package:explore_journal/ui/imghost/imghost_settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class CountingQueue extends Fake implements UploadQueue {
  int resumed = 0;

  @override
  Future<void> resume() async => resumed++;
}

void main() {
  late CountingQueue queue;
  setUp(() => queue = CountingQueue());

  Future<ProviderContainer> open(WidgetTester tester, AppSettings s,
      {Size size = const Size(393, 852)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    SharedPreferences.setMockInitialValues(
        {'app_settings_v1': jsonEncode(s.toJson())});
    FlutterSecureStorage.setMockInitialValues({});
    final container = ProviderContainer(
        overrides: [uploadQueueProvider.overrideWithValue(queue)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
          theme: buildAppTheme(Brightness.dark),
          home: const ImgHostSettingsScreen()),
    ));
    await tester.pumpAndSettle();
    return container;
  }

  testWidgets('访问令牌清空就是撤掉，重新打开也不会回来', (tester) async {
    final container = await open(
        tester,
        const AppSettings(
            imgHostKind: 'github',
            githubOwner: 'me',
            githubRepo: 'photos',
            githubPat: 'secret'));
    ImgHostBackend host() => backendFromSettings(container.read(settingsProvider));
    expect(host(), isA<GithubBackend>());

    final token = find.widgetWithText(TextField, '访问令牌');
    await tester.enterText(token.first, '');
    await tester.pump(SettingField.settle);
    await tester.pumpAndSettle();
    expect(host(), isA<NoopBackend>());

    await container.read(settingsProvider.notifier).reload();
    expect(host(), isA<NoopBackend>());
    expect(container.read(settingsProvider).githubOwner, 'me');
  });

  testWidgets('默认只要填三项，其余收在下面；分支和地址模板清空就用默认的', (tester) async {
    final container =
        await open(tester, const AppSettings(imgHostKind: 'github'));
    expect(find.byType(TextField), findsNWidgets(3));

    await container.read(settingsProvider.notifier).update((s) => s.copyWith(
        githubOwner: 'me',
        githubRepo: 'photos',
        githubPat: 'secret',
        githubBranch: '',
        githubCdnTemplate: ''));
    final host =
        backendFromSettings(container.read(settingsProvider)) as GithubBackend;
    expect(host.branch, 'main');
    expect(host.cdnTemplate, contains('{path}'));
  });

  testWidgets('试传：删没删掉照实说，网址不能用算没成，成了就接着传排队的', (tester) async {
    HttpOverrides.global = null; // 测试框架会把真的网络请求换成 400
    late HttpServer server;
    final deleted = <String>[];
    Object reply = {'data': {'url': 'https://i.example.com/a.png'}};
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await req.drain<void>();
        if (req.method == 'DELETE') deleted.add(req.uri.path);
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(reply));
        await req.response.close();
      });
    });
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final container = await open(tester,
        AppSettings(imgHostKind: 'custom', customUploadUrl: '$base/upload'));

    Future<void> tryIt() async {
      await tester.ensureVisible(find.text('试传一张图'));
      // 在真时钟里点，网络请求才走得完。
      await tester.runAsync(() => tester.tap(find.text('试传一张图')));
      for (var i = 0; i < 300; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
        if (find.text('正在试传').evaluate().isEmpty) return;
      }
    }

    await tryIt();
    expect(find.text('可以用。没填删除地址，试传的小图还留在图床上'), findsOneWidget);
    expect(deleted, isEmpty);
    expect(queue.resumed, 1);

    await container
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(customDeleteUrlTemplate: '$base/del/1'));
    await tryIt();
    expect(find.text('可以用，试传的图已经删掉'), findsOneWidget);
    expect(deleted, ['/del/1']);

    reply = {'data': {'url': 'a.png'}};
    await tryIt();
    expect(find.text('图床给的网址不能用：a.png'), findsOneWidget);
    reply = {'status': false, 'message': '超出容量'};
    await tryIt();
    expect(find.text('试传失败 · 图床没给照片的网址，说「超出容量」'), findsOneWidget);
    expect(queue.resumed, 2);
  });

  for (final size in const [Size(1368, 540), Size(360, 640)]) {
    testWidgets('${size.width.toInt()} 宽、字放大 1.25 倍，展开高级也不溢出', (tester) async {
      for (final kind in ['github', 'custom']) {
        await open(tester, AppSettings(imgHostKind: kind), size: size);
        await tester.scrollUntilVisible(find.text('高级'), 200,
            scrollable: find
                .descendant(
                    of: find.byType(ListView), matching: find.byType(Scrollable))
                .first);
        await tester.ensureVisible(find.text('高级'));
        await tester.pumpAndSettle();
        final folded = find.byType(TextField).evaluate().length;
        await tester.tap(find.text('高级'));
        await tester.pumpAndSettle();
        expect(find.byType(TextField).evaluate().length, greaterThan(folded));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      }
    });
  }
}
