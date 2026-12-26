import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_merge.dart';

/// 两台设备的同一片迷雾合到一起的规则：走过的取并集，少一格必须有擦除记录为证。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const tile = 210 * 512 + 400, bx = 400 * 128, by = 210 * 128;
  final key = FogCells.keyOf(bx, by);
  late AppDb db;
  setUp(() => db = AppDb.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  /// 一块里的第几格亮着。
  FogCells cells(Set<int> lit) {
    final out = FogCells();
    for (final i in lit) {
      out.add(bx * 64 + i, by * 64);
    }
    return out;
  }

  Uint8List mask(Set<int> lit) => cells(lit).blocks[key]!;
  Set<int> litOf(Uint8List? bits) => {
        if (bits != null)
          for (var i = 0; i < 64; i++)
            if (bits[i >> 3] & (0x80 >> (i & 7)) != 0) i,
      };

  Future<void> local(Set<int> lit, {Set<int> erased = const {}}) async {
    await FogEngine(db).mergeCells(cells(lit), 1);
    if (erased.isEmpty) return;
    await mergeFogErases(
        db, 1, {key: (mask: mask(erased), at: DateTime(2026, 3))});
  }

  Future<Set<int>> merge(Set<int> remote,
      {Set<int>? base, Map<int, FogEraseMark> remoteErases = const {}}) async {
    final m = await mergeFogTile(db,
        layerId: 1,
        tileId: tile,
        remote: cells(remote),
        base: base == null ? null : cells(base),
        remoteErases: remoteErases);
    final row = (await db.fogTilesForLayers([1], FogEngine.tileZoom))
        .where((r) => r.tileX == bx && r.tileY == by)
        .singleOrNull;
    expect(litOf(row?.bitmap), litOf(m.merged.blocks[key]),
        reason: '写进库里的就是返回的');
    return litOf(row?.bitmap);
  }

  Future<Set<int>> records() async => litOf(
      (await db.fogErasesForLayer(1)).singleOrNull?.mask);

  test('头一次同步只取并集，擦除记录也不拿来删', () async {
    await local({1, 2}, erased: {3});
    expect(await merge({2, 3, 4}), {1, 2, 3, 4});
  });

  test('以后逐格比：新走的都要，少了的有记录才去掉，没记录的补回来', () async {
    // 上次都有 1–6；本机少了 1、2（2 有记录），云端少了 3、4（4 有记录）。
    await local({3, 4, 5, 6, 7}, erased: {2, 4});
    expect(await merge({1, 2, 5, 6, 8}, base: {1, 2, 3, 4, 5, 6}),
        {1, 3, 5, 6, 7, 8});
  });

  test('擦完又走亮的，从记录里划掉；这次才从云端来、对方又说擦过的先留着', () async {
    await local({1}, erased: {1, 2, 3});
    // 云端 2 是新走的；3 也亮着，可云端的记录说它擦过 —— 对方的迷雾还没传完。
    await merge({2, 3},
        base: const {}, remoteErases: {key: (mask: mask({3}), at: DateTime(2026, 4))});
    expect(await records(), {3});
  });

  test('擦除记录：一边划掉的另一边也划掉，除非那边后来又擦过', () async {
    final march = DateTime(2026, 3), april = DateTime(2026, 4);
    FogEraseMark at(Set<int> lit, DateTime t) => (mask: mask(lit), at: t);
    await mergeFogErases(db, 1, {key: at({1, 2}, march)});
    // 对方又走过 1，划掉了；本机没再擦过。
    await mergeFogErases(db, 1, {key: at({2}, march)},
        base: {key: at({1, 2}, march)});
    expect(await records(), {2});
    // 对方四月又擦了 2，本机这边划掉 2 不算数。
    await mergeFogErases(db, 1, const {}, base: {key: at({2}, march)});
    expect(await records(), isEmpty);
    await mergeFogErases(db, 1, {key: at({2}, april)},
        base: {key: at({2}, march)});
    expect(await records(), {2});
  });
}
