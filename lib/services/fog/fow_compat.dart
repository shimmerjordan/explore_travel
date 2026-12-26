import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'fog_cells.dart';
import 'fog_engine.dart';

/// 世界迷雾（Fog of World）文件格式：编解码与 Sync.zip 收发。
///
/// 一个瓦片一个文件，内容是 zlib 压缩的 `32768 字节索引 + N × 515 字节块`：
///   * 索引：128×128 个小端 u16，0 = 没有这个块，否则是从 1 起的块序号；
///   * 块：512 字节 64×64 位图（高位在左）+ 3 字节附加信息 —— 前 10 位是两个
///     5 位的地区码（'?' 起偏移，"??" 表示还没算过），后 14 位是
///     `2 × 亮格数 + 1`（用真实 Sync 数据逐块核对过，46009 块全部吻合）。

/// FOW file format constants.
const _mask1 = 'olhwjsktri';
const _mask2 = 'eizxdwknmo';
const _tileWidth = 128;
const _bitmapSize = 512;
const _blockSize = 515; // 512 bitmap + 3 extra bytes
const _headerLen = _tileWidth * _tileWidth; // 16384
const _headerSize = _headerLen * 2; // 32768 bytes

/// 地区码 "??"：还没算过。世界迷雾自己会在之后补上。
const int kFowUnknownRegion = 0;

/// Encode a tile ID into the FOW filename format.
String tileIdToFilename(int id) {
  final s = id.toString();
  final md5hex = crypto.md5.convert(utf8.encode(s)).toString();
  final prefix = md5hex.substring(0, 4);
  final body = s.split('').map((d) => _mask1[int.parse(d)]).join();
  final suffix = s.split('').map((d) => _mask2[int.parse(d)]).join();
  final tail = suffix.length > 2 ? suffix.substring(suffix.length - 2) : suffix;
  return '$prefix$body$tail';
}

/// Decode a FOW filename to tile ID and coordinates.
///
/// 只认能原样编码回去的名字：文件名的前 4 位和末 2 位是校验，对不上就不是瓦片
/// 文件（以前只解中段，任何碰巧由那 10 个字母拼成的名字都会被当成瓦片）。
({int id, int x, int y})? filenameToTile(String name) {
  if (name.length < 6 || name.length > 12) return null;
  final end = name.length == 6 ? 5 : name.length - 2;
  var id = 0;
  for (var i = 4; i < end; i++) {
    final d = _mask1.indexOf(name[i]);
    if (d < 0) return null;
    id = id * 10 + d;
  }
  if (id >= 512 * 512 || tileIdToFilename(id) != name) return null;
  return (id: id, x: id % 512, y: id ~/ 512);
}

/// 从路径或文件名里取出瓦片名。云盘在冲突时会留下「名字 2」「名字 (1)」这样的副本，
/// 里面可能有另一台设备的数据，按同一个瓦片并进来；不是瓦片文件返回 null。
String? fowTileNameOf(String path) {
  final base = path.split(RegExp(r'[/\\]')).last;
  final name = base.split(RegExp(r'[ (]')).first;
  return filenameToTile(name) == null ? null : name;
}

/// Parsed FOW block.
class FowBlock {
  final int bx, by;
  final Uint8List bitmap;

  /// 10 位地区码原值（0 = "??"）。回写世界迷雾的文件时原样带回去。
  final int region;
  FowBlock(this.bx, this.by, this.bitmap, this.region);
}

/// Parsed FOW tile.
class FowTile {
  final String filename;
  final int tileX, tileY;
  final List<FowBlock> blocks;

  /// 旧版 App 写的文件，里面是 50 m 画笔撑粗的迷雾，用之前要先还原成细线。
  ///
  /// 旧版把块尾的 3 字节留成 0；世界迷雾和现在的 App 一定写着亮格数，不可能是 0。所以
  /// 粗细由文件自己说明，不管它是从云端、备份还是手工拷来的。
  final bool fat;
  FowTile(this.filename, this.tileX, this.tileY, this.blocks,
      {this.fat = false});

  int get id => tileY * 512 + tileX;

  FogCells get cells {
    final out = FogCells();
    for (final b in blocks) {
      out.blocks[FogCells.keyOf(
          tileX * _tileWidth + b.bx, tileY * _tileWidth + b.by)] = b.bitmap;
    }
    return out;
  }
}

