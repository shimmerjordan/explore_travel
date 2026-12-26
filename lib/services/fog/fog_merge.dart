import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show md5;
import 'package:drift/drift.dart';

import '../../data/db/database.dart';
import 'fog_cells.dart';
import 'fog_engine.dart';
import 'fow_compat.dart';

/// 迷雾合并：云同步、备份导入共用同一套规则。
///
/// 走过的格子永远取并集；**少一格必须有擦除记录为证**。某一边缺了格子却没有对应的擦除
/// 记录，只会是上传到一半断了、被另一台设备盖掉、旧版 App 重写过这类意外，一律补回来。
/// 宁可让擦掉的格子在罕见的冲突里重新亮起，也不误删走过的路。

/// 一个块的擦除记录：扫过哪些格子、最近一次是什么时候。
typedef FogEraseMark = ({Uint8List mask, DateTime at});

/// 一个瓦片合并并写库之后的样子。
class FogMergeResult {
  /// 合并后的内容，也就是本机现在的内容。
  final FogCells merged;

  /// 改写了多少块。
  final int changed;

  /// 写完之后这个瓦片的记号，见 [fogSignatures]。
  final String signature;
  const FogMergeResult(this.merged, this.changed, this.signature);
}

int fogTileOf(int blockX, int blockY) =>
    (blockY ~/ FogCells.tileBlocks) * 512 + blockX ~/ FogCells.tileBlocks;

/// 迷雾内容的指纹，与块的存放顺序、压缩方式都无关，空块不计。
String fogFingerprint(FogCells cells) {
  final keys = [
    for (final e in cells.blocks.entries)
      if (!_isEmpty(e.value)) e.key,
  ]..sort();
  const stride = 4 + FogCells.blockBytes;
  final buf = Uint8List(keys.length * stride);
  final view = ByteData.sublistView(buf);
  for (var i = 0; i < keys.length; i++) {
    view.setUint32(i * stride, keys[i]);
    buf.setRange(i * stride + 4, (i + 1) * stride, cells.blocks[keys[i]]!);
  }
  return md5.convert(buf).toString().substring(0, 16);
}

/// 编成一个世界迷雾瓦片文件；没有亮格时是一个合法的空瓦片。
Uint8List encodeFogTile(int tileId, FogCells cells) =>
    buildFowTile(tileId % 512, tileId ~/ 512, {
      for (final MapEntry(:key, :value) in cells.blocks.entries)
        (FogCells.blockXOf(key) % 128, FogCells.blockYOf(key) % 128): value,
    });

// ─── 哪些瓦片自上次之后变过 ───────────────────────────────────────────────

const _signatureColumns = 'COUNT(*) AS n, SUM(rowid) AS r, '
    'SUM(updated_at) AS u, MAX(updated_at) AS m';

/// 行数、行号和、时间和。每次改写一个块都是换一行，行号与时间总有一个会变。唯一的例外
/// 是同一秒里又改了一次最后插入的那一行，所以当前这一秒内动过的瓦片不给记号，下次照样
/// 会去比内容。
String _signature(QueryRow r) {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  if (r.read<int>('n') == 0) return 'none';
  if (r.read<int>('m') >= now) return '';
  return '${r.read<int>('n')}.${r.read<int>('r')}.${r.read<int>('u')}';
}

/// 每个图层每个瓦片的记号：`(图层 id, 瓦片号) → 记号`。与上次记下的相同就说明没动过，
/// 不用读位图；空串表示说不准。
Future<Map<(int, int), String>> fogSignatures(AppDb db) async {
  final rows = await db
      .customSelect('SELECT layer_id AS l, '
          '(tile_y >> 7) * 512 + (tile_x >> 7) AS t, $_signatureColumns '
          'FROM fog_tiles WHERE zoom = ${FogEngine.tileZoom} GROUP BY 1, 2')
      .get();
  return {
    for (final r in rows) (r.read<int>('l'), r.read<int>('t')): _signature(r),
  };
}

