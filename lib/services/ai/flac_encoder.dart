import 'dart:math' as math;
import 'dart:typed_data';

/// 16 位单声道 PCM 编成 FLAC：无损，说话声大约省一半流量，语音识别接口普遍认它。
///
/// 只用最简单的那部分规格：固定预测（拿前几个采样外推下一个）加 Rice 编码。
Uint8List encodeFlac(Uint8List pcm, {int rate = 16000}) {
  final count = pcm.length ~/ 2;
  final bytes = ByteData.sublistView(pcm);
  final samples = Int32List(count);
  for (var i = 0; i < count; i++) {
    samples[i] = bytes.getInt16(i * 2, Endian.little);
  }

  final out = _Bits();
  for (final c in 'fLaC'.codeUnits) {
    out.put(c, 8);
  }
  out
    ..put(0x80, 8) // 唯一的说明块
    ..put(34, 24)
    ..put(_block, 16)
    ..put(_block, 16)
    ..put(0, 24) // 帧的最小、最大字节数，不填
    ..put(0, 24)
    ..put(rate, 20)
    ..put(0, 3) // 单声道
    ..put(15, 5) // 16 位
    ..put(0, 4) // 总采样数共 36 位
    ..put(count, 32);
  for (var i = 0; i < 16; i++) {
    out.put(0, 8); // MD5，不填
  }
  for (var start = 0, n = 0; start < count; start += _block, n++) {
    _frame(out, samples, start, math.min(count, start + _block), n);
  }
  return out.take();
}

const _block = 4096;

void _frame(_Bits out, Int32List samples, int start, int end, int number) {
  final size = end - start;
  final from = out.length;
  out
    ..put(0xFFF8, 16)
    ..put(size == _block ? 12 : 7, 4) // 4096，或者写在后面
    ..put(0, 4) // 采样率看说明块
    ..put(0, 4) // 单声道
    ..put(4, 3) // 16 位
    ..put(0, 1);
  if (number < 0x80) {
    out.put(number, 8);
  } else {
    out
      ..put(0xC0 | number >> 6, 8)
      ..put(0x80 | number & 0x3F, 8);
  }
  if (size != _block) out.put(size - 1, 16);
  out.put(out.crc(from, 8, 0x07), 8);

  // 逐次求差就是 0～4 阶固定预测的残差，挑绝对值总和最小的那一阶。
  var residual = Int32List.sublistView(samples, start, end);
  var order = 0, best = residual, least = _sum(residual, 0);
  for (var k = 1; k <= 4 && k < size; k++) {
    final next = Int32List(size);
    for (var i = k; i < size; i++) {
      next[i] = residual[i] - residual[i - 1];
    }
    residual = next;
    final total = _sum(next, k);
    if (total < least) (order, best, least) = (k, next, total);
  }
  out
    ..put(8 | order, 7)
    ..put(0, 1);
  for (var i = 0; i < order; i++) {
    out.put(samples[start + i] & 0xFFFF, 16);
  }

  // 整块分 16 段，各用各的参数：说话声一会儿响一会儿轻。
  final parts = size == _block ? 4 : 0;
  out.put(parts, 6);
  final step = size >> parts;
  for (var p = 0; p < 1 << parts; p++) {
    final a = p == 0 ? order : p * step, b = (p + 1) * step;
    var total = 0;
    for (var i = a; i < b; i++) {
      total += best[i].abs();
    }
    final mean = b > a ? total / (b - a) : 0;
    final k = mean < 1 ? 0 : math.min(14, (math.log(mean) / math.ln2).round());
    out.put(k, 4);
    for (var i = a; i < b; i++) {
      final v = best[i], zigzag = v >= 0 ? v * 2 : -v * 2 - 1;
      for (var zeros = zigzag >> k; zeros > 0; zeros -= 24) {
        out.put(0, math.min(24, zeros));
      }
      out
        ..put(1, 1)
        ..put(zigzag & (1 << k) - 1, k);
    }
  }
  out
    ..align()
    ..put(out.crc(from, 16, 0x8005), 16);
}

int _sum(Int32List values, int from) {
  var total = 0;
  for (var i = from; i < values.length; i++) {
    total += values[i].abs();
  }
  return total;
}

class _Bits {
  final _all = <int>[];
  int _pending = 0, _count = 0;

  int get length => _all.length;

  void put(int value, int bits) {
    for (var left = bits; left > 0;) {
      final n = math.min(left, 8 - _count);
      left -= n;
      _pending = _pending << n | value >> left & (1 << n) - 1;
      _count += n;
      if (_count == 8) {
        _all.add(_pending);
        _pending = _count = 0;
      }
    }
  }

  void align() {
    if (_count > 0) put(0, 8 - _count);
  }

  /// 从第 [from] 个字节到现在的校验和。
  int crc(int from, int bits, int poly) {
    final top = 1 << bits - 1, mask = (1 << bits) - 1;
    var crc = 0;
    for (var i = from; i < _all.length; i++) {
      crc ^= _all[i] << bits - 8;
      for (var b = 0; b < 8; b++) {
        crc = (crc & top != 0 ? crc << 1 ^ poly : crc << 1) & mask;
      }
    }
    return crc;
  }

  Uint8List take() => Uint8List.fromList(_all);
}
