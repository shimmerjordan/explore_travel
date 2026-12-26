import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 本机假云端的公共部分：计数，以及按概率捣乱（弱网、抽风的服务器）。
abstract class FakeServer {
  late HttpServer _http;

  /// 捣乱用的随机数；测试里给固定种子。
  Random random = Random(1);

  Duration latency = Duration.zero;

  /// 请求还没处理就断线。
  double dropBefore = 0;

  /// 处理完了，回执丢在路上：客户端以为失败，其实已经生效。
  double dropAfter = 0;

  /// 接下来的这么多个回执一定丢（[dropAfter] 的确定版）。
  int dropReplies = 0;

  /// 回 503 / 429。
  double busy = 0;

  /// 429 时带的 Retry-After（秒）。
  int retryAfter = 0;

  /// 请求方法 → 次数；[received]、[sent] 是正文字节数，[overhead] 是头部估算。
  final Map<String, int> requests = {};
  int received = 0, sent = 0, overhead = 0;

  String get base => 'http://127.0.0.1:${_http.port}';
  int get total => requests.values.fold(0, (a, b) => a + b);

  void resetCounters() {
    requests.clear();
    received = sent = overhead = 0;
  }

  String get summary => '$total 请求 $requests，上行 $received B，下行 $sent B，'
      '头部约 $overhead B';

  Future<void> start({int port = 0}) async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _http.listen(_serve, onError: (_) {});
  }

  Future<void> stop() => _http.close(force: true);

  bool _hit(double p) => p > 0 && random.nextDouble() < p;

  Future<void> _serve(HttpRequest r) async {
    try {
      final body = (await r.fold<BytesBuilder>(
              BytesBuilder(copy: false), (b, d) => b..add(d)))
          .takeBytes();
      requests[r.method] = (requests[r.method] ?? 0) + 1;
      received += body.length;
      overhead += '${r.method} ${r.uri} HTTP/1.1\r\n'.length;
      r.headers.forEach((k, v) => overhead += k.length + v.join(',').length + 4);
      if (latency > Duration.zero) await Future<void>.delayed(latency);
      if (_hit(dropBefore)) return await _cut(r);
      if (_hit(busy)) {
        final limited = random.nextBool();
        if (limited) r.response.headers.set('retry-after', '$retryAfter');
        return await reply(r, limited ? 429 : 503);
      }
      _dropReply = dropReplies > 0 || _hit(dropAfter) ? r : null;
      if (dropReplies > 0) dropReplies--;
      await handle(r, body);
    } on _Cut {
      await _cut(r);
    } catch (e, st) {
      stderr.writeln('fake server: $e\n$st');
      try {
        await reply(r, 500);
      } catch (_) {}
    }
  }

  HttpRequest? _dropReply;

  Future<void> _cut(HttpRequest r) async {
    final socket = await r.response.detachSocket(writeHeaders: false);
    socket.destroy();
  }

  Future<void> handle(HttpRequest r, Uint8List body);

  Future<void> reply(HttpRequest r, int status,
      {List<int> body = const [], Map<String, String> headers = const {}}) async {
    if (identical(_dropReply, r)) return _cut(r);
    r.response.statusCode = status;
    headers.forEach((k, v) => r.response.headers.set(k, v));
    if (status != 304 && status != 204) {
      r.response.contentLength = body.length;
      r.response.add(body);
      sent += body.length;
    }
    overhead += 40;
    headers.forEach((k, v) => overhead += k.length + v.length + 4);
    await r.response.close();
  }

  Future<void> replyJson(HttpRequest r, Object? json, {int status = 200}) =>
      reply(r, status,
          body: utf8.encode(jsonEncode(json)),
          headers: {'content-type': 'application/json'});
}

/// 抛出它 = 处理到一半断线。
class _Cut implements Exception {}

class FakeFile {
  Uint8List bytes;
  int version;
  DateTime modified;
  FakeFile(this.bytes, this.version) : modified = DateTime.now().toUtc();
}

/// 假 WebDAV：够用的那一小部分协议，加上各家服务器的怪脾气。
class FakeDavServer extends FakeServer {
  static const user = 'u', password = '口令 p@ss';