/// [fogSignatures] 里的一项。
Future<String> fogSignature(AppDb db, int layerId, int tileId) async {
  final x = tileId % 512 * 128, y = tileId ~/ 512 * 128;
  return _signature(await db.customSelect(
      'SELECT $_signatureColumns FROM fog_tiles '
      'WHERE layer_id = ? AND zoom = ${FogEngine.tileZoom} '
      'AND tile_x BETWEEN ? AND ? AND tile_y BETWEEN ? AND ?',
      variables: [
        for (final v in [layerId, x, x + 127, y, y + 127]) Variable.withInt(v),
      ]).getSingle());
}

// ─── 合并 ─────────────────────────────────────────────────────────────────

/// 把云端（或备份里）的一个瓦片 [remote] 并进本机图层，在一个事务里完成。
///
/// [base] 是两边上次同步时共同的内容，有它就能逐格算清谁新增、谁少了。没有它（头一次
/// 同步）就只取并集：擦除记录每块只有一个时间，按它去删会误伤后来又走过的格子。
///
/// 例外是导入备份和旧布局的云端，[remoteTime] 给得出对方每一块最后改动的时间，可以按
/// 先后判断：对方的擦除 [remoteErases] 晚于本机这一块最后一次改动才生效，本机的擦除晚于
/// 对方的内容才生效，时间不明的不生效。
///
/// [commit] 在同一个事务里执行，用来落同步进度：迷雾写进去了进度却没记上，或者反过来，
/// 都不会发生。
Future<FogMergeResult> mergeFogTile(
  AppDb db, {
  required int layerId,
  required int tileId,
  required FogCells remote,
  FogCells? base,
  Map<int, FogEraseMark> remoteErases = const {},
  DateTime? Function(int blockKey)? remoteTime,
  Future<void> Function(FogMergeResult result)? commit,
}) =>
    db.transaction(() async {
      final x = tileId % 512 * 128, y = tileId ~/ 512 * 128;
      final local = {
        for (final r in await db.fogTilesInRange(
            [layerId], FogEngine.tileZoom, x, x + 127, y, y + 127))
          FogCells.keyOf(r.tileX, r.tileY): r,
      };
      final erased = {
        for (final e in await (db.select(db.fogErases)
              ..where((e) =>
                  e.layerId.equals(layerId) &
                  e.zoom.equals(FogEngine.tileZoom) &
                  e.tileX.isBetweenValues(x, x + 127) &
                  e.tileY.isBetweenValues(y, y + 127)))
            .get())
          FogCells.keyOf(e.tileX, e.tileY): e,
      };

      final merged = FogCells();
      final writes = <FogTilesCompanion>[];
      final gone = <int, Uint8List>{};
      final now = DateTime.now();
      for (final key in {
        ...local.keys,
        ...remote.blocks.keys,
        if (base != null) ...base.blocks.keys,
      }) {
        final row = local[key];
        final l = row == null ? _dark : _fit(row.bitmap);
        final r = remote.blocks[key] ?? _dark;
        final b = base?.blocks[key] ?? _dark;
        final erase = erased[key], cut = remoteErases[key];
        final e = erase == null ? _dark : _fit(erase.mask);
        final Uint8List out;
        if (base != null) {
          out = Uint8List(FogCells.blockBytes);
          for (var i = 0; i < out.length; i++) {
            final gone = b[i] & e[i] & ~(l[i] & r[i]);
            out[i] = (l[i] | r[i]) & ~gone;
          }
        } else if (remoteTime == null) {
          out = _union(l, r);
        } else {
          final mine = row != null && cut != null && cut.at.isAfter(row.updatedAt)
              ? _minus(l, cut.mask)
              : l;
          final at = remoteTime(key);
          final theirs = at != null && erase != null && erase.erasedAt.isAfter(at)
              ? _minus(r, e)
              : r;
          out = _union(mine, theirs);
        }
        if (erase != null) {
          // 擦过之后又走亮的，就不算擦掉了。两种不能划，多半是别的设备刚擦、迷雾还没
          // 传完，划掉就没了证据：上次就亮着的；这次才从云端来、云端的记录又说擦过的。
          final unsure =
              cut == null || remoteTime != null ? _dark : _minus(cut.mask, l);
          await _unmark(db, erase, _minus(out, _union(b, unsure)));
        }
        if (!_isEmpty(out)) merged.blocks[key] = out;
        if (_same(out, l)) continue;
        final lost = _minus(l, out);
        if (!_isEmpty(lost)) gone[key] = lost;
        writes.add(FogTilesCompanion.insert(
          tileX: FogCells.blockXOf(key),
          tileY: FogCells.blockYOf(key),
          zoom: FogEngine.tileZoom,
          layerId: layerId,
          bitmap: out,
          // 本机没有的块沿用对方的时间，别让一份旧备份看起来是刚走的。
          updatedAt: (row == null ? remoteTime?.call(key) : null) ?? now,
        ));
      }
      if (writes.isNotEmpty) await db.batchUpsertFogTiles(writes);
      await FogEngine.noteErased(db, gone);

      final result = FogMergeResult(
          merged, writes.length, await fogSignature(db, layerId, tileId));
      await commit?.call(result);
      return result;
    });

