import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/models.dart';
import '../services/backup/backup_service.dart' show kVaultSecretKeys;
import '../services/security/secure_credentials.dart';
import 'settings_file.dart';

/// 轨迹粗细的档数与默认档，见 [AppSettings.trailLevel]。
const int kTrailLevels = 5;
const int kDefaultTrailLevel = 2;

class AppSettings {
  /// True once the persisted prefs have actually been read from disk.
  /// The provider starts from `const AppSettings()` and loads async — style
  /// consumers (fog veil, trail widths) should skip rendering until this
  /// flips, or the first frames flash default styles. Never persisted.
  final bool loaded;
  final MapProvider mapProvider;
  final MapStyle mapStyle;
  final RecordingMode recordingMode;
  final int fogColor; // ARGB，出厂是 [FogStyle.black]
  final double fogOpacity; // 0..1
  final double fogPenRadius; // meters — manual erase/add brush radius
  final double trailWidth; // meters — visible recorded path/point size

  /// 轨迹粗细档位 0..4（2 = 与世界迷雾默认一致）。只影响显示，数据永远是一格宽的
  /// 线，随时可改、对所有历史轨迹立即生效。
  final int trailLevel;
  final bool allowMapRotation; // two-finger rotation gesture (default off)
  final String? amapApiKey;
  final String? googleMapKey;
  /// Optional override URL template for OSM/raster tiles, used when the
  /// default tile.openstreetmap.org server is unreachable (it often is
  /// from China). Supports {z}/{x}/{y} placeholders.
  final String? customOsmTileUrl;

  /// 奥维 WEB 瓦片服务的 URL 模板（{z}/{x}/{y}，也接受奥维自家的 {$z} 写法）。
  /// 空 = 未配置，选奥维底图时回落到 OSM 瓦片。
  final String? ovitalTileUrl;

  /// 奥维瓦片是否为 GCJ-02（奥维大陆境内底图默认 GCJ-02；若接的是
  /// WGS-84 源可关掉，否则轨迹会偏几百米）。
  final bool ovitalGcj02;

  // ── 热图（人生点点式 3D 热力山脊，样式参数；显示模式即 3D，无持久开关）──
  /// HeatPalette.all 的下标（按索引存盘，只能追加）。
  final int heatPalette;
  /// 曝光：每次经过叠加的亮度倍率，0.3..3。
  final double heatExposure;
  /// 粗细倍率，0.5..3。
  final double heatWidth;
  /// 3D 倾斜视图里山脊的高度倍率，0.3..2。
  final double heatHeight;
  /// 时间范围：0 全部 / 1 今年 / 2 近 30 天 / 3 自定义（下面两个毫秒时间戳）。
  final int heatRange;
  final int heatRangeFromMs;
  final int heatRangeToMs;
  /// 把纯迷雾块（如 FOW 导入、没有轨迹点的区域）算作淡淡的底噪。
  final bool heatFogBaseline;
  final String? aiBaseUrl;
  final String? aiApiKey;
  final String aiModel;
  final String musicApiBase;
  final String? webdavUrl;
  final String? webdavUser;
  final String? webdavPass;
  final bool autoBackup;
  /// OneDrive (Microsoft Graph) OAuth. [oneDriveClientId] is your Azure app
  /// registration's Application (client) ID. [oneDriveRefreshToken] is the
  /// long-lived credential obtained after login (scrubbed from backups);
  /// [oneDriveAccount] is a human label (email/name) for the UI.
  final String? oneDriveClientId;
  final String? oneDriveRefreshToken;
  final String? oneDriveAccount;
  /// Which sync transport the incremental [SyncEngine] uses. One of
  /// [SyncBackend.all] ('onedrive' | 'github' | 'webdav'). Defaults to
  /// 'onedrive' so existing installs and mobile behave exactly as before. An
  /// unrecognized persisted value falls back to 'onedrive' at the provider.
  final String syncBackend;
  /// Where the web-display console lives, e.g. `http://192.168.1.9:48080`.
  /// Non-secret, and only the phone needs it (the browser reaches the console
  /// at its own origin). The session token is NOT here — it's
  /// bearer-equivalent and short-lived, kept in a clearable session store.
  /// Key for the credentials that ride along with cloud sync, encrypted.
  ///
  /// Cloud sync runs unattended — nobody is there to type a password — so an
  /// encrypted credential blob needs a key the device already holds and the
  /// OTHER device can also hold. There are only two ways to get one there: the
  /// user types the same thing twice, or a password-protected backup carries it.
  /// Both work here, because this field is itself in [kVaultSecretKeys]: it is
  /// scrubbed from any plaintext settings that travel, and sealed into a
  /// password-protected backup — so restoring such a backup on a new device
  /// bootstraps encrypted sync with nothing else typed.
  ///
  /// **Deliberately not `p2pPassphrase`.** That one is *meant* to be shared with
  /// the people you travel with; using it here would mean any group member who
  /// got hold of your sync folder could decrypt your cloud credentials.
  ///
  /// Empty/null → credentials do not travel through sync at all (the behaviour
  /// before this existed): the settings blob still has every secret scrubbed.
  final String? syncCredentialsPassphrase;

  final String? nasServerUrl;
  final String displayName;
  final String? p2pPassphrase;
  final String? groupId;
  final String? selfPeerId;
  final bool groupBroadcastMusic;
  final bool groupFollowMusic;
  final GroupTransport groupTransport;
  /// When true, the group service auto-starts on app launch (and persists
  /// across navigation — the chat screen does not own its lifecycle). Map
  /// screen keeps showing peer trails as long as this is on.
  final bool groupAutoConnect;
  /// Which local IP to base the active LAN scan on. Empty = all private
  /// interfaces (and we'll only walk a /24 around each). Pin this to your
  /// ZeroTier interface IP so the scan doesn't poke your Wi-Fi neighbours.
  final String? lanScanIp;
  /// Per-music-platform credentials. Stored opaquely (Cookie / token /
  /// username:password) — actual direct integration with each backend is
  /// future work; today the music screen still resolves everything through
  /// GD 音乐台. Kept here so when direct backends land we don't have to
  /// migrate user data.
  /// Shape: { 'netease': '...', 'spotify': 'Bearer ...', ... }
  final Map<String, String> musicCredentials;

