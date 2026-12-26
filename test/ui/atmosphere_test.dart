import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/ui/common/atmosphere.dart';

/// 足迹页抬头的像素天气只是装饰：看得见时才动，动一会儿就停，车机上不动。
void main() {
  Future<void> open(WidgetTester tester, Size size,
      {bool noAnimations = false}) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    if (noAnimations) {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
    }
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(const MaterialApp(home: Atmosphere()));
    await tester.pump(const Duration(seconds: 1));
  }

  /// [duration] 里它重画了几次。
  Future<int> paints(WidgetTester tester, Duration duration) async {
    final target = tester.renderObject(find.descendant(
        of: find.byType(Atmosphere), matching: find.byType(CustomPaint)));
    var n = 0;
    debugOnProfilePaint = (o) {
      if (identical(o, target)) n++;
    };
    try {
      for (var t = Duration.zero;
          t < duration;
          t += const Duration(milliseconds: 125)) {
        await tester.pump(const Duration(milliseconds: 125));
      }
    } finally {
      debugOnProfilePaint = null;
    }
    return n;
  }

  const phone = Size(393, 852);
  const three = Duration(seconds: 3);

  testWidgets('手机上一秒动八下，一分钟后停住', (tester) async {
    await open(tester, phone);
    expect(await paints(tester, three), 24);
    await paints(tester, const Duration(minutes: 1));
    expect(await paints(tester, three), 0);
  });

  testWidgets('车机那样又矮又宽的屏上不动', (tester) async {
    await open(tester, const Size(1368, 540));
    expect(await paints(tester, three), 0);
  });

  testWidgets('系统关了动画就不动', (tester) async {
    await open(tester, phone, noAnimations: true);
    expect(await paints(tester, three), 0);
  });

  testWidgets('被别的页面盖住、App 在后台时停，回来接着动', (tester) async {
    await open(tester, phone);
    // 只走时间不出帧：还有定时器在跑的话，它会要求画下一帧。
    Future<bool> ticking() async {
      await tester.binding.delayed(const Duration(seconds: 1));
      return tester.binding.hasScheduledFrame;
    }

    expect(await ticking(), isTrue);
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(await ticking(), isFalse);

    nav.pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(await paints(tester, three), 24);

    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(await paints(tester, three), 0);
    for (final state in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(await paints(tester, three), 24);
  });
}