/// 把不知道来龙去脉的一整层迷雾（备份、旧布局的云端）并进图层，返回改写的块数。
Future<int> mergeFogLayer(
  AppDb db, {
  required int layerId,
  required FogCells remote,
  Map<int, FogEraseMark> remoteErases = const {},
  DateTime? Function(int blockKey)? remoteTime,
}) async {
  final tiles = remote.keysByTile();
  // 整块擦空之后对方根本不会带这个块，只有擦除记录说得清。
  for (final key in remoteErases.keys) {
    tiles.putIfAbsent(
        fogTileOf(FogCells.blockXOf(key), FogCells.blockYOf(key)), () => []);
  }
  var changed = 0;
  for (final MapEntry(key: tileId, value: keys) in tiles.entries) {
    final result = await mergeFogTile(
      db,
      layerId: layerId,
      tileId: tileId,
      remote: FogCells()
        ..blocks.addAll({for (final k in keys) k: remote.blocks[k]!}),
      remoteErases: remoteErases,
      remoteTime: remoteTime,
    );
    changed += result.changed;
  }
  return changed;
}

/// 让图层的迷雾变得和 [cells] 一模一样，返回新点亮和去掉的格子数。
///
/// 去掉的都记成擦掉的：不留证据的话，下次云同步会当成意外给补回来。
Future<({int added, int removed})> replaceFogLayer(
        AppDb db, int layerId, FogCells cells) =>
    db.transaction(() async {
      final now = DateTime.now();
      final own = FogCells();
      for (final r in await db.fogTilesForLayers([layerId], FogEngine.tileZoom)) {
        own.addBlock(r.tileX, r.tileY, r.bitmap);
      }
      final extra = own.minus(cells);
      final marks = {
        for (final e in await db.fogErasesForLayer(layerId))
          FogCells.keyOf(e.tileX, e.tileY): e.mask,
      };
      await db.batch((batch) {
        for (final MapEntry(:key, value: gone) in extra.blocks.entries) {
          final x = FogCells.blockXOf(key), y = FogCells.blockYOf(key);
          batch.insert(
              db.fogErases,
              FogErasesCompanion.insert(
                tileX: x,
                tileY: y,
                zoom: FogEngine.tileZoom,
                layerId: layerId,
                mask: _union(gone, _fit(marks[key] ?? _dark)),
                erasedAt: now,
              ),
              mode: InsertMode.insertOrReplace);
          batch.insert(
              db.fogTiles,
              FogTilesCompanion.insert(
                tileX: x,
                tileY: y,
                zoom: FogEngine.tileZoom,
                layerId: layerId,
                bitmap: _minus(own.blocks[key]!, gone),
                updatedAt: now,
              ),
              mode: InsertMode.insertOrReplace);
        }
      });
      await FogEngine.noteErased(db, extra.blocks);
      final added = cells.minus(own).count;
      await FogEngine(db).mergeCells(cells, layerId);
      return (added: added, removed: extra.count);
    });

// ─── 擦除记录 ─────────────────────────────────────────────────────────────

/// 擦除记录保留多久。只要撑到每台设备都同步过一次就够了。
const kFogEraseLife = Duration(days: 180);