  /// Per-peer display overrides keyed by peer id.
  /// Each value: { 'color': ARGB int?, 'visible': bool?, 'name': String? }
  /// Used by the members list + map trails to let the user rename / recolor
  /// / hide individual peers.
  final Map<String, Map<String, dynamic>> peerOverrides;
  /// CIDR prefix bits for the active scan. 24 (default, 254 hosts, ~5s),
  /// 22 (~1k, ~30s), 20 (~4k, ~2min), 16 (~65k, ~20min). Anything below 24
  /// is treated as a "big scan" — runs only when manually triggered.
  final int lanScanCidrBits;
  /// WebDAV subpath used as a "mailbox" for WebRTC signaling. Reuses the
  /// regular [webdavUrl] + credentials. Each peer drops SDP/ICE files under
  /// `<signalingPath>/<groupId>/<toPeerId>/` and polls its own subdir.
  final String webrtcSignalingPath;
  /// How often (seconds) to poll the WebDAV mailbox for new signaling
  /// messages. Lower = snappier connect, higher = friendlier to providers
  /// with strict rate limits (坚果云 etc).
  final int webrtcSignalingPollSec;
  /// Comma-separated STUN/TURN URLs. Public Google STUN is fine for casual
  /// use, but cross-NAT may need TURN.
  final String webrtcIceServers;

  // ── frp XTCP transport (GroupTransport.frp) ───────────────────────────
  /// frp server (frps) host/IP. The embedded frpc connects here to coordinate
  /// XTCP hole punching with other members. Empty disables the transport.
  final String? frpServerAddr;
  /// frps bind port (frpc `serverPort`). frp default is 7000.
  final int frpServerPort;
  /// frps auth token (frpc `auth.token`). Empty = no token.
  final String? frpToken;
  /// XTCP punch protocol once connected: 'quic' (default, robust) or 'kcp'.
  final String frpProtocol;
  /// frps dashboard API base URL (e.g. http://host:7500). Used purely to
  /// auto-discover the group roster: we list xtcp proxies whose name starts
  /// with the group prefix and open a visitor to each. Empty = no auto
  /// discovery (members must be added manually).
  final String? frpDashboardUrl;
  final String? frpDashboardUser;
  final String? frpDashboardPass;

  // ── 云中继 transport (GroupTransport.relay) ────────────────────────────
  /// Self-hosted backend base URL (backends/ in this repo), e.g.
  /// `https://ej.example.com` or `http://1.2.3.4:48081`. The client derives
  /// the WebSocket endpoint (`/group/v1/ws`) from it. Empty disables.
  final String? relayServerUrl;
  /// Optional access token — must equal the server's `GROUP_TOKEN`.
  final String? relayToken;

  // ── Image host (for journal photos) ───────────────────────────────────
  /// 'none' | 'github' | 'custom'
  final String imgHostKind;
  /// When true (default) queued journal photos upload to the image host
  /// automatically in the background. When false they stay `pending` until the
  /// user taps 上传 in the upload list — a data/roaming saver.
  final bool autoUploadImages;
  /// GitHub Personal Access Token with `contents:write` on the target repo.
  final String? githubPat;
  final String? githubOwner;
  final String? githubRepo;
  final String githubBranch;
  /// Path prefix within the repo — final upload path is
  ///   `<prefix>/<yyyy>/<mm>/<journalId>/<uuid>.<ext>`.
  final String githubPathPrefix;
  /// CDN URL template — supports {user} {repo} {branch} {path} placeholders.
  /// Default uses jsDelivr; users in China may switch to Statically or
  /// raw.githubusercontent.
  final String githubCdnTemplate;

  /// Custom image host. uploadUrl receives a multipart POST with the file in
  /// [customFileField]. The response JSON path [customResponseUrlPath] is
  /// extracted and substituted into [customDisplayUrlTemplate] (`{url}`).
  /// [customDeleteUrlTemplate] receives `{url}` and is DELETEd on entry
  /// removal — empty string disables remote delete.
  final String? customUploadUrl;
  final String customFileField;
  final String customResponseUrlPath;
  final String customDisplayUrlTemplate;
  final String customDeleteUrlTemplate;
  final String customAuthHeader;

  /// Separate config for private (level=private) journals. Only used when an
  /// entry is marked private — public entries always go through the public
  /// repo above. Private images can't be served by jsDelivr; the app fetches
  /// raw.githubusercontent.com with `Authorization: Bearer <privatePat>`.
  final String? githubPrivatePat;
  final String? githubPrivateOwner;
  final String? githubPrivateRepo;
  final String githubPrivateBranch;
  final String githubPrivatePathPrefix;

  /// When true, the map screen fires a low-rate reverse-geocode in the
  /// background for the screen center as the user pans, so the local cache
  /// gradually fills in without waiting for a journal save to trigger it.
  final bool geocodingPrewarm;
  /// Backup import: when on, each imported module clears the local table
  /// first; when off (default), imports merge by UUID. Persisted so users
  /// don't have to re-tick it every session.
  final bool importClearBeforeImport;
  /// Which backup modules were last selected. Persisted so the user
  /// doesn't have to re-tick every time. Empty = "all".
  final List<String> backupSelectedModules;
  /// Hidden debug mode — flipped by tapping the version label 10 times on
  /// the home screen. Unlocks the sim panel on release builds and a log
  /// viewer.
  final bool debugMode;

  /// UI theme: 'dark' | 'light' | 'system'. Defaults to the light "轻快"
  /// scheme; 暗黑/跟随系统 via 设置 → 外观.
  final String themePref;

  /// When true, the map tile layer is rendered through an invert-style
  /// `ColorFilter` so light raster tiles look like a dark theme. None
  /// of the upstream providers (高德 / Google / OSM) expose a real
  /// dark-tile URL on terms we can ship; the filter is the next-best
  /// option and matches what other Flutter apps in the wild do.
  final bool darkMap;

  // ── Profile / avatar ──────────────────────────────────────────────────
  /// Base64-encoded JPEG (256×256, ~10–20 KB). Empty = no avatar; UI
  /// falls back to hue-from-peerId initials. Stored in prefs so it's
  /// covered by the settings backup module and travels with the user.
  final String avatarBase64;

  // ── Leaderboard (decentralised, append-only LWW) ──────────────────────
  /// Ed25519 keypair generated once per device. Each leaderboard entry the
  /// user contributes is signed with [leaderboardPrivateKey]; peers verify
  /// with [leaderboardPublicKey]. Both base64 (raw bytes).
  final String leaderboardPrivateKey;
  final String leaderboardPublicKey;
  /// Optional: target repo for "贡献到社区榜单" PR flow. Owner/repo, branch,
  /// PAT with `pull_requests:write` + `contents:write` on a fork.
  final String? leaderboardRepoOwner;
  final String? leaderboardRepoName;
  final String leaderboardRepoBranch;
  final String? leaderboardRepoPat;
  /// Optional: centralised leaderboard server (REST). See
  /// docs/leaderboard-server-api.md for the contract. Empty = disabled.
  final String? leaderboardServerUrl;
  final String? leaderboardServerToken;

