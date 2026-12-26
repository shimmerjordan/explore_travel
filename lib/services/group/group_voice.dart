import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../device/sound_focus.dart';

enum PttPhase {
  idle,

  /// 按下了，还在等授权或者打开麦克风，这时候说的话录不进去。
  starting,
  talking,
}

/// 按住说话：按下录一个文件，松手整段发出去。
///
/// 要授权、开麦克风、收尾都得等，手却随时会松开或者再按一次。所以录音机的操作全
/// 排在一条队伍里，每一步做完都对一下 [_turn]：号变了就是手已经不在原来那一按上
/// 了，立刻收手。麦克风不会在松手之后还开着。
class PttController extends StateNotifier<PttPhase> {
  PttController(this._send,
      {AudioRecorder Function() recorder = AudioRecorder.new,
      Future<Directory> Function() temp = getTemporaryDirectory})
      : _makeRecorder = recorder,
        _temp = temp,
        super(PttPhase.idle);

  final Future<void> Function(Uint8List audio, Duration length, String? to) _send;
  final AudioRecorder Function() _makeRecorder;
  final Future<Directory> Function() _temp;

  static const _longest = Duration(seconds: 60);
  static const _shortest = Duration(milliseconds: 600);
  static const _tooShort = '说话时间太短，按住了再说';
  static const _noMic = '麦克风用不了，可能正被别的应用占着';

  /// 一批数据都还没进来时量到的响度。真的一片安静是负无穷，不是它。
  static const _nothing = -160.0;

  AudioRecorder? _recorder;

  /// 从按下到录完都借着声音，车上放着的歌先停一停。
  SoundLoan? _loan;
  Future<void> _lane = Future.value();
  int _turn = 0;
  DateTime _since = DateTime.now();
  String? _to;
  Timer? _limit;

  /// 边录边量，记下最响的一下（分贝），还没有声音进来时是空的。麦克风被系统关掉时不会报错，
  /// 录下来的是一段空白。
  Timer? _meter;
  double? _loudest;

  /// [to] 为空是说给全队。返回一句没录成的原因，正常是 null。
  Future<String?> press({String? to}) {
    if (state != PttPhase.idle) return Future.value(); // 又按上来一根手指
    final turn = ++_turn;
    state = PttPhase.starting;
    return _next(() => _begin(turn, to));
  }

  /// 返回一句没发出去的原因，正常是 null。
  Future<String?> release() {
    _turn++;
    _limit?.cancel();
    _meter?.cancel();
    final talking = state == PttPhase.talking;
    final length = DateTime.now().difference(_since);
    if (mounted) state = PttPhase.idle;
    return talking ? _next(() => _finish(length)) : Future.value();
  }

  Future<String?> _next(Future<String?> Function() step) {
    final done = _lane.then((_) => step()).catchError((Object e) {
      debugPrint('[对讲] $e');
      if (mounted) state = PttPhase.idle;
      return e is StateError ? e.message : _noMic;
    }).whenComplete(() {
      // 还按着，或者又按下来了，先不还。
      if (mounted && state != PttPhase.idle) return;
      _loan?.giveBack();
      _loan = null;
    });
    _lane = done;
    return done;
  }