/// 从 [cells] 里去掉这个图层擦掉过的格子。
Future<void> minusErased(AppDb db, int layerId, FogCells cells) async {
  for (final e in await db.fogErasesForLayer(layerId)) {
    final key = FogCells.keyOf(e.tileX, e.tileY);
    final bits = cells.blocks[key];
    if (bits != null) cells.blocks[key] = _minus(bits, _fit(e.mask));
  }
}

/// 从本机的擦除记录里去掉现在亮着的格子：擦了又走过，就不算擦掉了。[known] 是上次同步时
/// 云端就有的记录，按图层 id，那些不动。
Future<void> dropRelitErases(
        AppDb db, Map<int, Map<int, FogEraseMark>> known) =>
    db.transaction(() async {
      final rows = await db
          .customSelect('SELECT e.*, t.bitmap FROM fog_erases e '
              'JOIN fog_tiles t USING (tile_x, tile_y, zoom, layer_id)')
          .get();
      for (final r in rows) {
        final erase = db.fogErases.map(r.data);
        final cloud =
            known[erase.layerId]?[FogCells.keyOf(erase.tileX, erase.tileY)];
        await _unmark(db, erase,
            _minus(_fit(r.read<Uint8List>('bitmap')), cloud?.mask ?? _dark));
      }
    });

/// 从一条擦除记录里划掉 [lit]。
Future<void> _unmark(AppDb db, FogErase erase, Uint8List lit) async {
  final old = _fit(erase.mask), mask = _minus(old, lit);
  if (_same(mask, old)) return;
  if (_isEmpty(mask)) {
    await db.delete(db.fogErases).delete(erase);
  } else {
    await db.update(db.fogErases).replace(erase.copyWith(mask: mask));
  }
}

/// 把对方的擦除记录并进本机，时间取较新的。只记账，不动迷雾。
///
/// [base] 是上次同步时对方的记录：里面有、现在哪一边没有了的，是又走过、划掉了的，另一边
/// 也跟着划掉；除非另一边在那之后又擦过。
Future<void> mergeFogErases(
    AppDb db, int layerId, Map<int, FogEraseMark> marks,
    {Map<int, FogEraseMark> base = const {}}) async {
  if (marks.isEmpty && base.isEmpty) return;
  await db.transaction(() async {
    final mine = {
      for (final e in await db.fogErasesForLayer(layerId))
        FogCells.keyOf(e.tileX, e.tileY): e,
    };
    for (final key in {...marks.keys, ...base.keys}) {
      final row = mine[key], theirs = marks[key];
      final own = row == null ? null : (mask: _fit(row.mask), at: row.erasedAt);
      final both = own == null || theirs == null
          ? own ?? theirs
          : _join(own, theirs);
      if (both == null) continue;
      final was = base[key];
      Uint8List kept(FogEraseMark? side) => side == null
          ? _dark
          : was == null || side.at.isAfter(was.at)
              ? side.mask
              : _minus(side.mask, was.mask);
      final l = own?.mask ?? _dark, r = theirs?.mask ?? _dark;
      final mask = _union(kept(own), kept(theirs));
      for (var i = 0; i < mask.length; i++) {
        mask[i] |= l[i] & r[i];
      }
      if (_isEmpty(mask)) {
        if (row != null) await db.delete(db.fogErases).delete(row);
        continue;
      }
      if (own != null &&
          _same(mask, own.mask) &&
          both.at.isAtSameMomentAs(own.at)) {
        continue;
      }
      await db.into(db.fogErases).insertOnConflictUpdate(
          FogErasesCompanion.insert(
        tileX: FogCells.blockXOf(key),
        tileY: FogCells.blockYOf(key),
        zoom: FogEngine.tileZoom,
        layerId: layerId,
        mask: mask,
        erasedAt: both.at,
      ));
    }
  });
}

FogEraseMark _join(FogEraseMark a, FogEraseMark b) =>
    (mask: _union(a.mask, b.mask), at: a.at.isAfter(b.at) ? a.at : b.at);

/// 归档里迷雾的两份附带数据：擦除记录，以及旧版才有的每块时间。
const kFogErasesPath = 'fog/erases.jsonl';
const kFogTimesPath = 'fog/index.json';

