import 'dart:convert';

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
    // 这几项的界面还没拆完，拆完一起删。
    const leaving = {
      'fogPenRadius', 'trailWidth', 'googleMapKey', 'musicApiBase', //
      'musicCredentials', 'autoBackup', 'importClearBeforeImport',
      'geocodingPrewarm', 'lanScanIp', 'lanScanCidrBits', 'webrtcSignalingPath',
      'webrtcSignalingPollSec', 'webrtcIceServers', 'frpServerAddr',
      'frpServerPort', 'frpToken', 'frpProtocol', 'frpDashboardUrl',
      'frpDashboardUser', 'frpDashboardPass', 'leaderboardRepoOwner',
      'leaderboardRepoName', 'leaderboardRepoBranch', 'leaderboardRepoPat',
    };
    expect(seen.toSet().difference({'trailLevel'}),
        const AppSettings().toJson().keys.toSet().difference(leaving));
  });

  test('只发动过的几组，不发设备自己的身份和用法', () {
    final sent = settingsToShare(phone);
    expect(configuredGroups(sent), [
      SharedGroup.cloud,
      SharedGroup.server,
      SharedGroup.group,
      SharedGroup.ai,
    ]);
    expect(sent.keys.toSet().intersection(SharedGroup.deviceOnly), isEmpty);
    expect(jsonEncode(sent), isNot(contains('phone-id')));
    expect(settingsToShare(const AppSettings(selfPeerId: 'x')), isEmpty);
  });

  test('只换选中的几组，每组整个换，其余原样', () {
    const car = AppSettings(
      loaded: true,
      selfPeerId: 'car-id',
      leaderboardPrivateKey: 'car-key',
      // 车机原来用的是另一个账号，密码在，地址不同。
      webdavUrl: 'https://old.example.com',
      webdavPass: 'old-pass',
      customUploadUrl: 'https://img.example.com',
      aiApiKey: 'sk-car',
      groupId: 'car-group',
      themePref: 'dark',
    );
    final sent = jsonDecode(jsonEncode(settingsToShare(phone)))
        as Map<String, dynamic>;
    final next =
        withShared(car, sent, {SharedGroup.cloud, SharedGroup.group});
    expect(next.webdavUrl, 'https://dav.example.com');
    expect(next.webdavPass, 'phone-pass');
    expect(next.customUploadUrl, isNull, reason: '同一组里手机没填的也跟着清掉');
    expect(next.groupId, 'trip');
    expect(next.aiApiKey, 'sk-car', reason: '没选的组不动');
    expect(next.nasServerUrl, isNull);
    expect(next.themePref, 'dark');
    expect(next.selfPeerId, 'car-id');
    expect(next.leaderboardPrivateKey, 'car-key');
    expect(next.recordingMode, RecordingMode.balanced);
    expect(next.loaded, isTrue);
  });

  test('有一项读不懂就整份不换', () {
    expect(
        () => withShared(const AppSettings(), {'webdavUrl': 7, 'groupId': 'a'},
            {SharedGroup.cloud, SharedGroup.group}),
        throwsStateError);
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
      final next = withShared(
          notifier.state, settingsToShare(phone), SharedGroup.values.toSet());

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
