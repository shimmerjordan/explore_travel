import 'package:explore_journal/ui/common/adaptive.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> open(WidgetTester tester, Size size,
      {EdgeInsets insets = EdgeInsets.zero, bool scrollable = true}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.viewInsets = FakeViewPadding(bottom: insets.bottom);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAppSheet<void>(
              context: context,
              title: '标题',
              scrollable: scrollable,
              builder: (_) => scrollable
                  ? Column(children: [
                      for (var i = 0; i < 30; i++)
                        SizedBox(height: 48, child: Text('第 $i 行')),
                    ])
                  : ListView(children: [
                      for (var i = 0; i < 30; i++)
                        SizedBox(height: 48, child: Text('第 $i 行')),
                    ]),
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('竖屏从底部升起，内容再长也能滚到最后一行', (tester) async {
    await open(tester, const Size(393, 852));
    expect(tester.takeException(), isNull);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(tester.getSize(find.byType(BottomSheet)).height,
        lessThanOrEqualTo(852 * 0.9));
    await tester.scrollUntilVisible(find.text('第 29 行'), 200,
        scrollable: find.descendant(
            of: find.byType(BottomSheet), matching: find.byType(Scrollable)));
    expect(find.text('第 29 行').hitTestable(), findsOneWidget);
  });

  testWidgets('车机横屏改成右侧面板：占满高度、左半边留给地图、有关闭键', (tester) async {
    await open(tester, const Size(1368, 540));
    expect(tester.takeException(), isNull);
    expect(find.byType(BottomSheet), findsNothing);
    final panel = tester.getRect(find
        .ancestor(of: find.text('标题'), matching: find.byType(Material))
        .first);
    expect(panel.height, 540);
    expect(panel.right, 1368);
    expect(panel.left, greaterThanOrEqualTo(684));
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('标题'), findsNothing);
  });

  testWidgets('车机上弹出软键盘（占高 57%）不溢出', (tester) async {
    await open(tester, const Size(1368, 540),
        insets: const EdgeInsets.only(bottom: 308));
    expect(tester.takeException(), isNull);
    expect(find.text('标题').hitTestable(), findsOneWidget);
  });

  testWidgets('自带列表的内容由它自己滚', (tester) async {
    for (final size in const [Size(393, 852), Size(1368, 540)]) {
      await open(tester, size, scrollable: false);
      expect(tester.takeException(), isNull);
      expect(find.text('第 0 行'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });

  for (final (name, size, left, right) in [
    ('车机上提示条只占中间一截，不压两边的控件', const Size(1368, 540), 404.0, 964.0),
    ('手机上照旧占满，两边留一点', const Size(393, 852), 15.0, 378.0),
  ]) {
    testWidgets(name, (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: buildAppTheme(Brightness.dark),
        builder: (_, child) => CompactSnackBars(child: child!),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                      content: const Text('记录停了'),
                      action: SnackBarAction(label: '查看', onPressed: () {}))),
              child: const Text('打开'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      final bar = tester.getRect(find
          .ancestor(of: find.text('记录停了'), matching: find.byType(Material))
          .first);
      expect((bar.left, bar.right), (left, right));
    });
  }
}
