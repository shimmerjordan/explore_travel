import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show CancelToken, DioException;

import 'onedrive_service.dart';
import 'sync_net.dart';
import 'sync_storage.dart';

/// OneDrive 里的一个文件夹当作同步存储。
///
/// 默认是应用专属文件夹下的 `Sync`；给了 [folderId] 就是那个文件夹（世界迷雾自己的
/// Sync，要整个网盘的权限才读得到）。
class OneDriveStorage implements SyncStorage {
  final OneDriveService _od;
  final String? folderId;
  OneDriveStorage(this._od, {this.folderId});

  /// 传文件内容用的地址自带授权，不经过 Graph，也不能把令牌带过去。
  final _net = SyncNet();

  /// Graph 不收更大的直接上传，超过就开上传会话分块传。
  static const _simplePutLimit = 4 << 20;

  /// 分块大小，Graph 要求是 320 KiB 的倍数。取小一点：弱网下断一次少重传一点。
  static const _chunk = 4 * 320 * 1024;

  /// 列目录时顺带拿到的下载地址。紧接着的下载就只要一个请求，不必再问一遍。
  final _links = <String, ({String tag, String url, int size, DateTime at})>{};
  static const _linkLife = Duration(minutes: 30);

  /// 从哪个目录里下载了几个没有现成地址的文件。
  final _misses = <String, int>{};
  static const _lookAhead = 8;

  static const _fields = r'$select=id,name,size,eTag,folder,parentReference,'
      '@microsoft.graph.downloadUrl';

  @override
  String get id => 'onedrive:'
      '${md5.convert('${_od.account ?? ''}|${folderId ?? ''}'.codeUnits)}';

  /// [rel] 在 Graph 里的地址，[tail] 是动作（`content`、`children`…）。
  String _at(String rel, [String tail = '']) {
    final base = folderId == null
        ? 'me/drive/special/approot'
        : 'me/drive/items/$folderId';
    final path = [
      if (folderId == null) 'Sync',
      ...rel.split('/').where((s) => s.isNotEmpty),
    ].map(Uri.encodeComponent).join('/');
    if (path.isEmpty) return tail.isEmpty ? base : '$base/$tail';
    return tail.isEmpty ? '$base:/$path' : '$base:/$path:/$tail';
  }

  // ── 写 ──

  static bool _conflicted(NetReply r) => r.status == 409 || r.status == 412;

  @override
  Future<String> putSyncFile(String rel, List<int> bytes,
      {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken}) async {
    _links.remove(rel);
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final condition = {
      if (ifMatch != null && ifMatch.isNotEmpty) 'If-Match': ifMatch,
    };
    if (data.length > _simplePutLimit) {
      return _putInChunks(rel, data, condition, ifAbsent, cancelToken);
    }
    final r = await _od.send(
        'PUT',
        '${_at(rel, 'content')}'
            '${ifAbsent ? '?@microsoft.graph.conflictBehavior=fail' : ''}',
        data: data,
        bytes: data.length,
        headers: condition,
        contentType: 'application/octet-stream',
        cancelToken: cancelToken);
    if (_conflicted(r)) throw SyncConflict(rel);
    r.expectOk();
    return '${r.map['eTag'] ?? ''}';
  }

  Future<String> _putInChunks(
      String rel,
      Uint8List data,
      Map<String, String> condition,
      bool ifAbsent,
      CancelToken? cancelToken) async {
    final open = await _od.send('POST', _at(rel, 'createUploadSession'),
        data: {
          'item': {
            '@microsoft.graph.conflictBehavior': ifAbsent ? 'fail' : 'replace',
          },
        },
        headers: condition,
        cancelToken: cancelToken);
    if (_conflicted(open)) throw SyncConflict(rel);
    final url = open.map['uploadUrl'] as String?;
    if (!open.ok || url == null) throw open.error;

    final total = data.length;
    var at = 0;
    var rejected = 0;
    while (true) {
      final end = math.min(at + _chunk, total);
      final part = Uint8List.sublistView(data, at, end);
      var r = await _net.send('PUT', url,
          data: part,
          bytes: part.length,
          headers: {'Content-Range': 'bytes $at-${end - 1}/$total'},
          contentType: 'application/octet-stream',
          cancelToken: cancelToken);
      if (r.status == 416 && ++rejected <= 3) {
        // 这一块其实已经收到了，只是上次的回执丢在路上。问它接下来要哪儿。
        r = await _net.send('GET', url, cancelToken: cancelToken);
      }
      if (_conflicted(r)) throw SyncConflict(rel);
      r.expectOk();
      final next = r.map['nextExpectedRanges'];
      if (next is! List || next.isEmpty) return '${r.map['eTag'] ?? ''}';
      at = int.parse('${next.first}'.split('-').first);
      if (at >= total) throw r.error;
    }
  }

  // ── 读 ──