  /// 绝对路径（解码后，无末尾斜杠）→ 文件。
  final Map<String, FakeFile> files = {};
  final Set<String> dirs = {''};
  int _clock = 0;

  /// '' = 不要求登录，否则 'basic' / 'digest'。
  String auth = 'basic';

  /// 不认 If-Match / If-None-Match（不少 NAS 就是这样）。
  bool ignoreConditions = false;

  /// 不给 ETag，只给修改时间。
  bool noEtags = false;

  /// 上传时断线，文件被截成半截留在服务器上。
  double tornWrites = 0;

  /// 访问路径与 PROPFIND 里报告的路径前缀不同（反向代理后面常见）。
  String hrefPrefix = '';

  /// 一次最多列这么多项，剩下的给个链接接着要（坚果云是这样）；0 = 一次给全。
  int pageSize = 0;

  /// 扮演网页版那台代读的服务器：它自己不答应，回这个状态码和原因。
  (int, String)? refusal;

  String _nonce = 'n0';
  void expireNonce() => _nonce = 'n${++_clock}';

  /// 直接往目录里放一个文件（模拟别的程序写入）。
  void poke(String path, List<int> bytes) {
    _mkdirs(_parent(path));
    files[path] = FakeFile(Uint8List.fromList(bytes), ++_clock);
  }

  void _mkdirs(String dir) {
    for (var d = dir; d.isNotEmpty; d = _parent(d)) {
      dirs.add(d);
    }
  }

  static String _parent(String path) =>
      path.substring(0, path.lastIndexOf('/').clamp(0, path.length));

  static String _h(String s) => md5.convert(utf8.encode(s)).toString();

  bool _authorized(HttpRequest r) {
    final got = r.headers.value('authorization') ?? '';
    if (auth == 'basic') {
      return got == 'Basic ${base64Encode(utf8.encode('$user:$password'))}';
    }
    if (!got.startsWith('Digest ')) return false;
    final p = {
      for (final m in RegExp(r'(\w+)=(?:"([^"]*)"|([^\s,]+))').allMatches(got))
        m[1]!: m[2] ?? m[3]!,
    };
    final expected = _h('${_h('$user:dav:$password')}:$_nonce:${p['nc']}:'
        '${p['cnonce']}:auth:${_h('${r.method}:${p['uri']}')}');
    return p['nonce'] == _nonce &&
        p['uri'] == r.uri.path &&
        p['response'] == expected;
  }

