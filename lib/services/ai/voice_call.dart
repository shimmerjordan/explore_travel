import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/widgets.dart';
import 'package:record/record.dart';

import '../device/sound_focus.dart';
import 'ai_service.dart';
import 'chat_book.dart';
import 'stt_service.dart';
import 'tts_service.dart';
import 'utterance_cutter.dart';

/// 通话到了哪一步：没在通话，或者在 接通 → 听 → 想 → 说 → 听…… 里；[waiting] 是别的声音正
/// 说着，先让一让；[trouble] 是这一轮没成，停几秒让人看清原因再接着听。
enum CallPhase { off, dialing, waiting, listening, thinking, speaking, trouble }

/// 麦克风。每听一句新开一个、听完就整个关掉，不跨句留着。
class Mic {
  AudioRecorder? _recorder;

  Future<bool> allowed() async {
    final recorder = AudioRecorder();
    try {
      return await recorder.hasPermission();
    } finally {
      await recorder.dispose();
    }
  }

  /// 开始录，16 kHz 单声道 16 位。
  Future<Stream<Uint8List>> open() =>
      (_recorder = AudioRecorder()).startStream(RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: UtteranceCutter.rate,
        numChannels: 1,
        noiseSuppress: true,
        audioInterruption:
            SoundFocus.recording(AudioInterruptionMode.pauseResume),
      ));

  /// 别的应用把声音要走了，录音被系统暂停着。
  Future<bool> taken() async => await _recorder?.isPaused() ?? false;

  /// 停下并放掉麦克风，真放掉了才返回。插件会排队：就算 [open] 还没返回，也是等它开完马上关。
  Future<void> close() async {
    final recorder = _recorder;
    _recorder = null;
    await recorder?.stop(); // dispose 只是打个招呼就返回，麦克风那时多半还占着
    await recorder?.dispose();
  }
}

/// 语音通话：你一句我一句地循环 听 → 转成字 → 问模型 → 念出来。
///
/// 每次通话有自己的编号，每等完一件事都核对一遍，挂断后老循环醒来发现编号不对就收拾
/// 东西走人，不会和重拨的那一通同时录、同时答。每一步都有时限，坏了会说为什么，连着
/// 三次不成、五分钟没人说话、退到后台一分钟都自动挂断——车上没人盯着，不能一直占着
/// 麦克风。
class VoiceCall extends ChangeNotifier {
  VoiceCall({
    required this.book,
    required this.stt,
    required this.tts,
    Mic Function()? mic,
    this.now = DateTime.now,
  }) : _newMic = mic ?? Mic.new;

  /// 听到的话和回复都记进这里正开着的那段对话。
  final ChatBook book;
  final SttService stt;
  final TtsService tts;
  final Mic Function() _newMic;
  final DateTime Function() now;

  static const idleLimit = Duration(minutes: 5);
  static const awayLimit = Duration(minutes: 1);
  static const _maxFailures = 3;
  static const _ready = '说完停一下就好';
  static const _mute = '一点声音都没收到。麦克风可能关着，或者正被别的应用占着';

  CallPhase phase = CallPhase.off;

  /// 正在做什么，或者刚才哪里没成。
  String hint = '';

  /// 上一通为什么自己断了；用户自己挂的为空。
  String? ended;

  bool get active => phase != CallPhase.off;

  void dismissEnded() {
    ended = null;
    notifyListeners();
  }

  int _call = 0;
  CancelToken? _turn;

  final _focus = SoundFocus.shared;

  /// 整通电话都借着声音：两句话之间别的应用的歌不会冒出来，挂了才接着放。
  SoundLoan? _loan;

  /// 这一通里麦克风出过声没有。被系统关掉、被车机的语音助手占着时不会报错，只给一串零。
  bool _sounded = false;
  AppLifecycleListener? _lifecycle;
  DateTime? _leftAt;
  Timer? _away;

  /// 拨号。打不通时返回原因。
  Future<String?> start() async {
    if (active) return null;
    final call = ++_call;
    ended = null;
    _sounded = false;
    book.stop();
    _show(CallPhase.dialing, '');
    String? why;
    try {
      why = await _blocked();
    } catch (e) {
      debugPrint('[通话] 接不通：$e');
      why = '麦克风用不了';
    }
    if (call != _call) return null;
    if (why != null) {
      _show(CallPhase.off, '');
      return why;
    }
    final loan = _loan = _focus.borrow();
    _focus.addListener(_yield);
    _lifecycle = AppLifecycleListener(onHide: _leave, onShow: _return);
    unawaited(_run(call, loan));
    return null;
  }

