import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/ai/chat_session.dart';
import 'package:explore_journal/services/ai/companion_controller.dart';
import 'package:explore_journal/services/ai/stt_service.dart';
import 'package:explore_journal/services/ai/tts_service.dart';
import 'package:explore_journal/services/ai/voice_call.dart';
import 'package:explore_journal/services/device/sound_focus.dart';
import 'package:explore_journal/services/geo/geocoding_service.dart';
import 'package:explore_journal/services/geo/learned_regions.dart';
import 'package:explore_journal/ui/companion/chat_view.dart';
import 'package:explore_journal/ui/companion/companion_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/fake_ai.dart';
import '../support/screens.dart';

class _Mic extends Mic {
  static int opened = 0;
  @override
  Future<bool> allowed() async => true;
  @override
  Future<Stream<Uint8List>> open() async {
    opened++;
    return StreamController<Uint8List>.broadcast().stream;
  }

  @override
  Future<bool> taken() async => false;
  @override
  Future<void> close() async => opened--;
}

class _Tts extends TtsService {
  String? why;
  @override
  Future<String?> whyNot(AppSettings s) async => why;
  @override
  Future<void> stop() async {}
}

const _screens = {...screens, '手机横屏': Size(852, 393)};
final _long = '**先说结论**：走滨江步道，人少。\n\n${'- 从南桥往下游走，左手边有台阶\n' * 14}';

