import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show CancelToken;
import 'package:xml/xml.dart';

import '../sync/sync_net.dart';
import '../sync/sync_storage.dart';

/// 精简的 WebDAV 客户端：每个动作恰好一个请求。
///
/// 同步要传几百个小文件，慢就慢在往返次数上。现成的 `webdav_client` 每次写入要先
/// OPTIONS、再建目录、再 PUT，读一次也要两个请求，在高延迟网络上把时间翻了几倍，
/// 而且不支持条件请求。
class DavClient {
  final Uri base;
  final String user;
  final String _password;
  final SyncNet _net;

  /// 网页版：[base] 是发网页的那台服务器，由它代读，账号口令也由它填。
  final bool _relayed;

  /// 服务器要求过的认证方式。第一次请求不带口令：有的服务器只认摘要认证，抢先发
  /// Basic 等于把口令明文送出去。问过一次就记住，之后不再多花往返。
  _Challenge? _challenge;
  int _nonceCount = 0;

  /// 已经确认存在的目录。
  final _dirs = <String>{};

  DavClient(String url, {required this.user, required String password})
      : base = Uri.parse(url),
        _password = password,
        _relayed = false,
        // 现有用户可能正用着公网明文 WebDAV。那是他自己填的地址，不能因为换了
        // 客户端就突然连不上。
        _net = SyncNet(allowCleartextHosts: {Uri.parse(url).host});

  DavClient.relayed(this.base)
      : user = '',
        _password = '',
        _relayed = true,
        _net = SyncNet(allowCleartextHosts: {base.host});

  /// [path] 是相对服务器地址的路径，`/` 分隔，未编码。目录带上末尾斜杠，否则有的
  /// 服务器回一个重定向，而非 GET 请求不会自动跟过去。
  String _url(String path, {bool dir = false}) {
    final segments = [
      ...base.pathSegments.where((s) => s.isNotEmpty),
      ...path.split('/').where((s) => s.isNotEmpty),
    ];
    final joined = segments.map(Uri.encodeComponent).join('/');
    return base
        .replace(path: dir && joined.isNotEmpty ? '/$joined/' : '/$joined')
        .toString();
  }

  Future<NetReply> _send(
    String method,
    String path, {
    List<int>? body,
    Map<String, Object?>? headers,
    String? contentType,
    bool dir = false,
    String query = '',
    CancelToken? cancelToken,
  }) async {
    final url = '${_url(path, dir: dir)}${query.isEmpty ? '' : '?$query'}';
    Future<NetReply> once() => _net.send(
          method,
          url,
          data: body == null
              ? null
              : (body is Uint8List ? body : Uint8List.fromList(body)),
          bytes: body?.length ?? 0,
          contentType: contentType,
          headers: {
            ...?headers,
            if (_challenge != null)
              'Authorization': _authorization(method, Uri.parse(url)),
          },
          cancelToken: cancelToken,
        );
    final carried = _challenge;
    var r = await once();
    if (_relayed && !r.ok) {
      // 代读的服务器自己不答应时回一段 JSON，网盘的回答则是原样转来的。
      final why = r.map['error'];
      if (why != null) {
        throw StateError(r.status == 401 ? '登录过期了，刷新页面重新登录' : '$why');
      }
    }
    if (r.status == 401) {
      final next = _Challenge.pick(r.headers('www-authenticate'));
      // 带着口令来过还是 401，就是账号或口令不对；摘要认证的一次性随机数过期除外。
      if (next != null &&
          (carried == null || (next.digest && next.nonce != carried.nonce))) {
        _challenge = next;
        _nonceCount = 0;
        r = await once();
      }
      if (r.status == 401) {
        _challenge = null;
        throw StateError('WebDAV 账号或密码不对');
      }
    }
    return r;
  }

  static bool _gone(NetReply r) => r.status == 404 || r.status == 410;

  /// 下载；不存在返回 null。[knownTag] 没变时只回标签。
  Future<SyncFile?> get(String path,
      {String? knownTag, CancelToken? cancelToken}) async {
    final r = await _send('GET', path,
        headers: {
          // 有的服务器压缩之后会给标签加个后缀，这样的标签它自己反而认不出来。
          'Accept-Encoding': 'identity',
          if (_isEtag(knownTag)) 'If-None-Match': '"$knownTag"',
        },
        cancelToken: cancelToken);
    if (_gone(r)) return null;
    if (r.status == 304) return SyncFile(null, knownTag!);
    r.expectOk();
    final bytes = r.body;
    return SyncFile(bytes,
        _tagOf(r.header('etag'), r.header('last-modified'), bytes.length));
  }

