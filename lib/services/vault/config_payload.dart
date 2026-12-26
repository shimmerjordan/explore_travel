import 'package:flutter/foundation.dart';

import '../../core/prefs.dart';
import '../../core/settings_file.dart';
import '../backup/backup_service.dart' show kVaultSecretKeys;

/// The roaming settings config: the subset of [AppSettings] needed to reach the
/// user's own cloud and render their data on another device (notably the
/// read-only web client).
///
/// This travels as plaintext JSON over an authenticated session. The console
/// server keeps it encrypted at rest under a key derived from the admin
/// password and decrypts it for any caller holding a valid session — so the
/// server CAN read these fields. The confidentiality boundary is the admin
/// credential, not the transport.
///
/// Two halves:
///   * **secrets** — [kVaultSecretKeys] (the constant the backup scrubber
///     uses) minus [deviceOnlySecretKeys]. Sharing the scrubber's set is
///     deliberate: a credential that gets scrubbed from backups is a
///     credential worth thinking about here too, so the two can't silently
///     drift apart as fields are added.
///   * **locators** — non-secret config (URLs, owners, repos, CDN templates)
///     that's useless to an attacker alone but required to *use* the secrets.
///
/// **Deliberately excluded**: `leaderboardPrivateKey` / `leaderboardPublicKey`
/// — the device's Ed25519 leaderboard identity is per-device by design (each
/// install signs as itself). Roaming the private key would let a single
/// cracked password forge leaderboard entries as every one of the user's
/// devices, and the read-only web client has no leaderboard-signing role at
/// all. So the identity stays on the device that made it.
///
/// Also excluded, for a different reason: see [deviceOnlySecretKeys].
///
/// NOTE: this reads/writes the in-memory [AppSettings], which always carries
/// the REAL secret values — PrefsStore overlays them from platform secure
/// storage on load and moves them back on save. No keystore bridge is needed
/// here.
class ConfigPayload {
  /// Schema version of the payload. Bumped when key names change.
  ///
  /// [applyTo] only logs when the remote stamp is newer; there is nothing to
  /// migrate while v1 is the only version.
  static const schemaVersion = 1;

  /// 备份时要藏好、但不必交给网页的密码。
  ///
  /// [kVaultSecretKeys] 回答的是「泄露了要不要紧」，这里问的是「别的设备用不用得上」：
  /// 语音、组队只在手机和车机上跑，网页用不到，传上去只会让管理员密码一旦失守丢得更多。
  /// 同一批功能的地址、音色也因此不在 [locatorKeys] 里。
  static const deviceOnlySecretKeys = <String>{
    'sttApiKey',
    'ttsApiKey',
    'volcTtsToken',
    'relayToken',
    // 给同步里的密码加密用的口令，跟着密文一起走就白加密了。
    'syncCredentialsPassphrase',
  };

  /// 不是密码、但少了它密码就用不上的那些：地址、仓库名、选的是哪家。高德密钥不在这里，它
  /// 算密码，从 [kVaultSecretKeys] 那边带上：网页一样要搜地名。
  static const locatorKeys = <String>{
    // WebDAV
    'webdavUrl', 'webdavUser',
    // GitHub public image host
    'githubOwner', 'githubRepo', 'githubBranch', 'githubPathPrefix',
    'githubCdnTemplate',
    // GitHub private image host
    'githubPrivateOwner', 'githubPrivateRepo', 'githubPrivateBranch',
    'githubPrivatePathPrefix',
    // OneDrive
    'oneDriveClientId', 'oneDriveAccount',
    // Custom image host
    'customUploadUrl', 'customFileField', 'customResponseUrlPath',
    'customDisplayUrlTemplate', 'customDeleteUrlTemplate',
    // AI
    'aiBaseUrl', 'aiModel',
    // Leaderboard server (public, non-key)
    'leaderboardServerUrl',
    // Which transport the web/other device should drive.
    'syncBackend',
  };

  /// The single authoritative set of [AppSettings] keys the config carries.
  /// `(secrets − device-only) ∪ locators`. Producers and consumers import
  /// THIS — never their own copy.
  static Set<String> get kConfigPayloadKeys =>
      {...kVaultSecretKeys, ...locatorKeys}
          .difference(deviceOnlySecretKeys);

  /// The raw payload map. Always carries `_schema`.
  final Map<String, dynamic> fields;
  const ConfigPayload(this.fields);

  int get schema => (fields['_schema'] as num?)?.toInt() ?? 0;

  /// Pull the roaming subset out of a full [AppSettings].
  factory ConfigPayload.extract(AppSettings s) {
    final j = s.toJson();
    final out = <String, dynamic>{'_schema': schemaVersion};
    for (final k in kConfigPayloadKeys) {
      if (j.containsKey(k)) out[k] = j[k];
    }
    return ConfigPayload(out);
  }

  Map<String, dynamic> toJson() => fields;
  factory ConfigPayload.fromJson(Map<String, dynamic> j) => ConfigPayload(j);

  /// 把服务器上存的那份并进 [current]。空的不算数；认不出的字段、类型不对的值都跳过，
  /// 一个坏字段不能让人登录不进来。
  ///
  /// [touched] 给发布配置的那台设备用，是用户在它上面改过的几项：填过的、选过的都不动，只补
  /// 空着的和还是出厂那样的。不然在手机上刚换的密钥，一登录就被服务器上的旧值换掉，接着又
  /// 原样传回去，两边都只剩旧的；反过来，新装的手机也不能拿出厂设置把服务器上配好的换掉。
  AppSettings applyTo(AppSettings current, {Set<String>? touched}) {
    if (schema > schemaVersion) {
      debugPrint('[ConfigPayload] 远端配置 schema v$schema 高于本端已知的 '
          'v$schemaVersion：本端只会应用它认得的字段，其余原样保留在服务端');
    }
    final m = current.toJson();
    bool keep(String k) =>
        touched != null &&
        (m[k] ?? '') != '' &&
        (touched.contains(k) || m[k] != factorySettings[k]);
    for (final k in kConfigPayloadKeys) {
      final v = fields[k];
      if (v is! String) {
        if (v != null) {
          debugPrint('[ConfigPayload] 跳过 $k：远端值类型 ${v.runtimeType} 与本端字段不符');
        }
        continue;
      }
      if (v.isEmpty || keep(k)) continue;
      m[k] = v;
    }
    return AppSettings.fromJson(m);
  }
}