  // ── AI 旅伴（地图页悬浮聊天 + 语音通话）────────────────────────────────
  /// 人设 system prompt；空 = 用内置默认旅行搭子人设。
  final String aiPersona;
  /// 发图片时用的多模态模型；空 = 直接用 [aiModel]。
  final String aiVisionModel;
  /// 语音识别 —— 任何 OpenAI 兼容 /audio/transcriptions 端点
  /// （硅基流动 SenseVoice 免费 / Groq Whisper / OpenAI / 自建 whisper）。
  final String sttBaseUrl;
  /// 空 = 复用 [aiApiKey]。
  final String? sttApiKey;
  final String sttModel;
  /// 语音合成引擎：'system'（手机自带引擎，免费离线）
  /// | 'volcano'（火山引擎豆包，付费音色）
  /// | 'openai'（OpenAI 兼容 /audio/speech，硅基流动 CosyVoice 等）。
  final String ttsEngine;
  /// 语速倍率，三个引擎通用（系统引擎映射 speechRate，火山是 speed_ratio）。
  final double ttsSpeed;
  final String ttsBaseUrl;
  /// 空 = 复用 [aiApiKey]。
  final String? ttsApiKey;
  final String ttsModel;
  final String ttsVoice;
  final String? volcTtsAppId;
  final String? volcTtsToken;
  final String volcTtsCluster;
  /// 火山 voice_type，默认湾湾小何（需在火山控制台开通对应音色）。
  final String volcTtsVoice;

  const AppSettings({
    this.loaded = false,
    this.mapProvider = MapProvider.amap,
    this.mapStyle = MapStyle.standard,
    this.recordingMode = RecordingMode.balanced,
    this.fogPenRadius = 50,
    this.trailWidth = 14,
    this.fogColor = 0xFF0B0B0B,
    this.fogOpacity = 0.55,
    this.trailLevel = kDefaultTrailLevel,
    this.allowMapRotation = false,
    this.amapApiKey,
    this.googleMapKey,
    this.customOsmTileUrl,
    this.ovitalTileUrl,
    this.ovitalGcj02 = true,
    this.heatPalette = 0,
    this.heatExposure = 1.0,
    this.heatWidth = 1.0,
    this.heatHeight = 1.0,
    this.heatRange = 0,
    this.heatRangeFromMs = 0,
    this.heatRangeToMs = 0,
    this.heatFogBaseline = true,
    this.aiBaseUrl = 'https://api.siliconflow.cn/v1',
    this.aiApiKey,
    this.aiModel = 'Qwen/Qwen2.5-7B-Instruct',
    this.musicApiBase = 'https://music-api.gdstudio.xyz/api.php',
    this.webdavUrl,
    this.webdavUser,
    this.webdavPass,
    this.autoBackup = false,
    this.oneDriveClientId,
    this.oneDriveRefreshToken,
    this.oneDriveAccount,
    this.syncBackend = 'onedrive',
    this.syncCredentialsPassphrase,
    this.nasServerUrl,
    this.displayName = '旅人',
    this.p2pPassphrase,
    this.groupId,
    this.selfPeerId,
    this.groupBroadcastMusic = false,
    this.groupFollowMusic = true,
    this.groupTransport = GroupTransport.lan,
    this.groupAutoConnect = true,
    this.lanScanIp,
    this.lanScanCidrBits = 24,
    this.peerOverrides = const {},
    this.musicCredentials = const {},
    this.webrtcSignalingPath = '/explore_journal/signaling',
    this.webrtcSignalingPollSec = 5,
    this.webrtcIceServers = 'stun:stun.l.google.com:19302',
    this.frpServerAddr,
    this.frpServerPort = 7000,
    this.frpToken,
    this.frpProtocol = 'quic',
    this.frpDashboardUrl,
    this.frpDashboardUser,
    this.frpDashboardPass,
    this.relayServerUrl,
    this.relayToken,
    this.imgHostKind = 'none',
    this.autoUploadImages = true,
    this.githubPat,
    this.githubOwner,
    this.githubRepo,
    this.githubBranch = 'main',
    this.githubPathPrefix = 'media',
    this.githubCdnTemplate =
        'https://cdn.jsdelivr.net/gh/{user}/{repo}@{branch}/{path}',
    this.customUploadUrl,
    this.customFileField = 'file',
    this.customResponseUrlPath = 'data.url',
    this.customDisplayUrlTemplate = '{url}',
    this.customDeleteUrlTemplate = '',
    this.customAuthHeader = '',
    this.githubPrivatePat,
    this.githubPrivateOwner,
    this.githubPrivateRepo,
    this.githubPrivateBranch = 'main',
    this.githubPrivatePathPrefix = 'media',
    this.geocodingPrewarm = false,
    this.importClearBeforeImport = false,
    this.backupSelectedModules = const [],
    this.debugMode = false,
    this.themePref = 'light',
    this.darkMap = false,
    this.avatarBase64 = '',
    this.leaderboardPrivateKey = '',
    this.leaderboardPublicKey = '',
    this.leaderboardRepoOwner,
    this.leaderboardRepoName,
    this.leaderboardRepoBranch = 'main',
    this.leaderboardRepoPat,
    this.leaderboardServerUrl,
    this.leaderboardServerToken,
    this.aiPersona = '',
    this.aiVisionModel = '',
    this.sttBaseUrl = 'https://api.siliconflow.cn/v1',
    this.sttApiKey,
    this.sttModel = 'FunAudioLLM/SenseVoiceSmall',
    this.ttsEngine = 'system',
    this.ttsSpeed = 1.0,
    this.ttsBaseUrl = 'https://api.siliconflow.cn/v1',
    this.ttsApiKey,
    this.ttsModel = 'FunAudioLLM/CosyVoice2-0.5B',
    this.ttsVoice = 'FunAudioLLM/CosyVoice2-0.5B:anna',
    this.volcTtsAppId,
    this.volcTtsToken,
    this.volcTtsCluster = 'volcano_tts',
    this.volcTtsVoice = 'zh_female_wanwanxiaohe_moon_bigtts',
  });

