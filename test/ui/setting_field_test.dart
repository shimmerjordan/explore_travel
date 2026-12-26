import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/ui/common/setting_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// 只记下每次存的地址，不碰磁盘。
class _Settings extends SettingsNotifier {
  _Settings(this.saved) : super(_NoDisk());
  final List<String> saved;

  @override
  Future<void> update(AppSettings Function(AppSettings) f) async {
    state = f(state);
    saved.add(state.webdavUrl!);
  }
}

class _NoDisk extends PrefsStore {
  @override
  Future<AppSettings> load() async => const AppSettings(selfPeerId: 'me');
}

void main() {
  late List<String> saved;
  setUp(() => saved = []);

  Widget app(Widget body) => ProviderScope(
        overrides: [settingsProvider.overrideWith((_) => _Settings(saved))],
        child: MaterialApp(home: Scaffold(body: body)),
      );

  AppSettings apply(AppSettings s, String text) => s.copyWith(webdavUrl: text);

  /// [show] 为假时输入框不在页面上，等于离开了这一页。
  Widget page({String? value = 'old', bool show = true}) => app(Column(
        children: [
          if (show) SettingField('地址', value, apply),
          const TextField(key: Key('别的框')),
        ],
      ));

  final field = find.descendant(
      of: find.byType(SettingField), matching: find.byType(EditableText));

  /// 像人那样一个字一个字敲。
  Future<void> type(WidgetTester tester, String text) async {
    await tester.showKeyboard(field);
    for (var i = 1; i <= text.length; i++) {
      tester.testTextInput.enterText(text.substring(0, i));
      await tester.pump(const Duration(milliseconds: 80));
    }
  }

  testWidgets('连敲十个字只存一次，存的是最后的样子', (tester) async {
    await tester.pumpWidget(page());
    await type(tester, '0123456789');
    expect(saved, isEmpty);
    await tester.pump(SettingField.settle);
    expect(saved, ['0123456789']);
    await tester.pump(const Duration(seconds: 2));
    expect(saved, hasLength(1));
  });

  testWidgets('还没停手就离开这一页：照样存下', (tester) async {
    await tester.pumpWidget(page());
    await type(tester, 'new');
    await tester.pumpWidget(page(show: false));
    expect(tester.takeException(), isNull);
    expect(saved, ['new']);
  });

  testWidgets('点到别的框、切到别的应用：马上存', (tester) async {
    await tester.pumpWidget(page());
    await type(tester, 'a');
    await tester.tap(find.byKey(const Key('别的框')));
    await tester.pump();
    expect(saved, ['a']);

    await tester.pumpWidget(page(value: 'a'));
    await type(tester, 'b');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(saved, ['a', 'b']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('没停手就点「测试」：先存下再测', (tester) async {
    await tester.pumpWidget(page());
    await type(tester, 'new');
    SettingField.commit();
    expect(saved, ['new']);
    await tester.pump(SettingField.settle);
    SettingField.commit();
    expect(saved, hasLength(1));
  });

  testWidgets('清空就是撤掉这一项；头尾空格不算', (tester) async {
    await tester.pumpWidget(page());
    await type(tester, ' ');
    await tester.pump(SettingField.settle);
    expect(saved, ['']);

    await tester.pumpWidget(page(value: ''));
    await type(tester, ' x ');
    await tester.pump(SettingField.settle);
    expect(saved, ['', 'x']);
  });

  testWidgets('改来改去又改回原样：不存', (tester) async {
    await tester.pumpWidget(page(value: 'ab'));
    await type(tester, 'ab');
    await tester.pump(SettingField.settle);
    expect(saved, isEmpty);
  });

  testWidgets('别处改了设置，框里跟着变；正在打的字不被冲掉', (tester) async {
    await tester.pumpWidget(page());
    await tester.pumpWidget(page(value: '恢复来的'));
    expect(find.text('恢复来的'), findsOneWidget);

    await type(tester, '正在打');
    await tester.pumpWidget(page(value: '又恢复了一次'));
    expect(find.text('正在打'), findsOneWidget);
    await tester.pump(SettingField.settle);
    expect(saved, ['正在打']);
  });

  testWidgets('口令默认遮住，点眼睛才看得见', (tester) async {
    await tester
        .pumpWidget(app(SettingField('口令', 's3cret', apply, secret: true)));
    expect(tester.widget<EditableText>(field).obscureText, isTrue);
    await tester.tap(find.byTooltip('显示'));
    await tester.pump();
    expect(tester.widget<EditableText>(field).obscureText, isFalse);
  });
}
