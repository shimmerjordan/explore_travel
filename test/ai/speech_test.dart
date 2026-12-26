import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/ai/ai_service.dart';
import 'package:explore_journal/services/ai/stt_service.dart';
import 'package:explore_journal/services/ai/tts_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_sound.dart';
import 'fake_ai.dart';
import 'voice_samples.dart';

/// 不真的出声，记下放了什么。
class _Quiet extends TtsService {
  _Quiet() : super(retryAfter: const Duration(milliseconds: 10));
  final played = <int>[];
  @override
  Future<void> play(Uint8List audio) async => played.add(audio.length);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  // 测试框架默认把网络请求都拦成 400。
  HttpOverrides.global = null;

  group('语音识别', () {
    late FakeAiServer server;
    late SttService stt;
    final voice = VoiceSamples();
    final pcm = pcmOf([...voice.silence(.3), ...voice.speech(5)]);
    setUp(() async {
      server = FakeAiServer();
      await server.start();
      stt = SttService(retryAfter: const Duration(milliseconds: 10));
    });
    tearDown(() => server.stop());

    Future<String> hear() =>
        stt.transcribe(settings: server.settings, pcm: pcm);
    String body(int i) => latin1.decode(server.requests[i].body);

    test('发 FLAC，比 WAV 小四成以上', () async {
      server.replies = [server.answer(200, {'text': '附近有什么好吃的'})];
      expect(await hear(), '附近有什么好吃的');
      expect(body(0), allOf(contains('filename="speech.flac"'), contains('fLaC')));
      final wav = pcm.length + 44;
      expect(server.received, lessThan(wav * .6));
      // ignore: avoid_print
      print('[STT] 5 秒话：WAV $wav → 实发 ${server.received} 字节');
    });

    test('服务器不收 FLAC：改发 WAV，后面不再碰壁', () async {
      server.replies = [
        server.answer(400, {'message': 'unsupported format'}),
        server.answer(200, {'text': '你好'}),
      ];
      expect(await hear(), '你好');
      expect(await hear(), '你好');
      expect(server.requests, hasLength(3));
      expect(body(1), allOf(contains('speech.wav'), contains('RIFF')));
      expect(body(2), contains('speech.wav'));
    });

    test('断线自己再试；对着噪声回的句号、表情当没听到', () async {
      server.replies = [server.drop, server.answer(200, {'text': '。😊 '})];
      expect(await hear(), '');
      expect(server.requests, hasLength(2));
    });

    test('密钥不对：不重试，说清楚', () async {
      server.replies = [server.answer(401, {'message': 'bad key'})];
      await expectLater(
          hear(),
          throwsA(isA<AiException>()
              .having((e) => e.message, 'message', contains('密钥'))));
      expect(server.requests, hasLength(1));
    });
  });

  group('在线语音', () {
    late FakeAiServer server;
    late _Quiet tts;
    setUp(() async {
      server = FakeAiServer();
      await server.start();
      tts = _Quiet();
    });
    tearDown(() => server.stop());

    test('同一句只合成一次；换了音色才重来', () async {
      server.replies = [server.answer(200, List.filled(300, 7), type: 'audio/mpeg')];
      final s = server.settings;
      for (final said in ['你好呀！', '**你好呀！**', '再见。', '你好呀！']) {
        await (await tts.prepare(s, said))();
      }
      expect(server.requests, hasLength(2));
      expect(tts.played, [300, 300, 300, 300]);
      await tts.prepare(s.copyWith(ttsVoice: '别的'), '你好呀！');
      expect(server.requests, hasLength(3));
      expect(server.json(0)['input'], '你好呀！');
    });

    test('合成失败的不会被记住，下次还会再试', () async {
      server.replies = [
        server.answer(400, {'message': 'x'}),
        server.answer(200, [1, 2, 3], type: 'audio/mpeg'),
      ];
      await expectLater(tts.prepare(server.settings, '好'), throwsA(isA<AiException>()));
      await (await tts.prepare(server.settings, '好'))();
      expect(tts.played, [3]);
    });

    test('火山没填 AppID：拨号前就说', () async {
      const s = AppSettings(ttsEngine: 'volcano');
      expect(await tts.whyNot(s), contains('AppID'));
      expect(
          await tts.whyNot(s.copyWith(volcTtsAppId: 'a', volcTtsToken: 't')),
          isNull);
    });
  });