  @override
  Future<void> handle(HttpRequest r, Uint8List body) async {
    if (refusal case (final status, final why)) {
      return replyJson(r, {'error': why}, status: status);
    }
    if (auth.isNotEmpty && !_authorized(r)) {
      return reply(r, 401, headers: {
        'www-authenticate': auth == 'basic'
            ? 'Basic realm="dav"'
            : 'Digest realm="dav", qop="auth,auth-int", nonce="$_nonce", '
                'opaque="x", algorithm=MD5',
      });
    }
    final raw = r.uri.pathSegments.where((s) => s.isNotEmpty).join('/');
    final path = raw.isEmpty ? '' : '/$raw';
    final file = files[path];
    String etag(FakeFile f) => '"e${f.version}"';
    switch (r.method) {
      case 'GET':
        if (file == null) return reply(r, 404);
        if (r.headers.value('if-none-match') == etag(file) && !noEtags) {
          return reply(r, 304);
        }
        // Apache 的脾气：压缩过的回复，标签后面加个后缀，这样的标签它自己不认。
        final zipped =
            '${r.headers.value('accept-encoding')}'.contains('gzip');
        return reply(r, 200, body: file.bytes, headers: {
          if (!noEtags)
            'etag': zipped ? etag(file).replaceAll('"', '-gzip"') : etag(file),
          'last-modified': HttpDate.format(file.modified),
        });
      case 'PUT':
        if (!dirs.contains(_parent(path))) return reply(r, 409);
        if (!ignoreConditions && !noEtags) {
          final match = r.headers.value('if-match');
          if (match != null && (file == null || match != etag(file))) {
            return reply(r, 412);
          }
          if (r.headers.value('if-none-match') == '*' && file != null) {
            return reply(r, 412);
          }
        }
        if (_hit(tornWrites)) {
          files[path] = FakeFile(
              Uint8List.fromList(body.sublist(0, body.length ~/ 2)), ++_clock);
          throw _Cut();
        }
        final now = files[path] = FakeFile(body, ++_clock);
        return reply(r, file == null ? 201 : 204,
            headers: {if (!noEtags) 'etag': etag(now)});
      case 'MKCOL':
        if (dirs.contains(path)) return reply(r, 405);
        if (!dirs.contains(_parent(path))) return reply(r, 409);
        dirs.add(path);
        return reply(r, 201);
      case 'DELETE':
        if (dirs.contains(path)) {
          // nginx 的脾气：删目录必须带末尾斜杠。
          if (!r.uri.path.endsWith('/')) return reply(r, 409);
          dirs.removeWhere((d) => d == path || d.startsWith('$path/'));
          files.removeWhere((f, _) => f.startsWith('$path/'));
          return reply(r, 204);
        }
        return reply(r, files.remove(path) == null ? 404 : 204);
      case 'PROPFIND':
        if (!dirs.contains(path)) return reply(r, 404);
        String item(String p, FakeFile? f) => '<D:response><D:href>'
            '$hrefPrefix${p.split('/').map(Uri.encodeComponent).join('/')}'
            '${f == null ? '/' : ''}</D:href><D:propstat><D:prop>'
            '<D:resourcetype>${f == null ? '<D:collection/>' : ''}'
            '</D:resourcetype>'
            '${f == null ? '' : '<D:getcontentlength>${f.bytes.length}'
                '</D:getcontentlength>'
                '${noEtags ? '' : '<D:getetag>${etag(f)}</D:getetag>'}'
                '<D:getlastmodified>${HttpDate.format(f.modified)}'
                '</D:getlastmodified>'}'
            '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
            '</D:response>';
        final all = [
          for (final d in dirs)
            if (d.isNotEmpty && d != path && _parent(d) == path) item(d, null),
          for (final e in files.entries)
            if (_parent(e.key) == path) item(e.key, e.value),
        ];
        final from = int.parse(r.uri.queryParameters['mk'] ?? '0');
        final to = pageSize == 0 ? all.length : min(from + pageSize, all.length);
        return reply(r, 207,
            headers: {
              'content-type': 'application/xml; charset=utf-8',
              // 坚果云给的路径多编码了一层。
              if (to < all.length)
                'link': '<$base${r.uri.path.replaceAll('%', '%25')}?mk=$to>; '
                    'rel="next"',
            },
            body: utf8.encode('<?xml version="1.0" encoding="utf-8"?>'
                '<D:multistatus xmlns:D="DAV:">${item(path, null)}'
                '${all.sublist(from, to).join()}</D:multistatus>'));
      default:
        return reply(r, 405);
    }
  }
}

class GraphItem {
  final String id;
  final String name;
  final GraphItem? parent;
  final Map<String, GraphItem> children = {};
  Uint8List? bytes; // null = 文件夹
  int version;
  GraphItem(this.id, this.name, this.parent, this.version, [this.bytes]);
}

/// 假 Microsoft Graph：应用文件夹、按 id 寻址、增量链接、上传会话、令牌刷新。
class FakeGraphServer extends FakeServer {
  int _seq = 0;
  late final GraphItem root = GraphItem('root', '', null, 0);
  late final GraphItem apps = _add(root, '应用');
  late final GraphItem appRoot = _add(apps, 'Explore Journal');

  /// (序号, 条目, 是否删除)，增量链接用。
  final List<(int, GraphItem, bool)> _log = [];
  final Map<String, GraphItem> _byId = {};
  final Map<String, ({GraphItem dir, String name, List<int> got, bool fail})>
      _sessions = {};

  /// 上传会话里每块多大概率「收到了但回执丢了」由 [dropAfter] 控制。
  String refreshToken = 'refresh-0';
  Set<String> granted = {'Files.ReadWrite.AppFolder'};
  final Map<String, Set<String>> _access = {};
  int tokenRequests = 0;

  /// 下一次带令牌的请求回 401，模拟令牌被提前作废。
  void revokeAccess() => _access.clear();

  /// 增量起点全部作废。
  int deltaValidFrom = 0;
  int pageSize = 200;

