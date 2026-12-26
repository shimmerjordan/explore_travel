import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/data/db/database.dart';

/// 「附近手账」和地图气泡按位置查，不按「最近写的 N 条」筛：写得多的人回到几年前去过
/// 的地方，也要找得到当时写的那篇。
void main() {
  late AppDb db;
  setUp(() => db = AppDb.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> add(String title, double lat, double lng, DateTime time) =>
      db.insertJournal(JournalEntriesCompanion.insert(
          time: time,
          lat: lat,
          lng: lng,
          title: title,
          richContent: const Value(''),
          layerId: 1));

  test('最老的那篇就在脚下：前面有 300 篇更新的也查得到', () async {
    await add('三年前', 30.0001, 104.0001, DateTime(2023));
    for (var i = 0; i < 300; i++) {
      await add('$i', 31, 105, DateTime(2026).add(Duration(hours: i)));
    }
    final near = await db.journalNear(30, 104);
    expect(near.map((j) => j.title), ['三年前']);

    final spots = await db.journalSpotsIn(
        south: 29.9, north: 30.1, west: 103.9, east: 104.1);
    expect(spots.single.title, '三年前');
    expect((await db.journalById(spots.single.id))!.title, '三年前');
  });

  test('附近是五公里的圆，近的在前；高纬度东西方向也按米算', () async {
    // 60 度处经度一度只有约 55.7 km。
    await add('东 4 km', 60, 104 + 4 / 55.7, DateTime(2026));
    await add('东 6 km', 60, 104 + 6 / 55.7, DateTime(2026));
    await add('北 1 km', 60 + 1 / 111.3, 104, DateTime(2026));
    await add('东北 6 km', 60 + 4.3 / 111.3, 104 + 4.3 / 55.7, DateTime(2026));
    expect((await db.journalNear(60, 104)).map((j) => j.title),
        ['北 1 km', '东 4 km']);
  });

  test('一屏最多画 200 个，多了留最近写的', () async {
    for (var i = 0; i < 230; i++) {
      await add('$i', 30, 104, DateTime(2026).add(Duration(hours: i)));
    }
    final spots =
        await db.journalSpotsIn(south: 29, north: 31, west: 103, east: 105);
    expect(spots, hasLength(200));
    expect(spots.first.title, '229');
    expect(spots.last.title, '30');
  });
}
