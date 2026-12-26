import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';

void main() {
  test('有轨迹或手账的日子：按本地日期分天，隔几年也找得到', () async {
    final db = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    expect(await db.daysWithContent(), isEmpty);

    await db.insertPoints([
      for (final t in [
        DateTime(2019, 2, 28, 12),
        DateTime(2026, 8, 20, 0, 0, 0),
        DateTime(2026, 8, 20, 23, 59, 59),
        DateTime(2026, 8, 22, 0, 0, 1),
      ])
        TrackPointsCompanion.insert(lat: 30, lng: 104, time: t, layerId: 1),
    ]);
    await db.insertJournal(JournalEntriesCompanion.insert(
        time: DateTime(2024, 12, 31, 23, 59),
        lat: 30,
        lng: 104,
        title: '跨年',
        richContent: const Value(''),
        layerId: 1));

    expect(await db.daysWithContent(),
        {'2019-02-28', '2024-12-31', '2026-08-20', '2026-08-22'});
  });
}
