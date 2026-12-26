import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../../core/prefs.dart';
import '../../ui/common/failure.dart' show describeFailure;
import '../security/http_guard.dart';

class UploadResult {
  /// Public URL — what gets stored in the journal entry.
  final String displayUrl;
  /// Backend-specific opaque token used to delete later (e.g. GitHub
  /// content SHA, or the original URL for a custom host).
  final String deleteToken;
  const UploadResult({required this.displayUrl, required this.deleteToken});
}

/// Extra context for path templating + private routing. All fields are
/// optional — backends use what they can and fall back to a date-based
/// path for the rest.
class UploadContext {
  final int journalId;
  final String level; // 'public' | 'private'
  final String? continent;
  final String? country;
  final String? province;
  final String? city;
  final String? titleSlug;
  const UploadContext({
    required this.journalId,
    this.level = 'public',
    this.continent,
    this.country,
    this.province,
    this.city,
    this.titleSlug,
  });
}

abstract class ImgHostBackend {
  /// [ext] 带点（`.jpg`）。
  Future<UploadResult> upload(Uint8List bytes, String ext,
      {required UploadContext ctx});

  /// 已经不在了、或者这个图床不支持删除，都算成功；其余失败照抛，由调用方决定再试。
  Future<void> delete(String displayUrl, String deleteToken);
}

class NoopBackend implements ImgHostBackend {
  @override
  Future<UploadResult> upload(Uint8List bytes, String ext,
      {required UploadContext ctx}) async {
    throw StateError('图床未配置');
  }

  @override
  Future<void> delete(String displayUrl, String deleteToken) async {}
}

/// 一张图一兆上下，五分钟还没传完就当断了，免得后面的照片一直排着。
Dio _uploadDio() {
  final dio = guardedDio();
  dio.options
    ..sendTimeout = const Duration(minutes: 5)
    ..receiveTimeout = const Duration(minutes: 1);
  return dio;
}

bool _gone(DioException e) => e.response?.statusCode == 404;

/// 没传上去的原因，直接给人看。
String whyNotUploaded(Object e) {
  final reply = e is DioException ? e.response : null;
  final said = _saidBy(reply?.data);
  return switch (reply?.statusCode) {
    401 || 403 => '图床拒绝了，检查访问令牌',
    404 => '找不到这个地址或仓库，也可能是令牌没有权限',
    413 || 422 when said == null => '图床不收这张照片',
    final code? when code < 500 && said != null => '图床没收，说「$said」',
    _ => describeFailure(e) ?? '图床没有收下',
  };
}

/// 图床在回复里说的话。
String? _saidBy(Object? reply) {
  if (reply is! Map) return null;
  final error = reply['error'];
  final said = (error is Map ? error['message'] : error) ??
      reply['message'] ??
      reply['msg'];
  if (said is! String || said.trim().isEmpty) return null;
  final text = said.trim().replaceAll(RegExp(r'\s+'), ' ');
  return text.length > 80 ? '${text.substring(0, 80)}…' : text;
}

String _sanitize(String s, {String fallback = 'x'}) {
  if (s.isEmpty) return fallback;
  // Keep ASCII alphanumerics, CJK, dash, underscore. Replace everything else.
  final out = StringBuffer();
  for (final r in s.runes) {
    final ch = String.fromCharCode(r);
    if (RegExp(r'[A-Za-z0-9\-_]').hasMatch(ch) ||
        (r >= 0x4E00 && r <= 0x9FFF)) {
      out.write(ch);
    } else if (ch == ' ' || ch == '/' || ch == '\\') {
      out.write('-');
    }
  }
  final s2 = out.toString();
  return s2.isEmpty ? fallback : s2;
}

