import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/ui/common/app_theme.dart';
import 'package:explore_journal/ui/settings/storage_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('手账删掉七天后，照片能在这里清掉；还在用的不动（车机横屏、字放大 1.25 倍）', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1368, 540);
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    SharedPreferences.setMockInitialValues({});
    final root = Directory.systemTemp.createTempSync('ej_storage_ui');
    addTearDown(() => root.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => (Directory('${root.path}/${call.method}')
                  ..createSync(recursive: true))
                .path);
    final media = Directory(
        '${root.path}/getApplicationDocumentsDirectory/journal_media')
      ..createSync(recursive: true);
    File photo(String name) => File('${media.path}/$name')
      ..writeAsStringSync(name * 300)
      ..setLastModifiedSync(DateTime.now().subtract(const Duration(days: 8)));
    final used = photo('used.jpg'), gone = photo('gone.jpg');

    final db = AppDb.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    Future<int> write(File f) => db.insertJournal(
        JournalEntriesCompanion.insert(
            time: DateTime(2026, 8, 1),
            lat: 1,
            lng: 2,
            title: 'x',
            layerId: 1,
            mediaPaths: Value(f.path)));
    await write(used);
    await db.deleteJournalById(await write(gone));

    Future<void> until(Finder what) async {
      for (var i = 0; i < 200 && what.evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(what, findsOneWidget);
    }

    await tester.pumpWidget(ProviderScope(
      overrides: [dbProvider.overrideWithValue(db)],
      child: MaterialApp(
          theme: buildAppTheme(Brightness.dark), home: const StorageScreen()),
    ));
    final row = find.textContaining('1 张已经没有手账在用');
    await until(row);
    await tester.ensureVisible(row);
    await tester.pump();
    await tester.tap(row);
    await tester.pumpAndSettle(const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate, const Duration(seconds: 5));
    await tester.tap(find.widgetWithText(FilledButton, '清理'));
    await until(find.textContaining('手账删掉后，照片再留 7 天'));
    expect((used.existsSync(), gone.existsSync()), (true, false));
    expect(tester.takeException(), isNull);
  });
}