  /// 上传，返回新标签；服务器没告诉时为空串。
  Future<String> put(String path, List<int> bytes,
      {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken}) async {
    Future<NetReply> once() => _send('PUT', path,
        body: bytes,
        contentType: 'application/octet-stream',
        headers: {
          if (ifAbsent) 'If-None-Match': '*',
          if (_isEtag(ifMatch)) 'If-Match': '"$ifMatch"',
        },
        cancelToken: cancelToken);

    final parent = _parentOf(path);
    var r = await once();
    // 确认过的目录也可能后来被人删了。
    if (r.status == 409 || r.status == 404) _dirs.clear();
    // 父目录不存在时标准回 409，但各家回什么的都有。这个目录还没确认过，就先建好再
    // 试一次；平时不为它多花请求。
    if (!r.ok && r.status != 412 && !_dirs.contains(parent)) {
      await mkdirs(parent, cancelToken: cancelToken);
      r = await once();
    }
    if (r.status == 412) throw SyncConflict(path);
    r.expectOk();
    _dirs.add(parent);
    final etag = r.header('etag');
    return etag == null ? '' : _tagOf(etag, null, 0);
  }

  /// 删除文件或整个目录；不存在也算成功。
  Future<void> delete(String path, {CancelToken? cancelToken}) async {
    var r = await _send('DELETE', path, cancelToken: cancelToken);
    // nginx 删目录时非要末尾的斜杠。
    if (r.status == 409) {
      r = await _send('DELETE', path, dir: true, cancelToken: cancelToken);
    }
    if (!_gone(r)) r.expectOk();
  }

  Future<void> mkdirs(String path, {CancelToken? cancelToken}) async {
    if (path.isEmpty || path == '/' || _dirs.contains(path)) return;
    var r = await _send('MKCOL', path, dir: true, cancelToken: cancelToken);
    if (r.status == 409 || r.status == 404) {
      await mkdirs(_parentOf(path), cancelToken: cancelToken);
      r = await _send('MKCOL', path, dir: true, cancelToken: cancelToken);
    }
    // 405 / 301 = 已经有了。别的失败留给随后的写入去报，那里的原因更具体。
    if (r.ok || r.status == 405 || r.status == 301) {
      _dirs.add(path);
    }
  }

  static const _propfind = '<?xml version="1.0" encoding="utf-8"?>'
      '<propfind xmlns="DAV:"><prop><getetag/><getcontentlength/>'
      '<getlastmodified/><resourcetype/></prop></propfind>';

  /// 列出一层目录；不存在返回 null。
  Future<List<SyncEntry>?> list(String path, {CancelToken? cancelToken}) async {
    final found = <(List<String> at, SyncEntry)>[];
    final pages = <String>{};
    for (String? page = ''; page != null && pages.add(page);) {
      final r = await _send('PROPFIND', path,
          dir: true,
          query: page,
          body: utf8.encode(_propfind),
          contentType: 'application/xml; charset=utf-8',
          headers: {'Depth': '1'},
          cancelToken: cancelToken);
      if (_gone(r)) return null;
      r.expectOk();
      final doc = XmlDocument.parse(utf8.decode(r.body));
      for (final item in doc.findAllElements('response', namespace: 'DAV:')) {
        final href =
            item.getElement('href', namespace: 'DAV:')?.innerText.trim();
        if (href == null || href.isEmpty) continue;
        final segments =
            Uri.parse(href).pathSegments.where((s) => s.isNotEmpty).toList();
        String? prop(String name) => item
            .findAllElements(name, namespace: 'DAV:')
            .map((e) => e.innerText.trim())
            .where((t) => t.isNotEmpty)
            .firstOrNull;
        final size = int.tryParse(prop('getcontentlength') ?? '') ?? 0;
        found.add((
          segments,
          SyncEntry(
            segments.isEmpty ? '' : segments.last,
            size: size,
            tag: _tagOf(prop('getetag'), prop('getlastmodified'), size),
            isDir: item
                .findAllElements('collection', namespace: 'DAV:')
                .isNotEmpty,
          ),
        ));
      }
      page = _nextPage(r);
    }
    // 结果里有被列的目录自己（分页时每页都有），它比里面的东西浅一层。不拿路径去比：
    // 反向代理后面的服务器给出的前缀常常和我们访问的不一样。
    if (found.isNotEmpty) {
      final top = found.map((e) => e.$1.length).reduce(math.min);
      final shallowest = found.where((e) => e.$1.length == top);
      if (shallowest.every((e) => e.$2.isDir) &&
          {for (final (at, _) in shallowest) at.join('/')}.length == 1) {
        found.removeWhere((e) => e.$1.length == top);
      }
    }
    return [for (final (_, e) in found) e];
  }