/// 私有仓里的图记成 `gh-private://<owner>/<repo>@<branch>/<path>`，这里给出真正的下载地址
/// （要带访问令牌）；不是这种地址返回 null。
///
/// 走接口域名而不是 raw 域名：国内能传上去的网络就能取回来，网页端也只有它允许带令牌。
String? privateImageUrl(String src) {
  final m = RegExp(r'^gh-private://([^/]+)/([^/@]+)@([^/]+)/(.+)$')
      .firstMatch(src);
  return m == null
      ? null
      : 'https://api.github.com/repos/${m[1]}/${m[2]}/contents/${m[4]}'
          '?ref=${m[3]}';
}

/// Uploads via GitHub Contents API (no CI involved). The file lands in a
/// public repo at `{prefix}/{yyyy}/{mm}/{journalId}/{uuid}.{ext}` and we
/// hand back a jsDelivr/Statically URL by substituting into the user's
/// configured template.
class GithubBackend implements ImgHostBackend {
  final String pat;
  final String owner;
  final String repo;
  final String branch;
  final String pathPrefix;
  final String cdnTemplate;
  final Dio _dio = _uploadDio();

  GithubBackend({
    required this.pat,
    required this.owner,
    required this.repo,
    required this.branch,
    required this.pathPrefix,
    required this.cdnTemplate,
    this.isPrivate = false,
  });

  String _buildPath(String ext, UploadContext ctx) {
    final now = DateTime.now();
    final yyyy = now.year.toString();
    final mm = now.month.toString().padLeft(2, '0');
    final id = const Uuid().v4().substring(0, 8);
    final prefix =
        pathPrefix.isEmpty ? '' : '${pathPrefix.replaceAll(RegExp(r'/+$'), '')}/';
    // Hierarchy: prefix / self / yyyy / mm / continent / country /
    // <title-journalId> / <uuid>.ext. Title gets the journal id appended so
    // two entries with the same name don't collide.
    final continent =
        _sanitize(ctx.continent ?? 'unknown', fallback: 'unknown');
    final country = _sanitize(ctx.country ?? 'unknown', fallback: 'unknown');
    final province = _sanitize(ctx.province ?? '', fallback: '');
    final city = _sanitize(ctx.city ?? '', fallback: '');
    final titleBase = _sanitize(ctx.titleSlug ?? 'untitled',
        fallback: 'untitled');
    final titleDir = '$titleBase-${ctx.journalId}';
    // Insert province/city only when known — keeps URLs cleaner for points
    // that only resolved to country level.
    final regionParts = [
      continent,
      country,
      if (province.isNotEmpty) province,
      if (city.isNotEmpty) city,
    ].join('/');
    // `self` 没有别的意思，留着它，新照片才和早先传的放在一处。
    return '${prefix}self/$yyyy/$mm/$regionParts/$titleDir/$id$ext';
  }

  String _cdnUrlFor(String path) => cdnTemplate
      .replaceAll('{user}', owner)
      .replaceAll('{repo}', repo)
      .replaceAll('{branch}', branch)
      .replaceAll('{path}', path);

  /// When true, the backend skips the CDN template and returns a custom
  /// `gh-private://` URL that the in-app loader will fetch with the PAT.
  final bool isPrivate;

  @override
  Future<UploadResult> upload(Uint8List bytes, String ext,
      {required UploadContext ctx}) async {
    final path = _buildPath(ext, ctx);
    final url = 'https://api.github.com/repos/$owner/$repo/contents/$path';
    final resp = await _dio.put(
      url,
      options: Options(
        headers: {
          'Authorization': 'Bearer $pat',
          'Accept': 'application/vnd.github+json',
        },
      ),
      data: {
        'message': 'upload $path',
        'branch': branch,
        'content': base64Encode(bytes),
      },
    );
    final data = resp.data as Map<String, dynamic>;
    final sha = (data['content']?['sha'] as String?) ?? '';
    final displayUrl = isPrivate
        ? 'gh-private://$owner/$repo@$branch/$path'
        : _cdnUrlFor(path);
    return UploadResult(
      displayUrl: displayUrl,
      // Encode both path and sha — we need both for DELETE.
      deleteToken: jsonEncode({'path': path, 'sha': sha}),
    );
  }

