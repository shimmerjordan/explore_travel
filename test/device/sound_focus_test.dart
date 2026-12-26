import 'dart:async';

import 'package:explore_journal/services/device/sound_focus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:record/record.dart';

import '../support/fake_sound.dart';

/// 记下放、停；[finish] 是自然放完。
class _Player extends Fake implements AudioPlayer {
  final log = <String>[];
  Completer<void>? _playing;
  @override
  ProcessingState processingState = ProcessingState.ready;

  void finish() {
    processingState = ProcessingState.completed;
    _done();
  }

  void _done() {
    if (_playing?.isCompleted == false) _playing!.complete();
  }

  @override
  Future<void> play() {
    log.add('放');
    return (_playing = Completer<void>()).future;
  }

  @override
  Future<void> pause() async {
    log.add('停');
    _done();
  }

  @override
  Future<void> stop() async {
    processingState = ProcessingState.idle;
    _done();
  }
}

void main() {
  late FakeSound sound;
  late SoundFocus focus;
  late _Player player;
  setUp(() {
    sound = FakeSound();
    focus = SoundFocus.shared;
    player = _Player();
  });
  tearDown(() => expect(focus.busy, isFalse, reason: '借来的声音没还'));

  test('几处一起借只向系统要一次，最后一处用完才还；还过了再还没关系', () async {
    final a = focus.borrow(), b = focus.borrow();
    a
      ..giveBack()
      ..giveBack();
    await pumpEventQueue();
    expect(sound.log, ['borrow']);
    expect((focus.busy, b.held), (true, true));
    b.giveBack();
    await pumpEventQueue();
    expect(sound.log, ['borrow', 'giveBack']);
    expect(focus.busy, isFalse);
  });

  test('刚还又借：最后是借着的', () async {
    focus.borrow().giveBack();
    final again = focus.borrow();
    await pumpEventQueue();
    expect(sound.log.last, 'borrow');
    again.giveBack();
    await pumpEventQueue();
    expect(sound.log.last, 'giveBack');
  });

  test('导航插进来：停下，等它说完从停下的地方接着放，放完就还', () async {
    var over = false;
    unawaited(focus
        .play(player, limit: const Duration(seconds: 9))
        .then((_) => over = true));
    await pumpEventQueue();
    await sound.change(-3);
    await pumpEventQueue();
    expect(player.log, ['放', '停']);
    expect(over, isFalse);
    await sound.change(1);
    await pumpEventQueue();
    expect(player.log, ['放', '停', '放']);
    player.finish();
    await pumpEventQueue();
    expect(over, isTrue);
    expect(sound.log, ['borrow', 'giveBack']);
  });

  for (final before in [<int>[], [-2]]) {
    test('声音被别的应用整个要走${before.isEmpty ? '' : '，在导航说话时'}：再借一次，接着放',
        () async {
      unawaited(focus.play(player, limit: const Duration(seconds: 9)));
      await pumpEventQueue();
      for (final change in [...before, -1]) {
        await sound.change(change);
        await pumpEventQueue();
      }
      expect(sound.log, ['borrow', 'borrow']);
      expect(player.log.last, '放');
      player.finish();
      await pumpEventQueue();
    });
  }

  test('导航说话时用户叫停了：说完也不再放', () async {
    var over = false;
    unawaited(focus
        .play(player, limit: const Duration(seconds: 9))
        .then((_) => over = true));
    await pumpEventQueue();
    await sound.change(-2);
    await player.stop();
    await sound.change(1);
    await pumpEventQueue();
    expect((over, player.log.last), (true, '停'));
  });

  test('更急的插进来：停下，等它完了接着放；急的不用让', () async {
    unawaited(focus.play(player, limit: const Duration(seconds: 9)));
    await pumpEventQueue();
    final friend = _Player();
    final queue = focus.borrow(urgent: true);
    unawaited(focus.play(friend,
        limit: const Duration(seconds: 9), urgent: true));
    await pumpEventQueue();
    expect((player.log.last, friend.log.last), ('停', '放'));
    friend.finish();
    await pumpEventQueue();
    expect(player.log.last, '停', reason: '后面还排着一条');
    queue.giveBack();
    await pumpEventQueue();
    expect(player.log.last, '放');
    expect(sound.log, ['borrow'], reason: '自己人之间让一让，不用惊动系统');
    player.finish();
    await pumpEventQueue();
  });

  test('正打着电话：一知道就停，等挂了再放', () async {
    sound.answer = 2;
    unawaited(focus.play(player, limit: const Duration(seconds: 9)));
    await pumpEventQueue();
    expect(player.log.last, '停');
    await sound.change(1);
    await pumpEventQueue();
    expect(player.log.last, '放');
    player.finish();
    await pumpEventQueue();
  });

  test('系统不肯给：照样放', () async {
    sound.answer = 0;
    unawaited(focus.play(player, limit: const Duration(seconds: 9)));
    await pumpEventQueue();
    expect(player.log, ['放']);
    player.finish();
    await pumpEventQueue();
  });

  testWidgets('要走了忘了还：半分钟后自己再去要', (tester) async {
    final loan = focus.borrow();
    await tester.pump();
    await sound.change(-2);
    var back = false;
    unawaited(loan.ready().then((_) => back = true));
    await tester.pump(const Duration(seconds: 29));
    expect((back, sound.log.length), (false, 1));
    await tester.pump(const Duration(seconds: 2));
    expect((back, sound.log.length), (true, 2));
    loan.giveBack();
    await tester.pump();
  });

  testWidgets('放了半天没下文：到点报出来，声音照样还', (tester) async {
    Object? error;
    unawaited(focus
        .play(player, limit: const Duration(seconds: 9))
        .catchError((Object e) {
      error = e;
    }));
    await tester.pump(const Duration(seconds: 8));
    expect(error, isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(error, isA<TimeoutException>());
    expect(sound.log.last, 'giveBack');
  });

  test('别的平台：不去要，插件原来怎么做还怎么做', () async {
    expect(SoundFocus.recording(AudioInterruptionMode.pause),
        AudioInterruptionMode.none);
    expect(SoundFocus.speechAsks, isFalse);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(SoundFocus.recording(AudioInterruptionMode.pause),
        AudioInterruptionMode.pause);
    expect(SoundFocus.speechAsks, isTrue);
    unawaited(focus.play(player, limit: const Duration(seconds: 9)));
    await pumpEventQueue();
    expect((player.log.single, focus.busy), ('放', true));
    player.finish();
    await pumpEventQueue();
    expect(sound.log, isEmpty);
  });
}
