import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha512;
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// 两台设备凭同一个短配对码换出一把 256 位的钥匙：CPace（draft-irtf-cfrg-cpace，
/// X25519 + SHA-512，先开口的算「甲」）。
///
/// 6 位数字只有一百万种。直接拿它推钥匙，抓到包的人回去挨个试，几秒钟就猜出来了，加盐、
/// 加慢都没用。这里双方各挑一个随机数，去乘「由配对码算出来的那个点」，只把乘积发给对方：
///   * 旁听的人手里没有随机数，拿哪个码去套都说得通，无从验证；
///   * 冒充其中一方的人，一次连接只能赌一个码，赌错了钥匙就对不上，由出码的一方数着次数。
class PairingExchange {
  PairingExchange(String code, this.sid, {required this.initiator})
      : _secret = randomBytes(32) {
    message = x25519(_secret, pairingPoint(utf8.encode(code), _context, sid));
  }

  /// 这次连接的编号，每次都不同，两边要一样。
  final List<int> sid;
  final bool initiator;
  final Uint8List _secret;

  /// 发给对方的 32 字节，谁看见都没关系。
  late final Uint8List message;

  static final _context = utf8.encode('explore_journal/link');

  /// 收到对方的 32 字节后得到钥匙。两边的码不一样，得到的钥匙也不一样，这里看不出来，
  /// 要等第一条加密的话解不开才知道。对方发来的是个废点（乘出来恒为零）时返回 null。
  Uint8List? finish(List<int> theirs) {
    final k = sharedPoint(_secret, theirs);
    if (k == null) return null;
    final (a, b) = initiator ? (message, theirs) : (theirs, message);
    return Uint8List.sublistView(pairingSecret(sid, k, a, b), 0, 32);
  }
}

final _rng = Random.secure();

Uint8List randomBytes(int n) =>
    Uint8List.fromList([for (var i = 0; i < n; i++) _rng.nextInt(256)]);

Uint8List x25519(List<int> secret, List<int> point) => Uint8List.fromList(
    (const DartX25519().sharedSecretSync(
            keyPairData: SimpleKeyPairData(secret,
                publicKey: SimplePublicKey(const [], type: KeyPairType.x25519),
                type: KeyPairType.x25519),
            remotePublicKey: SimplePublicKey(point, type: KeyPairType.x25519))
        as SecretKeyData)
        .bytes);

/// 用自己的随机数去乘对方发来的点；是个废点时返回 null。
Uint8List? sharedPoint(List<int> secret, List<int> theirs) {
  if (theirs.length != 32) return null;
  final k = x25519(secret, theirs);
  return k.every((b) => b == 0) ? null : k;
}

/// 草案里的 `calculate_generator`：配对码先哈希，再用 Elligator 2 映成曲线上的点。
@visibleForTesting
Uint8List pairingPoint(List<int> code, List<int> context, List<int> sid) {
  final dsi = utf8.encode('CPace255');
  // 用零把配对码这一段补满一个哈希分组（128 字节），哈希耗时就不随它的长短变。
  final pad = max(0, 128 - 1 - (code.length + 1) - (dsi.length + 1));
  final r = sha512
      .convert(_joined([dsi, code, Uint8List(pad), context, sid]))
      .bytes
      .sublist(0, 32);
  r[31] &= 0x7f;

  final u = _decode(r);
  final v = -_a * (BigInt.one + BigInt.two * u * u).modInverse(_p) % _p;
  final square = (v * v * v + _a * v * v + v) % _p;
  final onCurve = square.modPow((_p - BigInt.one) >> 1, _p) == BigInt.one;
  return _encode(onCurve ? v : (-v - _a) % _p);
}

/// 草案里的 ISK：把这次连接的编号、双方发过的话和算出来的点一起哈希。
@visibleForTesting
Uint8List pairingSecret(
        List<int> sid, List<int> k, List<int> first, List<int> second,
        {List<int> firstNote = const [], List<int> secondNote = const []}) =>
    Uint8List.fromList(sha512.convert([
      ..._joined([utf8.encode('CPace255_ISK'), sid, k]),
      ..._joined([first, firstNote, second, secondNote]),
    ]).bytes);

/// 每段前面写上长度再接起来，免得两种不同的切法接出同一串。
List<int> _joined(List<List<int>> parts) {
  assert(parts.every((p) => p.length < 128)); // 再长要用多字节的长度
  return [for (final p in parts) ...[p.length, ...p]];
}

final _p = (BigInt.one << 255) - BigInt.from(19);
final _a = BigInt.from(486662);

BigInt _decode(List<int> le) => le.reversed
    .fold(BigInt.zero, (n, b) => (n << 8) | BigInt.from(b));

Uint8List _encode(BigInt n) {
  final out = Uint8List(32);
  for (var i = 0; i < 32; i++) {
    out[i] = (n >> (8 * i)).toUnsigned(8).toInt();
  }
  return out;
}
