import 'dart:convert';

import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/core/settings_file.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/security/secure_credentials.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 系统的安全存储：记下写了几次、删了什么，也能装作坏了。
class _Box extends SecureCredentials {
  final Map<String, String> held = {};
  final List<String> touched = [];
  bool broken = false, full = false;

  @override
  Future<String?> read(String key) async => broken ? null : held[key];

  @override
  Future<bool> write(String key, String? value) async {
    if (broken) return false;
    if (full) throw StateError('写不进去');
    touched.add(key);
    value == null || value.isEmpty ? held.remove(key) : held[key] = value;
    return true;
  }
}

/// 设置是最不能坏的一份：每次启动都要读，里面还有全部密码的去向。
void main() {
  const file = 'app_settings_v1';
  late _Box box;
  setUp(() {
    box = _Box();
    SharedPreferences.setMockInitialValues({});
  });

  Future<Map<String, dynamic>> stored() async =>
      jsonDecode((await SharedPreferences.getInstance()).getString(file)!)
          as Map<String, dynamic>;
  Future<String?> editedAt() async =>
      (await SharedPreferences.getInstance()).getString('settings_updated_at');

  Future<SettingsNotifier> start() async {
    final n = SettingsNotifier(PrefsStore(creds: box));
    await n.ready;
    return n;
  }

  group('读不懂的内容', () {
    test('一项坏了只坏它自己，每一项都这样', () async {
      final good = const AppSettings(
        displayName: '小明',
        fogOpacity: 0.5,
        groupId: 'g',
      ).toJson();
      for (final key in good.keys) {
        for (final bad in [
          'x',
          -7,
          99.5,
          true,
          const [1],
          const {'a': 1}
        ]) {
          final s = AppSettings.fromJson({...good, key: bad});
          if (key != 'displayName') expect(s.displayName, '小明', reason: key);
          if (key != 'fogOpacity') expect(s.fogOpacity, 0.5, reason: key);
          if (key != 'groupId') expect(s.groupId, 'g', reason: key);
        }
      }
    });

    test('坏的那项原样留在盘上，改别的设置也不会把它抹掉', () async {
      SharedPreferences.setMockInitialValues({
        file: jsonEncode({'selfPeerId': 'me', 'mapProvider': 99})
      });
      final n = await start();
      expect(n.state.mapProvider, MapProvider.amap);
      await n.update((s) => s.copyWith(displayName: '小明'));
      expect((await stored())['mapProvider'], 99, reason: '更新的版本认得它');
    });

    test('整份读不懂：原文另存，密码一把不少，之后改的照样存得住', () async {
      for (final junk in ['{"webdavPass":"__secure', '[]', '7']) {
        SharedPreferences.setMockInitialValues({
          file: junk,
          'settings_updated_at': '2026-06-01T00:00:00',
          'secure_credential_keys': ['webdavPass'],
        });
        box
          ..held['webdavPass'] = '密码'
          ..touched.clear();
        final n = await start();
        final p = await SharedPreferences.getInstance();
        expect(p.getString(SettingsFile.kUnreadable), junk);
        expect(n.state.webdavPass, '密码');
        expect((await stored())['webdavPass'], PrefsStore.kSecureSentinel,
            reason: '没有记号，加密备份就会漏掉它');
        expect(await editedAt(), isNull, reason: '出厂默认值不能当成刚改过的');

        await n.update((s) => s.copyWith(displayName: '小明'));
        expect(box.touched, isEmpty, reason: '没改密码就不碰安全存储');
        final again = await start();
        expect(again.state.displayName, '小明');
        expect(again.state.webdavPass, '密码');
      }
    });
  });

  group('存盘', () {
    test('只写变了的那把密钥', () async {
      final n = await start();
      await n.update((s) => s.copyWith(webdavPass: 'a', aiApiKey: 'b'));
      expect(box.held, {'webdavPass': 'a', 'aiApiKey': 'b'});
      expect((await stored())['webdavPass'], PrefsStore.kSecureSentinel);

      box.touched.clear();
      await n.update((s) => s.copyWith(displayName: '小明'));
      expect(box.touched, isEmpty);
      await n.update((s) => s.copyWith(aiApiKey: 'c'));
      expect(box.touched, ['aiApiKey']);
      await n.update((s) => s.copyWith(aiApiKey: ''));
      expect(box.held, {'webdavPass': 'a'});
      expect((await start()).state.aiApiKey ?? '', '');
    });

    test('安全存储一时读不出来，存别的设置不会把密钥清掉', () async {
      await (await start()).update((s) => s.copyWith(webdavPass: 'a'));
      box.broken = true;
      final n = await start();
      expect(n.state.webdavPass, isNull);
      await n.update((s) => s.copyWith(displayName: '小明'));
      box.broken = false;
      expect((await start()).state.webdavPass, 'a');
    });

    test('安全存储根本用不了：密码留在设置里，不丢', () async {
      box.broken = true;
      await (await start()).update((s) => s.copyWith(webdavPass: 'a'));
      expect((await start()).state.webdavPass, 'a');
      box.broken = false;
      await start();
      expect(box.held, {'webdavPass': 'a'}, reason: '好了就搬进去');
      expect((await stored())['webdavPass'], PrefsStore.kSecureSentinel);
    });

    test('还没读完就改：等读完，不拿出厂值盖掉存着的', () async {
      SharedPreferences.setMockInitialValues({
        file: jsonEncode({'selfPeerId': 'me', 'groupId': 'g'})
      });
      final n = SettingsNotifier(PrefsStore(creds: box));
      await n.update((s) => s.copyWith(displayName: '小明'));
      expect((n.state.groupId, n.state.selfPeerId), ('g', 'me'));
      expect((await start()).state.groupId, 'g');
    });

    test('云同步在后台并进来的设置，不会被内存里旧的一份盖回去', () async {
      final n = await start();
      final p = await SharedPreferences.getInstance();
      await SettingsFile(p).change({'displayName': '云端的'}, byUser: true);
      await n.record((s) => s.copyWith(oneDriveRefreshToken: '换了新的'));
      final reading = n.reload();
      final toggled = n.update((s) => s.copyWith(darkMap: true));
      await Future.wait([reading, toggled]);
      for (final s in [n.state, (await start()).state]) {
        expect((s.displayName, s.darkMap, s.oneDriveRefreshToken),
            ('云端的', true, '换了新的'));
      }
    });

    test('有一次没写成，下次存的时候补上', () async {
      final n = await start();
      box.full = true;
      await expectLater(
          n.update((p) => p.copyWith(displayName: '小明', webdavPass: 'x')),
          throwsStateError);
      box.full = false;
      await n.update((p) => p.copyWith(fogOpacity: 0.4));
      final again = (await start()).state;
      expect((again.displayName, again.webdavPass, again.fogOpacity),
          ('小明', 'x', 0.4));
    });

    test('连着改几次，最后存下的是最后那次', () async {
      final n = await start();
      await Future.wait([
        for (var i = 0; i < 9; i++)
          n.update((s) => s.copyWith(displayName: '$i', webdavPass: '$i')),
      ]);
      final again = (await start()).state;
      expect((again.displayName, again.webdavPass), ('8', '8'));
    });
  });

  group('「我改过设置」的时间', () {
    test('程序自己写的不算，用户改的才算', () async {
      final n = await start();
      expect(n.state.selfPeerId, isNotEmpty);
      await n.record((s) => s.copyWith(oneDriveRefreshToken: 't'));
      expect(await editedAt(), isNull);
      expect((await start()).state.oneDriveRefreshToken, 't');

      await n.update((s) => s.copyWith(recordingMode: RecordingMode.batterySaver));
      expect(await editedAt(), isNull, reason: '只属于这台设备的也不算');
      await n.update((s) => s.copyWith(displayName: '小明'));
      expect(await editedAt(), isNotNull);
    });

    test('设备时钟走慢了，刚改的也比原来的新', () async {
      final future = DateTime.now().add(const Duration(days: 900));
      SharedPreferences.setMockInitialValues({
        file: jsonEncode({'selfPeerId': 'me', 'displayName': '旧'}),
        'settings_updated_at': future.toIso8601String(),
      });
      await (await start()).update((s) => s.copyWith(displayName: '新'));
      expect(DateTime.parse((await editedAt())!).isAfter(future), isTrue);
    });
  });
}