  AppSettings copyWith({
    bool? loaded,
    MapProvider? mapProvider,
    MapStyle? mapStyle,
    RecordingMode? recordingMode,
    int? fogColor,
    double? fogOpacity,
    double? fogPenRadius,
    double? trailWidth,
    int? trailLevel,
    bool? allowMapRotation,
    String? amapApiKey,
    String? googleMapKey,
    String? customOsmTileUrl,
    String? ovitalTileUrl,
    bool? ovitalGcj02,
    int? heatPalette,
    double? heatExposure,
    double? heatWidth,
    double? heatHeight,
    int? heatRange,
    int? heatRangeFromMs,
    int? heatRangeToMs,
    bool? heatFogBaseline,
    String? aiBaseUrl,
    String? aiApiKey,
    String? aiModel,
    String? musicApiBase,
    String? webdavUrl,
    String? webdavUser,
    String? webdavPass,
    bool? autoBackup,
    String? oneDriveClientId,
    String? oneDriveRefreshToken,
    String? oneDriveAccount,
    String? syncBackend,
    String? syncCredentialsPassphrase,
    String? nasServerUrl,
    String? displayName,
    String? p2pPassphrase,
    String? groupId,
    String? selfPeerId,
    bool? groupBroadcastMusic,
    bool? groupFollowMusic,
    GroupTransport? groupTransport,
    bool? groupAutoConnect,
    String? lanScanIp,
    int? lanScanCidrBits,
    Map<String, Map<String, dynamic>>? peerOverrides,
    Map<String, String>? musicCredentials,
    String? webrtcSignalingPath,
    int? webrtcSignalingPollSec,
    String? webrtcIceServers,
    String? frpServerAddr,
    int? frpServerPort,
    String? frpToken,
    String? frpProtocol,
    String? frpDashboardUrl,
    String? frpDashboardUser,
    String? frpDashboardPass,
    String? relayServerUrl,
    String? relayToken,
    String? imgHostKind,
    bool? autoUploadImages,
    String? githubPat,
    String? githubOwner,
    String? githubRepo,
    String? githubBranch,
    String? githubPathPrefix,
    String? githubCdnTemplate,
    String? customUploadUrl,
    String? customFileField,
    String? customResponseUrlPath,
    String? customDisplayUrlTemplate,
    String? customDeleteUrlTemplate,
    String? customAuthHeader,
    String? githubPrivatePat,
    String? githubPrivateOwner,
    String? githubPrivateRepo,
    String? githubPrivateBranch,
    String? githubPrivatePathPrefix,
    bool? geocodingPrewarm,
    bool? importClearBeforeImport,
    List<String>? backupSelectedModules,
    bool? debugMode,
    String? themePref,
    bool? darkMap,
    String? avatarBase64,
    String? leaderboardPrivateKey,
    String? leaderboardPublicKey,
    String? leaderboardRepoOwner,
    String? leaderboardRepoName,
    String? leaderboardRepoBranch,
    String? leaderboardRepoPat,
    String? leaderboardServerUrl,
    String? leaderboardServerToken,
    String? aiPersona,
    String? aiVisionModel,
    String? sttBaseUrl,
    String? sttApiKey,
    String? sttModel,
    String? ttsEngine,
    double? ttsSpeed,
    String? ttsBaseUrl,
    String? ttsApiKey,
    String? ttsModel,
    String? ttsVoice,
    String? volcTtsAppId,
    String? volcTtsToken,
    String? volcTtsCluster,
    String? volcTtsVoice,
  }) =>
      AppSettings(
        loaded: loaded ?? this.loaded,
        mapProvider: mapProvider ?? this.mapProvider,
        mapStyle: mapStyle ?? this.mapStyle,
        recordingMode: recordingMode ?? this.recordingMode,
        fogColor: fogColor ?? this.fogColor,
        fogOpacity: fogOpacity ?? this.fogOpacity,
        fogPenRadius: fogPenRadius ?? this.fogPenRadius,
        trailWidth: trailWidth ?? this.trailWidth,
        trailLevel: trailLevel ?? this.trailLevel,
        allowMapRotation: allowMapRotation ?? this.allowMapRotation,
        amapApiKey: amapApiKey ?? this.amapApiKey,
        googleMapKey: googleMapKey ?? this.googleMapKey,
        customOsmTileUrl: customOsmTileUrl ?? this.customOsmTileUrl,
        ovitalTileUrl: ovitalTileUrl ?? this.ovitalTileUrl,
        ovitalGcj02: ovitalGcj02 ?? this.ovitalGcj02,
        heatPalette: heatPalette ?? this.heatPalette,
        heatExposure: heatExposure ?? this.heatExposure,
        heatWidth: heatWidth ?? this.heatWidth,
        heatHeight: heatHeight ?? this.heatHeight,
        heatRange: heatRange ?? this.heatRange,
        heatRangeFromMs: heatRangeFromMs ?? this.heatRangeFromMs,
        heatRangeToMs: heatRangeToMs ?? this.heatRangeToMs,
        heatFogBaseline: heatFogBaseline ?? this.heatFogBaseline,
        aiBaseUrl: aiBaseUrl ?? this.aiBaseUrl,
        aiApiKey: aiApiKey ?? this.aiApiKey,
        aiModel: aiModel ?? this.aiModel,
        musicApiBase: musicApiBase ?? this.musicApiBase,
        webdavUrl: webdavUrl ?? this.webdavUrl,
        webdavUser: webdavUser ?? this.webdavUser,
        webdavPass: webdavPass ?? this.webdavPass,
        autoBackup: autoBackup ?? this.autoBackup,
        oneDriveClientId: oneDriveClientId ?? this.oneDriveClientId,
        oneDriveRefreshToken: oneDriveRefreshToken ?? this.oneDriveRefreshToken,
        oneDriveAccount: oneDriveAccount ?? this.oneDriveAccount,
        syncBackend: syncBackend ?? this.syncBackend,
        syncCredentialsPassphrase:
            syncCredentialsPassphrase ?? this.syncCredentialsPassphrase,
        nasServerUrl: nasServerUrl ?? this.nasServerUrl,
        displayName: displayName ?? this.displayName,
        p2pPassphrase: p2pPassphrase ?? this.p2pPassphrase,
        groupId: groupId ?? this.groupId,
        selfPeerId: selfPeerId ?? this.selfPeerId,
        groupBroadcastMusic: groupBroadcastMusic ?? this.groupBroadcastMusic,
        groupFollowMusic: groupFollowMusic ?? this.groupFollowMusic,
        groupTransport: groupTransport ?? this.groupTransport,
        groupAutoConnect: groupAutoConnect ?? this.groupAutoConnect,
        lanScanIp: lanScanIp ?? this.lanScanIp,
        lanScanCidrBits: lanScanCidrBits ?? this.lanScanCidrBits,
        peerOverrides: peerOverrides ?? this.peerOverrides,
        musicCredentials: musicCredentials ?? this.musicCredentials,
        webrtcSignalingPath: webrtcSignalingPath ?? this.webrtcSignalingPath,
        webrtcSignalingPollSec:
            webrtcSignalingPollSec ?? this.webrtcSignalingPollSec,
        webrtcIceServers: webrtcIceServers ?? this.webrtcIceServers,
        frpServerAddr: frpServerAddr ?? this.frpServerAddr,
        frpServerPort: frpServerPort ?? this.frpServerPort,
        frpToken: frpToken ?? this.frpToken,
        frpProtocol: frpProtocol ?? this.frpProtocol,
        frpDashboardUrl: frpDashboardUrl ?? this.frpDashboardUrl,
        frpDashboardUser: frpDashboardUser ?? this.frpDashboardUser,
        frpDashboardPass: frpDashboardPass ?? this.frpDashboardPass,
        relayServerUrl: relayServerUrl ?? this.relayServerUrl,
        relayToken: relayToken ?? this.relayToken,
        imgHostKind: imgHostKind ?? this.imgHostKind,
        autoUploadImages: autoUploadImages ?? this.autoUploadImages,
        githubPat: githubPat ?? this.githubPat,
        githubOwner: githubOwner ?? this.githubOwner,
        githubRepo: githubRepo ?? this.githubRepo,
        githubBranch: githubBranch ?? this.githubBranch,
        githubPathPrefix: githubPathPrefix ?? this.githubPathPrefix,
        githubCdnTemplate: githubCdnTemplate ?? this.githubCdnTemplate,
        customUploadUrl: customUploadUrl ?? this.customUploadUrl,
        customFileField: customFileField ?? this.customFileField,
        customResponseUrlPath:
            customResponseUrlPath ?? this.customResponseUrlPath,
        customDisplayUrlTemplate:
            customDisplayUrlTemplate ?? this.customDisplayUrlTemplate,
        customDeleteUrlTemplate:
            customDeleteUrlTemplate ?? this.customDeleteUrlTemplate,
        customAuthHeader: customAuthHeader ?? this.customAuthHeader,
        githubPrivatePat: githubPrivatePat ?? this.githubPrivatePat,
        githubPrivateOwner: githubPrivateOwner ?? this.githubPrivateOwner,
        githubPrivateRepo: githubPrivateRepo ?? this.githubPrivateRepo,
        githubPrivateBranch:
            githubPrivateBranch ?? this.githubPrivateBranch,
        githubPrivatePathPrefix:
            githubPrivatePathPrefix ?? this.githubPrivatePathPrefix,
        geocodingPrewarm: geocodingPrewarm ?? this.geocodingPrewarm,
        importClearBeforeImport:
            importClearBeforeImport ?? this.importClearBeforeImport,
        backupSelectedModules:
            backupSelectedModules ?? this.backupSelectedModules,
        debugMode: debugMode ?? this.debugMode,
        themePref: themePref ?? this.themePref,
        darkMap: darkMap ?? this.darkMap,
        avatarBase64: avatarBase64 ?? this.avatarBase64,
        leaderboardPrivateKey:
            leaderboardPrivateKey ?? this.leaderboardPrivateKey,
        leaderboardPublicKey:
            leaderboardPublicKey ?? this.leaderboardPublicKey,
        leaderboardRepoOwner:
            leaderboardRepoOwner ?? this.leaderboardRepoOwner,
        leaderboardRepoName: leaderboardRepoName ?? this.leaderboardRepoName,
        leaderboardRepoBranch:
            leaderboardRepoBranch ?? this.leaderboardRepoBranch,
        leaderboardRepoPat: leaderboardRepoPat ?? this.leaderboardRepoPat,
        leaderboardServerUrl:
            leaderboardServerUrl ?? this.leaderboardServerUrl,
        leaderboardServerToken:
            leaderboardServerToken ?? this.leaderboardServerToken,
        aiPersona: aiPersona ?? this.aiPersona,
        aiVisionModel: aiVisionModel ?? this.aiVisionModel,
        sttBaseUrl: sttBaseUrl ?? this.sttBaseUrl,
        sttApiKey: sttApiKey ?? this.sttApiKey,
        sttModel: sttModel ?? this.sttModel,
        ttsEngine: ttsEngine ?? this.ttsEngine,
        ttsSpeed: ttsSpeed ?? this.ttsSpeed,
        ttsBaseUrl: ttsBaseUrl ?? this.ttsBaseUrl,
        ttsApiKey: ttsApiKey ?? this.ttsApiKey,
        ttsModel: ttsModel ?? this.ttsModel,
        ttsVoice: ttsVoice ?? this.ttsVoice,
        volcTtsAppId: volcTtsAppId ?? this.volcTtsAppId,
        volcTtsToken: volcTtsToken ?? this.volcTtsToken,
        volcTtsCluster: volcTtsCluster ?? this.volcTtsCluster,
        volcTtsVoice: volcTtsVoice ?? this.volcTtsVoice,
      );

