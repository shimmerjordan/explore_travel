import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 排行榜上的一行：一个人最新的成绩，用他自己的钥匙签过名。
///
/// 防的只有一件事——有人把自己（或别人）的数字改大。签名盖住 [canonicalBytes] 里的每一个
/// 字段，谁转手都改不了，所以成绩可以从服务器来，也可以从队友、从备份来。
class LeaderboardEntry {
  /// 这个人的编号，就是设置里的 `selfPeerId`。
  final String peerId;

  /// Ed25519 公钥，base64。同一个 [peerId] 只认第一次见到的那把。
  final String publicKey;
  final String displayName;

  /// 头像 JPEG，base64，和 `AppSettings.avatarBase64` 是同一份。放在签名里，换不掉。
  final String avatarBase64;

  /// 点亮的面积。
  final double globalKm2;

  /// [globalKm2] 占地球表面的几分之几，0 到 1。
  final double globalPercent;

  /// 每个月点亮了多少，只有旧版 App 还在算。它盖在签名里，别人的要原样留着才验得过；
  /// 自己的一律交空的。
  final Map<String, double> monthKm2;

  /// 什么时候签的。同一个人有几份时留最晚的，不比大小。
  final DateTime statsAt;

  /// 对 [canonicalBytes] 的 Ed25519 签名，base64。
  final String signature;

  const LeaderboardEntry({
    required this.peerId,
    required this.publicKey,
    required this.displayName,
    required this.avatarBase64,
    required this.globalKm2,
    required this.globalPercent,
    required this.monthKm2,
    required this.statsAt,
    required this.signature,
  });

  /// What gets signed. Sorted keys, no whitespace. `backends/server/lib/
  /// canonical.js` builds the very same bytes; change both or neither.
  Map<String, dynamic> _canonical() => {
        'peerId': peerId,
        'publicKey': publicKey,
        'displayName': displayName,
        'avatarBase64': avatarBase64,
        'globalKm2': globalKm2,
        'globalPercent': globalPercent,
        'monthKm2': Map.fromEntries(
            monthKm2.entries.toList()..sort((a, b) => a.key.compareTo(b.key))),
        'statsAt': statsAt.toUtc().toIso8601String(),
      };

  List<int> canonicalBytes() => utf8.encode(_sortedJson(_canonical()));

  /// 头像在服务器上的编号：图片的 SHA-256，取前 32 位十六进制。没有头像、或者 base64 写得
  /// 不规范（拆开再拼对不上原来那串）时是空的，那样的头像只能整份传。
  String get avatarId {
    if (avatarBase64.isEmpty) return '';
    try {
      final bytes = base64.decode(avatarBase64);
      return base64.encode(bytes) == avatarBase64
          ? sha256.convert(bytes).toString().substring(0, 32)
          : '';
    } on FormatException {
      return '';
    }
  }

  Map<String, dynamic> toJson() => {
        ..._canonical(),
        'signature': signature,
      };

  factory LeaderboardEntry.fromJson(Map<String, dynamic> j) =>
      LeaderboardEntry(
        peerId: j['peerId']?.toString() ?? '',
        publicKey: j['publicKey']?.toString() ?? '',
        displayName: j['displayName']?.toString() ?? '',
        avatarBase64: j['avatarBase64']?.toString() ?? '',
        globalKm2: (j['globalKm2'] as num?)?.toDouble() ?? 0,
        globalPercent: (j['globalPercent'] as num?)?.toDouble() ?? 0,
        monthKm2: ((j['monthKm2'] as Map?) ?? const {}).map(
            (k, v) => MapEntry(k.toString(), (v as num).toDouble())),
        statsAt: DateTime.tryParse(j['statsAt']?.toString() ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        signature: j['signature']?.toString() ?? '',
      );

  LeaderboardEntry copyWith({DateTime? statsAt, String? signature}) =>
      LeaderboardEntry(
        peerId: peerId,
        publicKey: publicKey,
        displayName: displayName,
        avatarBase64: avatarBase64,
        globalKm2: globalKm2,
        globalPercent: globalPercent,
        monthKm2: monthKm2,
        statsAt: statsAt ?? this.statsAt,
        signature: signature ?? this.signature,
      );
}

/// Stable JSON for signing/hashing — sorted keys, no whitespace,
/// numbers normalised so e.g. 3 and 3.0 give the same bytes.
String _sortedJson(Object? value) {
  if (value == null) return 'null';
  if (value is num) {
    if (value is int || value == value.truncate()) {
      return value.toInt().toString();
    }
    return value.toString();
  }
  if (value is bool) return value ? 'true' : 'false';
  if (value is String) return jsonEncode(value);
  if (value is List) {
    return '[${value.map(_sortedJson).join(',')}]';
  }
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${_sortedJson(value[k])}').join(',')}}';
  }
  return jsonEncode(value);
}
