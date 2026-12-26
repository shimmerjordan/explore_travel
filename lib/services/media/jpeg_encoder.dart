import 'dart:typed_data';

/// 把 RGBA 像素（颜色已乘过透明度，即 `ImageByteFormat.rawRgba`）编成 JPEG。
///
/// 系统自带的图片接口只会编 PNG，照片编出来比原图还大；为这一个编码器引入整套图像库又太重。
/// 只写像素，拍摄信息（位置、时间、机型）一概带不出去。透明的地方当白底。
/// 纯计算，1200 万像素要几百毫秒，放后台 isolate 跑。
Uint8List encodeJpeg(Uint8List rgba, int width, int height,
        {int quality = 85}) =>
    _Encoder(rgba, width, height, quality).run();

/// 基线 JPEG，颜色按 4:2:0 存（每 16×16 一组：四块亮度、两块色度）。表格出自标准附录 K。
class _Encoder {
  _Encoder(this.rgba, this.width, this.height, int quality)
      : _out = Uint8List(width * height ~/ 2 + 4096) {
    final scale = quality < 50 ? 5000 ~/ quality : 200 - quality * 2;
    for (final (base, table, divisors) in [
      (_lumaQuant, _quantY, _divY),
      (_chromaQuant, _quantC, _divC),
    ]) {
      for (var i = 0; i < 64; i++) {
        table[i] = ((base[i] * scale + 50) ~/ 100).clamp(1, 255);
        divisors[i] = 1 / (table[i] * _aan[i >> 3] * _aan[i & 7] * 8);
      }
    }
  }

  final Uint8List rgba;
  final int width, height;

  final _quantY = Uint8List(64), _quantC = Uint8List(64);
  final _divY = Float64List(64), _divC = Float64List(64);

  Uint8List _out;
  int _len = 0;
  int _bits = 0, _bitCount = 0;

  Uint8List run() {
    _header();
    _pixels();
    // 末尾不足一字节的用 1 补齐。
    _write(0x7F, 7);
    _word(0xFFD9);
    return Uint8List.sublistView(_out, 0, _len);
  }

  void _header() {
    _word(0xFFD8);
    _segment(0xE0, [0x4A, 0x46, 0x49, 0x46, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0]);
    _segment(0xDB, [0, for (final n in _zigzag) _quantY[n]]);
    _segment(0xDB, [1, for (final n in _zigzag) _quantC[n]]);
    _segment(0xC0, [
      8, height >> 8, height & 255, width >> 8, width & 255, //
      3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1,
    ]);
    _segment(0xC4, [0x00, ..._dcLuma.bits, ..._dcLuma.values]);
    _segment(0xC4, [0x10, ..._acLuma.bits, ..._acLuma.values]);
    _segment(0xC4, [0x01, ..._dcChroma.bits, ..._dcChroma.values]);
    _segment(0xC4, [0x11, ..._acChroma.bits, ..._acChroma.values]);
    _segment(0xDA, [3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0]);
  }

  void _pixels() {
    final luma = [for (var i = 0; i < 4; i++) Float64List(64)];
    final cb = Float64List(64), cr = Float64List(64);
    var dcY = 0, dcCb = 0, dcCr = 0;
    for (var my = 0; my < height; my += 16) {
      for (var mx = 0; mx < width; mx += 16) {
        cb.fillRange(0, 64, 0);
        cr.fillRange(0, 64, 0);
        for (var y = 0; y < 16; y++) {
          // 图边不满 16 的，重复最后一行一列。
          final row = (my + y < height ? my + y : height - 1) * width;
          for (var x = 0; x < 16; x++) {
            final i = (row + (mx + x < width ? mx + x : width - 1)) * 4;
            final white = 255 - rgba[i + 3];
            final r = rgba[i] + white;
            final g = rgba[i + 1] + white;
            final b = rgba[i + 2] + white;
            luma[(y >> 3) * 2 + (x >> 3)][(y & 7) * 8 + (x & 7)] =
                0.299 * r + 0.587 * g + 0.114 * b - 128;
            final c = (y >> 1) * 8 + (x >> 1);
            cb[c] += (-0.168736 * r - 0.331264 * g + 0.5 * b) / 4;
            cr[c] += (0.5 * r - 0.418688 * g - 0.081312 * b) / 4;
          }
        }
        for (final block in luma) {
          dcY = _block(block, _divY, dcY, _dcLuma, _acLuma);
        }
        dcCb = _block(cb, _divC, dcCb, _dcChroma, _acChroma);
        dcCr = _block(cr, _divC, dcCr, _dcChroma, _acChroma);
      }
    }
  }

  final _coef = Int32List(64);

  /// 变换、量化、写出一个 8×8 块，返回它的直流分量（下一块只存与它的差）。
  int _block(Float64List d, Float64List divisors, int previousDc,
      _Huffman dcTable, _Huffman acTable) {
    for (var i = 0; i < 64; i += 8) {
      _dct(d, i, 1);
    }
    for (var i = 0; i < 8; i++) {
      _dct(d, i, 8);
    }
    var last = 0;
    for (var k = 0; k < 64; k++) {
      final n = _zigzag[k];
      final v = (d[n] * divisors[n]).round();
      _coef[k] = v;
      if (v != 0) last = k;
    }

    final diff = _coef[0] - previousDc;
    final size = diff.abs().bitLength;
    _write(dcTable.code[size], dcTable.length[size]);
    _value(diff, size);

    var zeros = 0;
    for (var k = 1; k <= last; k++) {
      final v = _coef[k];
      if (v == 0) {
        zeros++;
        continue;
      }
      for (; zeros > 15; zeros -= 16) {
        _write(acTable.code[0xF0], acTable.length[0xF0]);
      }
      final size = v.abs().bitLength;
      final symbol = zeros << 4 | size;
      _write(acTable.code[symbol], acTable.length[symbol]);
      _value(v, size);
      zeros = 0;
    }
    if (last < 63) _write(acTable.code[0], acTable.length[0]);
    return _coef[0];
  }

