import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import '../../core/pbkdf2.dart';

/// 队内加密：从大家约好的口令推出同一把钥匙，每份载荷用新的随机数做
/// AES-256-GCM。服务器和旁人只看得到长度。
///
/// 载荷的样子：`[1][nonce 12][密文][tag 16]`；没设口令时是 `[0][明文]`。
///
/// 全是同步计算：一条位置几十微秒、一块 8 KB 语音一两毫秒，不值得为它把
/// 收发都变成异步、再去操心先后顺序。
class P2PCrypto {
  /// [key] 来自 [deriveKey]；null 表示没设口令。
  P2PCrypto(List<int>? key) : _key = key == null ? null : SecretKeyData(key);

  final SecretKeyData? _key;

  static final _algo = DartAesGcm.with256bits();

  /// 盐是固定的——同一个口令在每台设备上要推出同一把钥匙，中间没有任何交换。
  static Future<List<int>> deriveKey(String passphrase) => passwordKey(
      utf8.encode(passphrase), utf8.encode('explore_journal/v1'), 50000);

  /// [context] 把密文和它的用途（谁发的、第几条）绑在一起，挪到别处就解不开。
  Uint8List seal(Uint8List plain, String context) {
    final key = _key;
    if (key == null) {
      return Uint8List(plain.length + 1)..setAll(1, plain);
    }
    final box =
        _algo.encryptSync(plain, secretKeyData: key, aad: utf8.encode(context));
    return Uint8List.fromList(
        [1, ...box.nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  /// 解不开（口令不同、一边设了口令一边没设、被改过）返回 null。
  Uint8List? open(Uint8List sealed, String context) {
    final key = _key;
    if (sealed.isEmpty) return null;
    if (key == null) {
      return sealed[0] == 0 ? Uint8List.sublistView(sealed, 1) : null;
    }
    if (sealed[0] != 1 || sealed.length < 29) return null;
    final end = sealed.length - 16;
    try {
      final plain = _algo.decryptSync(
        SecretBox(
          Uint8List.sublistView(sealed, 13, end),
          nonce: Uint8List.sublistView(sealed, 1, 13),
          mac: Mac(Uint8List.sublistView(sealed, end)),
        ),
        secretKeyData: key,
        aad: utf8.encode(context),
      );
      return plain is Uint8List ? plain : Uint8List.fromList(plain);
    } on SecretBoxAuthenticationError {
      return null;
    }
  }
}
