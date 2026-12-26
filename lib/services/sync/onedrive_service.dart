import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken, Headers;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import 'onedrive_config.dart';
import 'onedrive_storage.dart';
import 'sync_net.dart';

/// OneDrive 账号：Microsoft 登录（授权码 + PKCE）与带令牌的 Graph 请求。
/// 文件读写在 [OneDriveStorage]。
///
/// [connect] opens the Microsoft sign-in page in an in-app browser tab
/// (Android Custom Tab / iOS ASWebAuthenticationSession), gets an auth code
/// back through a custom-scheme redirect, then we exchange it for tokens and
/// store the long-lived refresh token.
///
/// PREREQUISITE: the user registers an Azure app (any personal MS account
/// works) and pastes its Application (client) ID into settings, and adds the
/// redirect URI [redirectUri] under "Mobile and desktop applications".
class OneDriveService {
  final Ref ref;

  /// Graph 与令牌接口的地址；测试里指向本机的假服务。
  final String graph;
  final String tokenUrl;

  OneDriveService(
    this.ref, {
    this.graph = 'https://graph.microsoft.com/v1.0',
    this.tokenUrl =
        'https://login.microsoftonline.com/common/oauth2/v2.0/token',
  });

  // `common` authority accepts personal + work accounts.
  static const _authorize =
      'https://login.microsoftonline.com/common/oauth2/v2.0/authorize';

  /// Custom-scheme redirect. NOTE: the scheme must satisfy flutter_web_auth_2's
  /// `^[a-z][a-z\d+.-]*$` (no underscores!) — hence `...explorejournal.oauth`,
  /// not the underscore-bearing bundle id. Register this exact URI in Azure.
  static const redirectUri = 'com.explorejournal.oauth://auth';
  static const callbackScheme = 'com.explorejournal.oauth';

  /// Web redirect target: our own hosted `auth.html` next to the app. A
  /// browser can't dispatch a custom scheme back into the page — that's the
  /// "要打开 …oauth 吗？" prompt that goes nowhere — so web must round-trip
  /// through an https callback page. Register this URI in Azure under the
  /// **单页应用程序 (SPA)** platform (NOT "Mobile and desktop"), or the
  /// browser-side token exchange is rejected with AADSTS9002326.
  static String redirectUriForBase(Uri base) =>
      // resolve() drops the base's query and fragment (RFC 3986), so a hash
      // route like http://host/app/#/backup yields http://host/app/auth.html.
      base.resolve('auth.html').removeFragment().toString();

  /// Platform-appropriate redirect URI (custom scheme on native, auth.html
  /// on web).
  static String get effectiveRedirectUri =>
      kIsWeb ? redirectUriForBase(Uri.base) : redirectUri;

  // App-folder gives a sandboxed folder + least privilege. User.Read is only
  // for showing which account is connected.
  static const _appScopes = 'Files.ReadWrite.AppFolder offline_access User.Read';

  /// 与世界迷雾互通要读写它自己的文件夹，应用专属权限够不着，只能要整个网盘的。
  /// 所以只在用户启用那一项时才申请，平时的登录不提。
  static const _driveScopes = 'Files.ReadWrite $_appScopes';

  /// 记着手上这份登录有没有整个网盘的权限。
  static const _scopeKey = 'onedrive_scope';

  /// Baked-in Azure app client ID so users just tap "连接 OneDrive" and get
  /// redirected to Microsoft login with NO manual entry. Source order:
  ///   1. `--dart-define=ONEDRIVE_CLIENT_ID=...` (lets CI inject without
  ///      committing the id), else
  ///   2. [OneDriveConfig.clientId] from onedrive_config.dart.
  /// Empty in both → fall back to the optional in-app override field.
  static const _envClientId =
      String.fromEnvironment('ONEDRIVE_CLIENT_ID', defaultValue: '');
  static String get defaultClientId =>
      _envClientId.isNotEmpty ? _envClientId : OneDriveConfig.clientId;

  final _net = SyncNet();

  // In-memory access-token cache (the provider is a singleton, so it persists).
  String? _accessToken;
  DateTime _accessExpiry = DateTime.fromMillisecondsSinceEpoch(0);
  Future<String>? _refreshing;