  group('系统语音', () {
    const channel = MethodChannel('flutter_tts');
    const s = AppSettings();
    final calls = <String>[];
    Object? Function(String method) reply = (_) => 1;
    setUp(() {
      calls.clear();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (call) async {
        calls.add(call.method);
        final r = reply(call.method);
        return r is Future ? await r : r;
      });
    });
    tearDown(() => binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));

    testWidgets('有中文语音就能打；没有、或者干脆不回话，六秒内给出能照做的提示', (tester) async {
      reply = (_) => true;
      expect(await TtsService().whyNot(s), isNull);
      reply = (_) => false;
      expect(await TtsService().whyNot(s), contains('换成在线的'));
      reply = (_) => Completer<Object?>().future;
      String? why;
      unawaited(TtsService().whyNot(s).then((w) => why = w));
      await tester.pump(const Duration(milliseconds: 6100));
      expect(why, contains('换成在线的'));
    });

    testWidgets('念完不通知的手机：按字数估着等，十个字不超过 8 秒', (tester) async {
      reply = (m) => m == 'speak' ? Completer<Object?>().future : 1;
      final tts = TtsService();
      final say = await tts.prepare(s, '前面路口左转有家店。');
      Object? error;
      unawaited(say().catchError((Object e) {
        error = e;
      }));
      await tester.pump(const Duration(seconds: 7));
      expect(error, isNull);
      await tester.pump(const Duration(milliseconds: 1100));
      expect('$error', contains('没有反应'));
      expect(calls.last, 'stop');
    });

    testWidgets('导航插进来：先停，等它说完把这句重念；叫停的就不再念', (tester) async {
      final sound = FakeSound();
      var saying = Completer<Object?>();
      reply = (m) {
        if (m == 'speak') return (saying = Completer()).future;
        if (m == 'stop' && !saying.isCompleted) saying.complete(0);
        return 1;
      };
      int spoken() => calls.where((m) => m == 'speak').length;
      final tts = TtsService();
      final say = await tts.prepare(s, '前面路口左转。');
      String? end;
      void go() => unawaited(
          say().then((_) => end = '念完了', onError: (Object e) => end = '$e'));

      go();
      await tester.pump();
      await sound.change(-3);
      await tester.pump();
      expect((spoken(), calls.last, end), (1, 'stop', null));
      await sound.change(1);
      await tester.pump();
      expect(spoken(), 2);
      saying.complete(1);
      await tester.pump();
      expect(end, '念完了');
      expect(sound.log, ['borrow', 'giveBack']);

      go();
      await tester.pump();
      await sound.change(-3);
      await tts.stop();
      await sound.change(1);
      await tester.pump();
      expect(spoken(), 3);
      expect(sound.log.last, 'giveBack');
    });
  });

  test('按句子切：短的并着念，长的在逗号断开，半句留着', () {
    final carry = StringBuffer('好的！我们先去西湖。然后');
    expect(takeSentences(carry), ['好的！我们先去西湖。']);
    carry.write('吃饭');
    expect(takeSentences(carry), isEmpty);
    expect(takeSentences(carry, all: true), ['然后吃饭']);
    expect('$carry', isEmpty);
    expect(takeSentences(StringBuffer('${'一' * 50}，${'二' * 50}')),
        ['${'一' * 50}，']);
    expect(takeSentences(StringBuffer('**\n---😀'), all: true), isEmpty);
    expect(speakable('## 第一天 🏔️ **西湖**\n- 断桥'), '第一天 西湖 断桥');
  });
}
