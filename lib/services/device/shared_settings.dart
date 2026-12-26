import '../../core/prefs.dart';
import '../../core/settings_file.dart';

/// 能从一台设备搬到另一台的设置，按「一起换才有意义」分组：只换地址不换密码，两边都用不了。
enum SharedGroup {
  cloud('云同步和图床', {
    'syncBackend', 'syncCredentialsPassphrase', //
    'webdavUrl', 'webdavUser', 'webdavPass',
    'oneDriveClientId', 'oneDriveRefreshToken',
    'imgHostKind', 'autoUploadImages',
    'githubPat', 'githubOwner', 'githubRepo', 'githubBranch',
    'githubPathPrefix', 'githubCdnTemplate',
    'githubPrivatePat', 'githubPrivateOwner', 'githubPrivateRepo',
    'githubPrivateBranch', 'githubPrivatePathPrefix',
    'customUploadUrl', 'customFileField', 'customResponseUrlPath',
    'customDisplayUrlTemplate', 'customDeleteUrlTemplate', 'customAuthHeader',
  }),
  server('自己的服务器地址', {'nasServerUrl'}),
  group('组队', {
    'groupId', 'p2pPassphrase', 'groupTransport', 'groupAutoConnect', //
    'relayServerUrl', 'relayToken',
    'groupBroadcastMusic', 'groupFollowMusic', 'peerOverrides',
  }),
  ai('AI 旅伴和语音', {
    'aiBaseUrl', 'aiApiKey', 'aiModel', 'aiPersona', 'aiVisionModel', //
    'sttBaseUrl', 'sttApiKey', 'sttModel',
    'ttsEngine', 'ttsSpeed', 'ttsBaseUrl', 'ttsApiKey', 'ttsModel', 'ttsVoice',
    'volcTtsAppId', 'volcTtsToken', 'volcTtsCluster', 'volcTtsVoice',
  }),
  map('地图', {
    'mapProvider', 'mapStyle', 'darkMap', 'allowMapRotation', //
    'amapApiKey', 'customOsmTileUrl',
    'ovitalTileUrl', 'ovitalGcj02',
  }),
  look('主题、迷雾和热图样式', {
    'themePref', 'fogColor', 'fogOpacity', 'trailLevel', //
    'heatPalette', 'heatExposure', 'heatWidth', 'heatHeight',
    'heatRange', 'heatRangeFromMs', 'heatRangeToMs', 'heatFogBaseline',
  }),
  board('排行榜', {
    'leaderboardServerUrl', 'leaderboardServerToken', //
  }),
  profile('昵称和头像', {'displayName', 'avatarBase64'});

  const SharedGroup(this.label, this.keys);
  final String label;
  final Set<String> keys;

  /// 不搬的。身份不在这里换：两边各有一个时该留谁的，要看谁先有，由云同步去定（见
  /// `mergeSettings`）。界面大小、上车自动记录这些根本不在 [AppSettings] 里（见
  /// DeviceNotifier）。
  static const deviceOnly = {...kDeviceOnlySettings, ...kIdentitySettings};

  bool sameIn(Map<String, dynamic> a, Map<String, dynamic> b) =>
      keys.every((k) => sameSetting(a[k], b[k]));
}

/// 这份设置里动过的那几组。没配过的不列，发过去只会把对方配好的冲掉。
List<SharedGroup> configuredGroups(Map<String, dynamic> settings) => [
      for (final g in SharedGroup.values)
        if (g.keys.any(settings.containsKey) && !g.sameIn(settings, factorySettings)) g
    ];

/// 要发给另一台设备的内容：动过的那几组，每组都是完整的。
Map<String, dynamic> settingsToShare(AppSettings mine) {
  final all = mine.toJson();
  return {
    for (final g in configuredGroups(all))
      for (final k in g.keys) k: all[k]
  };
}

/// 用收到的 [theirs] 换掉 [mine] 里选中的几组，每组整个换。对方版本太新、某一项的样子
/// 这里读不懂时抛出，一项都不换。
AppSettings withShared(
    AppSettings mine, Map<String, dynamic> theirs, Set<SharedGroup> chosen) {
  final all = mine.toJson();
  final taken = {
    for (final g in chosen)
      for (final k in g.keys)
        if (theirs.containsKey(k)) k: theirs[k],
  };
  final next = AppSettings.fromJson({...all, ...taken});
  // 读不懂的那项会变成默认值，那样还不如不换。
  final read = next.toJson();
  if (taken.keys.any((k) => !sameSetting(read[k], taken[k]))) {
    throw StateError('两台设备的应用版本差太多，先都更新到最新再搬');
  }
  return next.copyWith(loaded: mine.loaded);
}
