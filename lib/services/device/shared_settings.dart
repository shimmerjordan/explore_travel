import '../../core/settings_file.dart';

/// 两台设备之间能直接同步的设置，按「一起换才有意义」分组：只换地址不换密码，两边都用不了。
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

  /// 不由人挑着同步的。界面大小、记录方式这些各管各的；身份另有规矩，见
  /// `LinkSettings.take`。上车自动记录根本不在设置里，见 `DeviceNotifier`。
  static const deviceOnly = {...kDeviceOnlySettings, ...kIdentitySettings};

  bool sameIn(Map<String, dynamic> a, Map<String, dynamic> b) =>
      keys.every((k) => sameSetting(a[k], b[k]));
}
