import 'dart:io';

import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/app/startup_maintenance.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/main.dart';
import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';
import 'package:explore_journal/services/fog/fog_migration.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/legacy_fog.dart';

/// 老用户升级后第一次打开：旧迷雾改细、地图跟着刷新、说一句话，且只说这一次。
void main() {
  const done = '旧迷雾已改成和世界迷雾一样的细线，走过的地方都还在';
  late Directory tmp;
  late AppDb db;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('ej_up_');
    FogMigration.backupRoot = () async => tmp;
    db = AppDb.forTesting(DatabaseConnection(NativeDatabase.memory(),
        closeStreamsSynchronously: true));
    await FogEngine(db).mergeCells(
        LegacyFog.expand(FogCells()
          ..addLine(3534000, 1561000, 3534300, 1561120)
          ..addLine(3534300, 1561120, 3534500, 1561000)),
        1);
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  test('只说一次；没改成说清原因', () async {
    final blocker = File('${tmp.path}/旧迷雾备份')..writeAsStringSync('x');
    expect(await thinLegacyFog(db), contains('下次打开会再试'));
    blocker.deleteSync();
    expect(await thinLegacyFog(db), done);
    expect(await thinLegacyFog(db), isNull);
  });

  testWidgets('打开应用就会做，不用人管', (tester) async {
    Future<ProviderContainer> open() async {
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [dbProvider.overrideWithValue(db)],
        child: const ExploreJournalApp(),
      ));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      return ProviderScope.containerOf(
          tester.element(find.byType(ExploreJournalApp)));
    }

    var container = await open();
    expect(find.text(done), findsOneWidget);
    expect(container.read(fogRefreshProvider), 1);

    container = await open();
    expect(find.text(done), findsNothing);
    expect(container.read(fogRefreshProvider), 0);
    expect(tester.takeException(), isNull);

    // 拆掉界面，数据流的收尾定时器才走得完。
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
