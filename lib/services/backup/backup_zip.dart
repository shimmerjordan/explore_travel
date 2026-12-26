import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart' show compute, debugPrint;

/// zip 里的一份份内容：路径 → 解压好的字节，取到哪份才解压哪份，用完不留。
///
/// 整个读进内存再全解开，几百兆的备份要占好几倍的内存，车机上系统会直接把应用关掉。
/// 给了文件路径就只读目录，内容随用随从盘上取。要遍历时用 [keys]：遍历 `entries` 会把
/// 每一份都解开。
class ZipEntries extends UnmodifiableMapBase<String, List<int>> {
  ZipEntries._(Archive archive, [this._file, this.path])
      : _files = {
          for (final f in archive.files)
            if (f.isFile) f.name: f,
        };

  factory ZipEntries.bytes(Uint8List bytes) {
    _check(Uint8List.sublistView(bytes, max(0, bytes.length - _tail)));
    return ZipEntries._(_open(InputStream(bytes)));
  }

  /// 用完要 [close]。
  factory ZipEntries.file(String path) {
    final raw = File(path).openSync();
    try {
      raw.setPositionSync(max(0, raw.lengthSync() - _tail));
      _check(raw.readSync(_tail));
    } finally {
      raw.closeSync();
    }
    final file = InputFileStream(path);
    try {
      return ZipEntries._(_open(file), file, path);
    } catch (_) {
      file.closeSync();
      rethrow;
    }
  }

  final Map<String, ArchiveFile> _files;
  final InputFileStream? _file;

  /// 在盘上的位置；网页版整个在内存里，没有。
  final String? path;

  /// 目录的结尾最多离文件末尾这么远（后面只能跟一段注释）。
  static const _tail = 22 + 0xFFFF;

  /// 没下载完的 zip 缺了末尾的目录。解压库会从头到尾一个字节一个字节地找它，大文件要
  /// 找上几个小时，所以先自己看一眼。
  static void _check(Uint8List end) {
    for (var i = end.length - 22; i >= 0; i--) {
      if (end[i] == 0x50 &&
          end[i + 1] == 0x4B &&
          end[i + 2] == 5 &&
          end[i + 3] == 6) {
        return;
      }
    }
    throw StateError(_broken);
  }

  static const _broken = '这个文件不完整，可能没有传完，重新拷一份再试';

  static Archive _open(InputStreamBase from) {
    try {
      return ZipDecoder().decodeBuffer(from);
    } catch (e) {
      debugPrint('[backup] 读不出 zip 的目录: $e');
      throw StateError(_broken);
    }
  }

  void close() => _file?.closeSync();

  @override
  Iterable<String> get keys => _files.keys;

  @override
  bool containsKey(Object? key) => _files.containsKey(key);

  /// 内容坏了（解不开、和目录里记的校验对不上）就抛，免得把乱码当成数据导进去。
  ///
  /// 不用 `ArchiveFile.content`：它解过一次就把整份留在内存里，清掉再取，给出来的又是
  /// 没解压的原样。
  @override
  List<int>? operator [](Object? key) {
    final f = _files[key];
    if (f == null) return null;
    final raw = f.rawContent!.toUint8List();
    final bytes = switch (f.compressionType) {
      ArchiveFile.STORE => raw,
      ArchiveFile.DEFLATE => inflateBuffer(raw)!,
      _ => throw StateError('$key 用了不支持的压缩方式'),
    };
    if (getCrc32(bytes) != f.crc32) throw StateError('$key 坏了');
    return bytes;
  }
}

/// 几份合在一起看，取到哪份才去那一份里拿；同名的以后面的为准。
class JoinedEntries extends UnmodifiableMapBase<String, List<int>> {
  JoinedEntries(Iterable<Map<String, List<int>>> parts)
      : _from = {
          for (final part in parts)
            for (final path in part.keys) path: part,
        };

  final Map<String, Map<String, List<int>>> _from;

  @override
  Iterable<String> get keys => _from.keys;

  @override
  bool containsKey(Object? key) => _from.containsKey(key);

  @override
  List<int>? operator [](Object? key) => _from[key]?[key];
}

/// [path] 这个 zip 里每一份都解得开，内容也对得上。
bool zipIntact(String path) {
  ZipEntries? zip;
  try {
    zip = ZipEntries.file(path);
    return zip.keys.every((k) => zip![k] != null);
  } catch (_) {
    return false;
  } finally {
    zip?.close();
  }
}

/// 一批一批往 zip 里写，写完的就放掉。压缩放在后台算，不卡界面。[add] 的 `pack` 为假时
/// 原样放进去：照片本来就压过，再压一遍白费功夫。
class ZipWriter {
  ZipWriter(String path) {
    _zip.create(path);
  }

  final _zip = ZipFileEncoder();

  Future<void> add(Map<String, List<int>> files, {bool pack = true}) async {
    if (!pack) {
      for (final MapEntry(key: path, value: bytes) in files.entries) {
        _zip.addArchiveFile(ArchiveFile.noCompress(path, bytes.length, bytes));
      }
      return;
    }
    for (final (path, size, crc, packed) in await compute(_pack, files)) {
      _zip.addArchiveFile(ArchiveFile(
          path, size, InputStream(packed), ArchiveFile.DEFLATE)
        ..crc32 = crc);
    }
  }

  void close() => _zip.closeSync();
}

List<(String, int, int, List<int>)> _pack(Map<String, List<int>> files) => [
      for (final MapEntry(key: path, value: bytes) in files.entries)
        (path, bytes.length, getCrc32(bytes), ZLibCodec(raw: true).encode(bytes)),
    ];
