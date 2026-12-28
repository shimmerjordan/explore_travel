import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../sync/local_folder_storage.dart';
import '../sync/sync_storage.dart';
import 'link_line.dart';

/// 车机上的中转文件夹，布局和云端一样：车机先把自己的内容摆进去，手机当它是云端来同步，
/// 手机放进来的车机再并回去。两边走的都是云同步那一套，断了能接着来，谁也盖不掉谁。
Future<LocalFolderStorage> linkRelay() async => LocalFolderStorage(
    p.join((await getApplicationSupportDirectory()).path, 'link_relay'));

/// 同步引擎的话是照着云同步说的。到了这里，「云端」是车机上的中转文件夹，「这台设备」要说清
/// 是哪一台：车机上出的错，得到手机上去看。
String linkWords(String text, {required String cloud, required String here}) =>
    text
        .replaceAll('。云端的没有动', '')
        .replaceAll('云端', cloud)
        .replaceAll(RegExp('这台设备|本机'), here);

/// 手机这一侧看到的那个文件夹。
class LinkStorage implements SyncStorage {
  LinkStorage(this._line, String carId) : id = idOf(carId);

  final LinkLine _line;

  @override
  final String id;
  static String idOf(String carId) => 'link:$carId';

  /// 改动过那个文件夹，车机得再收一遍。
  bool touched = false;

  @override
  Future<String> putSyncFile(String rel, List<int> bytes,
      {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken}) async {
    touched = true;
    final r = await _line.ask('file.put',
        args: {
          'rel': rel,
          if (ifMatch != null) 'match': ifMatch,
          if (ifAbsent) 'absent': true,
        },
        body: bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
        cancel: cancelToken);
    return r.head['tag'] as String;
  }

  @override
  Future<SyncFile?> getSyncFile(String rel,
      {String? knownTag, CancelToken? cancelToken}) async {
    final r = await _line.ask('file.get',
        args: {'rel': rel, if (knownTag != null) 'known': knownTag},
        cancel: cancelToken);
    final tag = r.head['tag'];
    return tag is String ? SyncFile(r.body, tag) : null;
  }

  @override
  Future<void> deleteSyncFile(String rel, {CancelToken? cancelToken}) async {
    touched = true;
    await _line.ask('file.del', args: {'rel': rel}, cancel: cancelToken);
  }

  @override
  Future<SyncListing?> listSyncDir(String dir,
      {String? cursor, CancelToken? cancelToken}) async {
    final r = await _line
        .ask('file.list', args: {'rel': dir}, cancel: cancelToken);
    final body = r.body;
    if (body == null) return null;
    return SyncListing([
      for (final e in jsonDecode(utf8.decode(body)) as List)
        SyncEntry(e[0] as String,
            size: e[1] as int, tag: e[2] as String, isDir: e[3] == true),
    ]);
  }
}

/// 车机这一侧替手机读写 [relay]；不是这几件事返回 null。
Future<LinkReply?> serveRelay(LinkAsk ask, SyncStorage relay) async {
  final rel = ask.args['rel'];
  switch (ask.what) {
    case 'file.put':
      final tag = await relay.putSyncFile(rel as String, ask.body!,
          ifMatch: ask.args['match'] as String?,
          ifAbsent: ask.args['absent'] == true);
      return (data: {'tag': tag}, body: null);
    case 'file.get':
      final f = await relay.getSyncFile(rel as String,
          knownTag: ask.args['known'] as String?);
      final bytes = f?.bytes;
      return (data: {if (f != null) 'tag': f.tag}, body: bytes);
    case 'file.del':
      await relay.deleteSyncFile(rel as String);
      return (data: const <String, Object?>{}, body: null);
    case 'file.list':
      final all = await relay.listSyncDir(rel as String);
      return (
        data: const <String, Object?>{},
        body: all == null
            ? null
            : utf8.encode(jsonEncode([
                for (final e in all.entries) [e.name, e.size, e.tag, e.isDir],
              ])),
      );
  }
  return null;
}
