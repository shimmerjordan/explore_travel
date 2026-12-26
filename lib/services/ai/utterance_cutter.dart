import 'dart:math' as math;
import 'dart:typed_data';

/// 从麦克风的声音里切出一句一句话（16 kHz 单声道 16 位）。
///
/// 只看音量，不认内容。难处在车上：发动机和路噪一直很响，还会随车速变。所以
///
/// - 先滤掉低频再量音量。路噪几乎全在低频，人声的辅音和泛音在高处，一滤就分开了；
/// - 底噪取最近两秒里最安静的那一刻：说话总有换气和停顿，漏出来的就是底噪；路噪变大时
///   两秒就跟上，不会一直当成有人在说。
///
/// 底噪跨句保留；开口前 0.3 秒一直留着，安静多久之后开口都不丢头一个字。
class UtteranceCutter {
  static const rate = 16000;

  /// 一格 20 毫秒。
  static const _frame = rate ~/ 50;
  static const _bytes = _frame * 2;

  /// 停这么久算说完。
  static const _pause = 40;

  /// 开口前、说完后各多留一点，免得削掉轻的字头字尾。
  static const _lead = 15, _tail = 10;

  /// 一句最长 30 秒，不停顿也先送走。
  static const _longest = 30 * 50;

  /// 响声不到 0.2 秒的是关门、咳嗽、按键。
  static const _shortest = 10;

  /// 比底噪高多少分贝算开口。
  int _margin = 10;

  final _rest = BytesBuilder();
  final _recent = <double>[]; // 最近两秒每一格的音量
  final _lastFew = <double>[];
  double _previous = 0;

  final _kept = <Uint8List>[]; // 没开口时是最近 0.3 秒，开口后是整句
  final _levels = <double>[]; // 开口后每一格的音量
  bool _speaking = false;
  int _loud = 0, _hits = 0, _silent = 0;

  /// 有没有人正在说。
  bool get speaking => _speaking;

  /// 重新开始听。底噪留着，不用每句都从头适应。
  void begin() {
    _rest.clear();
    _kept.clear();
    _lastFew.clear();
    _drop();
  }

  /// 刚切出来的那句没听出字，多半是噪声：把门槛抬高一点。听出来了就恢复。
  void heard(bool words) =>
      _margin = words ? 10 : math.min(_margin + 3, 19);

  /// 收一块声音，长短随意。一句话说完时返回这一句，否则返回空。
  Uint8List? add(Uint8List pcm) {
    _rest.add(pcm);
    if (_rest.length < _bytes) return null;
    final data = _rest.takeBytes();
    var at = 0;
    for (; at + _bytes <= data.length; at += _bytes) {
      final done = _take(Uint8List.sublistView(data, at, at + _bytes));
      if (done == null) continue;
      _rest.add(Uint8List.sublistView(data, at + _bytes));
      return done;
    }
    _rest.add(Uint8List.sublistView(data, at));
    return null;
  }

  Uint8List? _take(Uint8List frame) {
    final level = _level(frame);
    _recent.add(level);
    if (_recent.length > 100) _recent.removeAt(0);
    // 有的手机会把安静处抹成一点声音都没有，那不是真的底噪。
    final floor = math.max(-76.0, _recent.reduce(math.min));
    _kept.add(frame);

    if (!_speaking) {
      if (_kept.length > _lead + 8) _kept.removeAt(0);
      _lastFew.add(level);
      if (_lastFew.length > 8) _lastFew.removeAt(0);
      // 刚开始听的 0.2 秒用来认底噪。连着几格都响才算开口，单独一下不算。
      _hits = _lastFew.where((l) => l > floor + _margin).length;
      if (_recent.length < 10 || _hits < 5) return null;
      _speaking = true;
      _loud = _hits;
      _levels.addAll(_lastFew);
      return null;
    }

    _levels.add(level);
    if (level > floor + 6) {
      // 过一个坎响一下，不该让已经说完的话重新等满。
      _silent = math.max(0, _silent - 4);
      _loud++;
    } else {
      _silent++;
    }
    if (_silent < _pause && _kept.length < _longest) return null;
    return _finish();
  }

  /// 说话有高低起伏，路噪变大只是平平地高一截；太短、太平的都不是话。
  Uint8List? _finish() {
    final voiced = _levels.sublist(0, _levels.length - _silent)..sort();
    final swing = voiced.isEmpty
        ? 0.0
        : voiced[voiced.length * 9 ~/ 10] - voiced[voiced.length ~/ 10];
    final speech = _loud >= _shortest && swing >= 6;
    final out = BytesBuilder(copy: false);
    if (speech) {
      final extra = math.max(0, _silent - _tail);
      _kept.take(_kept.length - extra).forEach(out.add);
    }
    _kept.removeRange(0, math.max(0, _kept.length - _lead));
    _drop();
    return speech ? out.takeBytes() : null;
  }

  void _drop() {
    _speaking = false;
    _loud = _hits = _silent = 0;
    _levels.clear();
    _lastFew.clear();
  }

  /// 滤掉低频之后的音量（分贝，满刻度为 0）。
  double _level(Uint8List frame) {
    final samples = ByteData.sublistView(frame);
    var sum = 0.0;
    for (var i = 0; i < _frame; i++) {
      final now = samples.getInt16(i * 2, Endian.little).toDouble();
      final high = now - 0.97 * _previous;
      _previous = now;
      sum += high * high;
    }
    // 数字静音量出来是负无穷，封到 -90。
    return math.max(
        -90, 10 * math.log(sum / _frame / (32768.0 * 32768.0) + 1e-12) / math.ln10);
  }
}
