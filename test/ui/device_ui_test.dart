import 'package:drift/native.dart';
import 'package:explore_journal/app/device_controller.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/permissions/permissions_screen.dart';
import 'package:explore_journal/ui/settings/device_screen.dart';
import 'package:explore_journal/ui/settings/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _tank = DeviceFacts(
    widthPx: 2880, heightPx: 1080, systemDpi: 160, sdk: 28, release: '9');
const _phone = DeviceFacts(
    widthPx: 1080, heightPx: 2400, systemDpi: 480, sdk: 34, release: '14');

/// 设置、设备信息、权限三页在车机和手机上各该是什么样，以及改了设置有没有真的生效。
void main() {
  late AppDb db;
  late ProviderContainer app;
  late List<MethodCall> native;

  Future<void> tick(WidgetTester t) async {
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 300));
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

    answer('explorejournal/device', (call) {
      native.add(call);
      return switch (call.method) {
        'info' => {'gms': false, 'providers': ['gps'], 'enabledProviders': []},
        'relaunch' => true,
        _ => null,
      };
    });
    answer('flutter_foreground_task/methods', (_) => false);
    answer('flutter.baseflow.com/permissions/methods', (_) => 1);

    final profile = DeviceProfile(facts: facts);
    db = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    app = ProviderContainer(overrides: [
      dbProvider.overrideWithValue(db),
      deviceProvider.overrideWith((ref) => DeviceNotifier(ref, profile)),
    ]);
    addTearDown(app.dispose);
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

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 3));
  }

  group('设置页', () {
    // 车机标准、特大两档的逻辑尺寸，和窄屏手机
    for (final (name, facts, size) in [
      ('车机标准', _tank, const Size(1368, 540)),
      ('车机特大', _tank, const Size(1052, 415)),
      ('车机分屏', _tank, const Size(950, 540)),
      ('车机窄分屏', _tank, const Size(560, 540)),
      ('窄屏手机', _phone, const Size(360, 780)),
    ]) {
      testWidgets('$name：不溢出；横屏不用滚就看得到四组', (t) async {
        await open(t, const SettingsScreen(), facts: facts, size: size);
        expect(find.text('设备信息'), findsOneWidget);
        expect(find.text('同步与备份'), findsNothing);
        expect(find.text('从手机接收设置'), findsNothing);
        if (size.width > 900) {
          for (final group in ['外观', '上车自动记录', 'AI', '更多', '手账图床']) {
            expect(t.getRect(find.text(group)).bottom, lessThan(size.height),
                reason: group);
          }
        }
        await close(t);
      });
    }

    testWidgets('车机上是「上车自动记录」，关掉会记住', (t) async {
      await open(t, const SettingsScreen(),
          facts: _tank, size: const Size(1368, 540));
      expect(find.text('记录模式'), findsNothing);
      expect(app.read(deviceProvider).autoRecord, isTrue);
      await t.tap(find.text('上车自动记录'));
      await tick(t);
      expect(app.read(deviceProvider).autoRecord, isFalse);
      final p = await SharedPreferences.getInstance();
      expect(p.getBool(DeviceNotifier.kAutoRecord), isFalse);
      expect(native.map((c) => c.method), contains('autoRecordChanged'));
      await close(t);
    });

    testWidgets('手机上照旧选记录模式，没有自动记录', (t) async {
      await open(t, const SettingsScreen(),
          facts: _phone, size: const Size(402, 874));
      expect(find.text('记录模式'), findsOneWidget);
      expect(find.text('上车自动记录'), findsNothing);
      await close(t);
    });

    testWidgets('手机上把界面调到特大，几档选项也不把标题挤折行', (t) async {
      for (final width in [392.0, 392 / 1.3]) {
        await open(t, const SettingsScreen(),
            facts: _phone, size: Size(width, 874));
        for (final title in ['主题', '界面大小', '记录模式']) {
          final text = t.renderObject<RenderParagraph>(find.text(title));
          expect(text.size.width,
              greaterThanOrEqualTo(text.getMaxIntrinsicWidth(double.infinity)),
              reason: '$title，屏宽 $width');
        }
        await close(t);
      }
    });

    testWidgets('换界面大小：先存下、关好库，再重建并回到设置页', (t) async {
      await open(t, const SettingsScreen(),
          facts: _tank, size: const Size(1368, 540));
      await t.tap(find.text('特大'));
      await tick(t);
      final p = await SharedPreferences.getInstance();
      expect(p.getInt(DeviceNotifier.kUiPercent), UiSize.extraLarge.percent);
      final relaunch = native.singleWhere((c) => c.method == 'relaunch');
      expect(relaunch.arguments, '/settings');
      await expectLater(db.customSelect('select 1').get(), throwsA(anything),
          reason: '界面这边的库要先关掉，免得锁到进程结束');
      await close(t);
    });
  });

  testWidgets('设备信息：改成手机要存下来并重建；火星坐标开关只在车机上有', (t) async {
    // 比车机高，一屏装下整页，省得滚
    await open(t, const DeviceScreen(),
        facts: _tank, size: const Size(1368, 1400));
    expect(find.text('车机（自动判断）'), findsOneWidget);
    expect(find.text('没有在记录'), findsOneWidget);

    await t.tap(find.text('位置已经是火星坐标'));
    await tick(t);
    expect(app.read(deviceProvider).gpsIsGcj02, isTrue);

    await t.tap(find.text('自动（车机）'));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('手机').last);
    await t.pump(const Duration(milliseconds: 400));
    await tick(t);
    final p = await SharedPreferences.getInstance();
    expect(p.getString(DeviceNotifier.kType), 'phone');
    expect(p.getBool(DeviceNotifier.kCar), isFalse);
    expect(native.map((c) => c.method), contains('relaunch'));
    expect(find.text('位置已经是火星坐标'), findsNothing);
    await close(t);
  });

  testWidgets('权限页：车机只留定位和座舱管家', (t) async {
    await open(t, const PermissionsScreen(),
        facts: _tank, size: const Size(1368, 540));
    expect(find.text('定位权限已就绪'), findsOneWidget);
    expect(find.textContaining('座舱管家'), findsWidgets);
    expect(find.textContaining('电池'), findsNothing);
    expect(find.textContaining('通知'), findsNothing);
    expect(find.textContaining('MIUI'), findsNothing);

    await open(t, const PermissionsScreen(),
        facts: _phone, size: const Size(402, 1800));
    expect(find.textContaining('座舱管家'), findsNothing);
    expect(find.textContaining('电池'), findsWidgets);
    await close(t);
  });

  testWidgets('权限页：问过没给，往后直接去系统设置，不再点了没反应', (t) async {
    await open(t, const PermissionsScreen(),
        facts: _phone, size: const Size(402, 1800));
    final calls = <String>[];
    // 地图上已经拒绝过两次：系统不再弹窗，插件却认不出来，只说「没给」。
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'requestPermissions' => {
            for (final p in call.arguments as List) p as int: 0
          },
        'openAppSettings' => true,
        _ => 0,
      };
    });
    await t.tap(find.byTooltip('刷新'));
    await tick(t);
    expect(find.text('授权'), findsNWidgets(2)); // 定位、通知
    expect(find.text('去设置'), findsNothing);

    await t.tap(find.text('授权').first);
    await tick(t);
    expect(calls, contains('requestPermissions'));
    expect(calls, isNot(contains('openAppSettings')), reason: '刚回答完，别马上又跳走');
    expect(find.text('去设置'), findsOneWidget);

    // 后台定位要先有前台定位，那边问不出来了，这里也直接去设置页。
    for (final button in ['去设置', '前往设置']) {
      calls.clear();
      await t.tap(find.text(button));
      await tick(t);
      expect(calls, contains('openAppSettings'), reason: button);
      expect(calls, isNot(contains('requestPermissions')), reason: button);
    }
    await close(t);
  });
}