  Map<String, dynamic> toJson() => {
        'mapProvider': mapProvider.index,
        'mapStyle': mapStyle.index,
        'recordingMode': recordingMode.index,
        'fogColor': fogColor,
        'fogOpacity': fogOpacity,
        'fogPenRadius': fogPenRadius,
        'trailWidth': trailWidth,
        'trailLevel': trailLevel,
        'allowMapRotation': allowMapRotation,
        'amapApiKey': amapApiKey,
        'googleMapKey': googleMapKey,
        'customOsmTileUrl': customOsmTileUrl,
        'ovitalTileUrl': ovitalTileUrl,
        'ovitalGcj02': ovitalGcj02,
        'heatPalette': heatPalette,
        'heatExposure': heatExposure,
        'heatWidth': heatWidth,
        'heatHeight': heatHeight,
        'heatRange': heatRange,
        'heatRangeFromMs': heatRangeFromMs,
        'heatRangeToMs': heatRangeToMs,
        'heatFogBaseline': heatFogBaseline,
        'aiBaseUrl': aiBaseUrl,
        'aiApiKey': aiApiKey,
        'aiModel': aiModel,
        'musicApiBase': musicApiBase,
        'webdavUrl': webdavUrl,
        'webdavUser': webdavUser,
        'webdavPass': webdavPass,
        'autoBackup': autoBackup,
        'oneDriveClientId': oneDriveClientId,
        'oneDriveRefreshToken': oneDriveRefreshToken,
        'oneDriveAccount': oneDriveAccount,
        'syncBackend': syncBackend,
        'syncCredentialsPassphrase': syncCredentialsPassphrase,
        'nasServerUrl': nasServerUrl,
        'displayName': displayName,
        'p2pPassphrase': p2pPassphrase,
        'groupId': groupId,
        'selfPeerId': selfPeerId,
        'groupBroadcastMusic': groupBroadcastMusic,
        'groupFollowMusic': groupFollowMusic,
        'groupTransport': groupTransport.index,
        'groupAutoConnect': groupAutoConnect,
        'lanScanIp': lanScanIp,
        'lanScanCidrBits': lanScanCidrBits,
        'peerOverrides': peerOverrides,
        'musicCredentials': musicCredentials,
        'webrtcSignalingPath': webrtcSignalingPath,
        'webrtcSignalingPollSec': webrtcSignalingPollSec,
        'webrtcIceServers': webrtcIceServers,
        'frpServerAddr': frpServerAddr,
        'frpServerPort': frpServerPort,
        'frpToken': frpToken,
        'frpProtocol': frpProtocol,
        'frpDashboardUrl': frpDashboardUrl,
        'frpDashboardUser': frpDashboardUser,
        'frpDashboardPass': frpDashboardPass,
        'relayServerUrl': relayServerUrl,
        'relayToken': relayToken,
        'imgHostKind': imgHostKind,
        'autoUploadImages': autoUploadImages,
        'githubPat': githubPat,
        'githubOwner': githubOwner,
        'githubRepo': githubRepo,
        'githubBranch': githubBranch,
        'githubPathPrefix': githubPathPrefix,
        'githubCdnTemplate': githubCdnTemplate,
        'customUploadUrl': customUploadUrl,
        'customFileField': customFileField,
        'customResponseUrlPath': customResponseUrlPath,
        'customDisplayUrlTemplate': customDisplayUrlTemplate,
        'customDeleteUrlTemplate': customDeleteUrlTemplate,
        'customAuthHeader': customAuthHeader,
        'githubPrivatePat': githubPrivatePat,
        'githubPrivateOwner': githubPrivateOwner,
        'githubPrivateRepo': githubPrivateRepo,
        'githubPrivateBranch': githubPrivateBranch,
        'githubPrivatePathPrefix': githubPrivatePathPrefix,
        'geocodingPrewarm': geocodingPrewarm,
        'importClearBeforeImport': importClearBeforeImport,
        'backupSelectedModules': backupSelectedModules,
        'debugMode': debugMode,
        'themePref': themePref,
        'darkMap': darkMap,
        'avatarBase64': avatarBase64,
        'leaderboardPrivateKey': leaderboardPrivateKey,
        'leaderboardPublicKey': leaderboardPublicKey,
        'leaderboardRepoOwner': leaderboardRepoOwner,
        'leaderboardRepoName': leaderboardRepoName,
        'leaderboardRepoBranch': leaderboardRepoBranch,
        'leaderboardRepoPat': leaderboardRepoPat,
        'leaderboardServerUrl': leaderboardServerUrl,
        'leaderboardServerToken': leaderboardServerToken,
        'aiPersona': aiPersona,
        'aiVisionModel': aiVisionModel,
        'sttBaseUrl': sttBaseUrl,
        'sttApiKey': sttApiKey,
        'sttModel': sttModel,
        'ttsEngine': ttsEngine,
        'ttsSpeed': ttsSpeed,
        'ttsBaseUrl': ttsBaseUrl,
        'ttsApiKey': ttsApiKey,
        'ttsModel': ttsModel,
        'ttsVoice': ttsVoice,
        'volcTtsAppId': volcTtsAppId,
        'volcTtsToken': volcTtsToken,
        'volcTtsCluster': volcTtsCluster,
        'volcTtsVoice': volcTtsVoice,
      };

