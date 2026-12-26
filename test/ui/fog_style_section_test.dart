import 'dart:convert';
import 'dart:typed_data';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/settings/fog_style_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 设置页的「迷雾」一节：样式、粗细、自定义颜色与浓度，以及示意图。
void main() {
  late ProviderContainer app;
  AppSettings settings() => app.read(settingsProvider);

  /// 先让界面用上新设置，再等引擎真的把图解码出来（不能只推假时钟）。
  Future<void> settle(WidgetTester t) async {
    await t.pump();
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 300));
  }

  Future<void> open(WidgetTester t,
      {Size size = const Size(402, 874),
      double dpr = 1,
      double textScale = 1,
      Brightness brightness = Brightness.dark,
      Map<String, Object?>? stored}) async {
    SharedPreferences.setMockInitialValues(
        {if (stored != null) 'app_settings_v1': jsonEncode(stored)});
    t.view
      ..devicePixelRatio = dpr
      ..physicalSize = size * dpr;
    addTearDown(t.view.reset);
    app = ProviderContainer();
    addTearDown(app.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      key: UniqueKey(),
      container: app,
      child: MaterialApp(
        theme: buildAppTheme(brightness),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!),
        home: const Scaffold(
            body: SingleChildScrollView(child: FogStyleSection())),
      ),
    ));
    await settle(t);
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.tap(f);
    await settle(t);
  }

  /// 示意图里雾的那一层：每像素 RGBA（预乘）。
  Future<({Uint8List rgba, int width})> preview(WidgetTester t) async {
    final image = t.widget<RawImage>(find.byType(RawImage)).image!;
    final data = await t.runAsync(() => image.toByteData());
    return (rgba: data!.buffer.asUint8List(), width: image.width);
  }

  testWidgets('选现成样式：颜色浓度一起换，示意图跟着变', (t) async {
    await open(t);
    expect(FogStyle.of(settings().fogColor, settings().fogOpacity),
        FogStyle.black);
    for (final style in FogStyle.values.reversed) {
      await tap(t, find.text(style.label));
      expect(settings().fogColor, style.color);
      expect(settings().fogOpacity, style.opacity);
      expect(find.text('颜色'), findsNothing, reason: '现成样式不用调颜色');

      final p = await preview(t);
      final fog = p.rgba.sublist(p.rgba.length - 4); // 右下角没走过
      final a = (style.opacity * 255).round();
      expect(fog[3], closeTo(a, 1));
      expect(fog[0], closeTo((style.color & 0xFF) * style.opacity, 1));
      expect([for (var i = 3; i < p.rgba.length; i += 4) p.rgba[i]], contains(0),
          reason: '走过的街是全透明的');
    }
  });

  testWidgets('粗细五档：示意图里露出来的面积逐档变大', (t) async {
    await open(t);
    var last = 0;
    for (final (i, label)
        in const ['最细', '较细', '标准', '较粗', '最粗'].indexed) {
      await tap(t, find.text(label));
      expect(settings().trailLevel, i);
      final p = await preview(t);
      var open = 0;
      for (var i = 3; i < p.rgba.length; i += 4) {
        if (p.rgba[i] == 0) open++;
      }
      expect(open, greaterThan(last * 1.15), reason: label);
      last = open;
    }
  });

  testWidgets('自定义：点开先保持原样，再调颜色和浓度', (t) async {
    await open(t);
    await tap(t, find.text('自定义'));
    expect(settings().fogColor, FogStyle.black.color);
    expect(settings().fogOpacity, FogStyle.black.opacity);
    expect(find.text('55%'), findsOneWidget);

    await tap(t, find.byTooltip('靛蓝'));
    expect(settings().fogColor, 0xFF1A237E);

    // 滑杆一档 5%，存的是整数百分比。
    final slider = find.byType(Slider);
    await t.drag(slider, Offset(t.getSize(slider).width, 0));
    await settle(t);
    expect(settings().fogOpacity, 1.0);
    // 拖着的时候只有示意图跟着变，松手才存。
    t.widget<Slider>(slider).onChanged!(0.3 + 0.7 * 9 / 14);
    await settle(t);
    expect(find.text('75%'), findsOneWidget);
    expect(settings().fogOpacity, 1.0);
    t.widget<Slider>(slider).onChangeEnd!(0.3 + 0.7 * 9 / 14);
    await settle(t);
    expect(settings().fogOpacity, 0.75);

    // 颜色、浓度恰好又等于「浓黑雾」：不能一松手就把这两项收起来。
    await tap(t, find.byTooltip('黑'));
    expect(FogStyle.of(settings().fogColor, settings().fogOpacity),
        FogStyle.blackThick);
    expect(find.byType(Slider), findsOneWidget);

    await tap(t, find.text('白雾'));
    expect(find.byType(Slider), findsNothing);
  });

  testWidgets('调过颜色的老用户：显示为自定义，换掉之后还能选回来', (t) async {
    await open(t, stored: {'fogColor': 0xFF263238, 'fogOpacity': 0.1});
    expect(settings().fogColor, 0xFF263238);
    expect(find.text('10%'), findsOneWidget, reason: '比滑杆下限还淡也照实显示');
    await tap(t, find.byTooltip('红'));
    expect(settings().fogColor, 0xFFB71C1C);
    await tap(t, find.byTooltip('原来的颜色'));
    expect(settings().fogColor, 0xFF263238);
  });

  for (final (name, size, dpr) in [
    ('360 dp 窄屏', const Size(360, 760), 3.0),
    ('车机横屏', const Size(1368, 540), 2.0),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets('$name（${brightness.name}）：不溢出，过三条无障碍准则', (t) async {
        final handle = t.ensureSemantics();
        for (final scale in [1.0, 1.3, 2.0]) {
          await open(t,
              size: size, dpr: dpr, textScale: scale, brightness: brightness);
          await tap(t, find.text('自定义'));
          expect(t.takeException(), isNull, reason: '字号 $scale 倍');
        }
        await open(t, size: size, dpr: dpr, brightness: brightness);
        await tap(t, find.text('自定义'));
        await expectLater(t, meetsGuideline(androidTapTargetGuideline));
        await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
        await expectLater(t, meetsGuideline(textContrastGuideline));
        expect(find.bySemanticsLabel('迷雾效果示意图'), findsOneWidget);
        handle.dispose();
      });
    }
  }
}
