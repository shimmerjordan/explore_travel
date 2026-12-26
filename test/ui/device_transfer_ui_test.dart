import 'dart:convert';
import 'dart:io';

import 'package:explore_journal/app/device_controller.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/device/app_update.dart';
import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/services/device/settings_transfer.dart';
import 'package:explore_journal/services/device/shared_settings.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/settings/device_transfer_screen.dart';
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

/// 更新和搬设置两页：放得下、点得着，走一遍真的会生效。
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
    dir = Directory.systemTemp.createTempSync('xfer');
    addTearDown(() => dir.deleteSync(recursive: true));
    PhoneFinder.shoutTo = ('127.0.0.1', 20000 + pid % 10000);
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
      {required DeviceFacts facts,
      required Size size,
      Map<String, Object> prefs = const {}}) async {
    SharedPreferences.setMockInitialValues(prefs);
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
    for (final type in [FilledButton, TextButton, IconButton, CheckboxListTile]) {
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

    testWidgets('接收页放得下：$name', (t) async {
      await open(t, const DeviceTransferScreen(receive: true),
          facts: facts, size: size);
      expect(find.text('输入手机上的 6 位数字'), findsOneWidget);
      bigEnough(t);
      final manual = find.text('手动填地址');
      await t.ensureVisible(manual);
      await t.tap(manual);
      await t.pump();
      bigEnough(t);
      for (final k in '10.0.2.2:47841'.split('')) {
        final key = find.widgetWithText(FilledButton, k);
        await t.ensureVisible(key);
        await t.tap(key);
        await t.pump();
      }
      expect(find.text('10.0.2.2:47841'), findsOneWidget);
      final use = find.text('就用这个地址');
      await t.ensureVisible(use);
      await t.tap(use);
      await t.pump();
      expect(find.textContaining('手机在 10.0.2.2'), findsOneWidget);
    });

    testWidgets('发送页放得下：$name', (t) async {
      await open(t, const DeviceTransferScreen(receive: false),
          facts: facts, size: size, prefs: {
        'app_settings_v1': jsonEncode(const AppSettings(
                webdavUrl: 'https://dav.example.com', groupId: 'trip')
            .toJson()),
      });
      await until(t, find.textContaining('后失效'));
      expect(find.textContaining('会发过去：云同步和图床、组队，'), findsOneWidget);
      bigEnough(t);
    });
  }

  testWidgets('什么都没配过就不出码', (t) async {
    await open(t, const DeviceTransferScreen(receive: false),
        facts: _phone, size: const Size(360, 640));
    expect(find.text('这台设备上还没有可以发的设置'), findsOneWidget);
  });

  testWidgets('设置两边一样，也能把手机上的新版本拿过来', (t) async {
    const same = AppSettings(webdavUrl: 'https://dav.example.com');
    final apk = File('${dir.path}/phone.apk')..writeAsBytesSync(List.filled(90000, 7));
    final phone = SettingsSender(settingsToShare(same),
        app: {...me, 'version': '0.3.0', 'build': 9, 'size': 90000}, appFile: apk);
    addTearDown(phone.dispose);
    await t.runAsync(phone.start);

    await open(t, const DeviceTransferScreen(receive: true),
        facts: _tank,
        size: const Size(1368, 540),
        prefs: {'app_settings_v1': jsonEncode(same.toJson())});
    await until(t, find.textContaining('手机在 '));
    for (final k in phone.code.split('')) {
      await t.tap(find.widgetWithText(FilledButton, k));
      await t.pump();
    }
    await until(t, find.text('两边的设置已经一样'));
    await t.tap(find.text('拿过来更新'));
    await until(t, find.text('安装'));
    final got = app.read(updateProvider);
    expect((got.release!.version, got.received), ('0.3.0', 90000));
  });

  testWidgets('走一遍：找到手机、输错一次、输对、挑一样、换上', (t) async {
    final phone = SettingsSender(settingsToShare(const AppSettings(
        webdavUrl: 'https://dav.example.com',
        webdavPass: 'p',
        groupId: 'trip',
        aiApiKey: 'sk-1')));
    addTearDown(phone.dispose);
    await t.runAsync(phone.start);

    await open(t, const DeviceTransferScreen(receive: true),
        facts: _tank,
        size: const Size(1368, 540),
        prefs: {
          'app_settings_v1':
              jsonEncode(const AppSettings(groupId: 'old', selfPeerId: 'car').toJson()),
        });
    await until(t, find.textContaining('手机在 '));

    Future<void> type(String code) async {
      for (final k in code.split('')) {
        await t.tap(find.widgetWithText(FilledButton, k));
        await t.pump();
      }
    }

    final code = phone.code;
    await type('${(int.parse(code) + 1) % 1000000}'.padLeft(6, '0'));
    await until(t, find.text('数字不对，还能再试 4 次'));
    await type(code);
    await until(t, find.text('收到了，选要换上的'));
    for (var i = 0; i < 50 && phone.state != SendState.sent; i++) {
      await tick(t);
    }
    expect(phone.state, SendState.sent);
    expect(find.text('会换掉这台设备上现在的'), findsOneWidget);
    expect(find.text('这台设备上还没有配过'), findsNWidgets(2));
    bigEnough(t);

    // 组队留着车机自己的。
    await t.tap(find.widgetWithText(CheckboxListTile, '组队'));
    await t.pump();
    expect(app.read(settingsProvider).webdavUrl, isNull, reason: '没点之前什么都不动');
    await t.tap(find.text('换上这 2 样'));
    await until(t, find.text('换好了'));
    final now = app.read(settingsProvider);
    expect(now.webdavUrl, 'https://dav.example.com');
    expect(now.webdavPass, 'p');
    expect(now.aiApiKey, 'sk-1');
    expect(now.groupId, 'old');
    expect(now.selfPeerId, 'car');
  });

  testWidgets('安装前先带去打开开关，系统没装上时说人话', (t) async {
    await open(t, const UpdateScreen(), facts: _tank, size: const Size(1368, 540));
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
    await t.tap(find.text('安装'));
    await until(t, find.text('先允许安装应用'));
    await t.tap(find.text('去打开'));
    await until(t, find.text('空间不够，系统没装上'));
    expect(native.where((m) => m != 'self'), ['allow', 'inspect', 'install']);
  });
}
