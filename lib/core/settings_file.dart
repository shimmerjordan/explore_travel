import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/backup/backup_service.dart' show kVaultSecretKeys;
import 'prefs.dart';

/// 只属于这台设备的设置：不进备份，不随同步走，也不从手机搬到车机。
const kDeviceOnlySettings = <String>{
  'recordingMode', 'debugMode', 'backupSelectedModules', 'oneDriveAccount', //
};

/// 「我是谁」：组队和排行榜都靠它认人，一起换才有意义。
const kIdentitySettings = <String>{
  'selfPeerId', 'leaderboardPublicKey', 'leaderboardPrivateKey', //
};

/// 怎么连上云端，一套一套的。每台设备能用的地址可能不一样（家里的内网地址在车上连不通），
/// 所以同步只在一整套都空着时补上，绝不改掉这台正在用的：改错了就再也同步不回来。
const kCloudLinks = <Set<String>>[
  {'syncBackend'},
  {'webdavUrl', 'webdavUser', 'webdavPass'},
  {'oneDriveClientId', 'oneDriveRefreshToken'},
];

/// 出厂设置。
final factorySettings = const AppSettings().toJson();

/// 一份设置，和每一项最后一次是什么时候改的。没人动过的项没有时间。
typedef SettingsDoc = ({
  Map<String, dynamic> values,
  Map<String, DateTime> times,
});

