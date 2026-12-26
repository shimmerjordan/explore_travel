import 'dart:convert';
import 'dart:typed_data';

/// 给一张 JPEG 塞进手写的拍摄信息，测「位置读得出来」和「传出去的图里没有位置」。
/// [lat]/[lng] 是度分秒的分子分母对，直接写进文件，好测 0/0 这类坏数据。
Uint8List withExif(
  Uint8List jpeg, {
  int orientation = 1,
  String? taken,
  List<(int, int)>? lat,
  String latRef = 'N',
  List<(int, int)>? lng,
  String lngRef = 'E',
}) {
  final tiff = BytesBuilder()
    ..add(ascii.encode('II'))
    ..add(_u16(42))
    ..add(_u32(8));
  final exif = [if (taken != null) _Tag(0x9003, 2, ascii.encode('$taken\x00'))];
  final gps = [
    if (lat != null) ...[
      _Tag(1, 2, ascii.encode('$latRef\x00')),
      _Tag(2, 5, _rationals(lat)),
    ],
    if (lng != null) ...[
      _Tag(3, 2, ascii.encode('$lngRef\x00')),
      _Tag(4, 5, _rationals(lng)),
    ],
  ];
  // 主目录三条：方向、拍摄信息目录在哪、位置目录在哪。后两个目录紧跟其后。
  const root = 8, rootSize = 2 + 3 * 12 + 4;
  final exifBytes = _ifd(exif, root + rootSize);
  tiff
    ..add(_ifd([
      _Tag(0x0112, 3, _u16(orientation)),
      _Tag(0x8769, 4, _u32(root + rootSize)),
      _Tag(0x8825, 4, _u32(root + rootSize + exifBytes.length)),
    ], root))
    ..add(exifBytes)
    ..add(_ifd(gps, root + rootSize + exifBytes.length));
  final body = [...ascii.encode('Exif'), 0, 0, ...tiff.takeBytes()];
  return Uint8List.fromList([
    0xFF, 0xD8, 0xFF, 0xE1, (body.length + 2) >> 8, (body.length + 2) & 255, //
    ...body,
    ...jpeg.skip(2),
  ]);
}

class _Tag {
  _Tag(this.id, this.type, this.data);
  final int id, type;
  final List<int> data;
  int get count => data.length ~/ const {2: 1, 3: 2, 4: 4, 5: 8}[type]!;
}

List<int> _ifd(List<_Tag> tags, int offset) {
  final entries = BytesBuilder()..add(_u16(tags.length));
  final extra = BytesBuilder();
  final extraAt = offset + 2 + tags.length * 12 + 4;
  for (final t in tags) {
    entries
      ..add(_u16(t.id))
      ..add(_u16(t.type))
      ..add(_u32(t.count));
    if (t.data.length <= 4) {
      entries.add([...t.data, ...List.filled(4 - t.data.length, 0)]);
    } else {
      entries.add(_u32(extraAt + extra.length));
      extra.add(t.data);
    }
  }
  entries.add(_u32(0));
  return [...entries.takeBytes(), ...extra.takeBytes()];
}

List<int> _rationals(List<(int, int)> v) =>
    [for (final (n, d) in v) ...[..._u32(n), ..._u32(d)]];
List<int> _u16(int v) => [v & 255, v >> 8];
List<int> _u32(int v) =>
    [v & 255, v >> 8 & 255, v >> 16 & 255, v >> 24 & 255];