  @override
  Future<SyncFile?> getSyncFile(String rel,
      {String? knownTag, CancelToken? cancelToken}) async {
    final link = _links.remove(rel);
    if (link != null &&
        link.tag != knownTag &&
        DateTime.now().difference(link.at) < _linkLife) {
      final r = await _net.send('GET', link.url,
          bytes: link.size, cancelToken: cancelToken);
      if (r.ok) return SyncFile(r.body, link.tag);
      // 地址失效了，按没有它的走法再来。
    }
    final meta = await _od.send('GET', '${_at(rel)}?$_fields',
        cancelToken: cancelToken);
    if (meta.status == 404) return null;
    meta.expectOk();
    final item = meta.map;
    final tag = '${item['eTag'] ?? ''}';
    if (tag.isNotEmpty && tag == knownTag) return SyncFile(null, tag);
    await _listAhead(rel, cancelToken);
    final size = (item['size'] as num?)?.toInt() ?? 0;
    final url = item['@microsoft.graph.downloadUrl'] as String?;
    if (url != null) {
      final r =
          await _net.send('GET', url, bytes: size, cancelToken: cancelToken);
      if (r.ok) return SyncFile(r.body, tag);
    }
    final r = await _od.send('GET', _at(rel, 'content'),
        bytes: size, cancelToken: cancelToken);
    if (r.status == 404) return null;
    r.expectOk();
    return SyncFile(r.body, tag);
  }

  /// 接连从同一个目录下载时把它列一遍：一个请求拿到两百个文件的下载地址，后面的每个少
  /// 一个来回。新设备头一次同步全靠它，慢网下能快一倍。
  Future<void> _listAhead(String rel, CancelToken? cancelToken) async {
    final cut = rel.lastIndexOf('/');
    if (cut < 0) return;
    final dir = rel.substring(0, cut);
    final misses = _misses[dir] = (_misses[dir] ?? 0) + 1;
    if (misses < _lookAhead) return;
    _misses.remove(dir);
    try {
      await listSyncDir(dir, cancelToken: cancelToken);
    } on DioException {
      // 只是少了条近路。
    }
  }

  @override
  Future<void> deleteSyncFile(String rel, {CancelToken? cancelToken}) async {
    _links.remove(rel);
    final r = await _od.send('DELETE', _at(rel), cancelToken: cancelToken);
    if (r.status != 404) r.expectOk();
  }

  // ── 列目录 ──

  @override
  Future<SyncListing?> listSyncDir(String dir,
      {String? cursor, CancelToken? cancelToken}) async {
    // 增量里混着更深各层的东西，只有知道自己是哪个文件夹才分得出来。
    final incremental = cursor != null && folderId != null && dir.isEmpty;
    if (incremental && cursor.isNotEmpty) {
      final changed = await _pages(cursor, dir, cancelToken);
      if (changed != null && !changed.deletions) {
        return SyncListing(changed.entries,
            complete: false, cursor: changed.delta);
      }
      // 起点过期了，或者有文件被删：增量里看不出删的是谁，整份重来。
    }
    // 先取起点再列目录：中间这一小会儿的改动会在下次重复报一遍，而不是漏掉。
    final start = incremental
        ? await _pages('${_at(dir, 'delta')}?token=latest', dir, cancelToken)
        : null;
    final all = await _pages(
        '${_at(dir, 'children')}?\$top=200&$_fields', dir, cancelToken,
        required: true);
    return all == null ? null : SyncListing(all.entries, cursor: start?.delta);
  }

  /// 顺着分页读完一份列表。读不了返回 null；[required] 时只有「文件夹不存在」返回
  /// null，别的失败照常抛出。
  Future<({List<SyncEntry> entries, String? delta, bool deletions})?> _pages(
      String first, String dir, CancelToken? cancelToken,
      {bool required = false}) async {
    final self = dir.isEmpty ? folderId : null;
    final entries = <SyncEntry>[];
    final now = DateTime.now();
    var deletions = false;
    String? next = first;
    String? delta;
    while (next != null) {
      final r = await _od.send('GET', next, cancelToken: cancelToken);
      if (!r.ok) {
        if (required && r.status != 404) throw r.error;
        return null;
      }
      final page = r.map;
      for (final item in ((page['value'] as List?) ?? const []).cast<Map>()) {
        if (item['deleted'] != null) deletions = true;
        final parent = (item['parentReference'] as Map?)?['id'];
        if (self != null &&
            (item['id'] == self || (parent != null && parent != self))) {
          continue;
        }
        final entry = SyncEntry('${item['name']}',
            size: (item['size'] as num?)?.toInt() ?? 0,
            tag: '${item['eTag'] ?? ''}',
            isDir: item['folder'] != null);
        entries.add(entry);
        final url = item['@microsoft.graph.downloadUrl'] as String?;
        if (url != null) {
          _links[dir.isEmpty ? entry.name : '$dir/${entry.name}'] =
              (tag: entry.tag, url: url, size: entry.size, at: now);
        }
      }
      next = page['@odata.nextLink'] as String?;
      delta = page['@odata.deltaLink'] as String? ?? delta;
    }
    return (entries: entries, delta: delta, deletions: deletions);
  }

  /// 世界迷雾自己的 Sync 文件夹，没有返回 null。它和我们的应用文件夹是邻居，都在
  /// 「应用」下面（那个文件夹的名字跟着账号语言变，所以从自己的位置往上找）。
  static Future<String?> findFogOfWorld(OneDriveService od,
      {CancelToken? cancelToken}) async {
    final own = await od.send(
        'GET', r'me/drive/special/approot?$select=id,parentReference',
        cancelToken: cancelToken);
    own.expectOk();
    final apps = (own.map['parentReference'] as Map?)?['id'];
    if (apps == null) return null;
    final r = await od.send('GET',
        'me/drive/items/$apps:/Fog%20of%20World/Sync?\$select=id',
        cancelToken: cancelToken);
    if (r.status == 403) {
      throw StateError('还没有读写世界迷雾文件夹的权限，请重新授权 OneDrive');
    }
    return r.map['id'] as String?;
  }
}