  // 每一项都单独兜底：更新的版本写的、从别的设备并过来的、手改过的设置里，哪一项的样子
  // 不对，就只有那一项回到默认。整份一起作废的话，用户的设置和密码就全没了。
  static String? _str(Object? raw) => raw is String ? raw : null;

  /// [DateTime] 认得的最大毫秒数。
  static const _kMaxMs = 8640000000000000;

  static bool _flag(Object? raw, bool fallback) => raw is bool ? raw : fallback;

  static int _intIn(Object? raw, int lo, int hi, int fallback) {
    if (raw is num && raw.isFinite) {
      final v = raw.toInt();
      if (v >= lo && v <= hi) return v;
    }
    return fallback;
  }

  static double _dblIn(Object? raw, double lo, double hi, double fallback) {
    if (raw is num) {
      final v = raw.toDouble();
      if (v.isFinite && v >= lo && v <= hi) return v;
    }
    return fallback;
  }

  static T _enumAt<T extends Enum>(List<T> values, Object? raw, T fallback) {
    if (raw is int && raw >= 0 && raw < values.length) return values[raw];
    return fallback;
  }

  /// 存下来的迷雾颜色与浓度正是 2026 年底以前的出厂值，说明用户从没调过：跟着换成
  /// 现在的出厂样式。动过其中任何一项的原样保留。
  static bool _factoryFog(Map<String, dynamic> j) =>
      j['fogColor'] == 0xFF101820 && j['fogOpacity'] == 0.78;

