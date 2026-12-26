import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/services/device/sound_focus.dart';
import 'package:explore_journal/services/group/group_voice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:record/record.dart';

import '../support/fake_sound.dart';

/// 一支假话筒：记下被要求做了什么；授权可以卡住不回答，像系统弹着对话框那样。
class FakeRecorder extends Fake implements AudioRecorder {
  final log = <String>[];
  Completer<bool>? asking;
  Completer<void>? opening;
  bool granted = true;
  Object? broken;

  RecordConfig? config;
  late String path;

  /// 响度。麦克风被占着时插件不报错，它一直停在 -160。
  double level = -20;

  @override
  Future<Amplitude> getAmplitude() async =>
      Amplitude(current: level, max: level);

  @override
  Future<bool> hasPermission({bool request = true}) =>
      asking?.future ?? Future.value(granted);

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    if (broken case final e?) throw e;
    await opening?.future;
    this.config = config;
    this.path = path;
    log.add('start');
  }

  @override
  Future<String?> stop() async {
    log.add('stop');
    File(path).writeAsBytesSync([1, 2, 3]);
    return path;
  }

  @override
  Future<void> dispose() async => log.add('dispose');
}

/// 和真的一样：没叫停过的话，放完了也还算「在放」，这时再叫它放，什么也不做就返回。
class FakePlayer extends Fake implements AudioPlayer {
  final played = <String>[];
  @override
  bool playing = false;
  Completer<void>? _playing;
  String? _file;
  @override
  ProcessingState processingState = ProcessingState.idle;

  /// 自然放完。
  void finish() {
    processingState = ProcessingState.completed;
    _playing?.complete();
  }

  @override
  Future<Duration?> setFilePath(String filePath,
      {Duration? initialPosition, bool preload = true, dynamic tag}) async {
    if (filePath.contains('坏')) throw PlayerException(0, '放不了');
    _file = filePath;
    processingState = ProcessingState.ready;
    return null;
  }

  @override
  Future<void> play() async {
    if (playing) return;
    playing = true;
    played.add(_file!);
    await (_playing = Completer<void>()).future;
  }

  @override
  Future<void> pause() async {
    playing = false;
    if (_playing?.isCompleted == false) _playing!.complete();
  }