  GraphItem _add(GraphItem parent, String name, [Uint8List? bytes]) {
    final item = GraphItem('id${++_seq}', name, parent, _seq, bytes);
    parent.children[name] = item;
    _byId[item.id] = item;
    _log.add((_seq, item, false));
    return item;
  }

  GraphItem? _find(GraphItem from, Iterable<String> path, {bool create = false}) {
    GraphItem? at = from;
    for (final s in path) {
      if (at == null || at.bytes != null) return null;
      at = at.children[s] ?? (create ? _add(at, s) : null);
    }
    return at;
  }

  /// 应用文件夹旁边别的程序的文件夹里放一个文件。
  void poke(String path, List<int> bytes) {
    final parts = path.split('/');
    final dir = _find(apps, parts.take(parts.length - 1), create: true)!;
    _write(dir, parts.last, Uint8List.fromList(bytes));
  }

  Uint8List? peek(String path) => _find(apps, path.split('/'))?.bytes;

  void remove(String path) => _delete(_find(apps, path.split('/'))!);

  void _delete(GraphItem item) {
    item.parent!.children.remove(item.name);
    _byId.remove(item.id);
    _log.add((++_seq, item, true));
  }

  GraphItem _write(GraphItem dir, String name, Uint8List bytes) {
    final old = dir.children[name];
    if (old == null) return _add(dir, name, bytes);
    old.bytes = bytes;
    old.version = ++_seq;
    _log.add((_seq, old, false));
    return old;
  }

  static String _etag(GraphItem i) => '"{${i.id}},${i.version}"';

  Map<String, Object?> _json(GraphItem i, {bool deleted = false}) => {
        'id': i.id,
        'name': i.name,
        if (!deleted) 'size': i.bytes?.length ?? 0,
        'eTag': _etag(i),
        if (i.bytes == null) 'folder': {'childCount': i.children.length},
        if (deleted) 'deleted': {'state': 'deleted'},
        if (i.parent != null) 'parentReference': {'id': i.parent!.id},
        if (i.bytes != null && !deleted)
          '@microsoft.graph.downloadUrl': '$base/dl/${i.id}/${i.version}',
      };

  bool _inside(GraphItem i, GraphItem folder) {
    for (GraphItem? at = i; at != null; at = at.parent) {
      if (identical(at, folder)) return true;
    }
    return false;
  }