  factory AppSettings.fromJson(Map<String, dynamic> j) => AppSettings(
        mapProvider:
            _enumAt(MapProvider.values, j['mapProvider'], MapProvider.amap),
        mapStyle: _enumAt(MapStyle.values, j['mapStyle'], MapStyle.standard),
        recordingMode: _enumAt(
            RecordingMode.values, j['recordingMode'], RecordingMode.balanced),
        fogPenRadius: _dblIn(j['fogPenRadius'], 1, 1000, 50),
        trailWidth: _dblIn(j['trailWidth'], 1, 1000, 14),
        googleMapKey: _str(j['googleMapKey']),
        fogColor: _factoryFog(j)
            ? FogStyle.black.color
            : _intIn(j['fogColor'], 0, 0xFFFFFFFF, FogStyle.black.color),
        fogOpacity: _factoryFog(j)
            ? FogStyle.black.opacity
            : _dblIn(j['fogOpacity'], 0, 1, FogStyle.black.opacity),
        trailLevel: _intIn(j['trailLevel'], 0, 99, kDefaultTrailLevel)
            .clamp(0, kTrailLevels - 1),
        allowMapRotation: _flag(j['allowMapRotation'], false),
        amapApiKey: _str(j['amapApiKey']),
        customOsmTileUrl: _str(j['customOsmTileUrl']),
        ovitalTileUrl: _str(j['ovitalTileUrl']),
        ovitalGcj02: _flag(j['ovitalGcj02'], true),
        heatPalette: _intIn(j['heatPalette'], 0, 99, 0),
        heatExposure: _dblIn(j['heatExposure'], 0.3, 3.0, 1.0),
        heatWidth: _dblIn(j['heatWidth'], 0.5, 3.0, 1.0),
        heatHeight: _dblIn(j['heatHeight'], 0.3, 2.0, 1.0),
        heatRange: _intIn(j['heatRange'], 0, 3, 0),
        musicApiBase:
            _str(j['musicApiBase']) ?? 'https://music-api.gdstudio.xyz/api.php',
        autoBackup: _flag(j['autoBackup'], false),
        groupTransport: _enumAt(
            GroupTransport.values, j['groupTransport'], GroupTransport.lan),
        lanScanIp: _str(j['lanScanIp']),
        lanScanCidrBits: _intIn(j['lanScanCidrBits'], 8, 30, 24),
        musicCredentials: {
          if (j['musicCredentials'] case final Map all)
            for (final MapEntry(:key, :value) in all.entries) '$key': '$value',
        },
        webrtcSignalingPath:
            _str(j['webrtcSignalingPath']) ?? '/explore_journal/signaling',
        webrtcSignalingPollSec:
            _intIn(j['webrtcSignalingPollSec'], 1, 3600, 5),
        webrtcIceServers:
            _str(j['webrtcIceServers']) ?? 'stun:stun.l.google.com:19302',
        frpServerAddr: _str(j['frpServerAddr']),
        frpServerPort: _intIn(j['frpServerPort'], 1, 65535, 7000),
        frpToken: _str(j['frpToken']),
        frpProtocol: _str(j['frpProtocol']) ?? 'quic',
        frpDashboardUrl: _str(j['frpDashboardUrl']),
        frpDashboardUser: _str(j['frpDashboardUser']),
        frpDashboardPass: _str(j['frpDashboardPass']),
        heatRangeFromMs: _intIn(j['heatRangeFromMs'], 0, _kMaxMs, 0),
        heatRangeToMs: _intIn(j['heatRangeToMs'], 0, _kMaxMs, 0),
        heatFogBaseline: _flag(j['heatFogBaseline'], true),
        aiBaseUrl: _str(j['aiBaseUrl']) ?? 'https://api.siliconflow.cn/v1',
        aiApiKey: _str(j['aiApiKey']),
        aiModel: _str(j['aiModel']) ?? 'Qwen/Qwen2.5-7B-Instruct',
        webdavUrl: _str(j['webdavUrl']),
        webdavUser: _str(j['webdavUser']),
        webdavPass: _str(j['webdavPass']),
        oneDriveClientId: _str(j['oneDriveClientId']),
        oneDriveRefreshToken: _str(j['oneDriveRefreshToken']),
        oneDriveAccount: _str(j['oneDriveAccount']),
        syncBackend: _str(j['syncBackend']) ?? 'onedrive',
        syncCredentialsPassphrase: _str(j['syncCredentialsPassphrase']),
        nasServerUrl: _str(j['nasServerUrl']),
        displayName: _str(j['displayName']) ?? '旅人',
        p2pPassphrase: _str(j['p2pPassphrase']),
        groupId: _str(j['groupId']),
        selfPeerId: _str(j['selfPeerId']),
        groupBroadcastMusic: _flag(j['groupBroadcastMusic'], false),
        groupFollowMusic: _flag(j['groupFollowMusic'], true),
        groupAutoConnect: _flag(j['groupAutoConnect'], true),
        peerOverrides: {
          if (j['peerOverrides'] case final Map all)
            for (final MapEntry(:key, :value) in all.entries)
              if (value is Map) '$key': value.cast<String, dynamic>(),
        },
        relayServerUrl: _str(j['relayServerUrl']),
        relayToken: _str(j['relayToken']),
        imgHostKind: _str(j['imgHostKind']) ?? 'none',
        autoUploadImages: _flag(j['autoUploadImages'], true),
        githubPat: _str(j['githubPat']),
        githubOwner: _str(j['githubOwner']),
        githubRepo: _str(j['githubRepo']),
        githubBranch: _str(j['githubBranch']) ?? 'main',
        githubPathPrefix: _str(j['githubPathPrefix']) ?? 'media',
        githubCdnTemplate: _str(j['githubCdnTemplate']) ??
            'https://cdn.jsdelivr.net/gh/{user}/{repo}@{branch}/{path}',
        geocodingPrewarm: _flag(j['geocodingPrewarm'], false),
        importClearBeforeImport: _flag(j['importClearBeforeImport'], false),
        customUploadUrl: _str(j['customUploadUrl']),
        customFileField: _str(j['customFileField']) ?? 'file',
        customResponseUrlPath: _str(j['customResponseUrlPath']) ?? 'data.url',
        customDisplayUrlTemplate: _str(j['customDisplayUrlTemplate']) ?? '{url}',
        customDeleteUrlTemplate: _str(j['customDeleteUrlTemplate']) ?? '',
        customAuthHeader: _str(j['customAuthHeader']) ?? '',
        githubPrivatePat: _str(j['githubPrivatePat']),
        githubPrivateOwner: _str(j['githubPrivateOwner']),
        githubPrivateRepo: _str(j['githubPrivateRepo']),
        githubPrivateBranch: _str(j['githubPrivateBranch']) ?? 'main',
        githubPrivatePathPrefix: _str(j['githubPrivatePathPrefix']) ?? 'media',
        backupSelectedModules: [
          if (j['backupSelectedModules'] case final List all)
            ...all.whereType<String>(),
        ],
        debugMode: _flag(j['debugMode'], false),
        themePref: _str(j['themePref']) ?? 'light',
        darkMap: _flag(j['darkMap'], false),
        avatarBase64: _str(j['avatarBase64']) ?? '',
        leaderboardPrivateKey:
            _str(j['leaderboardPrivateKey']) ?? '',
        leaderboardPublicKey:
            _str(j['leaderboardPublicKey']) ?? '',
        leaderboardRepoOwner: j['leaderboardRepoOwner']?.toString(),
        leaderboardRepoName: j['leaderboardRepoName']?.toString(),
        leaderboardRepoBranch:
            j['leaderboardRepoBranch']?.toString() ?? 'main',
        leaderboardRepoPat: j['leaderboardRepoPat']?.toString(),
        leaderboardServerUrl: _str(j['leaderboardServerUrl']),
        leaderboardServerToken: _str(j['leaderboardServerToken']),
        aiPersona: _str(j['aiPersona']) ?? '',
        aiVisionModel: _str(j['aiVisionModel']) ?? '',
        sttBaseUrl:
            _str(j['sttBaseUrl']) ?? 'https://api.siliconflow.cn/v1',
        sttApiKey: _str(j['sttApiKey']),
        sttModel: _str(j['sttModel']) ?? 'FunAudioLLM/SenseVoiceSmall',
        // 'edge' 是本轮开发期的短命值（EdgeTTS 被微软按客户端指纹封了），
        // 落过盘的旧值静默迁移到系统引擎。
        ttsEngine: switch (j['ttsEngine']?.toString()) {
          'volcano' => 'volcano',
          'openai' => 'openai',
          _ => 'system',
        },
        ttsSpeed: _dblIn(j['ttsSpeed'], 0.1, 10, 1.0),
        ttsBaseUrl:
            _str(j['ttsBaseUrl']) ?? 'https://api.siliconflow.cn/v1',
        ttsApiKey: _str(j['ttsApiKey']),
        ttsModel:
            _str(j['ttsModel']) ?? 'FunAudioLLM/CosyVoice2-0.5B',
        ttsVoice: _str(j['ttsVoice']) ??
            'FunAudioLLM/CosyVoice2-0.5B:anna',
        volcTtsAppId: _str(j['volcTtsAppId']),
        volcTtsToken: _str(j['volcTtsToken']),
        volcTtsCluster: _str(j['volcTtsCluster']) ?? 'volcano_tts',
        volcTtsVoice: _str(j['volcTtsVoice']) ??
            'zh_female_wanwanxiaohe_moon_bigtts',
      );
}

extension PeerOverrideX on AppSettings {
  /// True unless the user has explicitly hidden this peer.
  bool peerVisible(String peerId) {
    final v = peerOverrides[peerId]?['visible'];
    return v is bool ? v : true;
  }

  /// Override color (ARGB) or null to fall back to the auto-assigned palette
  /// color reported by the peer itself.
  int? peerColor(String peerId) {
    final c = peerOverrides[peerId]?['color'];
    return c is int ? c : null;
  }