/// 本机的擦除记录，按图层 uuid 分组。太旧的顺手清掉。
Future<Map<String, Map<int, FogEraseMark>>> localFogErases(AppDb db) async {
  await db.gcFogErases(keep: kFogEraseLife);
  final uuids = {for (final l in await db.allLayers()) l.id: l.uuid};
  final out = <String, Map<int, FogEraseMark>>{};
  for (final e in await db.allFogErases()) {
    final uuid = uuids[e.layerId] ?? '';
    if (uuid.isEmpty || e.zoom != FogEngine.tileZoom) continue;
    (out[uuid] ??= {})[FogCells.keyOf(e.tileX, e.tileY)] =
        (mask: _fit(e.mask), at: e.erasedAt);
  }
  return out;
}

/// 编成归档里的擦除记录，每行一块。顺序固定、时间写 UTC：内容相同的两台设备编出来的
/// 必须逐字节相同，否则会没完没了地互相重传。
String encodeFogErases(Map<String, Map<int, FogEraseMark>> byLayer) => [
      for (final layer in byLayer.keys.toList()..sort())
        for (final key in byLayer[layer]!.keys.toList()..sort())
          jsonEncode({
            'l': layer,
            'x': FogCells.blockXOf(key),
            'y': FogCells.blockYOf(key),
            'z': FogEngine.tileZoom,
            'mask': base64Encode(byLayer[layer]![key]!.mask),
            't': byLayer[layer]![key]!.at.toUtc().toIso8601String(),
          }),
    ].join('\n');

/// 解析归档里的擦除记录，按图层键分组。看不懂的行跳过。
Map<String, Map<int, FogEraseMark>> parseFogErases(String jsonl) {
  final out = <String, Map<int, FogEraseMark>>{};
  for (final line in jsonl.split('\n')) {
    if (line.trim().isEmpty) continue;
    try {
      final m = jsonDecode(line) as Map<String, dynamic>;
      final mask = base64Decode(m['mask'] as String);
      if (mask.length != FogCells.blockBytes || m['z'] != FogEngine.tileZoom) {
        continue;
      }
      final layer = out['${m['l']}'] ??= {};
      final key = FogCells.keyOf(m['x'] as int, m['y'] as int);
      final mark = (mask: mask, at: DateTime.parse(m['t'] as String));
      final prev = layer[key];
      layer[key] = prev == null ? mark : _join(prev, mark);
    } catch (_) {}
  }
  return out;
}

/// 旧版归档附带的「每个块最后一次改动的时间」，按图层键分组。两种旧格式都认。
Map<String, Map<int, DateTime>> parseFogTimes(String json) {
  final out = <String, Map<int, DateTime>>{};
  try {
    final decoded = jsonDecode(json);
    final v2 = decoded is Map;
    for (final e in (v2 ? decoded['blocks'] : decoded) as List) {
      final at = DateTime.tryParse('${e[v2 ? 't' : 'updatedAt']}');
      if (at == null) continue;
      final key = FogCells.keyOf((e[v2 ? 'x' : 'tileX'] as num).toInt(),
          (e[v2 ? 'y' : 'tileY'] as num).toInt());
      (out['${e[v2 ? 'l' : 'layerId']}'] ??= {})[key] = at;
    }
  } catch (_) {}
  return out;
}

// ─── 位图 ─────────────────────────────────────────────────────────────────

final Uint8List _dark = Uint8List(FogCells.blockBytes);

/// 早期版本从备份里原样收过长度不对的块，补齐了再算，别让一行坏数据卡死整个同步。
Uint8List _fit(Uint8List bits) => bits.length == FogCells.blockBytes
    ? bits
    : (Uint8List(FogCells.blockBytes)
      ..setAll(0, bits.take(FogCells.blockBytes)));

bool _isEmpty(Uint8List bits) {
  for (var i = 0; i < bits.length; i++) {
    if (bits[i] != 0) return false;
  }
  return true;
}

bool _same(Uint8List a, Uint8List b) {
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Uint8List _minus(Uint8List a, Uint8List b) => Uint8List.fromList(
    [for (var i = 0; i < a.length; i++) a[i] & ~b[i] & 0xFF]);

Uint8List _union(Uint8List a, Uint8List b) =>
    Uint8List.fromList([for (var i = 0; i < a.length; i++) a[i] | b[i]]);