  @override
  Future<void> delete(String displayUrl, String deleteToken) async {
    final j = jsonDecode(deleteToken) as Map<String, dynamic>;
    final url = 'https://api.github.com/repos/$owner/$repo/contents/${j['path']}';
    final options = Options(headers: {
      'Authorization': 'Bearer $pat',
      'Accept': 'application/vnd.github+json',
    });
    try {
      var sha = j['sha'] as String? ?? '';
      if (sha.isEmpty) {
        final resp = await _dio
            .get(url, options: options, queryParameters: {'ref': branch});
        sha = resp.data['sha'] as String? ?? '';
      }
      await _dio.delete(url, options: options, data: {
        'message': 'delete ${j['path']}',
        'branch': branch,
        'sha': sha,
      });
    } on DioException catch (e) {
      if (!_gone(e)) rethrow;
    }
  }
}

/// 自己架的图床：照片用表单传上去，从回复里取出网址。各家的写法是对着源码核过的：
///
/// | 图床 | 照片放在 | 令牌放在 | 网址在 |
/// |---|---|---|---|
/// | 兰空 | `file` | `Authorization: Bearer …` | `data.links.url` |
/// | EasyImage | `image` | 表单里的 `token` | `url` |
/// | Chevereto | `source` | 表单里的 `key` | `image.url` |
/// | Telegraph-Image | `file` | — | `0.src`，只有路径 |
class CustomBackend implements ImgHostBackend {
  final String uploadUrl;
  final String fileField;

  /// 网址在回复里的哪一项，列表用序号。那里没有就挨个试 [_usualPlaces]。
  final String responseUrlPath;
  final String displayUrlTemplate; // e.g. "{url}"
  final String deleteUrlTemplate; // empty = unsupported
  final String authHeader; // raw "Bearer xxx" or "Basic yyy" — empty for none
  final Dio _dio = _uploadDio();

  CustomBackend({
    required this.uploadUrl,
    required this.fileField,
    required this.responseUrlPath,
    required this.displayUrlTemplate,
    required this.deleteUrlTemplate,
    required this.authHeader,
  });

  /// 最后一个是整篇回复就是网址。
  static const _usualPlaces = [
    'data.url', 'data.links.url', 'image.url', 'url', '0.src', 'data.link', '', //
  ];

  static String? _textAt(Object? reply, String place) {
    var at = reply;
    for (final part in place.isEmpty ? const <String>[] : place.split('.')) {
      final index = int.tryParse(part);
      at = switch (at) {
        Map() => at[part],
        List() when index != null && index < at.length => at[index],
        _ => null,
      };
    }
    return at is String && at.trim().isNotEmpty ? at.trim() : null;
  }

  String? _urlIn(Object? reply) {
    if (responseUrlPath.isNotEmpty) {
      if (_textAt(reply, responseUrlPath) case final url?) return url;
    }
    for (final place in _usualPlaces) {
      final url = _textAt(reply, place);
      if (url != null && RegExp(r'^(https?:/)?/\S+$').hasMatch(url)) return url;
    }
    return null;
  }

  /// 有的图床把 JSON 标成网页发回来，那样不会自动解开。
  static Object? _decoded(Object? reply) {
    if (reply is! String) return reply;
    try {
      return jsonDecode(reply);
    } on FormatException {
      return reply;
    }
  }

