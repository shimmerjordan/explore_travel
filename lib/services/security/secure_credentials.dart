import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 系统的安全存储（安卓是硬件密钥加密的那份，iOS 是钥匙串）。登录、令牌、口令都放这里，
/// 不写进明文的设置文件：手机丢了，或者装了什么翻文件的工具，也拿不走。
///
/// 哪些算密码由 `kVaultSecretKeys` 定，键名就是设置里的字段名；存取都经过 `PrefsStore`。
class SecureCredentials {
  SecureCredentials([FlutterSecureStorage? store])
      : _ss = store ??
            const FlutterSecureStorage(
                aOptions: AndroidOptions(encryptedSharedPreferences: true));

  final FlutterSecureStorage _ss;

  Future<String?> read(String key) async {
    try {
      return await _ss.read(key: key);
    } catch (e) {
      debugPrint('[SecureCredentials] read $key failed: $e');
      return null;
    }
  }

  /// 空值就是删掉。返回 false 说明这台设备的安全存储用不了，调用方得自己留着那一份。
  Future<bool> write(String key, String? value) async {
    try {
      if (value == null || value.isEmpty) {
        await _ss.delete(key: key);
      } else {
        await _ss.write(key: key, value: value);
      }
      return true;
    } catch (e) {
      debugPrint('[SecureCredentials] write $key failed: $e');
      return false;
    }
  }
}
