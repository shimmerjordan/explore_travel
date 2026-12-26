
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/playback/merged_trip_model.dart';
import 'package:flutter_test/flutter_test.dart';

/// 删图层、合并图层，以及别的设备删掉或并走一个图层之后，本机里面的东西怎么安置。
void main() {
  late AppDb db;
  late int home, trip, work;
  final monday = DateTime(2026, 6, 1, 9);
  final friday = DateTime(2026, 6, 5, 9);

  Future<int> layer(String name) => db.insertLayer(TrackLayersCompanion.insert(
      name: name, uuid: Value(name), colorValue: 1, createdAt: monday));

  Future<void> point(int layer, DateTime at) =>
      db.insertPoint(TrackPointsCompanion.insert(
          lat: 30, lng: 104, time: at, layerId: layer));

  Future<void> fog(int layer, int x, DateTime at) => db.batchUpsertFogTiles([
        FogTilesCompanion.insert(
            tileX: x,
            tileY: 7,
            zoom: 100,
            layerId: layer,
            bitmap: Uint8List(512)..[0] = 1,
            updatedAt: at),
      ]);

  Future<void> visit(int layer, DateTime at, {int status = 0}) =>
      db.insertVisits([
        VisitsCompanion.insert(
            layerId: layer,
            startedAt: at,
            endedAt: at.add(const Duration(hours: 1)),
            lat: 30,
            lng: 104,
            radius: 20,
            pointCount: 9,
            status: Value(status),
            createdAt: at),
      ]);

  Future<int> journal(int layer, {DateTime? edited}) =>
      db.insertJournal(JournalEntriesCompanion.insert(
          time: monday,
          lat: 30,
          lng: 104,
          title: '山里',
          layerId: layer,
          updatedAt: Value(edited)));

  /// 每个图层下面各有什么：`图层号 → 点/迷雾/擦除/到访/手账`。
  Future<Map<int, String>> contents() async {
    final out = <int, List<int>>{};
    for (final (i, t) in [
      'track_points',
      'fog_tiles',
      'fog_erases',
      'visits',
      'journal_entries',
    ].indexed) {
      for (final r in await db
          .customSelect('SELECT layer_id AS l, COUNT(*) AS n FROM $t GROUP BY 1')
          .get()) {
        (out[r.read<int>('l')] ??= [0, 0, 0, 0, 0])[i] = r.read<int>('n');
      }
    }
    return out.map((k, v) => MapEntry(k, v.join('/')));
  }

  /// 同步收到别的设备的删除记录：直接按 uuid 删图层行，收尾时跑一遍自愈。
  Future<int> receive(Map<String, DateTime> marks) async {
    await db.mergeTombstones([
      for (final MapEntry(key: uuid, value: at) in marks.entries)
        TombstonesCompanion.insert(
            tbl: 'track_layers', uuid: uuid, deletedAt: at),
    ]);
    await db.customUpdate('DELETE FROM track_layers WHERE uuid IN '
        "(SELECT uuid FROM tombstones WHERE tbl = 'track_layers')");
    return db.ensureLayersForContent();
  }

  Future<Set<String>> uuids() async =>
      {for (final l in await db.allLayers()) l.uuid};

  setUp(() async {
    db = AppDb.forTesting(NativeDatabase.memory());
    home = (await db.allLayers()).single.id;
    trip = await layer('trip');
    work = await layer('work');
    for (final at in [monday, friday]) {
      await point(trip, at);
      await fog(trip, at.day, at);
      await visit(trip, at);
    }
    await db.recordFogErase(1, 7, 100, trip, Uint8List(512)..[9] = 1);
    await point(work, monday);
    await point(home, monday);
  });
  tearDown(() => db.close());

  test('删图层：轨迹、迷雾、擦除和到访一起删，手账改归默认图层，重启不会复活', () async {
    final id = await journal(trip);
    await db.deleteLayer(trip);

    expect(await contents(), {home: '1/0/0/0/1', work: '1/0/0/0/0'});
    final kept = (await db.journalById(id))!;
    expect(kept.layerId, home);
    expect(kept.updatedAt, isNotNull, reason: '别的设备也要跟着改归属');
    expect(await db.ensureLayersForContent(), 0);
    expect(await uuids(), {kDefaultLayerUuid, 'work'});
  });

  test('默认图层每台设备都有，不给删', () async {
    await db.deleteLayer(home);
    expect(await uuids(), contains(kDefaultLayerUuid));
    expect((await contents())[home], '1/0/0/0/0');
    expect(await db.tombstonedUuids('track_layers'), isEmpty);
  });

  test('合并图层：到访和合并的行程跟着走', () async {
    await db.insertMergedTrip(MergedTripsCompanion.insert(
      name: '川西',
      segmentsJson: encodeTripSegments(const [
        TripSegment('trip', 1, 2),
        TripSegment('work', 3, 4),
        TripSegment(kDefaultLayerUuid, 5, 6),
      ]),
      createdAt: monday,
    ));
    await db.mergeLayers([trip], work);

    expect(await contents(), {home: '1/0/0/0/0', work: '3/2/0/2/0'});
    final t = (await db.allMergedTrips()).single;
    expect([for (final s in decodeTripSegments(t.segmentsJson)) s.layerUuid],
        ['work', 'work', kDefaultLayerUuid]);
    expect(t.updatedAt, isNotNull);
    expect(await db.ensureLayersForContent(), 0);
  });

  group('别的设备', () {
    final wednesday = DateTime(2026, 6, 3);

    test('删掉了图层：之前的一起删，之后走的归默认图层，手账留下', () async {
      final id = await journal(trip, edited: monday);
      expect(await receive({'trip': wednesday, 'trip>': wednesday}), 0);

      expect(await contents(), {home: '2/1/0/1/1', work: '1/0/0/0/0'});
      final j = (await db.journalById(id))!;
      expect(j.updatedAt, monday, reason: '盖上新时间会压过那边还没收到的修改');
      expect(await uuids(), {kDefaultLayerUuid, 'work'});
      expect(await db.ensureLayersForContent(), 0);
    });

    test('把图层并进了另一个：一样不少，也并进那一个', () async {
      expect(await receive({'trip': wednesday, 'trip>work': wednesday}), 0);
      expect(await contents(), {home: '1/0/0/0/0', work: '3/2/0/2/0'});
      // 至少记成合并的时候，才压得过目标图层里更早的擦除；之后走的不动。
      final times = [
        for (final f in await (db.select(db.fogTiles)
              ..orderBy([(f) => OrderingTerm.asc(f.tileX)]))
            .get())
          f.updatedAt,
      ];
      expect(times, [wednesday, friday]);
    });

    test('并进去的那个又被并走、删掉了，一路跟过去', () async {
      expect(
          await receive({
            'trip': monday,
            'trip>gone': monday,
            'gone': wednesday,
            'gone>work': wednesday,
          }),
          0);
      expect((await contents())[work], '3/2/0/2/0');
    });

    test('并进去之后连目标一起删了：之后走的归默认图层', () async {
      await receive({
        'trip': monday,
        'trip>work': monday,
        'work': wednesday,
        'work>': wednesday,
      });
      expect(await contents(), {home: '2/1/0/1/0'});
    });

    test('一台删、一台并：并走的算数，不丢东西', () async {
      await receive({
        'trip': friday,
        'trip>': friday,
        'trip>work': wednesday,
      });
      expect((await contents())[work], '3/2/0/2/0');
    });

    test('两台互相并成一个圈：归默认图层', () async {
      await receive({
        'trip': wednesday,
        'trip>work': wednesday,
        'work': wednesday,
        'work>trip': wednesday,
      });
      expect(await contents(), {home: '4/2/0/2/0'});
    });

    test('旧版本只说图层没了：分不清是删还是并，都留在默认图层', () async {
      expect(await receive({'trip': friday}), 0);
      expect(await contents(), {home: '3/2/0/2/0', work: '1/0/0/0/0'});
      expect(await uuids(), {kDefaultLayerUuid, 'work'});
    });

    test('默认图层被删过：本机的内容一点不动', () async {
      expect(
          await receive(
              {kDefaultLayerUuid: friday, '$kDefaultLayerUuid>': friday}),
          1);
      expect((await contents())[home], '1/0/0/0/0');
      expect(await uuids(), contains(kDefaultLayerUuid));
      expect(await db.tombstonedUuids('track_layers'),
          isNot(contains(kDefaultLayerUuid)));
    });
  });
}