  /// 坚果云一次只列几百项，剩下的从 `Link: <…?mk=…>; rel="next"` 接着要。漏了它们，没列
  /// 出来的文件会被当成不存在。只取链接里的参数：路径那一段它的编码和我们的不一样，也
  /// 不能让一个回复把口令引到别处去。
  static String? _nextPage(NetReply r) {
    for (final h in r.headers('link') ?? const <String>[]) {
      final link = RegExp(r'<([^>]+)>\s*;\s*rel="?next\b').firstMatch(h)?[1];
      final query = link == null ? '' : Uri.tryParse(link)?.query ?? '';
      if (query.isNotEmpty) return query;
    }
    return null;
  }

  static String _parentOf(String path) {
    final i = path.lastIndexOf('/');
    return i <= 0 ? '/' : path.substring(0, i);
  }

  // ── 版本标签 ──
  //
  // 有 ETag 就用它（去掉引号和 W/ 前缀，列目录和下载给的写法不一定一致）；没有的
  // 服务器退回「修改时间|大小」，它只能用来判断变没变，不能拿去做条件写。

  static String _tagOf(String? etag, String? modified, int size) {
    if (etag != null && etag.isNotEmpty) {
      final t = etag.startsWith('W/') ? etag.substring(2) : etag;
      return t.replaceAll('"', '');
    }
    return modified == null ? '' : 't:$modified|$size';
  }

  static bool _isEtag(String? tag) =>
      tag != null && tag.isNotEmpty && !tag.startsWith('t:');

  // ── 认证 ──

  String _authorization(String method, Uri url) {
    final c = _challenge!;
    if (!c.digest) {
      return 'Basic ${base64Encode(utf8.encode('$user:$_password'))}';
    }
    String h(String s) => md5.convert(utf8.encode(s)).toString();
    final uri = url.hasQuery ? '${url.path}?${url.query}' : url.path;
    final nc = (++_nonceCount).toRadixString(16).padLeft(8, '0');
    final cnonce = math.Random.secure()
        .nextInt(1 << 32)
        .toRadixString(16)
        .padLeft(8, '0');
    var ha1 = h('$user:${c.realm}:$_password');
    if (c.algorithm.toLowerCase() == 'md5-sess') {
      ha1 = h('$ha1:${c.nonce}:$cnonce');
    }
    final ha2 = h('$method:$uri');
    final response = c.qop
        ? h('$ha1:${c.nonce}:$nc:$cnonce:auth:$ha2')
        : h('$ha1:${c.nonce}:$ha2');
    return [
      'Digest username="$user"',
      'realm="${c.realm}"',
      'nonce="${c.nonce}"',
      'uri="$uri"',
      'algorithm=${c.algorithm}',
      if (c.qop) 'qop=auth, nc=$nc, cnonce="$cnonce"',
      'response="$response"',
      if (c.opaque.isNotEmpty) 'opaque="${c.opaque}"',
    ].join(', ');
  }
}

/// `WWW-Authenticate` 里挑出来的一种认证方式。
class _Challenge {
  final bool digest, qop;
  final String realm, nonce, opaque, algorithm;
  const _Challenge(
      {this.digest = false,
      this.qop = false,
      this.realm = '',
      this.nonce = '',
      this.opaque = '',
      this.algorithm = 'MD5'});

  /// 摘要认证优先于 Basic；两种都没有时返回 null。
  static _Challenge? pick(List<String>? headers) {
    _Challenge? basic;
    for (final h in headers ?? const <String>[]) {
      final at = h.toLowerCase().indexOf('digest ');
      if (at >= 0) {
        final params = {
          for (final m in RegExp(r'(\w+)\s*=\s*(?:"([^"]*)"|([^\s,]+))')
              .allMatches(h.substring(at + 7)))
            m[1]!.toLowerCase(): m[2] ?? m[3] ?? '',
        };
        final algorithm = params['algorithm'] ?? 'MD5';
        // 只会 MD5 一系；服务器同时给出 SHA-256 质询时等下一条。
        if (!algorithm.toLowerCase().startsWith('md5')) continue;
        return _Challenge(
          digest: true,
          qop: (params['qop'] ?? '')
              .split(',')
              .any((q) => q.trim().toLowerCase() == 'auth'),
          realm: params['realm'] ?? '',
          nonce: params['nonce'] ?? '',
          opaque: params['opaque'] ?? '',
          algorithm: algorithm,
        );
      }
      if (h.toLowerCase().contains('basic')) basic = const _Challenge();
    }
    return basic;
  }
}