  /// 一维快速余弦变换（AAN）。少掉的那些乘法并进了 [_divY]/[_divC]。
  static void _dct(Float64List d, int o, int s) {
    final t0 = d[o] + d[o + 7 * s], t7 = d[o] - d[o + 7 * s];
    final t1 = d[o + s] + d[o + 6 * s], t6 = d[o + s] - d[o + 6 * s];
    final t2 = d[o + 2 * s] + d[o + 5 * s], t5 = d[o + 2 * s] - d[o + 5 * s];
    final t3 = d[o + 3 * s] + d[o + 4 * s], t4 = d[o + 3 * s] - d[o + 4 * s];

    final a0 = t0 + t3, a3 = t0 - t3, a1 = t1 + t2, a2 = t1 - t2;
    d[o] = a0 + a1;
    d[o + 4 * s] = a0 - a1;
    final z1 = (a2 + a3) * 0.707106781;
    d[o + 2 * s] = a3 + z1;
    d[o + 6 * s] = a3 - z1;

    final b0 = t4 + t5, b1 = t5 + t6, b2 = t6 + t7;
    final z5 = (b0 - b2) * 0.382683433;
    final z2 = 0.541196100 * b0 + z5;
    final z4 = 1.306562965 * b2 + z5;
    final z3 = b1 * 0.707106781;
    final z11 = t7 + z3, z13 = t7 - z3;
    d[o + 5 * s] = z13 + z2;
    d[o + 3 * s] = z13 - z2;
    d[o + s] = z11 + z4;
    d[o + 7 * s] = z11 - z4;
  }

  /// 负数按标准存成「减一后的低位」。
  void _value(int v, int size) {
    if (size > 0) _write((v < 0 ? v - 1 : v) & ((1 << size) - 1), size);
  }

  void _write(int value, int length) {
    _bits = _bits << length | value;
    _bitCount += length;
    while (_bitCount >= 8) {
      _bitCount -= 8;
      final byte = _bits >> _bitCount & 0xFF;
      _byte(byte);
      if (byte == 0xFF) _byte(0); // 数据里的 FF 后面要垫一个 0，免得被当成标记
    }
    _bits &= (1 << _bitCount) - 1;
  }

  void _segment(int marker, List<int> body) {
    _word(0xFF00 | marker);
    _word(body.length + 2);
    body.forEach(_byte);
  }

  void _word(int v) {
    _byte(v >> 8);
    _byte(v & 0xFF);
  }

  void _byte(int v) {
    if (_len == _out.length) {
      _out = Uint8List(_out.length * 2)..setAll(0, _out);
    }
    _out[_len++] = v;
  }
}

/// 一张标准霍夫曼表：[bits] 是各码长的个数，[values] 是按码长排的符号。
class _Huffman {
  _Huffman(this.bits, this.values) {
    var next = 0, k = 0;
    for (var n = 1; n <= 16; n++) {
      for (var i = 0; i < bits[n - 1]; i++) {
        code[values[k]] = next++;
        length[values[k++]] = n;
      }
      next <<= 1;
    }
  }

  final List<int> bits, values;
  final code = Int32List(256), length = Uint8List(256);
}

List<int> _hex(String s) => [
      for (var i = 0; i < s.length; i += 2)
        int.parse(s.substring(i, i + 2), radix: 16)
    ];

final _dcLuma = _Huffman(
    _hex('00010501010101010100000000000000'), _hex('000102030405060708090a0b'));
final _dcChroma = _Huffman(
    _hex('00030101010101010101010000000000'), _hex('000102030405060708090a0b'));
final _acLuma = _Huffman(
    _hex('0002010303020403050504040000017d'),
    _hex('01020300041105122131410613516107227114328191a1082342b1c11552d1f0'
        '2433627282090a161718191a25262728292a3435363738393a43444546474849'
        '4a535455565758595a636465666768696a737475767778797a83848586878889'
        '8a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5'
        'c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8'
        'f9fa'));
final _acChroma = _Huffman(
    _hex('00020102040403040705040400010277'),
    _hex('000102031104052131061241510761711322328108144291a1b1c109233352f0'
        '156272d10a162434e125f11718191a262728292a35363738393a434445464748'
        '494a535455565758595a636465666768696a737475767778797a828384858687'
        '88898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3'
        'c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae2e3e4e5e6e7e8e9eaf2f3f4f5f6f7f8'
        'f9fa'));

const _aan = [
  1.0, 1.387039845, 1.306562965, 1.175875602, //
  1.0, 0.785694958, 0.541196100, 0.275899379,
];

const _zigzag = [
  0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, //
  12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
  35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
  58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

const _lumaQuant = [
  16, 11, 10, 16, 24, 40, 51, 61, //
  12, 12, 14, 19, 26, 58, 60, 55,
  14, 13, 16, 24, 40, 57, 69, 56,
  14, 17, 22, 29, 51, 87, 80, 62,
  18, 22, 37, 56, 68, 109, 103, 77,
  24, 35, 55, 64, 81, 104, 113, 92,
  49, 64, 78, 87, 103, 121, 120, 101,
  72, 92, 95, 98, 112, 100, 103, 99,
];

const _chromaQuant = [
  17, 18, 24, 47, 99, 99, 99, 99, //
  18, 21, 26, 66, 99, 99, 99, 99,
  24, 26, 56, 99, 99, 99, 99, 99,
  47, 66, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
];