  @override
  Future<void> stop() {
    processingState = ProcessingState.idle;
    return pause();
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  late FakeSound sound;
  setUp(() => sound = FakeSound());
  tearDown(() async {
    await pumpEventQueue();
    expect(SoundFocus.shared.busy, isFalse, reason: '借来的声音没还');
  });

  group('按住说话', () {
    late FakeRecorder mic;
    late PttController ptt;
    late Directory temp;
    final sent = <(Uint8List, Duration, String?)>[];

    setUp(() {
      mic = FakeRecorder();
      temp = Directory.systemTemp.createTempSync('ptt');
      sent.clear();
      ptt = PttController((a, d, to) async => sent.add((a, d, to)),
          recorder: () => mic, temp: () async => temp);
    });
    tearDown(() {
      if (ptt.mounted) ptt.dispose();
      temp.deleteSync(recursive: true);
    });

    Future<void> hold(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

    test('按下录，松手整段发出去，用车机也认得的格式', () async {
      expect(await ptt.press(to: '阿甲'), isNull);
      expect(ptt.state, PttPhase.talking);
      await hold(700);
      expect(await ptt.release(), isNull);
      expect(ptt.state, PttPhase.idle);
      expect(mic.log, ['start', 'stop']);
      final (audio, length, to) = sent.single;
      expect(audio, [1, 2, 3]);
      expect(length.inMilliseconds, inInclusiveRange(750, 3000),
          reason: '从麦克风打开那一刻算起');
      expect(to, '阿甲');
      expect((mic.config!.encoder, mic.config!.sampleRate, mic.config!.numChannels),
          (AudioEncoder.aacLc, 16000, 1));
      expect(mic.config!.audioInterruption, AudioInterruptionMode.none,
          reason: '让插件自己去要，别的应用的歌就停了不再响，导航一开口录音也断了');
      expect(mic.config!.androidConfig.manageBluetooth, isFalse,
          reason: '插件接上蓝牙就不放，车上会一直当成在打电话');
      // 临时文件不留。删它不耽误发送，排在后面做，所以要等一下。
      while (temp.listSync().isNotEmpty) {
        await hold(5);
      }
    });

    test('授权框弹着的时候手松开了：给了权限也不开麦克风', () async {
      mic.asking = Completer();
      final pressed = ptt.press();
      await pumpEventQueue();
      expect(ptt.state, PttPhase.starting);
      await ptt.release();
      mic.asking!.complete(true);
      await pressed;
      await pumpEventQueue();
      expect(sound.log, ['borrow', 'giveBack']);
      expect(mic.log, isEmpty);
      expect(ptt.state, PttPhase.idle);
      expect(sent, isEmpty);
    });

    test('快速点几下：麦克风最后是关着的，什么也没发', () async {
      final steps = <Future<void>>[];
      for (var i = 0; i < 5; i++) {
        steps
          ..add(ptt.press())
          ..add(ptt.release());
      }
      await Future.wait(steps);
      expect(ptt.state, PttPhase.idle);
      expect(mic.log.where((e) => e == 'start').length,
          mic.log.where((e) => e == 'stop').length);
      expect(sent, isEmpty);
      // 点完以后还能正常用。
      await ptt.press();
      expect(ptt.state, PttPhase.talking);
    });

    test('说得太短：说一声，不发，录到的也不留', () async {
      await ptt.press();
      expect(await ptt.release(), contains('太短'));
      expect(mic.log, ['start', 'stop']);
      expect(sent, isEmpty);

      mic.opening = Completer(); // 只点了一下，麦克风还没打开手就松了
      final pressed = ptt.press();
      await pumpEventQueue();
      expect(await ptt.release(), isNull);
      mic.opening!.complete();
      expect(await pressed, contains('太短'));
      expect(mic.log, ['start', 'stop', 'start', 'stop']);
      expect(sent, isEmpty);
      await hold(20);
      expect(temp.listSync(), isEmpty);
    });

    test('麦克风只给一片空白：说一声，不发给队友；有声音的照常发', () async {
      Future<String?> talk(double level) async {
        mic.level = level;
        final pressed = ptt.press();
        if (level != -160) expect(await pressed, isNull);
        await hold(750);
        return ptt.release();
      }

      expect(await talk(-45), isNull);
      expect(await talk(double.negativeInfinity), contains('一点声音都没录到'));
      expect(await talk(-160), contains('一点声音都没录到'),
          reason: '麦克风被占着，还没等到说出来手就松了');
      expect(sent, hasLength(1));
      expect(await talk(-45), isNull);
      expect(sent, hasLength(2));
      expect(sent.last.$2.inMilliseconds, lessThan(3000), reason: '只算这一次');
    });

    test('没给权限、麦克风打不开：都说得出原因，不会卡在说话的样子', () async {
      mic.granted = false;
      expect(await ptt.press(), contains('权限'));
      expect(ptt.state, PttPhase.idle);
      mic
        ..granted = true
        ..broken = Exception('占用');
      expect(await ptt.press(), contains('麦克风用不了'));
      expect(ptt.state, PttPhase.idle);
      mic
        ..broken = null
        ..level = -160;
      expect(await ptt.press(), contains('麦克风用不了'),
          reason: '还按着就说，别等人讲完了才说没录上');
      expect(ptt.state, PttPhase.idle);
      expect(await ptt.release(), isNull);
      expect(mic.log, ['start', 'stop']);
      expect(sent, isEmpty);
      await pumpEventQueue();
      expect(sound.log.last, 'giveBack');
    });

    test('正和 AI 通话时按下：等它把麦克风让出来再开', () async {
      final call = SoundFocus.shared.borrow();
      final closed = Completer<void>();
      SoundFocus.shared.micBusy = closed.future;
      final pressed = ptt.press();
      await pumpEventQueue();
      expect(call.held, isFalse);
      expect((mic.log.length, ptt.state), (0, PttPhase.starting));
      closed.complete();
      SoundFocus.shared.micBusy = null;
      await pressed;
      expect((mic.log.single, ptt.state), ('start', PttPhase.talking));
      await ptt.release();
      await pumpEventQueue();
      expect(call.held, isTrue);
      call.giveBack();
    });

    test('按下就借走声音，录完才还', () async {
      await ptt.press();
      expect(sound.log, ['borrow']);
      await hold(700);
      final sending = ptt.release();
      await hold(100);
      expect(sound.log, ['borrow'], reason: '松手以后还多录一小会儿');
      await sending;
      await pumpEventQueue();
      expect(sound.log, ['borrow', 'giveBack']);
    });

    test('按着的时候又上来一根手指：不打断', () async {
      await ptt.press();
      await ptt.press();
      expect(mic.log, ['start']);
      expect(ptt.state, PttPhase.talking);
    });

    test('正说着话页面没了：麦克风也关掉', () async {
      await ptt.press();
      ptt.dispose();
      await hold(50);
      expect(mic.log, ['start', 'stop', 'dispose']);
      expect(sound.log.last, 'giveBack');
    });

    testWidgets('最长六十秒，到点自己停下', (tester) async {
      final ptt = PttController((_, __, ___) async {},
          recorder: () => mic, temp: () async => temp);
      ptt.press();
      await tester.pump();
      expect(ptt.state, PttPhase.talking);
      await tester.pump(const Duration(seconds: 59));
      expect(ptt.state, PttPhase.talking);
      await tester.pump(const Duration(seconds: 1));
      expect(ptt.state, PttPhase.idle);
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('播放收到的语音', () {
    late FakePlayer speaker;
    late VoicePlayer voices;

    setUp(() {
      speaker = FakePlayer();
      voices = VoicePlayer(player: () => speaker);
    });
    tearDown(() => voices.dispose());

    test('同时来几段：一段放完再放下一段，坏的跳过去', () async {
      voices
        ..enqueue('一')
        ..enqueue('坏')
        ..enqueue('二');
      await pumpEventQueue();
      expect(speaker.played, ['一']);
      expect(voices.state, '一');
      speaker.finish();
      await pumpEventQueue();
      expect(speaker.played, ['一', '二']);
      expect(sound.log, ['borrow'], reason: '两条中间不还');
      speaker.finish();
      await pumpEventQueue();
      expect(voices.state, isNull);
      expect(sound.log, ['borrow', 'giveBack']);
    });

    test('正和 AI 通话时来了几段：全放完才轮到它接着说', () async {
      final call = SoundFocus.shared.borrow();
      var turns = 0;
      void look() => turns += call.held ? 1 : 0;
      SoundFocus.shared.addListener(look);
      voices
        ..enqueue('一')
        ..enqueue('二');
      await pumpEventQueue();
      speaker.finish();
      await pumpEventQueue();
      expect(speaker.played, ['一', '二']);
      expect((call.held, turns), (false, 0));
      speaker.finish();
      await pumpEventQueue();
      expect(call.held, isTrue);
      SoundFocus.shared.removeListener(look);
      call.giveBack();
    });

    test('没有要放的就不去借', () async {
      await voices.hold(true);
      voices.enqueue('一');
      await pumpEventQueue();
      expect(sound.log, isEmpty);
      await voices.toggle('一');
      await voices.hold(false);
      await pumpEventQueue();
      expect(sound.log, ['borrow']);
      await voices.toggle('一');
      await pumpEventQueue();
      expect(sound.log, ['borrow', 'giveBack']);
      await voices.hold(true);
      await voices.hold(false);
      await pumpEventQueue();
      expect(sound.log, hasLength(2));
    });

    test('听着的时候按下对讲：换人用，中间不还', () async {
      final temp = Directory.systemTemp.createTempSync('ptt');
      final ptt = PttController((_, __, ___) async {},
          recorder: FakeRecorder.new, temp: () async => temp)
        ..addListener((s) => voices.hold(s != PttPhase.idle));
      voices.enqueue('一');
      await pumpEventQueue();
      await ptt.press();
      await pumpEventQueue();
      expect((voices.state, ptt.state), (null, PttPhase.talking));
      await ptt.release();
      await pumpEventQueue();
      expect(speaker.played, ['一', '一'], reason: '说完从头放');
      expect(sound.log, ['borrow']);
      speaker.finish();
      await pumpEventQueue();
      expect(sound.log, ['borrow', 'giveBack']);
      ptt.dispose();
      temp.deleteSync(recursive: true);
    });

    testWidgets('放到一半没了下文：一分半后跳过去放下一条', (tester) async {
      voices
        ..enqueue('一')
        ..enqueue('二');
      await tester.pump();
      expect(speaker.played, ['一']);
      await tester.pump(const Duration(seconds: 91));
      expect(speaker.played, ['一', '二']);
      speaker.finish();
      await tester.pump();
    });

    test('点一下马上放它，再点一下停', () async {
      voices.enqueue('一');
      await pumpEventQueue();
      await voices.toggle('二');
      await pumpEventQueue();
      expect(speaker.played, ['一', '二']);
      expect(voices.state, '二');
      await voices.toggle('二');
      await pumpEventQueue();
      expect(voices.state, isNull);
      expect(speaker.played, ['一', '二']);
    });

    test('自己说话时先别出声，说完把被打断的那段从头放', () async {
      voices
        ..enqueue('一')
        ..enqueue('二');
      await pumpEventQueue();
      await voices.hold(true);
      await pumpEventQueue();
      expect(speaker.played, ['一']);
      expect(voices.state, isNull);
      voices.enqueue('三');
      await pumpEventQueue();
      expect(speaker.played, ['一'], reason: '说话期间来的先排着');
      await voices.hold(false);
      for (var i = 0; i < 3; i++) {
        await pumpEventQueue();
        speaker.finish();
      }
      await pumpEventQueue();
      expect(speaker.played, ['一', '一', '二', '三']);
    });
  });
}
