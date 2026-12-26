import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fow_compat.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _inflate(Uint8List b) =>
    Uint8List.fromList(const ZLibDecoder().decodeBytes(b));

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

void main() {
  test('文件名与瓦片号双向对应，且只认能原样编码回去的名字', () {
    for (final id in [0, 7, 42, 511, 512, 100000, 512 * 512 - 1]) {
      final name = tileIdToFilename(id);
      final back = filenameToTile(name);
      expect(back, isNotNull, reason: '$id → $name');
      expect((back!.id, back.x, back.y), (id, id % 512, id ~/ 512));
    }
    final name = tileIdToFilename(103 * 512 + 402);
    // 前 4 位、末 2 位是校验位，动任何一个都不再是瓦片文件。
    final flip = name[0] == 'a' ? 'b' : 'a';
    expect(filenameToTile('$flip${name.substring(1)}'), isNull);
    expect(filenameToTile('${name.substring(0, name.length - 1)}?'), isNull);
    expect(filenameToTile(name.substring(1)), isNull);
    expect(filenameToTile(''), isNull);
    expect(filenameToTile('readme.txt'), isNull);
    expect(filenameToTile('.ej_index.json'), isNull);
  });

  test('云盘的冲突副本认作同一个瓦片', () {
    final name = tileIdToFilename(12345);
    expect(fowTileNameOf('Sync/$name'), name);
    expect(fowTileNameOf(r'C:\FoW\Sync\' '$name'), name);
    expect(fowTileNameOf('$name 2'), name);
    expect(fowTileNameOf('$name (1)'), name);
    expect(fowTileNameOf('Sync/.DS_Store'), isNull);
  });

  test('块尾 3 字节 = 地区码 + 2×亮格数+1，地区码原样带回', () {
    final one = Uint8List(512)..[0] = 0x81; // 2 格
    final full = Uint8List(512)..fillRange(0, 512, 0xFF); // 4096 格
    // "CN"：'C'-'?'=4，'N'-'?'=15。
    const cn = (4 << 5) | 15;
    final file = buildFowTile(402, 103, {(3, 5): one, (127, 127): full},
        regions: {(3, 5): cn});
    expect(file.sublist(0, 2), [0x78, 0x5e], reason: 'zlib 头与真实文件相同');
    final raw = _inflate(file);
    expect(raw.length, 32768 + 2 * 515);
    int extra(int i) {
      final o = 32768 + i * 515 + 512;
      return (raw[o] << 16) | (raw[o + 1] << 8) | raw[o + 2];
    }

    expect(extra(0), (cn << 14) | (2 * 2 + 1));
    expect(extra(1), 2 * 4096 + 1);
    // 索引从 1 起，按行优先排。
    final head = ByteData.sublistView(raw, 0, 32768);
    expect(head.getUint16((5 * 128 + 3) * 2, Endian.little), 1);
    expect(head.getUint16((127 * 128 + 127) * 2, Endian.little), 2);

    final tile = parseFowTile(tileIdToFilename(103 * 512 + 402), file);
    expect((tile.tileX, tile.tileY), (402, 103));
    expect(tile.blocks.map((b) => (b.bx, b.by, b.region)).toList(),
        [(3, 5, cn), (127, 127, kFowUnknownRegion)]);
    expect(tile.blocks.first.bitmap, one);
  });

  test('空块不写进文件，全空的瓦片不产出文件', () {
    final cells = FogCells()..add(8192 * 3 + 5, 8192 * 2 + 9);
    cells.addBlock(0, 0, Uint8List(512));
    final files = buildFowFiles(cells);
    expect(files.keys, [tileIdToFilename(2 * 512 + 3)]);
    final t = parseFowTile(files.keys.single, files.values.single);
    expect(t.blocks.length, 1);
  });

  test('截断的瓦片报错，绝不当成「没走过」', () {
    final name = tileIdToFilename(12345);
    final bits = Uint8List(512)..[9] = 1;
    final whole = _inflate(buildFowTile(12345 % 512, 12345 ~/ 512,
        {(0, 0): bits, (1, 0): bits, (2, 0): bits}));
    expect(() => parseFowTile(name, whole.sublist(0, 32768 + 515 * 2 + 100)),
        throwsFormatException);
    expect(() => parseFowTile(name, whole.sublist(0, 1000)),
        throwsFormatException);
    expect(parseFowTile(name, whole).blocks.length, 3);
  });

  final realZip = Platform.environment['FOW_SYNC_ZIP'] ?? '';
  test('真实 Sync.zip：导入再导出，每个文件解压后逐字节相同', () {
    final archive = ZipDecoder().decodeBytes(File(realZip).readAsBytesSync());
    final originals = <String, Uint8List>{
      for (final f in archive)
        if (f.isFile && fowTileNameOf(f.name) != null)
          fowTileNameOf(f.name)!: Uint8List.fromList(f.content as List<int>),
    };
    expect(originals.length, greaterThan(100));
    final parsed = parseFowInputs(
        [(name: 'Sync.zip', bytes: File(realZip).readAsBytesSync())]);
    expect(parsed.damaged, 0);
    expect(parsed.tiles, originals.length);
    final rebuilt = buildFowFiles(parsed.cells);
    expect(rebuilt.keys.toSet(), originals.keys.toSet());

    var reordered = 0;
    for (final MapEntry(key: name, value: bytes) in originals.entries) {
      final a = _inflate(bytes), b = _inflate(rebuilt[name]!);
      expect(b.length, a.length, reason: name);
      if (_same(a, b)) continue;
      // 世界迷雾后来追加的块排在文件末尾，不按位置排序：这种文件逐块比，515 字节
      // （位图 + 地区码 + 校验）都要一致。
      reordered++;
      final ha = ByteData.sublistView(a, 0, 32768);
      final hb = ByteData.sublistView(b, 0, 32768);
      for (var i = 0; i < 16384; i++) {
        final ia = ha.getUint16(i * 2, Endian.little);
        final ib = hb.getUint16(i * 2, Endian.little);
        expect(ia == 0, ib == 0, reason: '$name 块 $i');
        if (ia == 0) continue;
        expect(
            b.sublist(32768 + (ib - 1) * 515, 32768 + ib * 515),
            a.sublist(32768 + (ia - 1) * 515, 32768 + ia * 515),
            reason: '$name 块 $i');
      }
    }
    // ignore: avoid_print
    print('真实数据：${originals.length} 个瓦片，$reordered 个只有块的排列顺序不同，'
        '其余逐字节相同');
  }, skip: realZip.isEmpty ? '设置 FOW_SYNC_ZIP 指向真实 Sync.zip 后运行' : false);
}
