import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// 从口令推钥匙：标准的 PBKDF2-HMAC-SHA256，取 32 字节，放在后台 isolate 里算。
///
/// 不用 `cryptography` 包自带的：它每一轮都重新吃一遍口令的内外填充，还在界面线程上
/// 边算边让，60 万轮在车机上要卡十来秒。这里把两段填充只算一次，每轮恰好两次压缩，
/// 快三四倍，结果逐字节相同（测试用 RFC 7914 的向量和那个包各对一遍）。
Future<Uint8List> passwordKey(
  List<int> password,
  List<int> salt,
  int iterations,
) =>
    compute(
      (_) => pbkdf2Sha256(password, salt, iterations),
      null,
      debugLabel: 'passwordKey',
    );

@visibleForTesting
Uint8List pbkdf2Sha256(List<int> password, List<int> salt, int iterations) {
  var key = password;
  if (key.length > 64) key = _sha256(key);
  final inner = Uint32List(8), outer = Uint32List(8), w = Uint32List(64);
  final block = Uint32List(16);
  void pad(int x, Uint32List into) {
    final bytes = Uint8List(64)..fillRange(0, 64, x);
    for (var i = 0; i < key.length; i++) {
      bytes[i] ^= key[i];
    }
    _load(bytes, 0, block);
    into.setAll(0, _iv);
    _compress(into, block, w);
  }

  pad(0x36, inner);
  pad(0x5c, outer);

  // 第一轮的输入是 盐 + 分组号 1，长度不定；之后每轮都是恰好 32 字节。
  final msg = Uint8List(salt.length + 4)
    ..setAll(0, salt)
    ..[salt.length + 3] = 1;
  final state = Uint32List(8)..setAll(0, inner);
  _finish(state, msg, 64, block, w);
  final u = Uint32List(16);
  void outerPass() {
    u.setAll(0, state);
    u[8] = 0x80000000;
    u.fillRange(9, 15, 0);
    u[15] = (64 + 32) * 8;
    state.setAll(0, outer);
    _compress(state, u, w);
  }

  outerPass();
  final out = Uint32List.fromList(state);
  for (var i = 1; i < iterations; i++) {
    u.setAll(0, state);
    u[8] = 0x80000000;
    u.fillRange(9, 15, 0);
    u[15] = (64 + 32) * 8;
    state.setAll(0, inner);
    _compress(state, u, w);
    outerPass();
    for (var j = 0; j < 8; j++) {
      out[j] ^= state[j];
    }
  }
  final r = ByteData(32);
  for (var j = 0; j < 8; j++) {
    r.setUint32(j * 4, out[j]);
  }
  return r.buffer.asUint8List();
}

Uint8List _sha256(List<int> data) {
  final s = Uint32List.fromList(_iv);
  _finish(s, data, 0, Uint32List(16), Uint32List(64));
  final r = ByteData(32);
  for (var j = 0; j < 8; j++) {
    r.setUint32(j * 4, s[j]);
  }
  return r.buffer.asUint8List();
}

void _load(List<int> b, int at, Uint32List block) {
  for (var i = 0; i < 16; i++) {
    final o = at + i * 4;
    block[i] = b[o] << 24 | b[o + 1] << 16 | b[o + 2] << 8 | b[o + 3];
  }
}

/// 把 [data] 补齐并吃完；[before] 是之前已经吃进去的字节数。
void _finish(Uint32List state, List<int> data, int before, Uint32List block,
    Uint32List w) {
  final total = ((data.length + 9 + 63) ~/ 64) * 64;
  final p = Uint8List(total)..setAll(0, data);
  p[data.length] = 0x80;
  ByteData.sublistView(p).setUint32(total - 4, (before + data.length) * 8);
  for (var at = 0; at < total; at += 64) {
    _load(p, at, block);
    _compress(state, block, w);
  }
}

void _compress(Uint32List h, Uint32List block, Uint32List w) {
  for (var i = 0; i < 16; i++) {
    w[i] = block[i];
  }
  for (var i = 16; i < 64; i++) {
    final a = w[i - 15], b = w[i - 2];
    final s0 = (a >>> 7 | a << 25) ^ (a >>> 18 | a << 14) ^ (a >>> 3);
    final s1 = (b >>> 17 | b << 15) ^ (b >>> 19 | b << 13) ^ (b >>> 10);
    w[i] = w[i - 16] + (s0 & 0xffffffff) + w[i - 7] + (s1 & 0xffffffff);
  }
  var a = h[0], b = h[1], c = h[2], d = h[3];
  var e = h[4], f = h[5], g = h[6], q = h[7];
  for (var i = 0; i < 64; i++) {
    final s1 =
        ((e >>> 6 | e << 26) ^ (e >>> 11 | e << 21) ^ (e >>> 25 | e << 7)) &
            0xffffffff;
    final t1 = q + s1 + ((e & f) ^ (~e & g & 0xffffffff)) + _k[i] + w[i];
    final s0 =
        ((a >>> 2 | a << 30) ^ (a >>> 13 | a << 19) ^ (a >>> 22 | a << 10)) &
            0xffffffff;
    final t2 = s0 + ((a & b) ^ (a & c) ^ (b & c));
    q = g;
    g = f;
    f = e;
    e = (d + t1) & 0xffffffff;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & 0xffffffff;
  }
  h[0] += a;
  h[1] += b;
  h[2] += c;
  h[3] += d;
  h[4] += e;
  h[5] += f;
  h[6] += g;
  h[7] += q;
}

final _iv = Uint32List.fromList(const [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
]);

final _k = Uint32List.fromList(const [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);
