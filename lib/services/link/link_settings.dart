import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart' show settingsProvider;
import '../../core/prefs.dart';
import '../../core/settings_file.dart';
import '../backup/backup_service.dart' show kVaultSecretKeys;
import '../device/shared_settings.dart';

/// 两边的设置不一样时听谁的。
enum LinkWinner {
  /// 逐项比时间，后改的赢。正在用的云端地址不动，见 [kCloudLinks]。
  newer,
  phone,
  car,
}

/// 对方带来了「我是谁」，听谁的。
enum LinkWho {
  /// 各是各的：另一台手机可能是别人的。
  apart,

  /// 车机跟着手机走，不比谁先有。
  follow,

  /// 两台都是自己的手机：谁先有的听谁的，和云同步一样。
  elder,
}

/// 两台设备之间换设置：各自把选中的几组连同密码、每一项是什么时候改的递给对方，对方并进来。
///
/// 只走两台设备之间加密的那条连接，所以密码可以一起带着。
abstract final class LinkSettings {
  /// 这台设备上 [groups] 的设置。[identity] = 带上「我是谁」，缺一把钥匙就整套不带。
  static Future<Map<String, Object?>> pack(Ref ref, Set<SharedGroup> groups,
      {bool identity = false}) async {
    // 刚改的可能还没写完，排在它后面。
    await ref.read(settingsProvider.notifier).reload();
    final file = await SettingsFile.open();
    final secrets = await PrefsStore.secrets(skipLost: true);
    final all = {...file.read()}
      ..removeWhere((k, _) => kVaultSecretKeys.contains(k))
      ..addAll(secrets);
    final keys = {
      ..._keysOf(groups),
      if (identity && kIdentitySettings.every((k) => (all[k] ?? '') != ''))
        ...kIdentitySettings,
    };
    return {
      'values': {
        for (final k in keys)
          if (all.containsKey(k)) k: all[k],
      },
      'times': file.timesOf(keys, sync: false),
      if (file.updatedAt case final at?)
        'updatedAt': at.toUtc().toIso8601String(),
    };
  }

  /// 把对方的 [doc] 并进来，返回这台设备上哪几组变了。[replace] = 选中的几组整个换成对方的。
  static Future<Set<SharedGroup>> take(
      Ref ref, Map<String, dynamic> doc, Set<SharedGroup> groups,
      {bool replace = false, LinkWho who = LinkWho.apart}) async {
    final notifier = ref.read(settingsProvider.notifier);
    await notifier.reload();
    final before = ref.read(settingsProvider).toJson();

    final values = (doc['values'] as Map).cast<String, dynamic>();
    // 对方的版本更新，这一项的样子这里读不懂：留着自己的，比变成出厂的好。
    final odd = {
      for (final MapEntry(:key, :value) in values.entries)
        if (!_readable(key, value)) key,
    };
    final at = DateTime.tryParse('${doc['updatedAt']}');
    final theirs = (values: values, times: settingTimes(values, doc['times'], at));
    final file = await SettingsFile.open();
    await file.merge(theirs,
        updatedAt: at,
        replace: replace,
        sync: !replace,
        only: _keysOf(groups).difference(odd));
    if (who != LinkWho.apart && kIdentitySettings.every(values.containsKey)) {
      await file.merge(theirs,
          replace: who == LinkWho.follow, only: kIdentitySettings);
    }
    await notifier.reload();
    final after = ref.read(settingsProvider).toJson();
    return {
      for (final g in groups)
        if (!g.sameIn(before, after)) g,
    };
  }

  /// 两边连的云端不是同一个。平时不动它，见 [kCloudLinks]，但得说一声，不然会以为没同步上。
  /// OneDrive 的钥匙每台自己换着用，本来就不一样，不拿来比。
  static bool cloudDiffers(Ref ref, Map<String, dynamic> doc) {
    final mine = ref.read(settingsProvider).toJson();
    final theirs = {...factorySettings, ...doc['values'] as Map};
    return const ['syncBackend', 'webdavUrl', 'webdavUser', 'webdavPass']
        .any((k) => (mine[k] ?? '') != (theirs[k] ?? ''));
  }

  static Set<String> _keysOf(Set<SharedGroup> groups) =>
      {for (final g in groups) ...g.keys};

  static bool _readable(String key, Object? value) {
    if (!factorySettings.containsKey(key)) return false;
    try {
      return sameSetting(AppSettings.fromJson({key: value}).toJson()[key], value);
    } on Object catch (_) {
      return false;
    }
  }
}
