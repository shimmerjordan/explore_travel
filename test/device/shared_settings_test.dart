import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/device/shared_settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 此刻盘上的内容。
Map<String, Object> _disk(SharedPreferences p) =>
    {for (final k in p.getKeys()) k: p.get(k)!};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const phone = AppSettings(
    selfPeerId: 'phone-id',
    leaderboardPrivateKey: 'phone-key',
    leaderboardPublicKey: 'phone-pub',
    recordingMode: RecordingMode.highPerformance,
    webdavUrl: 'https://dav.example.com',
    webdavUser: 'me',
    webdavPass: 'phone-pass',
    syncBackend: 'webdav',
    groupId: 'trip',
    p2pPassphrase: 'secret',
    aiApiKey: 'sk-phone',
    nasServerUrl: 'https://ej.example.com',
  );

  test('每一项设置都想清楚了：要么在某一组里，要么说明只留在本机', () {
    final seen = <String>[
      for (final g in SharedGroup.values) ...g.keys,
      ...SharedGroup.deviceOnly,
    ];
    expect(seen.toSet().length, seen.length, reason: '有一项放进了两个地方');
    expect(seen.toSet(), const AppSettings().toJson().keys.toSet());
  });

  group('存盘', () {
    late Map<String, String> vault;
    late int writes;
    late Map<String, Object> crashed;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      vault = {};
      writes = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
              (call) async {
        final a = Map<String, dynamic>.from(call.arguments as Map);
        switch (call.method) {
          case 'write':
            // 第一把刚搬进去就断电：后面的都没有了。
            if (++writes == 1) crashed = _disk(await SharedPreferences.getInstance());
            vault['${a['key']}'] = '${a['value']}';
          case 'read':
            return vault['${a['key']}'];
          case 'delete':
            vault.remove('${a['key']}');
        }
        return null;
      });
    });

    test('写到一半断电，重启后读到的仍是完整的新设置', () async {
      final notifier = SettingsNotifier(PrefsStore());
      await notifier.ready;
      final next = phone.copyWith(loaded: true);

      await notifier.update((_) => next);
      expect(notifier.state.webdavPass, phone.webdavPass);
      final reread = await PrefsStore().load();
      expect(reread.toJson(), next.toJson());
      // 搬进安全存储的不再以明文留在设置文件里。
      final p = await SharedPreferences.getInstance();
      expect(p.getString('app_settings_v1'), isNot(contains('phone-pass')));

      SharedPreferences.setMockInitialValues(crashed);
      vault.clear();
      final afterCrash = await PrefsStore().load();
      expect(afterCrash.toJson(), next.toJson());
    });
  });
}