/// Parse a single FOW tile file (raw zlib-compressed bytes).
FowTile parseFowTile(String filename, Uint8List rawBytes) {
  final coords = filenameToTile(filename);
  if (coords == null) throw FormatException('Invalid FOW filename: $filename');

  Uint8List buf;
  try {
    final decoded = ZLibDecoder().decodeBytes(rawBytes);
    buf = decoded is Uint8List ? decoded : Uint8List.fromList(decoded);
  } catch (_) {
    buf = rawBytes;
  }

  if (buf.length < _headerSize) {
    throw FormatException('$filename: inflated size ${buf.length} < header $_headerSize');
  }

  final view = ByteData.sublistView(buf);
  final blocks = <FowBlock>[];
  var fat = false;
  for (int i = 0; i < _headerLen; i++) {
    final blockIdx = view.getUint16(i * 2, Endian.little);
    if (blockIdx == 0) continue;
    final start = _headerSize + (blockIdx - 1) * _blockSize;
    if (start + _blockSize > buf.length) {
      // 索引指到了文件外面：下载或写入中途断了。整个瓦片按损坏处理，绝不能当成
      // 「这些块没走过」继续往下用。
      throw FormatException('$filename: truncated');
    }
    final tail = start + _bitmapSize;
    final extra = (buf[tail] << 16) | (buf[tail + 1] << 8) | buf[tail + 2];
    if (extra == 0) fat = true;
    blocks.add(FowBlock(i % _tileWidth, i ~/ _tileWidth,
        buf.sublist(start, start + _bitmapSize), extra >> 14));
  }
  return FowTile(filename, coords.x, coords.y, blocks, fat: fat);
}

/// Build a FOW tile file (zlib-compressed bytes) from blocks. Empty blocks are
/// left out, exactly like Fog of World does.
///
/// [regions] 是各块的 10 位地区码（来自 [FowBlock.region]），缺省写 "??"。
Uint8List buildFowTile(int tileX, int tileY, Map<(int, int), Uint8List> blocks,
    {Map<(int, int), int> regions = const {}}) {
  final present = <((int, int), Uint8List, int)>[
    for (var by = 0; by < _tileWidth; by++)
      for (var bx = 0; bx < _tileWidth; bx++)
        if (blocks[(bx, by)] case final bitmap?)
          if (FogCells.popcount(bitmap) case final lit when lit > 0)
            ((bx, by), bitmap, lit),
  ];
  final raw = Uint8List(_headerSize + present.length * _blockSize);
  final header = ByteData.sublistView(raw, 0, _headerSize);
  var offset = _headerSize;
  for (var i = 0; i < present.length; i++) {
    final (pos, bitmap, lit) = present[i];
    header.setUint16((pos.$2 * _tileWidth + pos.$1) * 2, i + 1, Endian.little);
    raw.setRange(offset, offset + _bitmapSize, bitmap);
    final extra = ((regions[pos] ?? kFowUnknownRegion) << 14) | (lit * 2 + 1);
    raw[offset + _bitmapSize] = extra >> 16;
    raw[offset + _bitmapSize + 1] = (extra >> 8) & 0xFF;
    raw[offset + _bitmapSize + 2] = extra & 0xFF;
    offset += _blockSize;
  }
  return _deflate(raw);
}

/// 世界迷雾自己用的就是 5 级（标准 zlib 用 5 级重压真实 Sync 的 220 个文件，结果逐字节
/// 相同）。Dart 自带的 zlib 匹配策略略有不同，压缩结果不保证相同 —— 判断一个瓦片有没有
/// 变，必须比解压后的内容，不能比文件哈希。
Uint8List _deflate(Uint8List raw) {
  final out = kIsWeb
      ? const ZLibEncoder().encode(raw, level: 5)
      : ZLibCodec(level: 5).encode(raw);
  return out is Uint8List ? out : Uint8List.fromList(out);
}

/// 一批用户选中的文件解析出来的结果。
class FowInputs {
  final FogCells cells;

  /// 旧版 App 导出的粗迷雾，用之前要先整个还原成细线。
  final FogCells fat;

  /// 读到的瓦片文件数，以及其中坏掉（截断、解压失败）跳过的文件数。
  final int tiles;
  final int damaged;
  const FowInputs(this.cells, this.fat,
      {required this.tiles, required this.damaged});
}

