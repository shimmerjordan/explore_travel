import 'dart:convert';
import 'dart:io';

import 'package:explore_journal/app/device_controller.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/services/device/app_update.dart';
import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/settings/update_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _tank = DeviceFacts(
    widthPx: 2880, heightPx: 1080, systemDpi: 160, sdk: 28, release: '9', //
    abis: ['arm64-v8a']);
const _phone = DeviceFacts(
    widthPx: 1080, heightPx: 2400, systemDpi: 480, sdk: 34, release: '14', //
    abis: ['arm64-v8a']);

/// 车机两种大小、分屏，和一台窄手机。
const _sizes = [
  (_tank, Size(1368, 540)),
  (_tank, Size(1052, 415)),
  (_tank, Size(475, 540)),
  (_phone, Size(360, 640)),
];

/// 更新页：放得下、点得着，从手机拿来的安装包装得上。
void main() {
  late ProviderContainer app;
  late Directory dir;
  final me = {
    'package': 'ej', 'version': '0.2.0', 'build': 5, 'minSdk': 24, //
    'signer': 'ours', 'size': 100, 'free': 1 << 40, 'path': '/none',
    'abis': ['arm64-v8a'],
    'online': true, 'metered': false, 'mayInstall': false,
  };
  late List<String> native;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('update');
    addTearDown(() => dir.deleteSync(recursive: true));
  });

  Future<void> tick(WidgetTester t) async {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 200));
  }

  Future<void> until(WidgetTester t, Finder f) async {
    for (var i = 0; i < 150 && f.evaluate().isEmpty; i++) {
      await tick(t);
    }
    expect(f, findsOneWidget);
  }

  Future<void> open(WidgetTester t, Widget page,
      {required DeviceFacts facts, required Size size}) async {
    SharedPreferences.setMockInitialValues({});
    native = [];
    final messenger = t.binding.defaultBinaryMessenger;
    void answer(String channel, Object? Function(MethodCall) reply) {
      final c = MethodChannel(channel);
      messenger.setMockMethodCallHandler(c, (call) async => reply(call));
      addTearDown(() => messenger.setMockMethodCallHandler(c, null));
    }

    answer('explorejournal/update', (call) {
      native.add(call.method);
      return switch (call.method) {
        'self' => me,
        'allow' => true,
        'inspect' => {...me, 'build': 9},
        'install' => -4,
        _ => null,
      };
    });
    answer('plugins.it_nomads.com/flutter_secure_storage', (_) => null);
    final profile = DeviceProfile(facts: facts);
    app = ProviderContainer(overrides: [
      deviceProvider.overrideWith((ref) => DeviceNotifier(ref, profile)),
      updateProvider.overrideWith((ref) => AppUpdater(
          server: () => null,
          abis: facts.abis,
          sdk: facts.sdk,
          dir: () async => Directory('${dir.path}/update'))),
    ]);
    addTearDown(app.dispose);
    await t.runAsync(() => app.read(settingsProvider.notifier).ready);
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(t.view.reset);
    await t.pumpWidget(UncontrolledProviderScope(
      container: app,
      child: MaterialApp(
        theme: buildAppTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(profile.textScale)),
            child: child!),
        home: page,
      ),
    ));
    await tick(t);
  }

  void bigEnough(WidgetTester t) {
    for (final type in [FilledButton, TextButton, IconButton]) {
      for (final e in find.byType(type).evaluate()) {
        expect(e.size!.height, greaterThanOrEqualTo(48), reason: '${e.widget}');
        expect(e.size!.width, greaterThanOrEqualTo(48), reason: '${e.widget}');
      }
    }
  }

  for (final (facts, size) in _sizes) {
    final name = '${size.width.round()}×${size.height.round()}';

    testWidgets('更新页放得下：$name', (t) async {
      await open(t, const UpdateScreen(), facts: facts, size: size);
      expect(find.text('现在装着 0.2.0（5）'), findsOneWidget);
      bigEnough(t);

      // 清单是磁盘上已有的，页面不联网也要认得出来。
      final release = AppRelease.parse(
          jsonEncode({
            'format': 1, 'version': '0.3.0', 'build': 9, //
            'notes': '这一版做了很多事情，说明写得特别长。' * 8,
            'packages': [
              {
                'abis': ['arm64-v8a'], 'url': 'a.apk', //
                'size': 40 << 20, 'sha256': 'a' * 64
              }
            ],
          }),
          Uri.parse('https://e.com/app/latest.json'));
      // ignore: invalid_use_of_protected_member
      void show(UpdateState s) => app.read(updateProvider.notifier).state = s;
      final news = UpdateState(UpdateStep.available,
          release: release, package: release.packages.single);
      for (final (state, button) in [
        (news, '下载'),
        (news.to(UpdateStep.available, received: 9 << 20, error: StateError('网络换成流量了，先停下')), '继续下载'),
        (news.to(UpdateStep.downloading, received: 9 << 20), '暂停'),
        (news.to(UpdateStep.ready, received: 40 << 20), '安装'),
      ]) {
        show(state);
        await t.pump();
        final b = find.widgetWithText(FilledButton, button);
        await t.scrollUntilVisible(b, 100);
        expect(b, findsOneWidget);
        bigEnough(t);
      }
    });
  }

  /// 手机送来的安装包，收好了等着装。
  Future<void> handed(WidgetTester t) async {
    final updater = app.read(updateProvider.notifier);
    var ready = false;
    updater.ready.then((_) => ready = true);
    while (!ready) {
      await tick(t);
    }
    final release = releaseFromPhone({...me, 'version': '0.3.0', 'build': 9});
    await t.runAsync(
        () => updater.adopt(release, (f) async => f.writeAsBytes([1, 2, 3])));
    await t.pump();
  }

  testWidgets('安装前先带去打开开关，系统没装上时说人话', (t) async {
    await open(t, const UpdateScreen(), facts: _tank, size: const Size(1368, 540));
    await handed(t);
    await t.tap(find.text('安装'));
    await until(t, find.text('先允许安装应用'));
    await t.tap(find.text('去打开'));
    await until(t, find.text('空间不够，系统没装上'));
    expect(native.where((m) => m != 'self'), ['allow', 'inspect', 'install']);
  });

  testWidgets('弹窗里点过「现在安装」，进来就接着装，不用再点一次', (t) async {
    await open(t, const SizedBox(), facts: _tank, size: const Size(1368, 540));
    await handed(t);
    me['mayInstall'] = true;
    addTearDown(() => me['mayInstall'] = false);
    Navigator.of(t.element(find.byType(SizedBox).first)).push(
        MaterialPageRoute<void>(
            builder: (_) => const UpdateScreen(autoStart: true)));
    await until(t, find.text('空间不够，系统没装上'));
    expect(native.where((m) => m != 'self'), ['inspect', 'install']);
  });
}
