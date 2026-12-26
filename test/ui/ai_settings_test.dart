import 'dart:async';

import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/ai/ai_service.dart';
import 'package:explore_journal/services/ai/tts_service.dart';
import 'package:explore_journal/ui/settings/ai_settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/screens.dart';

class _Ai extends AiService {
  final tried = <AppSettings>[];
  AiException? error;
  @override
  Future<Duration> ping(AppSettings settings) async {
    tried.add(settings);
    if (error != null) throw error!;
    return const Duration(milliseconds: 820);
  }
}

class _Tts extends TtsService {
  String? why;
  AiException? error;
  Completer<void>? talking;
  final said = <String>[];
  int stopped = 0;

  @override
  Future<String?> whyNot(AppSettings s) async => why;
  @override
  Future<Speech> prepare(AppSettings s, String sentence) async {
    if (error != null) throw error!;
    return () {
      said.add('${s.ttsEngine} ${s.volcTtsAppId ?? ''}');
      return (talking = Completer()).future;
    };
  }

  @override
  Future<void> stop() async => stopped++;
}

const _screens = {...screens, '手机横屏': Size(852, 393)};

void main() {
  late AppDb db;
  late _Ai ai;
  late _Tts tts;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
    ai = _Ai();
    tts = _Tts();
  });
  tearDown(() => db.close());

  Future<ProviderContainer> open(WidgetTester tester,
          [Size size = const Size(1368, 540)]) =>
      openPage(tester, size, const AiSettingsScreen(), db: db, overrides: [
        aiServiceProvider.overrideWithValue(ai),
        ttsServiceProvider.overrideWithValue(tts),
      ]);

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  }

  Finder field(String label) => find.widgetWithText(TextField, label);
  Future<void> show(WidgetTester tester, Finder what) async {
    await tester.scrollUntilVisible(what, 120,
        scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(what);
    await settle(tester, 3);
  }

  for (final MapEntry(key: name, value: size) in _screens.entries) {
    testWidgets('$name：三种声音、折叠的全打开，从头翻到尾都不溢出，按钮够大', (tester) async {
      final container = await open(tester, size);
      Future<void> bigEnough() =>
          expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await bigEnough();
      for (final engine in ['system', 'volcano', 'openai']) {
        await container.read(settingsProvider.notifier).update((s) =>
            s.copyWith(
                ttsEngine: engine, sttBaseUrl: 'https://api.groq.com/openai/v1'));
        await settle(tester, 3);
        for (final group in ['音色和语速', '看照片的模型、旅伴的性格', '语音识别']) {
          await show(tester, find.text(group));
          final tile = find.ancestor(
              of: find.text(group), matching: find.byType(ExpansionTile));
          if (find
              .descendant(of: tile, matching: find.byType(TextField))
              .evaluate()
              .isEmpty) {
            await tester.tap(find.text(group));
            await settle(tester, 4);
          }
          await bigEnough();
        }
        await tester.fling(
            find.byType(ListView), const Offset(0, 3000), 9000);
        await settle(tester, 20);
      }
      await close(tester);
    });
  }

  testWidgets('打开只见地址、密钥、模型三格；报错里提到的那一栏找得到', (tester) async {
    await open(tester, const Size(393, 852));
    expect(find.byType(TextField), findsNWidgets(3));
    await show(tester, find.textContaining('看照片的模型'));
    await tester.tap(find.textContaining('看照片的模型'));
    await settle(tester, 4);
    expect(field('看照片的模型'), findsOneWidget);
    expect(find.textContaining('清空'), findsNothing);
    await close(tester);
  });

  testWidgets('测试连接用的是刚打的字；通不通都说清楚', (tester) async {
    await open(tester);
    await tester.enterText(field('地址'), ' https://ai.example.com/v1 ');
    await tester.enterText(field('密钥'), 'sk-new');
    await tester.tap(find.text('测试连接'));
    await settle(tester, 2);
    expect(ai.tried.single.aiBaseUrl, 'https://ai.example.com/v1');
    expect(ai.tried.single.aiApiKey, 'sk-new');
    expect(find.text('接通了，0.8 秒有回应'), findsOneWidget);

    ai.error = const AiException('没有这个模型，看看名字有没有写错');
    await tester.tap(find.text('测试连接'));
    await settle(tester, 2);
    expect(find.text('没有这个模型，看看名字有没有写错'), findsOneWidget);
    expect(find.textContaining('接通了'), findsNothing);
    await close(tester);
  });

  testWidgets('密钥清空就是撤掉', (tester) async {
    final container = await open(tester);
    await container
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(aiApiKey: 'sk-old'));
    await settle(tester, 2);
    await tester.enterText(field('密钥'), '');
    await settle(tester);
    expect(container.read(settingsProvider).aiApiKey, isEmpty);
    await container.read(settingsProvider.notifier).reload();
    expect(container.read(settingsProvider).aiApiKey ?? '', isEmpty);
    await close(tester);
  });

  testWidgets('试听：没有语音引擎、服务出错、念完了，各有说法；离开页面就闭嘴', (tester) async {
    await open(tester, const Size(393, 852));
    tts.why = '这台设备没有会说中文的系统语音';
    await tester.tap(find.text('试听'));
    await settle(tester, 2);
    expect(find.text('这台设备没有会说中文的系统语音'), findsOneWidget);
    expect(tts.said, isEmpty);

    tts
      ..why = null
      ..error = const AiException('密钥没填，或者不对');
    await tester.tap(find.text('试听'));
    await settle(tester, 2);
    expect(find.text('密钥没填，或者不对'), findsOneWidget);

    tts.error = null;
    await tester.tap(find.text('试听'));
    await settle(tester, 2);
    expect(find.text('请稍等…'), findsOneWidget);
    tts.talking!.complete();
    await settle(tester, 2);
    expect(find.textContaining('念完了'), findsOneWidget);
    expect(tts.stopped, 0);

    await tester.tap(find.text('试听'));
    await settle(tester, 2);
    await tester.pageBack();
    await settle(tester);
    expect(tts.stopped, 1);
    tts.talking!.complete();
    await close(tester);
  });

  testWidgets('换成火山：缺账号就自动展开；点现成的音色不会冲掉刚打的字', (tester) async {
    final container = await open(tester, const Size(393, 852));
    expect(field('AppID'), findsNothing);
    await tester.tap(find.text('火山引擎'));
    await settle(tester);
    await show(tester, field('AppID'));
    await tester.enterText(field('AppID'), '12345');
    await show(tester, find.text('灿灿'));
    await tester.tap(find.text('灿灿'));
    await settle(tester);
    final s = container.read(settingsProvider);
    expect(s.volcTtsAppId, '12345');
    expect(s.volcTtsVoice, 'zh_female_cancan_mars_bigtts');
    expect(field('zh_female_cancan_mars_bigtts'), findsOneWidget);
    await close(tester);
  });

  testWidgets('识别和聊天不是同一家又没填密钥：提醒一声；地址空着算默认那家', (tester) async {
    final container = await open(tester, const Size(393, 852));
    Future<void> use(String chat, String stt) async {
      await container.read(settingsProvider.notifier).update(
          (s) => s.copyWith(aiBaseUrl: chat, sttBaseUrl: stt));
      await settle(tester, 3);
      await show(tester, find.text('语音识别'));
    }

    await use('https://api.deepseek.com/v1', 'https://api.siliconflow.cn/v1');
    expect(find.textContaining('可能要另填密钥'), findsOneWidget);
    await use('', 'https://api.siliconflow.cn/v1');
    expect(find.textContaining('可能要另填密钥'), findsNothing);
    await close(tester);
  });

  testWidgets('拖语速：松手才存一次', (tester) async {
    final container = await open(tester, const Size(393, 852));
    await show(tester, find.text('音色和语速'));
    await tester.tap(find.text('音色和语速'));
    await settle(tester, 4);
    await show(tester, find.byType(Slider));
    var saved = 0;
    container.listen(settingsProvider, (_, __) => saved++);
    final hand = await tester.startGesture(tester.getCenter(find.byType(Slider)));
    for (var i = 0; i < 20; i++) {
      await hand.moveBy(const Offset(4, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(saved, 0);
    await hand.up();
    await settle(tester, 3);
    expect(saved, 1);
    expect(container.read(settingsProvider).ttsSpeed, greaterThan(1.2));
    await close(tester);
  });
}