  @override
  Future<void> handle(HttpRequest r, Uint8List body) async {
    final path = r.uri.path;
    if (path == '/token') return _token(r, body);
    if (path.startsWith('/dl/')) {
      if (r.headers.value('authorization') != null) return reply(r, 400);
      final i = _byId[r.uri.pathSegments[1]];
      if (i == null) return reply(r, 404);
      return reply(r, 200, body: i.bytes!);
    }
    if (path.startsWith('/upload/')) return _upload(r, body);

    final scopes =
        _access[(r.headers.value('authorization') ?? '').replaceFirst('Bearer ', '')];
    if (scopes == null) return replyJson(r, {'error': {}}, status: 401);
    final whole = scopes.contains('Files.ReadWrite');

    // me/drive/special/approot[:/路径[:/动作]] 或 me/drive/items/<id>[…]
    final rel = path.substring('/v1.0/'.length);
    if (rel == 'me') {
      return replyJson(r, {'userPrincipalName': 'me@example.com'});
    }
    final m = RegExp(r'^me/drive/(?:special/(approot)|items/([^:/]+))'
            r'(?::/(.*?)(?::/(\w+))?|/(\w+))?$')
        .firstMatch(rel);
    if (m == null) return reply(r, 400);
    final from = m[1] != null ? appRoot : _byId[m[2]];
    if (from == null) return reply(r, 404);
    if (!whole && !_inside(from, appRoot)) {
      return replyJson(r, {'error': {'code': 'accessDenied'}}, status: 403);
    }
    final parts = [
      for (final s in (m[3] ?? '').split('/'))
        if (s.isNotEmpty) Uri.decodeComponent(s),
    ];
    final action = m[4] ?? m[5];
    final item = _find(from, parts);
    final q = r.uri.queryParameters;

    bool conflicted() {
      final match = r.headers.value('if-match');
      return match != null && (item == null || match != _etag(item));
    }

    switch ((r.method, action)) {
      case ('GET', null):
        return item == null ? reply(r, 404) : replyJson(r, _json(item));
      case ('DELETE', null):
        if (item == null) return reply(r, 404);
        _delete(item);
        return reply(r, 204);
      case ('GET', 'content'):
        if (item == null) return reply(r, 404);
        return reply(r, 302,
            headers: {'location': '$base/dl/${item.id}/${item.version}'});
      case ('PUT', 'content'):
        if (body.length > 4 << 20) return reply(r, 413);
        if (conflicted()) return reply(r, 412);
        if (item != null && q['@microsoft.graph.conflictBehavior'] == 'fail') {
          return reply(r, 409);
        }
        final dir = _find(from, parts.take(parts.length - 1), create: true)!;
        final now = _write(dir, parts.last, body);
        return replyJson(r, _json(now), status: item == null ? 201 : 200);
      case ('POST', 'createUploadSession'):
        if (conflicted()) return reply(r, 412);
        final fail = (jsonDecode(utf8.decode(body))['item'] as Map)[
                '@microsoft.graph.conflictBehavior'] ==
            'fail';
        if (item != null && fail) return reply(r, 409);
        final id = 's${++_seq}';
        _sessions[id] = (
          dir: _find(from, parts.take(parts.length - 1), create: true)!,
          name: parts.last,
          got: [],
          fail: fail,
        );
        return replyJson(r, {'uploadUrl': '$base/upload/$id'});
      case ('GET', 'children'):
        if (item == null) return reply(r, 404);
        final all = item.children.values.toList();
        final skip = int.parse(q['skip'] ?? '0');
        final next = skip + pageSize;
        return replyJson(r, {
          'value': [for (final c in all.skip(skip).take(pageSize)) _json(c)],
          if (next < all.length)
            '@odata.nextLink': '$base$path?skip=$next',
        });
      case ('GET', 'delta'):
        if (item == null) return reply(r, 404);
        String link(int at) => '$base/v1.0/me/drive/items/${item.id}/delta'
            '?token=$at';
        if (q['token'] == 'latest') {
          return replyJson(
              r, {'value': [], '@odata.deltaLink': link(_seq)});
        }
        final since = int.parse(q['token']!);
        if (since < deltaValidFrom) return reply(r, 410);
        return replyJson(r, {
          'value': [
            _json(item),
            for (final (seq, i, deleted) in _log)
              if (seq > since && _inside(i, item)) _json(i, deleted: deleted),
          ],
          '@odata.deltaLink': link(_seq),
        });
      default:
        return reply(r, 405);
    }
  }

  Future<void> _token(HttpRequest r, Uint8List body) async {
    tokenRequests++;
    final form = Uri.splitQueryString(utf8.decode(body));
    final scopes = (form['scope'] ?? '')
        .split(' ')
        .where((s) => s.startsWith('Files.'))
        .toSet();
    if (form['refresh_token'] != refreshToken ||
        !granted.containsAll(scopes)) {
      return replyJson(r, {'error': 'invalid_grant'}, status: 400);
    }
    final access = 'access-${++_seq}';
    _access[access] = scopes;
    return replyJson(r, {'access_token': access, 'expires_in': 3600});
  }

  Future<void> _upload(HttpRequest r, Uint8List body) async {
    final id = r.uri.pathSegments[1];
    final s = _sessions[id];
    if (s == null) return reply(r, 404);
    final m = RegExp(r'bytes (\d+)-(\d+)/(\d+)')
        .firstMatch(r.headers.value('content-range') ?? '');
    if (r.method == 'PUT') {
      if (int.parse(m![1]!) != s.got.length) return reply(r, 416);
      s.got.addAll(body);
      if (s.got.length == int.parse(m[3]!)) {
        _sessions.remove(id);
        if (s.fail && s.dir.children.containsKey(s.name)) return reply(r, 409);
        final now = _write(s.dir, s.name, Uint8List.fromList(s.got));
        return replyJson(r, _json(now), status: 201);
      }
    }
    return replyJson(r, {
      'nextExpectedRanges': ['${s.got.length}-'],
    }, status: 202);
  }
}
