import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:record/record.dart';

/// 借声音：录音、念话、放队友的语音时请别的应用的歌停下，用完还回去，它们自己接着放。
///
/// 只有安卓要这么做，原生那边是 `SoundFocus.kt`。录音和播放的插件自己去要的话，要的是「从此
/// 归我」：按一下对讲，车上放着的歌就停了，不去点不会再响。所以说话用的播放器和录音设置都从
/// 这里拿，不让它们自己去要。放歌的播放器不归这里管，它本来就该一直占着，被借走时会自己停、
/// 自己接着放。
class SoundFocus extends ChangeNotifier {
  static final shared = SoundFocus();

  static const _channel = MethodChannel('explorejournal/sound_focus');
  static bool get _ours =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 说话用的播放器。
  static AudioPlayer player() => AudioPlayer(
      handleInterruptions: !_ours, handleAudioSessionActivation: !_ours);

  /// 录音被别的声音打断时怎么办；[elsewhere] 是别的平台上的办法。
  static AudioInterruptionMode recording(AudioInterruptionMode elsewhere) =>
      _ours ? AudioInterruptionMode.none : elsewhere;

  /// 系统的朗读要不要自己去要声音。
  static bool get speechAsks => !_ours;

  final _loans = <SoundLoan>{};
  bool _held = true, _gone = false;

  /// 麦克风开着的话，放掉时完成。开之前先等它：安卓 9 上一次只能开一处，后开的不报错，录下来是
  /// 空的。
  Future<void>? micBusy;

  /// 正借着，不管这会儿在不在手里。
  bool get busy => _loans.isNotEmpty;

  /// 有急的借着。
  bool get urgent => _loans.any((loan) => loan.urgent);

  /// 不等系统答复，先当借到了：不肯给也照用，正打着电话的话马上会知道。
  ///
  /// [urgent] 是对讲和队友的语音：它们一开口，不急的（和 AI 的通话）先停下，完了再接着。
  SoundLoan borrow({bool urgent = false}) {
    final loan = SoundLoan._(this, urgent);
    final first = !busy;
    _loans.add(loan);
    if (first || _gone) unawaited(_ask());
    notifyListeners();
    return loan;
  }

  void _return(SoundLoan loan) {
    if (!_loans.remove(loan)) return;
    if (!busy) {
      unawaited(_call('giveBack'));
      _held = true;
    }
    notifyListeners();
  }

  Future<void> _ask() async {
    _gone = false;
    // 2 是电话占着，挂了会给。0 是不给，有的车机对谁都不给。
    final got = await _call('borrow');
    if (!busy) return;
    _held = got != 2;
    notifyListeners();
  }

  Future<int?> _call(String method) async {
    if (!_ours) return null;
    try {
      _channel.setMethodCallHandler(_changed);
      return await _channel.invokeMethod<int>(method);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      debugPrint('[声音] $method 没成：$e');
      return null;
    }
  }

  Future<void> _changed(MethodCall call) async {
    if (!busy) return;
    final change = call.arguments as int;
    // −1 是别的应用开始放自己的了，不会再还；−2、−3 是临时借走。
    _gone = change == -1;
    _held = change > 0;
    notifyListeners();
  }

  /// 归属下一次有变化。
  Future<void> _change() {
    final changed = Completer<void>();
    void look() {
      removeListener(look);
      changed.complete();
    }

    addListener(look);
    return changed.future;
  }

  /// 把 [player] 里装好的这一段放完。别处叫停了它，这里随之返回。
  Future<void> play(AudioPlayer player,
          {required Duration limit, bool urgent = false}) =>
      say(
        start: player.play,
        pause: player.pause,
        done: () => switch (player.processingState) {
          ProcessingState.completed || ProcessingState.idle => true,
          _ => false,
        },
        limit: limit,
        urgent: urgent,
      );

  /// 借着声音说一段话。导航、更急的插进来就 [pause]，等它说完再 [start]，直到 [done]。[start]
  /// 说完了或者被停下才返回；超过 [limit] 还没返回，抛 [TimeoutException]。
  Future<void> say({
    required Future<void> Function() start,
    required void Function() pause,
    required bool Function() done,
    required Duration limit,
    bool urgent = false,
  }) async {
    final loan = borrow(urgent: urgent);
    var cut = !loan.held;
    void look() {
      if (loan.held) return;
      cut = true;
      pause();
    }

    addListener(look);
    try {
      do {
        if (cut) {
          await loan.ready();
          if (done()) return;
          cut = false;
        }
        await start().timeout(limit);
      } while (cut && !done());
    } finally {
      removeListener(look);
      loan.giveBack();
    }
  }
}

/// 借来的声音，用完 [giveBack]。还过了再还没关系。
class SoundLoan {
  SoundLoan._(this._focus, this.urgent);
  final SoundFocus _focus;
  final bool urgent;

  /// 轮到我们说、我们听。导航播报、来电话会把声音临时借走，更急的开口也要让。
  bool get held => _focus._held && (urgent || !_focus.urgent);

  /// 等到轮到我们。
  Future<void> ready() async {
    while (!held && _focus._loans.contains(this)) {
      if (_focus._gone) {
        await _focus._ask(); // 整个要走的不会再还
      } else if (_focus._held) {
        await _focus._change(); // 更急的在说
      } else {
        // 免得哪台机器忘了还，后面的话全堵在这里。
        await _focus
            ._change()
            .timeout(const Duration(seconds: 30), onTimeout: _focus._ask);
      }
    }
  }

  void giveBack() => _focus._return(this);
}
