import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/services/ai/ai_service.dart';
import 'package:explore_journal/services/ai/stt_service.dart';
import 'package:explore_journal/services/ai/trip_plan.dart';
import 'package:explore_journal/services/ai/tts_service.dart';
import 'package:explore_journal/services/ai/voice_call.dart';
import 'package:explore_journal/services/device/sound_focus.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_sound.dart';
import 'fake_ai.dart';
import 'voice_samples.dart';

/// 假麦克风：数着开了几个、关了几个。
class _Mic implements Mic {
  _Mic(this.rig);
  final _Rig rig;
  StreamController<Uint8List>? sound;

  @override
  Future<bool> allowed() async => rig.micAllowed;

  @override
  Future<Stream<Uint8List>> open() async {
    rig.mics.add(this);
    if (rig.micError != null) throw rig.micError!;
    if (rig.micHangs) return Completer<Stream<Uint8List>>().future;
    sound = StreamController<Uint8List>.broadcast();
    return sound!.stream;
  }

  @override
  Future<bool> taken() async => rig.micTaken;

  @override
  Future<void> close() async {
    rig.mics.remove(this);
    await sound?.close();
  }
}

class _Stt extends SttService {
  _Stt(this.rig);
  final _Rig rig;

  @override
  Future<String> transcribe({
    required AppSettings settings,
    required Uint8List pcm,
    CancelToken? cancelToken,
  }) async {
    rig.uploaded.add(pcm.length);
    rig.micMustBeFree('识别');
    if (rig.sttWait != null) await rig.sttWait!.future;
    final next = rig.heard.length > 1 ? rig.heard.removeAt(0) : rig.heard.single;
    if (next is AiException) throw next;
    return next as String;
  }
}

class _Tts extends TtsService {
  _Tts(this.rig);
  final _Rig rig;
  Completer<void>? _talking;

  @override
  Future<String?> whyNot(AppSettings s) async => rig.silent;

  @override
  Future<Speech> prepare(AppSettings s, String sentence) async {
    rig.log.add('备 $sentence');
    await Future<void>.delayed(const Duration(seconds: 1));
    if (rig.badSentences.any(sentence.contains)) {
      throw const AiException('网络断了', transient: true);
    }
    return () async {
      rig.micMustBeFree('说话');
      rig.log.add('念 $sentence');
      _talking = Completer();
      final end = Timer(const Duration(seconds: 2), _finish);
      await _talking!.future;
      end.cancel();
      rig.log.add('完 $sentence');
    };
  }

  void _finish() {
    if (_talking?.isCompleted == false) _talking!.complete();
  }

  @override
  Future<void> stop() async => _finish();
}

class _Ai extends AiService {
  _Ai(this.rig);
  final _Rig rig;
  @override
  Stream<String> chatStream({
    required AppSettings settings,
    required List<Map<String, dynamic>> messages,
    String? model,
    double temperature = 0.8,
    int maxTokens = 1024,
    CancelToken? cancelToken,
  }) async* {
    rig.maxTokens = maxTokens;
    if (rig.aiError != null) throw rig.aiError!;
    for (final piece in rig.reply) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (cancelToken!.isCancelled) return;
      yield piece;
    }
  }
}

class _Rig {
  _Rig(this.tester) {
    book = TripBook(
        ai: _Ai(this),
        settingsOf: () => const AppSettings(aiApiKey: 'k'),
        history: MemoryHistory());
    call = VoiceCall(
        book: book,
        stt: _Stt(this),
        tts: _Tts(this),
        mic: () => _Mic(this),
        now: () => tester.binding.clock.now().add(slept))
      ..addListener(() => shown.add('${call.phase.name} ${call.hint}'));
  }

  final WidgetTester tester;
  late final TripBook book;
  late final VoiceCall call;

  bool micAllowed = true, micHangs = false, micTaken = false;
  Object? micError;
  String? silent;
  List<Object> heard = ['附近有什么好吃的'];
  Completer<void>? sttWait;
  AiException? aiError;
  List<String> reply = ['前面路口有家', '小笼包，很不错。', '要不要我带你', '走过去看看呀？'];
  Set<String> badSentences = {};
  int? maxTokens;