bool sameSetting(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

bool _blank(Object? v) => v == null || v == '' || v is Map && v.isEmpty;

/// [fields] 是逐项记下的时间。旧版 App 只记一个总的 [updatedAt]：和出厂一样的算没动过，
/// 其余都算那一刻改的。
Map<String, DateTime> settingTimes(
    Map<String, dynamic> values, Object? fields, DateTime? updatedAt) {
  if (fields is Map) {
    return {
      for (final MapEntry(:key, :value) in fields.entries)
        if (DateTime.tryParse('$value') case final at?) '$key': at.toUtc(),
    };
  }
  return {
    if (updatedAt != null)
      for (final MapEntry(:key, :value) in values.entries)
        if (factorySettings.containsKey(key) &&
            !kIdentitySettings.contains(key) &&
            !kDeviceOnlySettings.contains(key) &&
            !_blank(value) &&
            !sameSetting(value, factorySettings[key]))
          key: updatedAt.toUtc(),
  };
}

/// 把 [theirs] 并进 [mine]：逐项比时间，后改的赢，没动过的输给动过的。所以新装的设备盖不掉
/// 别处配好的，手机和车机各改各的也都留得住。
///
/// [replace] = 整个换成对方的。[sync] = 后台同步，不动 [kCloudLinks]。[only] = 两台设备直接
/// 互传时只管这几项，别的原样留着。
SettingsDoc mergeSettings(SettingsDoc mine, SettingsDoc theirs,
    {bool replace = false, bool sync = false, Set<String>? only}) {
  final values = {...mine.values}, times = {...mine.times};
  final links = {if (sync) ...kCloudLinks.expand((link) => link)};
  bool wanted(String k) => only == null || only.contains(k);

  // 密码导出时都去掉了，空着只说明对方没带，不说明对方清掉了。
  bool carried(String k) =>
      theirs.values.containsKey(k) &&
      !(kVaultSecretKeys.contains(k) && _blank(theirs.values[k]));
  void take(String k) {
    values[k] = theirs.values[k];
    final at = theirs.times[k];
    at == null ? times.remove(k) : times[k] = at;
  }

  bool untouched(String k) =>
      _blank(values[k]) || sameSetting(values[k], factorySettings[k]);

  for (final k in factorySettings.keys) {
    if (!wanted(k) ||
        kDeviceOnlySettings.contains(k) ||
        kIdentitySettings.contains(k) ||
        links.contains(k)) {
      continue;
    }
    if (!carried(k)) {
      if (replace && !kVaultSecretKeys.contains(k)) {
        values.remove(k);
        times.remove(k);
      }
      continue;
    }
    // 清空的密码存的是空串；什么都没有是这台丢了它，拿得到就补上。
    final a = kVaultSecretKeys.contains(k) && values[k] == null
        ? null
        : times[k];
    final b = theirs.times[k];
    if (replace ||
        (a == null
            ? b != null || untouched(k)
            : b != null && b.isAfter(a))) {
      take(k);
    }
  }
  if (sync) {
    // 云同步能跑起来，说明用哪一家已经选好了；直接互传时这台可能一家都还没连过。
    final fresh = only != null &&
        links.every((k) => k == 'syncBackend' || _blank(values[k]));
    for (final link in kCloudLinks) {
      if (link.contains('syncBackend')
          ? fresh
          : link.every((k) => _blank(values[k]))) {
        link.where((k) => wanted(k) && carried(k)).forEach(take);
      }
    }
  }
  if (kIdentitySettings.every(wanted)) {
    _mergeIdentity(values, times, theirs, replace: replace);
  }
  return (values: values, times: times);
}

/// 同一个人的几台设备要认同一个身份，不然排行榜上会有两个自己。谁先有的听谁的：新装的
/// 那台自己刚生成一个，不能把用了几年的换掉。旧版本没记时间，算最早。
void _mergeIdentity(Map<String, dynamic> values, Map<String, DateTime> times,
    SettingsDoc theirs, {required bool replace}) {
  const id = 'selfPeerId', public = 'leaderboardPublicKey';
  void take(Iterable<String> keys) {
    for (final k in keys) {
      values[k] = theirs.values[k];
      final at = theirs.times[k];
      at == null ? times.remove(k) : times[k] = at;
    }
  }

  bool theirsWins(String k) {
    final a = values[k], b = theirs.values[k];
    if (b is! String || b.isEmpty) return false;
    if (replace || a is! String || a.isEmpty) return true;
    final x = times[k], y = theirs.times[k];
    if (x == y) return b.compareTo(a) < 0;
    return y == null || x != null && y.isBefore(x);
  }

  final keys = kIdentitySettings.difference({id});
  if (values[id] == theirs.values[id]) {
    if (theirsWins(public)) take(keys);
  } else if (theirsWins(id)) {
    take([id]);
    if (!_blank(theirs.values[public])) take(keys);
  }
}

/// 存在本机的那份设置。
class SettingsFile {
  SettingsFile(this._p);
  final SharedPreferences _p;

  static const _key = 'app_settings_v1';

  /// 旧版 App 只会比这一个总的时间，照旧记着给它看。
  static const _kUpdatedAt = 'settings_updated_at';

  /// 整份读不懂时，原文留在这里。
  static const kUnreadable = 'app_settings_v1_unreadable';

  /// 设置或者密码丢过，还没去云端找回来。数据库里的同步进度却还说「都并过了」，不管它的话，
  /// 下次同步会拿剩下的一点点把云端那份换掉。
  static const kLost = 'settings_lost';

  // 这两样和设置写在同一份里：断电时要么都是新的，要么都是旧的。
  static const kTimes = '_times';

  /// 云端那份里这台设备不用的几项。旧版 App 是整份替换的，少了哪一项它就退回出厂，所以
  /// 传上去时照抄回去。
  static const _kCloud = '_cloud';

  static Future<SettingsFile> open() async =>
      SettingsFile(await SharedPreferences.getInstance());

  /// 头一次打开，或者整份丢了。
  bool get missing => !_p.containsKey(_key);

  DateTime? get updatedAt =>
      DateTime.tryParse(_p.getString(_kUpdatedAt) ?? '');

  Map<String, dynamic> read() {
    final text = _p.getString(_key);
    if (text == null) return {};
    try {
      return jsonDecode(text) as Map<String, dynamic>;
    } on Object catch (e) {
      debugPrint('[设置] 读不懂，原文另存，从出厂设置开始: $e');
      _p.setString(kUnreadable, text);
      _p.remove(_key);
      _p.remove(_kUpdatedAt);
      return {};
    }
  }

  SettingsDoc _doc(Map<String, dynamic> j) =>
      (values: j, times: settingTimes(j, j[kTimes], updatedAt));

  /// 写下变了的几项，别的不碰：云同步刚在后台并进来的，不会被内存里旧的一份盖回去。
  ///
  /// 读和写之间不能有 await，不然别人的改动会插进来。
  Future<void> change(Map<String, dynamic> changes, {required bool byUser}) {
    final j = read();
    final times = _doc(j).times;
    final last = updatedAt;
    var edited = false;
    for (final k in changes.keys) {
      if (kIdentitySettings.contains(k)) {
        times[k] = _after(times[k]);
      } else if (byUser && !kDeviceOnlySettings.contains(k)) {
        times[k] = _after(times[k]);
        edited = true;
      }
    }
    return _write({...j, ...changes}, times,
        cloud: j[_kCloud], updatedAt: edited ? _after(last) : null);
  }

  /// 车机的时钟可能停在好几年前，刚改的也得比上一次的新。
  static DateTime _after(DateTime? last) {
    final now = DateTime.now().toUtc();
    return last == null || now.isAfter(last)
        ? now
        : last.toUtc().add(const Duration(milliseconds: 1));
  }

  /// 把归档里的、或者另一台设备直接递过来的一份并进来，返回换掉了几项、其中几项是密码。
  Future<(int, int)> merge(SettingsDoc theirs,
      {DateTime? updatedAt,
      bool replace = false,
      bool sync = false,
      Set<String>? only}) async {
    final j = read();
    final mine = _doc(j);
    final merged =
        mergeSettings(mine, theirs, replace: replace, sync: sync, only: only);
    final links = {if (sync) ...kCloudLinks.expand((link) => link)};
    var taken = 0, secrets = 0, ahead = false;
    for (final k in factorySettings.keys) {
      final v = merged.values[k];
      if (!sameSetting(v, mine.values[k])) {
        taken++;
        if (kVaultSecretKeys.contains(k)) secrets++;
      }
      final at = merged.times[k], their = theirs.times[k];
      if (at != null &&
          (their == null || at.isAfter(their)) &&
          !links.contains(k) &&
          !kIdentitySettings.contains(k) &&
          !kVaultSecretKeys.contains(k) &&
          !sameSetting(v, theirs.values[k])) {
        ahead = true;
      }
    }
    final own = this.updatedAt;
    await _write(merged.values, merged.times,
        cloud: sync && only == null
            ? {
                for (final MapEntry(:key, :value) in theirs.values.entries)
                  if (value != null &&
                      !kVaultSecretKeys.contains(key) &&
                      (!factorySettings.containsKey(key) ||
                          kDeviceOnlySettings.contains(key) ||
                          links.contains(key)))
                    key: value,
              }
            : j[_kCloud],
        // 这台还有对方没有的改动，就得比对方那份新，旧版 App 才会收。
        updatedAt: !ahead
            ? updatedAt
            : updatedAt == null || own != null && own.isAfter(updatedAt)
                ? own
                : updatedAt.add(const Duration(milliseconds: 1)));
    return (taken, secrets);
  }

  /// [keys] 里改过的各是什么时候改的。
  Map<String, String> timesOf(Iterable<String> keys, {required bool sync}) {
    final links = {if (sync) ...kCloudLinks.expand((link) => link)};
    final times = _doc(read()).times;
    return {
      for (final k in keys.toList()..sort())
        if (!links.contains(k))
          if (times[k] case final at?) k: at.toIso8601String(),
    };
  }

  /// 要写进归档的那份，密码都去掉了。
  ({Map<String, dynamic> values, Map<String, dynamic> meta})? archive(
      {required bool sync}) {
    final j = read();
    if (j.isEmpty) return null;
    final cloud = sync ? j[_kCloud] : null;
    final links = {if (sync) ...kCloudLinks.expand((link) => link)};
    final values = <String, dynamic>{
      for (final k in factorySettings.keys)
        if (j.containsKey(k) &&
            !kDeviceOnlySettings.contains(k) &&
            !kVaultSecretKeys.contains(k) &&
            !(cloud is Map && links.contains(k)))
          k: j[k],
      if (cloud is Map) ...cloud.cast<String, dynamic>(),
    };
    return (
      values: values,
      meta: {
        if (updatedAt case final at?) 'updatedAt': at.toUtc().toIso8601String(),
        'fields': timesOf(values.keys, sync: sync),
      },
    );
  }

  /// 当作从没设过 [keys] 这几项。时间也一并忘掉：这只是这台设备不留了，下次同步会从云端
  /// 拿回来，不会让别的设备跟着清空。
  Future<void> forget(Set<String> keys) async {
    final j = read();
    await _write(
      {...j}..removeWhere((k, _) => keys.contains(k)),
      {..._doc(j).times}..removeWhere((k, _) => keys.contains(k)),
      cloud: j[_kCloud],
    );
  }

  /// 回到出厂，密码和身份留着。
  Future<void> reset() async {
    await forget(factorySettings.keys
        .toSet()
        .difference({...kVaultSecretKeys, ...kIdentitySettings}));
    await _p.remove(_kUpdatedAt);
  }

  Future<void> _write(
      Map<String, dynamic> values, Map<String, DateTime> times,
      {Object? cloud, DateTime? updatedAt}) async {
    await _p.setString(
        _key,
        jsonEncode({
          for (final k in factorySettings.keys)
            if (values.containsKey(k)) k: values[k],
          kTimes: {
            for (final MapEntry(:key, :value) in times.entries)
              key: value.toIso8601String(),
          },
          if (cloud != null) _kCloud: cloud,
        }));
    if (updatedAt != null) {
      await _p.setString(_kUpdatedAt, updatedAt.toLocal().toIso8601String());
    }
  }
}