/// 解析用户选中的文件：Sync.zip、快照 `.fwss`、或直接多选的瓦片文件，可以混着来。
///
/// zip 里按文件名认瓦片，放在哪个目录都行；`.fwss` 快照里 `Model/*/` 就是同样的
/// 瓦片文件。坏文件跳过并计数，不让一个坏瓦片毁掉整次导入。
///
/// 顶层纯函数，放在 `compute` 里跑：完整的 Sync 文件夹约 4.5 万块。
FowInputs parseFowInputs(List<({String name, Uint8List bytes})> inputs) {
  final cells = FogCells(), fat = FogCells();
  var tiles = 0, damaged = 0;
  void one(String path, Uint8List bytes) {
    final name = fowTileNameOf(path);
    if (name == null) return;
    tiles++;
    try {
      final tile = parseFowTile(name, bytes);
      (tile.fat ? fat : cells).addAll(tile.cells);
    } catch (_) {
      damaged++;
    }
  }

  for (final inp in inputs) {
    final b = inp.bytes;
    final isZip = b.length >= 4 && b[0] == 0x50 && b[1] == 0x4B;
    if (!isZip) {
      one(inp.name, b);
      continue;
    }
    for (final f in ZipDecoder().decodeBytes(b)) {
      if (!f.isFile) continue;
      if (fowTileNameOf(f.name) == null) continue;
      one(f.name, Uint8List.fromList(f.content as List<int>));
    }
  }
  return FowInputs(cells, fat, tiles: tiles, damaged: damaged);
}

/// 把 [cells] 编成世界迷雾的瓦片文件（文件名 → 内容）。没有亮格的瓦片不产出文件。
Map<String, Uint8List> buildFowFiles(FogCells cells) {
  final out = <String, Uint8List>{};
  for (final MapEntry(key: tileId, value: keys) in cells.keysByTile().entries) {
    final blocks = <(int, int), Uint8List>{
      for (final k in keys)
        if (FogCells.popcount(cells.blocks[k]!) > 0)
          (FogCells.blockXOf(k) % _tileWidth, FogCells.blockYOf(k) % _tileWidth):
              cells.blocks[k]!,
    };
    if (blocks.isEmpty) continue;
    out[tileIdToFilename(tileId)] =
        buildFowTile(tileId % 512, tileId ~/ 512, blocks);
  }
  return out;
}

/// 若干图层迷雾的并集。
Future<FogCells> fogCellsOfLayers(FogEngine engine, List<int> layerIds) async {
  final cells = FogCells();
  for (final t in await engine.db
      .fogTilesForLayers(layerIds, FogEngine.tileZoom)) {
    cells.addBlock(t.tileX, t.tileY, t.bitmap);
  }
  return cells;
}

/// Export fog data for [layerIds] as a Fog of World-compatible `Sync.zip`.
/// The layout mirrors a real FoW Sync.zip exactly — every tile is one
/// obfuscated-name file under a top-level `Sync/` folder — so the archive can
/// be dropped into Fog of World's cloud sync as-is, extracted into its "Sync"
/// folder, or re-imported here via [parseFowInputs]. Returns an empty list
/// when there's nothing explored to export.
Future<Uint8List> exportFowArchive({
  required FogEngine engine,
  required List<int> layerIds,
}) async =>
    compute(zipFowFiles, await fogCellsOfLayers(engine, layerIds));

/// 编码 + 打包，约 4.5 万块要几秒，放后台 isolate。
Uint8List zipFowFiles(FogCells cells) {
  final files = buildFowFiles(cells);
  if (files.isEmpty) return Uint8List(0);
  final archive = Archive();
  for (final MapEntry(:key, :value) in files.entries) {
    // 瓦片本身已经是 zlib 压缩过的，再压一遍只费时间。
    archive.addFile(ArchiveFile('Sync/$key', value.length, value)
      ..compress = false);
  }
  final encoded = ZipEncoder().encode(archive);
  return encoded == null ? Uint8List(0) : Uint8List.fromList(encoded);
}

// ─── 旧的云同步、备份还按块读写，等它们换掉再删 ───

typedef FowBlockImport = ({
  int tileX,
  int tileY,
  int blockX,
  int blockY,
  Uint8List bitmap,
});

bool looksLikeFowTileName(String name) => filenameToTile(name) != null;

List<FowBlockImport> fowBlocksFromFile(String filename, Uint8List bytes) {
  if (!looksLikeFowTileName(filename)) return const [];
  final tile = parseFowTile(filename, bytes);
  return [
    for (final b in tile.blocks)
      (
        tileX: tile.tileX,
        tileY: tile.tileY,
        blockX: b.bx,
        blockY: b.by,
        bitmap: b.bitmap,
      ),
  ];
}
