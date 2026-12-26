import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';

void main() {
  late AppDb db;
  late ProviderContainer box;
  late TrackLayer home, drive;

  /// 换一个新容器，相当于重新打开应用。
  Future<void> relaunch() async {
    box = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    box.listen(effectiveActiveLayerIdProvider, (_, __) {});
    await box.read(activeLayerProvider.notifier).ready;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDb.forTesting(NativeDatabase.memory());
    await db.insertLayer(TrackLayersCompanion.insert(
        name: '自驾', colorValue: 0, createdAt: DateTime(2026)));
    [home, drive] = await db.allLayers();
    await relaunch();
  });
  tearDown(() async {
    box.dispose();
    await db.close();
  });

  int active() => box.read(effectiveActiveLayerIdProvider);

  test('重新打开还是上次选的图层；没选过是默认图层', () async {
    expect(active(), home.id);
    await box.read(activeLayerProvider.notifier).select(drive);
    box.dispose();
    await relaunch();
    expect(active(), drive.id);
  });

  test('选中的图层藏起来、删掉了，就记到看得见的那层', () async {
    await box.read(activeLayerProvider.notifier).select(drive);
    await db.updateLayer(drive.copyWith(visible: false));
    await pumpEventQueue();
    expect(active(), home.id);
    await db.updateLayer(drive.copyWith(visible: true));
    await pumpEventQueue();
    expect(active(), drive.id);
    await db.deleteLayer(drive.id);
    await pumpEventQueue();
    expect(active(), home.id);
  });

  test('上次的选择还没读出来就换了图层，听新的', () async {
    await box.read(activeLayerProvider.notifier).select(drive);
    box.dispose();
    box = ProviderContainer(overrides: [dbProvider.overrideWithValue(db)]);
    final picker = box.read(activeLayerProvider.notifier);
    await picker.select(home);
    await picker.ready;
    expect(box.read(activeLayerProvider), home.uuid);
  });
}