  @override
  Future<UploadResult> upload(Uint8List bytes, String ext,
      {required UploadContext ctx}) async {
    final headers = <String, dynamic>{};
    if (authHeader.isNotEmpty) headers['Authorization'] = authHeader;
    final token = authHeader.split(' ').last;
    final form = FormData.fromMap({
      if (token.isNotEmpty) ...{'token': token, 'key': token},
      fileField: MultipartFile.fromBytes(bytes,
          filename: '${const Uuid().v4()}$ext'),
    });
    final resp = await _dio.post(
      uploadUrl,
      data: form,
      options: Options(headers: headers),
    );
    final reply = _decoded(resp.data);
    final url = _urlIn(reply);
    if (url == null) {
      debugPrint('[CustomBackend] 回复里没有网址：$reply');
      // 兰空、EasyImage 不收时也回 200，原因只写在这里面。
      final said = _saidBy(reply);
      throw StateError(said == null
          ? '图床的回复里没有照片的网址，检查上传地址'
          : '图床没给照片的网址，说「$said」');
    }
    var display = displayUrlTemplate.replaceAll('{url}', url);
    // 只回一个路径的，按上传的那台服务器补全。
    if (display.startsWith('/')) {
      display = Uri.parse(uploadUrl).resolve(display).toString();
    }
    return UploadResult(displayUrl: display, deleteToken: url);
  }

  @override
  Future<void> delete(String displayUrl, String deleteToken) async {
    if (deleteUrlTemplate.isEmpty) return;
    final endpoint = deleteUrlTemplate.replaceAll('{url}', deleteToken);
    final headers = <String, dynamic>{};
    if (authHeader.isNotEmpty) headers['Authorization'] = authHeader;
    try {
      await _dio.delete(endpoint, options: Options(headers: headers));
    } on DioException catch (e) {
      if (!_gone(e)) rethrow;
    }
  }
}

/// Resolves the configured backend, or [NoopBackend] when the user hasn't
/// finished setting things up. Centralised so the upload queue and the
/// "test connection" button speak through one entry point.
///
/// [level] picks between the public and private GitHub configs when the
/// active host is `github`. Custom hosts are level-agnostic.
ImgHostBackend backendFromSettings(AppSettings s, {String level = 'public'}) {
  // 可填可不填的几项，清空就是用默认值。
  const standard = AppSettings();
  String or(String value, String fallback) => value.isEmpty ? fallback : value;
  switch (s.imgHostKind) {
    case 'github':
      if (level == 'private') {
        if ((s.githubPrivatePat ?? '').isEmpty ||
            (s.githubPrivateOwner ?? '').isEmpty ||
            (s.githubPrivateRepo ?? '').isEmpty) {
          return NoopBackend();
        }
        return GithubBackend(
          pat: s.githubPrivatePat!,
          owner: s.githubPrivateOwner!,
          repo: s.githubPrivateRepo!,
          branch: or(s.githubPrivateBranch, standard.githubPrivateBranch),
          pathPrefix: s.githubPrivatePathPrefix,
          cdnTemplate: '', // unused — isPrivate flips the display URL
          isPrivate: true,
        );
      }
      if ((s.githubPat ?? '').isEmpty ||
          (s.githubOwner ?? '').isEmpty ||
          (s.githubRepo ?? '').isEmpty) {
        return NoopBackend();
      }
      return GithubBackend(
        pat: s.githubPat!,
        owner: s.githubOwner!,
        repo: s.githubRepo!,
        branch: or(s.githubBranch, standard.githubBranch),
        pathPrefix: s.githubPathPrefix,
        cdnTemplate: or(s.githubCdnTemplate, standard.githubCdnTemplate),
      );
    case 'custom':
      if ((s.customUploadUrl ?? '').isEmpty) return NoopBackend();
      return CustomBackend(
        uploadUrl: s.customUploadUrl!,
        fileField: or(s.customFileField, standard.customFileField),
        responseUrlPath: s.customResponseUrlPath,
        displayUrlTemplate: or(
            s.customDisplayUrlTemplate, standard.customDisplayUrlTemplate),
        deleteUrlTemplate: s.customDeleteUrlTemplate,
        authHeader: s.customAuthHeader,
      );
    default:
      return NoopBackend();
  }
}