  final faults = <String>[];
  void micMustBeFree(String when) {
    if (mics.isNotEmpty) faults.add('$when的时候麦克风还开着');
  }

  /// 设备睡过去的时间：计时器不走，钟在走。
  Duration slept = Duration.zero;

  /// 现在开着的麦克风。
  final mics = <_Mic>[];
  final uploaded = <int>[];
  final log = <String>[];
  final shown = <String>[];
  final voice = VoiceSamples();

  Future<void> wait(num seconds) async {
    for (var i = 0; i < seconds * 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 对着麦克风放一段声音，一边放一边走时间。
  Future<void> play(List<double> wave) async {
    for (final chunk in chunks(pcmOf(wave), 3200)) {
      mics.lastOrNull?.sound?.add(chunk);
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> say() async => play([
        ...voice.silence(.5),
        ...voice.speech(2),
        ...voice.silence(1.2),
      ]);

  Future<void> close() async {
    call.dispose();
    await wait(5);
    expect(mics, isEmpty, reason: '收工时麦克风必须是放掉的');
    expect(faults, isEmpty);
    // ignore: invalid_use_of_protected_member
    expect(SoundFocus.shared.hasListeners, isFalse);
    book.dispose();
  }
}

void main() {
  void check(String name, Future<void> Function(_Rig r) body) =>
      testWidgets(name, (tester) async {
        final r = _Rig(tester);
        await body(r);
        await r.close();
      });

  check('一来一回：听完放掉麦克风，念第一句时已经在备第二句，念完接着听', (r) async {
    expect(await r.call.start(), isNull);
    await r.wait(.1);
    expect(r.call.phase, CallPhase.listening);
    expect(r.mics, hasLength(1));
    await r.say();
    expect(r.call.phase, isNot(CallPhase.listening));
    await r.wait(8);
    expect(r.log, [
      '备 前面路口有家小笼包，很不错。',
      '念 前面路口有家小笼包，很不错。',
      '备 要不要我带你走过去看看呀？',
      '完 前面路口有家小笼包，很不错。',
      '念 要不要我带你走过去看看呀？',
      '完 要不要我带你走过去看看呀？',
    ]);
    expect(r.call.phase, CallPhase.listening);
    expect(r.mics, hasLength(1));
    expect([for (final m in r.book.messages) m.text],
        ['附近有什么好吃的', '前面路口有家小笼包，很不错。要不要我带你走过去看看呀？']);
    expect(r.maxTokens, 320);
    expect(r.uploaded.single / 32000, inInclusiveRange(1.8, 2.8));
  });

  check('挂断后马上重拨：老循环不复活，一句话只答一遍', (r) async {
    await r.call.start();
    await r.wait(1);
    r.call.hangUp();
    expect(r.call.active, isFalse);
    expect(r.call.ended, isNull);
    await r.call.start();
    await r.wait(1);
    expect(r.mics, hasLength(1));
    await r.say();
    await r.wait(8);
    expect(r.uploaded, hasLength(1));
    expect(r.book.messages, hasLength(2));
    await r.play(r.voice.road(60));
    expect(r.mics, hasLength(1));
  });

  check('识别到一半挂断再重拨：上一通的结果作废', (r) async {
    r.sttWait = Completer();
    await r.call.start();
    await r.wait(.2);
    await r.say();
    expect(r.call.phase, CallPhase.thinking);
    r.call.hangUp();
    await r.call.start();
    await r.wait(.2);
    r.sttWait!.complete();
    await r.wait(3);
    expect(r.book.messages, isEmpty);
    expect(r.call.phase, CallPhase.listening);
    expect(r.mics, hasLength(1));
  });

  check('连点两下拨号只接一通；接通前挂断就不接了', (r) async {
    unawaited(r.call.start());
    unawaited(r.call.start());
    await r.wait(.5);
    expect(r.mics, hasLength(1));
    r.call.hangUp();
    await r.wait(.5);
    unawaited(r.call.start());
    r.call.hangUp();
    await r.wait(1);
    expect(r.mics, isEmpty);
    expect(r.call.active, isFalse);
  });

  check('识别失败：原因停 3 秒再接着听；中间成功一次就从头数', (r) async {
    const broken = AiException('现在没有网络');
    r.heard = [broken, broken, '你好呀', broken, broken, broken];
    await r.call.start();
    await r.wait(.2);
    await r.say();
    expect((r.call.phase, r.call.hint), (CallPhase.trouble, '现在没有网络'));
    await r.wait(2);
    expect(r.call.hint, '现在没有网络');
    await r.wait(1.5);
    expect(r.call.phase, CallPhase.listening);
    await r.say();
    await r.wait(4);
    await r.say(); // 这次成了
    await r.wait(8);
    for (var i = 0; i < 2; i++) {
      await r.say();
      await r.wait(4);
    }
    expect(r.call.active, isTrue);
    await r.say();
    expect(r.call.active, isFalse);
    expect(r.call.ended, '现在没有网络。连着三次没成，先挂断了');
    expect(r.mics, isEmpty);
  });

  check('模型出错也算没成，空的回复不念', (r) async {
    r.aiError = const AiException('账户余额不足，或者免费额度用完了');
    await r.call.start();
    await r.wait(.2);
    await r.say();
    await r.wait(.3);
    expect((r.call.phase, r.call.hint),
        (CallPhase.trouble, '账户余额不足，或者免费额度用完了'));
    expect(r.log, isEmpty);
  });

  check('五分钟没人说话：自动挂断，写明原因', (r) async {
    await r.call.start();
    await r.wait(.2);
    for (var i = 0; i < 29; i++) {
      await r.play(r.voice.road(10));
    }
    expect(r.call.active, isTrue);
    await r.play(r.voice.road(12));
    expect(r.call.active, isFalse);
    expect(r.call.ended, contains('五分钟没人说话'));
    expect(r.uploaded, isEmpty);
    expect(r.mics, isEmpty);
  });

  check('麦克风只给一串零：八秒后说清楚，有声音了就收回，不挂断', (r) async {
    await r.call.start();
    await r.wait(.2);
    await r.play(r.voice.silence(7));
    expect(r.call.hint, '说完停一下就好');
    await r.play(r.voice.silence(2));
    expect(r.call.phase, CallPhase.listening);
    expect(r.call.hint, contains('一点声音都没收到'));
    final said = r.shown.length;
    await r.play(r.voice.silence(20));
    expect(r.shown.length, said, reason: '说一遍就够，不反复重画');
    await r.play(r.voice.road(1));
    expect(r.call.hint, '说完停一下就好');
    await r.play(r.voice.silence(20));
    expect(r.call.hint, '说完停一下就好', reason: '出过声就是好的，安静抹成零不算');
    await r.say();
    await r.wait(8);
    expect(r.book.messages, hasLength(2));
  });

  check('一直只有零：挂断时说的是麦克风，不是没人说话', (r) async {
    await r.call.start();
    await r.wait(.2);
    for (var i = 0; i < 31 && r.call.active; i++) {
      await r.play(r.voice.silence(10));
    }
    expect(r.call.ended, contains('麦克风可能关着'));
    expect(r.mics, isEmpty);
  });

  check('一直误听成噪声也不会没完没了', (r) async {
    r.heard = [''];
    await r.call.start();
    await r.wait(.2);
    for (var i = 0; i < 100 && r.call.active; i++) {
      await r.say();
    }
    expect(r.call.ended, contains('五分钟没人说话'));
    expect(r.book.messages, isEmpty);
  });

  group('麦克风起不来：三次都不行就挂断', () {
    for (final (name, broken) in [
      ('没有声音', (_Rig r) {}),
      ('一直打不开', (_Rig r) => r.micHangs = true),
      ('直接报错', (_Rig r) => r.micError = StateError('mic')),
    ]) {
      check(name, (r) async {
        broken(r);
        await r.call.start();
        await r.wait(5.5);
        expect(r.call.phase, CallPhase.trouble);
        await r.wait(25);
        expect(r.call.active, isFalse);
        expect(r.call.ended, contains('连着三次'));
        expect(r.mics, isEmpty);
      });
    }
  });

  check('声音被别的应用要走了：让给它，挂断', (r) async {
    await r.call.start();
    await r.wait(.2);
    await r.play(r.voice.road(1));
    r.micTaken = true;
    await r.wait(16);
    expect(r.call.ended, contains('别的应用在用声音'));
  });

  void lifecycle(_Rig r, List<AppLifecycleState> states) =>
      states.forEach(r.tester.binding.handleAppLifecycleStateChanged);
  const leave = [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused];
  const back = [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed];

  check('锁屏、切走一会儿回来：接着打；超过一分钟：自动挂断', (r) async {
    await r.call.start();
    await r.wait(.2);
    lifecycle(r, leave);
    await r.play(r.voice.road(40));
    lifecycle(r, back);
    expect(r.call.active, isTrue);
    lifecycle(r, leave);
    await r.play(r.voice.road(58));
    expect(r.call.active, isTrue);
    await r.play(r.voice.road(3));
    expect(r.call.ended, contains('退到后台一分钟'));
    expect(r.mics, isEmpty);
    lifecycle(r, back);
  });

  check('车机睡了一夜再醒：计时器没走，看钟挂断', (r) async {
    await r.call.start();
    await r.wait(.2);
    lifecycle(r, leave);
    r.slept = const Duration(hours: 9);
    lifecycle(r, back);
    await r.wait(.2);
    expect(r.call.ended, contains('离开了一阵'));
    expect(r.mics, isEmpty);
  });

  check('有的车机睡觉不打招呼：醒来听到第一声就发现时间过了', (r) async {
    await r.call.start();
    await r.wait(.2);
    await r.play(r.voice.road(1));
    r.slept = const Duration(hours: 9);
    await r.play(r.voice.road(1));
    expect(r.call.active, isFalse);
    expect(r.mics, isEmpty);
  });

  check('某一句合成不出来：跳过它，后面的照念', (r) async {
    r.reply = ['第一句话说完了。', '第二句话说完了。', '第三句话说完了。'];
    r.badSentences = {'第二句'};
    await r.call.start();
    await r.wait(.2);
    await r.say();
    await r.wait(9);
    expect(r.log.where((l) => l.startsWith('念')),
        ['念 第一句话说完了。', '念 第三句话说完了。']);
    expect(r.shown, contains('speaking 有一句没念出来，看屏幕上的字'));
    expect(r.call.phase, CallPhase.listening);
  });

  check('一句都念不出来算没成，字还在屏幕上', (r) async {
    r.badSentences = {'。', '？'};
    await r.call.start();
    await r.wait(.2);
    await r.say();
    await r.wait(4);
    expect((r.call.phase, r.call.hint), (CallPhase.trouble, '网络断了'));
    expect(r.book.messages.last.text, contains('小笼包'));
  });

  check('打断：马上闭嘴，回来听我说', (r) async {
    await r.call.start();
    await r.wait(.2);
    await r.say();
    await r.wait(2);
    expect(r.call.phase, CallPhase.speaking);
    r.call.interrupt();
    await r.wait(.2);
    expect(r.call.phase, CallPhase.listening);
    expect(r.mics, hasLength(1));
    expect(r.log.where((l) => l.startsWith('念')), hasLength(1));
  });

  check('没有会说中文的语音、没有麦克风权限：拨号前就说，不接通', (r) async {
    r.silent = '这台设备没有会说中文的系统语音';
    expect(await r.call.start(), contains('系统语音'));
    r.silent = null;
    r.micAllowed = false;
    expect(await r.call.start(), contains('麦克风权限'));
    expect(r.call.active, isFalse);
    expect(r.shown.last, 'off ');
  });

  check('整通电话都借着声音，挂了才还', (r) async {
    final sound = FakeSound();
    await r.call.start();
    await r.wait(.1);
    await r.say();
    await r.wait(8);
    expect(r.call.phase, CallPhase.listening);
    expect(sound.log, ['borrow'], reason: '两句中间还了，别的应用的歌会冒出来');
    r.call.hangUp();
    await r.wait(.1);
    expect(sound.log, ['borrow', 'giveBack']);
  });

  check('不管拨到哪一步就挂了：借来的声音都还', (r) async {
    for (var step = 0; step < 20; step++) {
      unawaited(r.call.start());
      for (var i = 0; i < step; i++) {
        await null;
      }
      r.call.hangUp();
      await r.wait(.1);
      expect(SoundFocus.shared.busy, isFalse, reason: '第 $step 步');
    }
  });

  check('导航插一句：它说的不算，前后两半还是一句话', (r) async {
    final sound = FakeSound();
    await r.call.start();
    await r.wait(.1);
    await r.play(r.voice.speech(1));
    await sound.change(-3);
    await r.play(r.voice.speech(4));
    expect(r.mics, hasLength(1), reason: '不用关麦克风');
    await sound.change(1);
    await r.play([...r.voice.speech(1), ...r.voice.silence(1.2)]);
    expect(r.uploaded.single / 32000, inInclusiveRange(1.8, 3.2));
  });

  check('声音被别的应用拿去十五秒没还：挂断，说清楚', (r) async {
    final sound = FakeSound();
    await r.call.start();
    await r.wait(.1);
    await r.play(r.voice.silence(1));
    await sound.change(-2);
    await r.play(r.voice.silence(14));
    expect(r.call.active, isTrue);
    await r.play(r.voice.silence(2));
    expect(r.call.ended, contains('别的应用在用声音'));
  });

  check('按下对讲、队友开口：让出麦克风，完了接着听', (r) async {
    await r.call.start();
    await r.wait(.1);
    await r.play(r.voice.speech(1));
    final talk = SoundFocus.shared.borrow(urgent: true);
    expect(SoundFocus.shared.micBusy, isNotNull);
    await r.wait(.1);
    expect((r.mics.length, SoundFocus.shared.micBusy), (0, null));
    expect((r.call.phase, r.call.hint), (CallPhase.waiting, '对讲说完再接着聊'));
    await r.wait(40);
    expect(r.call.phase, CallPhase.waiting, reason: '多久都等');
    talk.giveBack();
    await r.wait(.1);
    expect((r.call.phase, r.mics.length), (CallPhase.listening, 1));
    expect(r.uploaded, isEmpty);
  });

  test('真的录音插件：还没开完就挂断，也会在开完之后马上关掉', () async {
    final messenger = TestWidgetsFlutterBinding.ensureInitialized()
        .defaultBinaryMessenger;
    final calls = <MethodCall>[];
    final opened = Completer<void>();
    const channel = MethodChannel('com.llfbandit.record/messages');
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'create') {
        final id = (call.arguments as Map)['recorderId'];
        for (final events in ['events', 'eventsRecord']) {
          messenger.setMockStreamHandler(
              EventChannel('com.llfbandit.record/$events/$id'),
              MockStreamHandler.inline(onListen: (_, __) {}));
        }
      }
      if (call.method == 'startStream') await opened.future;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final mic = Mic();
    final opening = mic.open();
    final closing = mic.close();
    await pumpEventQueue();
    expect([for (final c in calls) c.method], ['create', 'startStream']);
    opened.complete();
    await Future.wait([opening, closing]);
    expect([for (final c in calls.skip(2)) c.method], ['stop', 'dispose'],
        reason: '光 dispose 的话，麦克风还没放掉就返回了，对讲紧接着开会录不到声音');
    expect(calls[1].arguments, containsPair('sampleRate', 16000));
    expect(calls[1].arguments, containsPair('numChannels', 1));
    expect(calls[1].arguments, containsPair('encoder', 'pcm16bits'));
    expect(calls[1].arguments, containsPair('audioInterruption', 0),
        reason: '不让插件自己去要声音，它一要，别的应用的歌就停了不再响');
  });
}