  AppSettings get _s => ref.read(settingsProvider);

  bool get connected => (_s.oneDriveRefreshToken ?? '').isNotEmpty;

  /// Build-time baked-in client ID wins over the in-app field, so a shipped
  /// build lets users connect with one tap (no manual entry).
  String? get effectiveClientId {
    if (defaultClientId.isNotEmpty) return defaultClientId;
    final f = _s.oneDriveClientId;
    return (f != null && f.isNotEmpty) ? f : null;
  }

  String? get account => _s.oneDriveAccount;

  /// 当前登录能不能读写整个网盘。
  Future<bool> get hasWholeDrive async =>
      connected && await ref.read(dbProvider).readMeta(_scopeKey) == 'drive';

  Future<void> _rememberScope(bool wholeDrive) =>
      ref.read(dbProvider).writeMeta(_scopeKey, wholeDrive ? 'drive' : null);

  // ── OAuth ────────────────────────────────────────────────────────────────

  static String _randomString(int len) {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
    final r = Random.secure();
    return List.generate(len, (_) => chars[r.nextInt(chars.length)]).join();
  }

  /// Opens the Microsoft login page and, on success, persists the refresh
  /// token + the connected account label. Returns the account label.
  Future<String> connect({bool wholeDrive = false}) async {
    final clientId = effectiveClientId;
    if (clientId == null) {
      throw StateError('未配置 OneDrive 客户端 ID（在 onedrive_service.dart 的 '
          'defaultClientId 填入，或用 --dart-define，或在设置里粘贴；见 docs/onedrive_setup.md）');
    }

    final verifier = _randomString(64);
    final challenge =
        base64UrlEncode(sha256.convert(ascii.encode(verifier)).bytes)
            .replaceAll('=', '');
    final state = _randomString(24);
    final scopes = wholeDrive ? _driveScopes : _appScopes;

    final redirect = effectiveRedirectUri;
    final authUrl = Uri.parse(_authorize).replace(queryParameters: {
      'client_id': clientId,
      'response_type': 'code',
      'redirect_uri': redirect,
      'response_mode': 'query',
      'scope': scopes,
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
      'state': state,
      'prompt': 'select_account',
    }).toString();

    final String result;
    try {
      result = await FlutterWebAuth2.authenticate(
        url: authUrl,
        callbackUrlScheme: callbackScheme,
      );
    } on PlatformException catch (e) {
      if (e.code == 'CANCELED') throw StateError('没有登录');
      rethrow;
    }
    final cb = Uri.parse(result);
    if (cb.queryParameters['error'] != null) {
      throw StateError(
          '登录失败：${cb.queryParameters['error_description'] ?? cb.queryParameters['error']}');
    }
    if (cb.queryParameters['state'] != state) {
      throw StateError('登录失败：state 不匹配（可能被劫持）');
    }
    final code = cb.queryParameters['code'];
    if (code == null || code.isEmpty) {
      throw StateError('登录失败：未拿到授权码');
    }

    final resp = await _token({
      'client_id': clientId,
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirect,
      'code_verifier': verifier,
      'scope': scopes,
    });
    final data = resp.map;
    if (!resp.ok) {
      throw StateError('登录失败：${data['error_description'] ?? resp.status}');
    }
    final refresh = data['refresh_token'] as String?;
    if (refresh == null || refresh.isEmpty) {
      throw StateError('登录成功但未返回 refresh_token（确认勾选了 offline_access 权限）');
    }
    _cacheAccess(data);
    await _rememberScope(wholeDrive);

    // Best-effort account label.
    var label = 'OneDrive';
    try {
      final me = (await _net.send('GET', '$graph/me',
              headers: {'Authorization': 'Bearer $_accessToken'}))
          .map;
      label = (me['userPrincipalName'] ?? me['displayName'] ?? 'OneDrive')
          .toString();
    } catch (_) {}

    await ref.read(settingsProvider.notifier).update((p) => p.copyWith(
          oneDriveRefreshToken: refresh,
          oneDriveAccount: label,
        ));
    return label;
  }