  /// Override display name (e.g. "老王") or null to use what the peer
  /// reported.
  String? peerName(String peerId) {
    final n = peerOverrides[peerId]?['name'];
    return n is String && n.isNotEmpty ? n : null;
  }
}

/// 设置的读写。密码放在系统的安全存储里，设置文件里只留一个记号；安全存储用不了的设备上
/// 才留在设置文件里：宁可存得不够严，也不能把用户的密码弄丢。
class PrefsStore {
  PrefsStore({SecureCredentials? creds}) : _creds = creds ?? SecureCredentials();

  final SecureCredentials _creds;

  static const kSecureSentinel = '__secure__';

  /// 安全存储里现有哪几把。读写它一次一把、每次都过平台通道，没有的就不去问；设置文件
  /// 整份丢了时，也靠它把密码找回来。
  static const _kHeld = 'secure_credential_keys';


  /// 上次读到或存下的样子，存的时候只写和它不一样的。
  Map<String, dynamic> _last = factorySettings;

  Future<AppSettings> load() async {
    // 网页版是别人电脑上的只读浏览器，设置每次从自家控制台拿，只放在内存里。
    if (kIsWeb) return const AppSettings();
    final p = await SharedPreferences.getInstance();
    final file = SettingsFile(p), j = file.read();
    final plain = <String, String>{}, marked = <String>{};
    for (final k in kVaultSecretKeys) {
      if (j[k] case final String v when v != '') {
        // 刚恢复的备份、上次没能搬进安全存储的，设置文件里这份才是最新的。
        v == kSecureSentinel ? marked.add(k) : plain[k] = v;
      }
    }
    final held = {...?p.getStringList(_kHeld)};
    // 记号和安全存储对不上的，照安全存储里的改过来。换手机时系统只搬回设置文件和数据库，
    // 安全存储搬不过来；反过来设置文件坏了，密码还在。
    final wrong = <String, String?>{};
    await Future.wait([
      for (final k in kVaultSecretKeys)
        if (marked.contains(k) || held.contains(k) && j[k] is! String)
          () async {
            final v = j[k] = await _creds.read(k);
            if (marked.contains(k) != (v != null)) {
              wrong[k] = v == null ? null : kSecureSentinel;
            }
          }(),
    ]);
    // 这次没读到的也接着记着，也许只是一时读不出来。
    if (!held.containsAll(marked)) await _hold(p, held.union(marked));
    if (file.missing || wrong.containsValue(null)) {
      await p.setBool(SettingsFile.kLost, true);
    }
    if (wrong.isNotEmpty) await file.change(wrong, byUser: false);
    final settings = AppSettings.fromJson(j);
    if (plain.isNotEmpty) await _lockAway(p, plain);
    // 早先另存过一份用来比对的，里面还带着头像。
    if (p.containsKey('settings_scrub_snapshot')) {
      await p.remove('settings_scrub_snapshot');
    }
    _last = settings.toJson();
    return settings;
  }

  /// [byUser] 为假是程序自己写的（换了登录令牌、生成了钥匙），不算用户改过设置。
  Future<void> save(AppSettings s, {bool byUser = true}) async {
    if (kIsWeb) return;
    final p = await SharedPreferences.getInstance();
    final next = s.toJson();
    final changes = {
      for (final MapEntry(:key, :value) in next.entries)
        if (!sameSetting(value, _last[key])) key: value,
    };
    final keys = {
      for (final MapEntry(:key, :value) in changes.entries)
        if (kVaultSecretKeys.contains(key) && value is String && value != '')
          key: value,
    };
    // 清空的、已经取消的，先从安全存储里删掉，免得下次又冒出来。
    final held = {...?p.getStringList(_kHeld)};
    final gone = {
      ...held.difference(kVaultSecretKeys),
      ...held.where((k) => changes.containsKey(k) && !keys.containsKey(k)),
    };
    for (final k in gone) {
      await _creds.write(k, null);
    }
    if (gone.isNotEmpty) await _hold(p, held.difference(gone));

    final file = SettingsFile(p);
    // 一次换好几把（从手机搬设置）时先整份写下来：要一把一把搬进安全存储，中途断电的话
    // 下次启动接着搬，不会新旧混着。
    if (keys.length != 1) await file.change(changes, byUser: byUser);
    final marks = await _lockAway(p, keys, inFile: keys.length != 1);
    if (keys.length == 1) {
      await file.change({...changes, ...marks}, byUser: byUser);
    }
    // 都写好了才算数：半路没写成的，下次存的时候会再写一遍。
    _last = next;
  }

  /// 把 [keys] 搬进安全存储，返回它们在设置文件里该写成什么。[inFile] = 设置文件里已经
  /// 写着明文，搬好后换成记号。
  Future<Map<String, String>> _lockAway(
      SharedPreferences p, Map<String, String> keys,
      {bool inFile = true}) async {
    final marks = {
      for (final MapEntry(:key, :value) in keys.entries)
        key: await _creds.write(key, value) ? kSecureSentinel : value,
    };
    final moved = {
      for (final MapEntry(:key, :value) in marks.entries)
        if (value == kSecureSentinel) key,
    };
    if (moved.isEmpty) return marks;
    await _hold(p, {...?p.getStringList(_kHeld), ...moved});
    if (inFile) {
      final file = SettingsFile(p), j = file.read();
      await file.change({
        for (final k in moved)
          if (j[k] == keys[k]) k: kSecureSentinel,
      }, byUser: false);
    }
    return marks;
  }

  static Future<void> _hold(SharedPreferences p, Set<String> held) =>
      p.setStringList(_kHeld, held.toList()..sort());

  /// 清掉这台设备上存着的全部密码和登录。
  static Future<void> forgetSecrets() async {
    final p = await SharedPreferences.getInstance();
    final creds = SecureCredentials();
    for (final k in {...kVaultSecretKeys, ...?p.getStringList(_kHeld)}) {
      await creds.write(k, null);
    }
    await p.remove(_kHeld);
    await SettingsFile(p).forget({...kVaultSecretKeys, 'oneDriveAccount'});
  }

  /// 有没有存着密码。
  static Future<bool> hasSecrets() async {
    final j = (await SettingsFile.open()).read();
    return kVaultSecretKeys.any((k) => (j[k] ?? '') != '');
  }

  /// 存着的全部密码，封进加密备份用。有一把读不出来就抛：少了几把的，不能拿去换掉云端那份。
  static Future<Map<String, dynamic>> secrets() async {
    final j = (await SettingsFile.open()).read();
    final creds = SecureCredentials();
    return {
      for (final k in kVaultSecretKeys)
        if ((j[k] ?? '') != '')
          k: j[k] == kSecureSentinel
              ? await creds.read(k) ??
                  (throw StateError('这台设备存着的密码一时读不出来，重启应用再试'))
              : j[k],
    };
  }
}