void main() {
  late AppDb db;
  late ScriptedAi ai;
  late _Tts tts;
  late CompanionController c;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
    ai = ScriptedAi();
    tts = _Tts();
  });
  tearDown(() => db.close());

  /// 和地图页一样的位置和大小：横屏贴左缘占满高度，竖屏悬在左下角，都躲开键盘。
  Widget host() => Scaffold(
        resizeToAvoidBottomInset: false,
        body: Builder(builder: (context) {
          final size = MediaQuery.sizeOf(context);
          final keyboard = MediaQuery.viewInsetsOf(context).bottom;
          final card = CompanionCard(onClosed: () {});
          return Stack(children: [
            if (size.width > size.height)
              Positioned(
                  left: -6,
                  top: 0,
                  bottom: keyboard,
                  width: math.min(400, size.width * .5),
                  child: card)
            else
              Positioned(
                  left: -6,
                  bottom: keyboard + 8,
                  width: math.min(342, size.width * .92),
                  height: math.min(470, size.height - keyboard - 60),
                  child: card),
          ]);
        }),
      );

  Future<void> open(WidgetTester tester,
      {Size size = const Size(1368, 540), String? history}) async {
    await openPage(tester, size, host(), db: db, overrides: [
      companionProvider.overrideWith((ref) => c = CompanionController(
            ai: ai,
            settingsOf: () => const AppSettings(aiApiKey: 'k'),
            history: MemoryHistory(raw: history),
            stt: SttService(),
            tts: tts,
            geocodingOf: () =>
                GeocodingService(const AppSettings(), LearnedRegionsStore()),
            mic: _Mic.new,
          )),
    ]);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
    expect(_Mic.opened, 0, reason: '收工时麦克风必须是放掉的');
  }

  Future<void> bigEnough(WidgetTester tester) =>
      expectLater(tester, meetsGuideline(androidTapTargetGuideline));

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    testWidgets('$name：空着、长回复、断了、通话、历史都不溢出，按钮够大', (tester) async {
      await open(tester, size: size);
      expect(find.text('嗨，我是小岚！'), findsOneWidget);
      await bigEnough(tester);

      await tester.enterText(find.byType(TextField), '附近怎么散步');
      await tester.tap(find.byTooltip('发送'));
      await settle(tester, 2);
      expect(find.text('正在想…'), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse,
          reason: '接下来是读回复，键盘别挡着');
      ai.say(_long);
      await settle(tester, 3);
      final question = tester.getTopLeft(find.text('附近怎么散步'));
      ai.say(_long);
      await settle(tester, 3);
      expect(tester.getTopLeft(find.text('附近怎么散步')), question,
          reason: '回复往下长，正在看的地方不动');
      c.stop();
      await settle(tester);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -5000));
      await settle(tester);
      expect(find.text('接着说'), findsOneWidget);
      await bigEnough(tester);

      await tester.tap(find.byTooltip('语音通话'));
      await settle(tester, 3);
      expect(find.text('在听你说'), findsOneWidget);
      final talk = SoundFocus.shared.borrow(urgent: true);
      await settle(tester, 3);
      expect(find.text('先等等'), findsOneWidget);
      expect(find.text('对讲说完再接着聊'), findsOneWidget);
      talk.giveBack();
      await settle(tester, 3);
      expect(find.text('在听你说'), findsOneWidget);
      expect(find.text('接着说'), findsNothing, reason: '通话里不插一条进来');
      expect(find.byType(ChatInput), findsNothing);
      await bigEnough(tester);
      await tester.tap(find.text('历史'));
      await settle(tester, 3);
      expect(find.text('正在通话，挂断后才能换对话'), findsOneWidget);
      await tester.tap(find.byTooltip('挂断').first);
      await settle(tester);
      await bigEnough(tester);
      expect(find.text('附近怎么散步'), findsOneWidget);
      await close(tester);
    });

    testWidgets('$name：弹出键盘还看得见最近一问和输入框', (tester) async {
      await open(tester, size: size);
      await tester.enterText(find.byType(TextField), '附近怎么散步');
      await tester.tap(find.byTooltip('发送'));
      ai.say(_long);
      await ai.done();
      await settle(tester);
      // 车机输入法占掉 57% 的高度。
      final keyboard = size.height * (size.width > size.height ? .57 : .4);
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await settle(tester);
      expect(find.text('附近怎么散步').hitTestable(), findsOneWidget);
      expect(tester.getRect(find.byType(ChatInput)).bottom,
          lessThanOrEqualTo(size.height - keyboard));
      await close(tester);
    });
  }

  testWidgets('历史：点开接着聊；删一段、全部清空都要先确认', (tester) async {
    await open(tester,
        history: '{"v":2,"sessions":['
            '{"id":"b","updatedAt":"2026-12-20T09:00:00","title":"早饭吃什么",'
            '"messages":[{"role":"user","text":"早饭吃什么","at":"2026-12-20T09:00:00"}]},'
            '{"id":"a","updatedAt":"2026-12-19T09:00:00","title":"怎么去车站",'
            '"messages":[{"role":"user","text":"怎么去车站","at":"2026-12-19T09:00:00"},'
            '{"role":"assistant","text":"坐 3 路","at":"2026-12-19T09:00:00"}]}]}');
    expect(find.descendant(of: find.byType(ChatView), matching: find.text('早饭吃什么')),
        findsOneWidget);
    await tester.tap(find.text('历史'));
    await settle(tester, 3);
    await tester.tap(find.text('怎么去车站'));
    await settle(tester, 3);
    expect(find.text('坐 3 路'), findsOneWidget);

    await tester.tap(find.text('历史'));
    await settle(tester, 3);
    await tester.tap(find.byTooltip('删除这段对话').last);
    await settle(tester);
    await tester.tap(find.text('取消'));
    await settle(tester);
    expect(c.sessions.length, 2);
    await tester.tap(find.byTooltip('删除这段对话').last);
    await settle(tester);
    await tester.tap(find.text('删除'));
    await settle(tester);
    expect([for (final s in c.sessions) s.id], ['b']);

    await tester.tap(find.text('全部清空'));
    await settle(tester);
    await tester.tap(find.text('清空'));
    await settle(tester);
    expect(c.sessions, isEmpty);
    expect(find.text('还没聊过'), findsOneWidget);
    await close(tester);
  });

  testWidgets('更早的往上翻得到；问了新的，又从新的看起', (tester) async {
    await open(tester);
    for (var i = 1; i <= 4; i++) {
      await tester.enterText(find.byType(TextField), '第 $i 问');
      await tester.tap(find.byTooltip('发送'));
      ai.say(_long);
      await ai.done();
      await settle(tester, 3);
      expect(find.text('第 $i 问').hitTestable(), findsOneWidget);
    }
    await tester.fling(find.byType(CustomScrollView), const Offset(0, 4000), 9000);
    await settle(tester, 30);
    expect(find.text('第 1 问').hitTestable(), findsOneWidget);
    await tester.enterText(find.byType(TextField), '第 5 问');
    await tester.tap(find.byTooltip('发送'));
    await settle(tester, 3);
    expect(find.text('第 5 问').hitTestable(), findsOneWidget);
    await ai.done();
    await close(tester);
  });

  testWidgets('一个字一个字往外冒时，只有那条气泡重画，十来次而不是几百次', (tester) async {
    await open(tester);
    await tester.enterText(find.byType(TextField), '讲个故事');
    await tester.tap(find.byTooltip('发送'));
    await settle(tester, 2);
    var book = 0, bubble = 0;
    c.addListener(() => book++);
    c.messages.last.addListener(() => bubble++);
    for (var i = 0; i < 200; i++) {
      ai.say('字');
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(book, 0);
    expect(bubble, inInclusiveRange(8, 11));
    await ai.done();
    await close(tester);
  });

  testWidgets('没有能说话的声音：拨号前就说清楚，能直接去设置', (tester) async {
    tts.why = '这台设备没有会说中文的系统语音';
    await open(tester);
    await tester.tap(find.byTooltip('语音通话'));
    await settle(tester);
    expect(find.text('这台设备没有会说中文的系统语音'), findsOneWidget);
    expect(find.text('去设置'), findsOneWidget);
    expect(c.inCall, isFalse);
    await close(tester);
  });

  testWidgets('通话自己断了：留一句为什么，点掉才消失', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('语音通话'));
    await settle(tester, 3);
    c.call.hangUp('五分钟没人说话，已经挂断');
    await settle(tester, 3);
    expect(find.text('五分钟没人说话，已经挂断'), findsOneWidget);
    await bigEnough(tester);
    await tester.tap(find.byTooltip('知道了'));
    await settle(tester, 3);
    expect(find.text('五分钟没人说话，已经挂断'), findsNothing);
    await close(tester);
  });

  testWidgets('照片已经不在了：气泡里说明，不报错', (tester) async {
    await open(tester);
    c.messages.addAll([
      AiMessage(role: 'user', text: '这是什么', imagePath: '/没有/这张.jpg'),
      AiMessage(role: 'assistant', problem: '这张照片打不开，换一张试试'),
    ]);
    c.setCardOpen(true);
    await tester.pump();
    // 读文件走的是真的时间。
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await settle(tester);
    expect(find.text('照片已经不在这台设备上了'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    await close(tester);
  });
}