  /// Forget the connection. Empty strings (not null) because copyWith merges
  /// with `?? this.x` and can't write null.
  Future<void> disconnect() async {
    _accessToken = null;
    await _rememberScope(false);
    await ref.read(settingsProvider.notifier).update((p) =>
        p.copyWith(oneDriveRefreshToken: '', oneDriveAccount: ''));
  }

  Future<NetReply> _token(Map<String, String> form) => _net.send(
      'POST', tokenUrl,
      data: form, contentType: Headers.formUrlEncodedContentType);

  void _cacheAccess(Map<String, dynamic> tokenResponse) {
    _accessToken = tokenResponse['access_token'] as String?;
    final secs = (tokenResponse['expires_in'] as num?)?.toInt() ?? 3600;
    // Refresh a minute early to dodge clock skew / in-flight expiry.
    _accessExpiry = DateTime.now().add(Duration(seconds: secs - 60));
  }

  /// Returns a valid access token, refreshing via the stored refresh token
  /// when the cached one is missing/expired. 几个请求同时发现过期时只刷新一次。
  Future<String> _validAccessToken() async {
    final cached = _accessToken;
    if (cached != null && DateTime.now().isBefore(_accessExpiry)) return cached;
    return _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  }

  Future<String> _refresh() async {
    final clientId = effectiveClientId;
    final refresh = _s.oneDriveRefreshToken;
    if (clientId == null) throw StateError('缺少客户端 ID');
    if (refresh == null || refresh.isEmpty) {
      throw StateError('还没有连接 OneDrive');
    }
    Future<NetReply> ask(String scopes) => _token({
          'client_id': clientId,
          'grant_type': 'refresh_token',
          'refresh_token': refresh,
          'scope': scopes,
        });
    final wholeDrive = await hasWholeDrive;
    var resp = await ask(wholeDrive ? _driveScopes : _appScopes);
    if (wholeDrive && resp.status == 400) {
      // 用户在微软那边收回了授权，或这份登录是从别的设备同步过来的。自家云不需要
      // 那么大的权限，退回去还能接着用；互通那边会提示重新授权。
      await _rememberScope(false);
      resp = await ask(_appScopes);
    }
    final data = resp.map;
    if (resp.status == 400 || resp.status == 401) {
      debugPrint('[OneDrive] token refresh rejected: ${data['error']}');
      throw StateError('OneDrive 登录已过期，请重新连接');
    }
    final token = data['access_token'] as String?;
    if (!resp.ok || token == null) throw resp.error;
    _cacheAccess(data);
    // Rotates the refresh token if the server issues a new one.
    final rotated = data['refresh_token'] as String?;
    if (rotated != null && rotated.isNotEmpty && rotated != refresh) {
      await ref
          .read(settingsProvider.notifier)
          .record((p) => p.copyWith(oneDriveRefreshToken: rotated));
    }
    return token;
  }

  // ── Graph 请求 ─────────────────────────────────────────────────────────────

  /// 带令牌的 Graph 请求。[path] 是相对地址，或服务器给的下一页 / 增量链接。
  /// 令牌中途失效（401）会换新的再试一次。
  Future<NetReply> send(
    String method,
    String path, {
    Object? data,
    int bytes = 0,
    Map<String, Object?>? headers,
    String? contentType,
    CancelToken? cancelToken,
  }) async {
    final url = path.startsWith('http') ? path : '$graph/$path';
    // 令牌只交给 Graph 自己；链接是服务器回的，也不例外。
    if (!url.startsWith('$graph/')) {
      throw ArgumentError.value(path, 'path', 'not a Graph url');
    }
    for (var attempt = 1;; attempt++) {
      final token = await _validAccessToken();
      final r = await _net.send(method, url,
          data: data,
          bytes: bytes,
          headers: {...?headers, 'Authorization': 'Bearer $token'},
          contentType: contentType,
          cancelToken: cancelToken);
      if (r.status != 401 || attempt > 1) return r;
      if (_accessToken == token) _accessToken = null;
    }
  }
}

final oneDriveServiceProvider =
    Provider<OneDriveService>((ref) => OneDriveService(ref));

/// 自家云在 OneDrive 里的位置（应用专属文件夹下的 Sync）。
final oneDriveStorageProvider = Provider<OneDriveStorage>(
    (ref) => OneDriveStorage(ref.watch(oneDriveServiceProvider)));