  Future<String?> _blocked() async {
    final settings = book.settingsOf();
    if ((settings.aiApiKey ?? '').trim().isEmpty) {
      return '先去 设置 → AI 服务 填好密钥';
    }
    final silent = await tts.whyNot(settings);
    if (silent != null) return silent;
    // 上一通刚挂的话，等它把麦克风放掉。
    await _focus.micBusy;
    return await _newMic().allowed() ? null : '没有麦克风权限，去系统设置里打开';
  }

  /// 挂断。[why] 是自己断的原因，会留在屏幕上。
  void hangUp([String? why]) {
    if (!active) return;
    _call++;
    ended = why;
    _lifecycle?.dispose();
    _lifecycle = null;
    _away?.cancel();
    _leftAt = null;
    _cutIn();
    _focus.removeListener(_yield);
    _loan?.giveBack();
    _loan = null;
    _show(CallPhase.off, '');
  }

  /// 打断：别说了，听我说。
  void interrupt() {
    if (phase == CallPhase.thinking || phase == CallPhase.speaking) _cutIn();
  }

  /// 停掉这一轮正在做的事，不管做到哪一步。
  void _cutIn() {
    _turn?.cancel();
    book.stop();
    unawaited(tts.stop());
  }

  /// 按下对讲、队友开口了：这一句不听了，把麦克风让出来，完了重新听。导航插话不用让，它说的不算
  /// 进来就行。
  void _yield() {
    if (phase == CallPhase.listening && _focus.urgent) _turn?.cancel();
  }

  void _show(CallPhase next, String text) {
    phase = next;
    hint = text;
    notifyListeners();
  }

  void _leave() {
    _leftAt = now();
    _away = Timer(awayLimit, () => hangUp('退到后台一分钟，先挂断了'));
  }

  void _return() {
    final left = _leftAt;
    _leftAt = null;
    _away?.cancel();
    // 车机休眠时计时器跟着停，醒来得看钟。
    if (left != null && now().difference(left) >= awayLimit) {
      hangUp('离开了一阵，先挂断了');
    }
  }

