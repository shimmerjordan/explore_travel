import 'package:explore_journal/services/device/app_update.dart';
import 'package:explore_journal/ui/settings/update_prompt.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

UpdateState _state(UpdateStep step, {int received = 0}) {
  final p = AppPackage(
      const ['arm64-v8a'],
      Uri.parse('https://ej.example.com/app/arm64.apk'),
      1500000,
      '0' * 64);
  return UpdateState(step,
      release: AppRelease('0.3.0', 9, 24, '地图更快了', [p]),
      package: p,
      received: received);
}

Future<void> _ask(WidgetTester tester, UpdateState s,
    {required VoidCallback onGo, required VoidCallback onSkip}) async {
  await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: Builder(
              builder: (context) => FilledButton(
                  onPressed: () =>
                      showUpdatePrompt(context, s, onGo: onGo, onSkip: onSkip),
                  child: const Text('问'))))));
  await tester.tap(find.text('问'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('没下好的问要不要更新，三个选择都走得通', (tester) async {
    var go = 0, skip = 0;
    await _ask(tester, _state(UpdateStep.available),
        onGo: () => go++, onSkip: () => skip++);
    expect(find.text('发现新版本 0.3.0'), findsOneWidget);
    expect(find.text('地图更快了'), findsOneWidget);
    expect(find.text('安装包 1.4 MB。'), findsOneWidget);

    await tester.tap(find.text('忽略此版本'));
    await tester.pumpAndSettle();
    expect(skip, 1);
    expect(find.byType(AlertDialog), findsNothing);

    await _ask(tester, _state(UpdateStep.available),
        onGo: () => go++, onSkip: () => skip++);
    await tester.tap(find.text('下次再说'));
    await tester.pumpAndSettle();
    expect(go, 0);
    expect(skip, 1);
    expect(find.byType(AlertDialog), findsNothing);

    await _ask(tester, _state(UpdateStep.available),
        onGo: () => go++, onSkip: () => skip++);
    await tester.tap(find.text('去更新'));
    await tester.pumpAndSettle();
    expect(go, 1);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('下好的改成问安装，不再给「忽略此版本」', (tester) async {
    var go = 0;
    await _ask(tester, _state(UpdateStep.ready),
        onGo: () => go++, onSkip: () => fail('不该出现'));
    expect(find.text('0.3.0 已经下载好'), findsOneWidget);
    expect(find.text('忽略此版本'), findsNothing);
    await tester.tap(find.text('现在安装'));
    await tester.pumpAndSettle();
    expect(go, 1);
  });

  testWidgets('下到一半的说还剩多少', (tester) async {
    await _ask(tester, _state(UpdateStep.available, received: 500000),
        onGo: () {}, onSkip: () {});
    expect(find.text('已经下了 0.5 MB，还差 1.0 MB。'), findsOneWidget);
  });

  testWidgets('特大字号下不溢出', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
            child: Scaffold(
                body: Builder(
                    builder: (context) => FilledButton(
                        onPressed: () => showUpdatePrompt(context,
                            _state(UpdateStep.available),
                            onGo: () {}, onSkip: () {}),
                        child: const Text('问')))))));
    await tester.tap(find.text('问'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('发现新版本 0.3.0'), findsOneWidget);
  });
}
