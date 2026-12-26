import 'dart:convert';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/services/sync/onedrive_storage.dart';
import 'package:explore_journal/services/sync/webdav_sync_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('传到哪儿按设置来；旧版 App 留下的、认不出的值当作 OneDrive', () async {
    for (final (backend, storage) in [
      ('webdav', isA<WebdavSyncStorage>()),
      ('onedrive', isA<OneDriveStorage>()),
      ('github', isA<OneDriveStorage>()),
      ('nas', isA<OneDriveStorage>()),
    ]) {
      SharedPreferences.setMockInitialValues({
        'app_settings_v1': jsonEncode({'syncBackend': backend}),
      });
      final app = ProviderContainer();
      await app.read(settingsProvider.notifier).ready;
      expect(app.read(settingsProvider).syncBackend, backend);
      expect(app.read(syncStorageProvider), storage, reason: backend);
      app.dispose();
    }
  });
}
