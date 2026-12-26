import 'dart:math' as math;
import 'dart:typed_data';

/// 合成的声音（16 kHz 单声道 16 位），给断句、编码和通话的测试用。
class VoiceSamples {
  VoiceSamples([int seed = 7]) : _random = math.Random(seed);
  final math.Random _random;
  double _rumble = 0, _phase = 0;

  /// 路噪：几乎全是低频，响度 [db]（分贝，满刻度为 0），带一点起伏和少量风噪。
  List<double> road(double seconds, {double db = -28}) {
    final gain = math.pow(10, db / 20).toDouble();
    return List.generate((seconds * 16000).round(), (i) {
      _rumble = _rumble * .985 + _white() * .17;
      final sway = 1 + .3 * math.sin(i / 16000 * 2 * math.pi * .7);
      return gain * sway * (_rumble + .02 * _white());
    });
  }

  /// 说话：每秒约 4 个字，字与字之间有停顿，150 Hz 的嗓音加泛音，字头带气声。
  List<double> speech(double seconds, {double db = -26}) {
    final gain = math.pow(10, db / 20).toDouble();
    return List.generate((seconds * 16000).round(), (i) {
      final t = (i / 4000) % 1; // 这个字念到哪了
      final shape = t < .8 ? math.sin(t / .8 * math.pi) : 0.0;
      _phase += 2 * math.pi * (150 + 20 * math.sin(i / 9000)) / 16000;
      var voice = 0.0;
      for (var h = 1; h <= 16; h++) {
        voice += math.sin(_phase * h) / math.sqrt(h);
      }
      final breath = t < .15 ? _white() * 1.2 : 0.0;
      return gain * shape * (voice * .45 + breath);
    });
  }

  List<double> silence(double seconds) =>
      List.filled((seconds * 16000).round(), 0);

  double _white() => _random.nextDouble() * 2 - 1;
}

List<double> mix(List<double> a, List<double> b) => [
      for (var i = 0; i < math.max(a.length, b.length); i++)
        (i < a.length ? a[i] : 0) + (i < b.length ? b[i] : 0)
    ];

Uint8List pcmOf(List<double> wave) {
  final out = ByteData(wave.length * 2);
  for (var i = 0; i < wave.length; i++) {
    out.setInt16(
        i * 2, (wave[i] * 32767).round().clamp(-32768, 32767), Endian.little);
  }
  return out.buffer.asUint8List();
}

/// 切成一块一块，像麦克风那样来。
Iterable<Uint8List> chunks(Uint8List pcm, [int size = 2560]) sync* {
  for (var i = 0; i < pcm.length; i += size) {
    yield Uint8List.sublistView(pcm, i, math.min(i + size, pcm.length));
  }
}
