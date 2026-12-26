import 'dart:math' as math;
import 'dart:typed_data';

import 'package:explore_journal/services/ai/flac_encoder.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_samples.dart';

void main() {
  final voice = VoiceSamples();
  final noise = math.Random(3);
  for (final (name, pcm) in [
    ('一句话', pcmOf(voice.speech(5))),
    ('路上的一句话', pcmOf(mix(voice.road(5), voice.speech(5)))),
    ('全是静音', Uint8List(40000)),
    ('最难压的白噪声', Uint8List.fromList(
        List.generate(50000, (_) => noise.nextInt(256)))),
    ('只有几个采样', Uint8List.fromList([1, 0, 255, 127, 0, 128])),
    ('空的', Uint8List(0)),
  ]) {
    test('$name：解出来一个采样都不差', () {
      final flac = encodeFlac(pcm);
      expect(_decode(flac), pcm);
      if (name.contains('一句话')) {
        expect(flac.length, lessThan(pcm.length * .7));
      }
      // ignore: avoid_print
      print('[FLAC] $name ${pcm.length} → ${flac.length} 字节');
    });
  }
}

/// 只认编码器会写出来的那些写法，连校验和一起核对。
Uint8List _decode(Uint8List flac) {
  var at = 0;
  int bits(int n) {
    var v = 0;
    for (; n > 0; n--, at++) {
      v = v << 1 | flac[at >> 3] >> (7 - at % 8) & 1;
    }
    return v;
  }

  int signed(int n) {
    final v = bits(n);
    return v >= 1 << n - 1 ? v - (1 << n) : v;
  }

  int crc(int from, int width, int poly) {
    var c = 0;
    for (var i = from * 8; i < at; i++) {
      final bit = flac[i >> 3] >> (7 - i % 8) & 1;
      final top = c >> width - 1 & 1;
      c = c << 1 & (1 << width) - 1;
      if (top ^ bit == 1) c ^= poly;
    }
    return c;
  }

  expect(String.fromCharCodes(flac.take(4)), 'fLaC');
  at = 32 + 8;
  expect(bits(24), 34);
  at += 16 + 16 + 24 + 24;
  expect(bits(20), 16000);
  at += 3 + 5 + 4;
  final total = bits(32);
  at += 128;

  final out = <int>[];
  while (out.length < total) {
    final frame = at ~/ 8;
    expect(bits(16), 0xFFF8);
    final code = bits(4);
    at += 12;
    if (bits(8) >= 0xC0) at += 8;
    final size = code == 12 ? 4096 : bits(16) + 1;
    expect(crc(frame, 8, 7), bits(8));
    final order = bits(7) & 7;
    at += 1;
    final block = [for (var i = 0; i < order; i++) signed(16)];
    expect(bits(2), 0);
    final parts = 1 << bits(4);
    for (var p = 0; p < parts; p++) {
      final k = bits(4);
      for (var i = p == 0 ? order : 0; i < size ~/ parts; i++) {
        var high = 0;
        while (bits(1) == 0) {
          high++;
        }
        final z = high << k | bits(k);
        final r = z.isEven ? z >> 1 : -(z >> 1) - 1;
        int b(int n) => block[block.length - n];
        block.add(r +
            switch (order) {
              0 => 0,
              1 => b(1),
              2 => 2 * b(1) - b(2),
              3 => 3 * b(1) - 3 * b(2) + b(3),
              _ => 4 * b(1) - 6 * b(2) + 4 * b(3) - b(4),
            });
      }
    }
    at = (at + 7) & ~7;
    expect(crc(frame, 16, 0x8005), bits(16));
    out.addAll(block);
  }
  final pcm = ByteData(out.length * 2);
  for (var i = 0; i < out.length; i++) {
    pcm.setInt16(i * 2, out[i], Endian.little);
  }
  return pcm.buffer.asUint8List();
}
