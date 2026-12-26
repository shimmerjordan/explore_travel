import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;

/// 远端的一个文件。
class SyncFile {
  /// null = 远端还是 `knownTag` 那个版本，没有重新下载。
  final Uint8List? bytes;

  /// 版本标签，原样带回去就能做条件写。服务器不提供时为空串。
  final String tag;
  const SyncFile(this.bytes, this.tag);
}

/// 目录里的一项。
class SyncEntry {
  final String name;
  final int size;
  final String tag;
  final bool isDir;
  const SyncEntry(this.name,
      {this.size = 0, this.tag = '', this.isDir = false});
}

/// 列目录的结果。
class SyncListing {
  final List<SyncEntry> entries;

  /// true = [entries] 就是目录的全部内容；false = 只有上次之后新增和改过的几项。
  /// 期间有文件被删时，实现直接给全部内容，不单独报「删了谁」。
  final bool complete;

  /// 下次只问「变了什么」的起点；存储不支持时为 null。
  final String? cursor;
  const SyncListing(this.entries, {this.complete = true, this.cursor});
}

/// 条件写没通过：远端已经不是调用方看到的那个版本，要重新读一遍再合并。
class SyncConflict extends StateError {
  SyncConflict(String rel) : super('云端的 $rel 刚被另一台设备改过');
}

/// 同步用的字节存储：OneDrive / WebDAV / 本地文件夹。
///
/// 文件用同步根目录下的相对路径寻址（`meta.zip`、`fow/<图层>/<瓦片>`）。约定：
///   * 读不存在的文件返回 null，不抛；
///   * 删除不存在的文件算成功；[deleteSyncFile] 给目录就整个删掉；
///   * 写入要么完整生效要么不生效，父目录自动创建；
///   * 弱网下的超时、断连、限流由实现自己重试，抛出来的都是真的没办法了。
abstract class SyncStorage {
  /// 这个位置的稳定标识（哪个账号的哪个目录）。本机的同步进度按它分开记，换账号、
  /// 换服务器之后不会拿旧进度去判断新地方。
  String get id;

  /// 上传，返回新的版本标签（服务器不告诉时为空串）。
  ///
  /// [ifMatch] 只在远端还是这个版本时才写，[ifAbsent] 只在远端没有这个文件时才写，
  /// 条件不满足抛 [SyncConflict]。有些服务器不认条件写，所以它只是把两台设备同时写
  /// 的窗口缩小，调用方不能拿它当唯一的防线。
  Future<String> putSyncFile(String rel, List<int> bytes,
      {String? ifMatch, bool ifAbsent = false, CancelToken? cancelToken});

  /// 下载；不存在返回 null。[knownTag] 与远端相同则只回标签、不传内容。
  Future<SyncFile?> getSyncFile(String rel,
      {String? knownTag, CancelToken? cancelToken});

  Future<void> deleteSyncFile(String rel, {CancelToken? cancelToken});

  /// 列出目录（空串 = 同步根目录），只看一层；目录不存在返回 null。
  ///
  /// 想以后只问「变了什么」就传 [cursor]：头一次传空串，之后传上次返回的那个；
  /// 失效了由实现自己退回整份列出。不关心就不传，省一次请求。
  Future<SyncListing?> listSyncDir(String dir,
      {String? cursor, CancelToken? cancelToken});
}

/// [AppSettings.syncBackend] 的取值：云同步传到哪儿。存的是字符串，认不出的当作 OneDrive。
abstract final class SyncBackend {
  static const onedrive = 'onedrive';
  static const webdav = 'webdav';
}