  Future<void> _run(int call, SoundLoan loan) async {
    final cutter = UtteranceCutter();
    var failures = 0;
    var spoke = now();
    while (call == _call) {
      final turn = _turn = CancelToken();
      try {
        if (!loan.held) {
          _show(CallPhase.waiting, _focus.urgent ? '对讲说完再接着聊' : '等别的声音停下');
          await loan.ready();
          if (call != _call) return;
        }
        _show(CallPhase.listening, _ready);
        final pcm = await _listen(cutter, spoke.add(idleLimit), turn, loan);
        if (call != _call) return;
        if (pcm == null) {
          return hangUp(_sounded ? '五分钟没人说话，先挂断了' : '$_mute。先挂断了');
        }
        _show(CallPhase.thinking, '');
        final heard = await stt.transcribe(
            settings: book.settingsOf(), pcm: pcm, cancelToken: turn);
        if (call != _call) return;
        cutter.heard(heard.isNotEmpty);
        if (heard.isEmpty) continue;
        await _reply(heard, turn);
        spoke = now();
        failures = 0;
      } catch (e) {
        if (call != _call) return;
        if (turn.isCancelled) continue; // 用户打断的
        debugPrint('[通话] 这一轮没成：$e');
        final why = e is AiException ? e.message : '这台设备上录不了音';
        if (e is _MicTaken) return hangUp(why);
        if (++failures == _maxFailures) {
          return hangUp('$why。连着三次没成，先挂断了');
        }
        _show(CallPhase.trouble, why);
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  /// 听一句。等到 [until] 都没人开口返回空；怎么离开都会把麦克风关掉。
  Future<Uint8List?> _listen(UtteranceCutter cutter, DateTime until,
      CancelToken turn, SoundLoan loan) async {
    final mic = _newMic();
    final opened = now();
    final free = Completer<void>();
    final busy = _focus.micBusy = free.future;
    final result = Completer<Uint8List?>();
    void finish(Uint8List? pcm) {
      if (!result.isCompleted) result.complete(pcm);
    }

    void fail(Object why) {
      if (!result.isCompleted) result.completeError(why);
    }

    Timer? watchdog;
    // 录音起不来、休眠醒来后变哑，插件都不报错，只是不再有声音。
    void expectSound(Duration within) {
      watchdog?.cancel();
      watchdog = Timer(within, () async {
        final taken =
            !loan.held || await mic.taken().catchError((_) => false);
        fail(taken
            ? const _MicTaken()
            : const AiException('麦克风没有声音，可能正被别的应用占着'));
      });
    }

    StreamSubscription<Uint8List>? sound;
    try {
      cutter.begin();
      expectSound(const Duration(seconds: 5));
      unawaited(turn.whenCancel.then(fail));
      unawaited(mic.open().then((stream) {
        if (result.isCompleted) return;
        sound = stream.listen((chunk) {
          // 导航播报时录到的不算，不然会把「前方右转」当成有人说话。
          if (!loan.held) return;
          expectSound(const Duration(seconds: 15));
          if (!_sounded) {
            _sounded = chunk.any((byte) => byte != 0);
            // 有的手机会把安静抹成零，所以只提醒、不挂断，一有声音就收回。
            final say = !_sounded && now().difference(opened).inSeconds >= 8
                ? _mute
                : _ready;
            if (say != hint) _show(CallPhase.listening, say);
          }
          final sentence = cutter.add(chunk);
          if (sentence != null) {
            finish(sentence);
          } else if (!cutter.speaking && now().isAfter(until)) {
            finish(null);
          }
        }, onError: fail, onDone: () => fail(const AiException('录音断了')));
      }, onError: fail));
      return await result.future;
    } finally {
      watchdog?.cancel();
      unawaited(sound?.cancel());
      try {
        await mic.close().timeout(const Duration(seconds: 3));
      } catch (e) {
        debugPrint('[通话] 麦克风没关利索：$e');
      }
      free.complete();
      if (_focus.micBusy == busy) _focus.micBusy = null;
    }
  }

  /// 问模型，一边收一边按句子念。放这一句的同时备着下一句；哪句合成不出来就跳过，
  /// 后面的照念，字都在屏幕上。
  Future<void> _reply(String heard, CancelToken turn) async {
    final settings = book.settingsOf();
    final sentences = StreamController<String>();
    final carry = StringBuffer();
    void cut({bool all = false}) =>
        takeSentences(carry, all: all).forEach(sentences.add);

    final answer = book.send(heard, maxTokens: 320, onPiece: (piece) {
      carry.write(piece);
      cut();
    }).whenComplete(() {
      cut(all: true);
      sentences.close();
    });

    final queue = StreamIterator(sentences.stream);
    Object? failure;
    var said = 0;
    Future<Speech?> next() async {
      while (await queue.moveNext()) {
        try {
          return await tts
              .prepare(settings, queue.current)
              .timeout(const Duration(seconds: 25));
        } catch (e) {
          failure = e;
        }
      }
      return null;
    }

    final stopped = turn.whenCancel.then((_) => null);
    try {
      var ahead = next();
      while (true) {
        final Speech? say = await Future.any([ahead, stopped]);
        if (say == null || turn.isCancelled) break;
        ahead = next();
        _show(CallPhase.speaking, failure == null ? '' : '有一句没念出来，看屏幕上的字');
        try {
          await say();
          said++;
        } catch (e) {
          failure = e;
        }
        if (turn.isCancelled) break;
      }
    } finally {
      unawaited(queue.cancel());
    }

    final reply = await answer;
    if (turn.isCancelled) return;
    if (reply != null && reply.text.isEmpty) {
      throw AiException(reply.problem ?? '没有收到回复');
    }
    if (said == 0 && failure != null) {
      throw failure is AiException
          ? failure!
          : const AiException('这句话没念出来，看屏幕上的字');
    }
  }

  @override
  void dispose() {
    hangUp();
    super.dispose();
  }
}

class _MicTaken extends AiException {
  const _MicTaken() : super('别的应用在用声音，先挂断了');
}
