import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:explore_journal/services/device/pairing.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _hex(String s) {
  final h = s.replaceAll(RegExp(r'\s'), '');
  return Uint8List.fromList([
    for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)
  ]);
}

void main() {
  // draft-irtf-cfrg-cpace-21 附录 B.1 的官方向量。
  final sid = _hex('7e4b4791d6a8ef019b936c79fb7f2c57');
  final g = _hex(
      'd04bf6d41f6a289632a2e929fa29bebd51092512a7829fdde7d314b62f05a73f');
  final ya = _hex(
      '21b4f4bd9e64ed355c3eb676a28ebedaf6d8f17bdc365995b319097153044080');
  final yaPoint = _hex(
      '1d13c89278cdadd826f6d8d7f887701430f8380ddc17611cdd6dc989ce0c9f32');
  final yb = _hex(
      '848b0779ff415f0af4ea14df9dd1d3c29ac41d836c7808896c4eba19c51ac40a');
  final ybPoint = _hex(
      '248cccf6d5cdc3646f0ad593f9e6cef4e69d4945f8372e623512ecea32185623');
  final k = _hex(
      '5b067effbdc0b2a0e1d907b21ebb25cfedb96a852179a847c37e43ee71322c6b');

  Uint8List multiply(List<int> secret, List<int> point) =>
      Uint8List.fromList((const DartX25519().sharedSecretSync(
              keyPairData: SimpleKeyPairData(secret,
                  publicKey:
                      SimplePublicKey(const [], type: KeyPairType.x25519),
                  type: KeyPairType.x25519),
              remotePublicKey: SimplePublicKey(point, type: KeyPairType.x25519))
          as SecretKeyData)
          .bytes);

  test('和 CPace 草案的官方向量逐字节一致', () {
    expect(
        pairingPoint(utf8.encode('Password'),
            utf8.encode('\x0bA_initiator\x0bB_responder'), sid),
        g);
    expect(multiply(ya, g), yaPoint);
    expect(multiply(yb, g), ybPoint);
    expect(multiply(ya, ybPoint), k);
    expect(multiply(yb, yaPoint), k);
    expect(
        pairingSecret(sid, k, yaPoint, ybPoint,
            firstNote: utf8.encode('ADa'), secondNote: utf8.encode('ADb')),
        _hex('6e19b875f7a561d6b3ca3dbb9ef42ac55de3e717881018204b8922b4d5e53bb2'
            'aa82c300bea7b65d2b671da71922ddf6472301b79bc270adfa8bf413285f2263'));
  });

  PairingExchange side(String code, {required bool first, List<int>? id}) =>
      PairingExchange(code, id ?? sid, initiator: first);

  test('码一样，两边得到同一把钥匙；每次连接都不同', () {
    final a = side('048213', first: true), b = side('048213', first: false);
    final key = a.finish(b.message)!;
    expect(key, hasLength(32));
    expect(b.finish(a.message), key);

    final c = side('048213', first: true), d = side('048213', first: false);
    expect(c.message, isNot(a.message));
    expect(c.finish(d.message), isNot(key));
  });

  test('码不同、连接编号不同，得到的钥匙都不同', () {
    final a = side('048213', first: true);
    final wrong = side('048214', first: false);
    expect(wrong.finish(a.message), isNot(a.finish(wrong.message)));

    final b = side('048213', first: false, id: List.filled(16, 7));
    expect(b.finish(a.message), isNot(a.finish(b.message)));
  });

  test('对方发来废点就作罢，不会得到一把人人都算得出的钥匙', () {
    final a = side('048213', first: true);
    // 草案附录 B.1.10 里要求作罢的那几个。
    for (final low in [
      '00' * 32,
      '01${'00' * 31}',
      'ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f',
      'e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800',
      '5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157',
      'edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f',
      'eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f',
    ]) {
      expect(a.finish(_hex(low)), isNull, reason: low);
    }
    expect(a.finish(Uint8List(31)), isNull);
  });
}
