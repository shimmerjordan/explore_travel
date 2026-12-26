import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show CancelToken;

import '../webdav/dav_client.dart';
import '../webdav/webdav_service.dart' show WebDavService;
import 'sync_storage.dart';

/// WebDAV 目录当作同步存储。[root] 是服务器上的目录：自家云在
/// `/explore_journal/Sync`，与世界迷雾互通时指向它的 Sync 文件夹。
class WebdavSyncStorage implements SyncStorage {
  /// 自家云在服务器上的位置。
  static const defaultRoot = '/explore_journal/Sync';

  final DavClient? _client;
  final String root;
  WebdavSyncStorage(this._client, {this.root = defaultRoot});

  DavClient get _dav =>
      _client ?? (throw StateError(WebDavService.notReady));

  String _full(String rel) => rel.isEmpty ? root : '$root/$rel';

  @override
  String get id {
    final c = _dav;
    return 'webdav:${md5.convert('${c.base}|${c.user}|$root'.codeUnits)}';
  }

  @override
  Future<String> putSyncFile(String rel, List<int> bytes,
          {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken}) =>
      _dav.put(_full(rel), bytes,
          ifMatch: ifMatch, ifAbsent: ifAbsent, cancelToken: cancelToken);

  @override
  Future<SyncFile?> getSyncFile(String rel,
          {String? knownTag, CancelToken? cancelToken}) =>
      _dav.get(_full(rel), knownTag: knownTag, cancelToken: cancelToken);

  @override
  Future<void> deleteSyncFile(String rel, {CancelToken? cancelToken}) =>
      _dav.delete(_full(rel), cancelToken: cancelToken);

  @override
  Future<SyncListing?> listSyncDir(String dir,
      {String? cursor, CancelToken? cancelToken}) async {
    final entries = await _dav.list(_full(dir), cancelToken: cancelToken);
    return entries == null ? null : SyncListing(entries);
  }
}