  Future<String?> _begin(int turn, String? to) async {
    if (turn != _turn) return null;
    // 最先借：正放着的语音这时刚停，晚一步的话，别的应用的歌会趁空冒出半声。
    _loan ??= SoundFocus.shared.borrow(urgent: true);
    final rec = _recorder ??= _makeRecorder();
    if (!await rec.hasPermission()) {
      if (turn == _turn) state = PttPhase.idle;
      return '没有麦克风权限，请到系统设置里打开';
    }
    await SoundFocus.shared.micBusy; // 正和 AI 通话的话，等它把麦克风让出来
    // 授权框弹着的时候手多半已经松开了。
    if (turn != _turn) return null;
    final path = p.join((await _temp()).path, 'ptt_$turn.m4a');
    await rec.start(
        RecordConfig(
          encoder: AudioEncoder.aacLc,
          numChannels: 1,
          sampleRate: 16000,
          bitRate: 24000,
          audioInterruption: SoundFocus.recording(AudioInterruptionMode.pause),
          // 手就按在这台设备上，用它自己的麦克风。让插件去接蓝牙的话，它接上就不放：手机连着
          // 车的时候，车上会一直当成在打电话，歌和导航都没了声音。
          androidConfig: const AndroidRecordConfig(manageBluetooth: false),
        ),
        path: path);
    if (turn != _turn) {
      await _discard(rec);
      return mounted && state == PttPhase.idle ? _tooShort : null;
    }
    _since = DateTime.now();
    _to = to;
    _limit = Timer(_longest, release);
    _loudest = null;
    // 插件自带的那条响度流只能听一次，这支话筒是反复用的。
    _meter = Timer.periodic(const Duration(milliseconds: 100), (_) async {
      var now = 0.0; // 量不出来就当有声音，照发
      try {
        now = (await rec.getAmplitude()).current;
      } catch (_) {}
      if (now != _nothing) _loudest = math.max(_loudest ?? now, now);
    });
    state = PttPhase.talking;

    // 麦克风被占着时插件不报错，只是一直没有声音进来。早点说，别让人对着空气讲完一整段。
    for (var i = 0; turn == _turn && _loudest == null; i++) {
      if (i == 30) {
        _limit?.cancel();
        _meter?.cancel();
        state = PttPhase.idle;
        await _discard(rec);
        return _noMic;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return null;
  }

  Future<String?> _finish(Duration length) async {
    final rec = _recorder!;
    if (length < _shortest) {
      await _discard(rec);
      return _tooShort;
    }
    // 松手总比说完早一点，多录一会儿，最后一个字才不会被切掉。
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final path = await rec.stop();
    if (path == null) return '没有录到声音，再试一次';
    final file = File(path);
    final audio = await file.readAsBytes();
    file.delete().ignore();
    if (audio.isEmpty) return '没有录到声音，再试一次';
    if ((_loudest ?? _nothing) <= -90) {
      return '一点声音都没录到。麦克风可能关着，或者正被别的应用占着';
    }
    await _send(audio, length, _to);
    return null;
  }

  /// 录的不要了。不用插件的 cancel：它不等麦克风放掉就返回，紧接着开的那一处会录不到声音。
  Future<void> _discard(AudioRecorder rec) async {
    final path = await rec.stop();
    if (path != null) File(path).delete().ignore();
  }

  @override
  void dispose() {
    release();
    _lane.whenComplete(() => _recorder?.dispose());
    super.dispose();
  }
}

/// 播放收到的语音，一段放完再放下一段。状态是正在放的那个文件。
class VoicePlayer extends StateNotifier<String?> {
  VoicePlayer({AudioPlayer Function() player = SoundFocus.player})
      : _make = player,
        super(null);

  final AudioPlayer Function() _make;
  AudioPlayer? _player;
  final _queue = Queue<String>();
  bool _busy = false;
  bool _held = false;

  void enqueue(String path) {
    _queue.add(path);
    _drain();
  }

  /// 点了某一段：马上放它；正在放的就是它则停下。
  Future<void> toggle(String path) async {
    final playing = state;
    _queue.clear();
    if (playing != path) _queue.add(path);
    await _player?.stop();
    unawaited(_drain());
  }

  /// 自己要说话了，先别出声，不然会被录进去。被打断的那段等说完从头放。
  Future<void> hold(bool on) async {
    if (_held == on) return;
    _held = on;
    if (!on) return unawaited(_drain());
    final playing = state;
    if (playing != null) _queue.addFirst(playing);
    await _player?.stop();
  }

  Future<void> _drain() async {
    if (_busy || _held || _queue.isEmpty) return;
    _busy = true;
    // 一条接一条全放完才还，不然别的应用的歌会在两条中间冒出半声。
    final focus = SoundFocus.shared;
    final loan = focus.borrow(urgent: true);
    while (mounted && !_held && _queue.isNotEmpty) {
      final path = state = _queue.removeFirst();
      try {
        final player = _player ??= _make();
        await player.setFilePath(path);
        // 有的车机放到一半就没了下文，后面的语音不能跟着卡住。
        await focus
            .play(player, limit: const Duration(seconds: 90), urgent: true)
            .catchError((_) {}, test: (e) => e is TimeoutException);
        await player.stop();
      } catch (e) {
        debugPrint('[对讲] 播放失败: $e');
      }
    }
    loan.giveBack();
    if (mounted) state = null;
    _busy = false;
  }

  @override
  void dispose() {
    _queue.clear();
    _player?.dispose();
    super.dispose();
  }
}
