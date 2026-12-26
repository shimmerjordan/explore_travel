import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:explore_journal/core/pbkdf2.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  test('RFC 7914 第 11 节的向量（取前 32 字节）', () {
    expect(hex(pbkdf2Sha256(utf8.encode('passwd'), utf8.encode('salt'), 1)),
        '55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc');
    expect(
        hex(pbkdf2Sha256(utf8.encode('Password'), utf8.encode('NaCl'), 80000)),
        '4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56');
  });

  test('各种长度的口令和盐都与 cryptography 包一致', () async {
    // 口令超过 64 字节要先哈希一次；盐的长度决定第一轮要吃一段还是两段。
    for (final (p, s) in [
      ('', ''),
      ('川西自驾', 'explore_journal/v1'),
      ('x' * 64, 'y' * 51),
      ('x' * 65, 'y' * 52),
      ('很长的口令' * 20, 'z' * 200),
    ]) {
      final want =
          await Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 7, bits: 256)
              .deriveKey(
                  secretKey: SecretKey(utf8.encode(p)), nonce: utf8.encode(s));
      expect(await passwordKey(utf8.encode(p), utf8.encode(s), 7),
          await want.extractBytes(),
          reason: '口令 ${p.length} 字，盐 ${s.length} 字');
    }
  });
}
