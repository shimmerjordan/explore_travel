import 'dart:convert';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/backup/backup_service.dart';
import 'package:explore_journal/services/sync/onedrive_sync_engine.dart';
import 'package:explore_journal/services/vault/config_payload.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/sync_world.dart';

/// 一台设备：自己的设置文件、安全存储和数据库。测试里同一时刻只有一台开着。
class _Device {
  _Device({Map<String, Object> prefs = const {}}) : _prefs = {...prefs};

  final db = AppDb.forTesting(NativeDatabase.memory());
  Map<String, Object> _prefs;
  final Map<String, String> _box = {};
  final summaries = <ImportSummary>[];

  /// 开机做点事，关机时把盘上的内容留住。
  Future<T> on<T>(Future<T> Function(SettingsNotifier settings) body) async {
    SharedPreferences.setMockInitialValues(_prefs);
    FlutterSecureStorage.setMockInitialValues(_box);
    final n = SettingsNotifier(PrefsStore());
    await n.ready;
    try {
      return await body(n);
    } finally {
      final p = await SharedPreferences.getInstance();
      _prefs = {for (final k in p.getKeys()) k: p.get(k)!};
    }
  }

  Future<AppSettings> get settings => on((n) async => n.state);

  Future<void> edit(AppSettings Function(AppSettings) f) =>
      on((n) => n.update(f));

  Future<Map<String, List<int>>> export({String? password, bool sync = true}) =>
      on((_) => BackupService(db).exportToFiles({'settings'},
          credentialsPassword: password, forSync: sync));

  Future<ImportSummary> import(Map<String, List<int>> files,
          {String? password, bool sync = true, bool clear = false}) =>
      on((n) async {
        final s = await BackupService(db).importFromFiles(files,
            modules: {'settings'},
            forSync: sync,
            clearBeforeImport: clear,
            credentialsPassword: password);
        await n.reload();
        return s;
      });

  /// 用真的同步引擎和 [cloud] 同步一次。
  Future<void> sync(FlakyStorage cloud, {String? password}) => on((n) async {
        final app = ProviderContainer(overrides: [
          dbProvider.overrideWithValue(db),
          backupServiceProvider.overrideWithValue(BackupService(db)),
        ]);
        final r = await app.read(syncEngineProvider).syncUp(
            modules: {'settings'},
            storage: cloud,
            credentialsPassphrase: password);
        summaries.add(r.pulled);
        await n.reload();
        app.dispose();
      });
}

/// 云端看到的内容；比对时看得出差在哪。
Map<String, Object?> _read(Map<String, List<int>> files) =>
    {for (final k in files.keys) k: jsonDecode(utf8.decode(files[k]!))};

Object? _json(Map<String, List<int>> files, String name) =>
    jsonDecode(utf8.decode(files['settings/$name']!));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true; // 每台设备一个库
  late _Device phone, car;
  setUp(() {
    phone = _Device();
    car = _Device();
  });
  tearDown(() async {
    await phone.db.close();
    await car.db.close();
  });

  /// 用了一阵子的手机。
  Future<void> usePhone() => phone.on((n) async {
        await n.record((s) => s.copyWith(
            leaderboardPublicKey: '手机公钥', leaderboardPrivateKey: '手机私钥'));
        await n.update((s) => s.copyWith(
              displayName: '老王',
              aiPersona: '你是一只猫',
              relayServerUrl: 'https://ej.example.com',
              relayToken: '令牌',
              aiApiKey: '密钥',
              darkMap: true,
              recordingMode: RecordingMode.highPerformance,
              webdavUrl: 'http://192.168.1.5',
              webdavUser: 'wang',
              webdavPass: '家里的密码',
            ));
      });

  /// 新车机：没有浏览器，先在上面打好 WebDAV 地址，才同步得了。
  Future<void> setUpCar() => car.on((n) async {
        await n.record((s) => s.copyWith(
            leaderboardPublicKey: '车机公钥', leaderboardPrivateKey: '车机私钥'));
        await n.update((s) => s.copyWith(syncBackend: 'webdav'));
        await n.update((s) => s.copyWith(
            webdavUrl: 'https://nas.example.com',
            webdavUser: 'wang',
            webdavPass: '外网的密码'));
      });

  test('哪些算密码：拿到就能用别人账号的都算；排行榜的身份不算，换手机要靠备份带走', () {
    expect(
        kVaultSecretKeys,
        containsAll([
          'webdavPass', 'p2pPassphrase', 'githubPat', 'relayToken', //
          'amapApiKey', 'syncCredentialsPassphrase', 'oneDriveRefreshToken',
        ]));
    expect(kVaultSecretKeys, isNot(contains('leaderboardPrivateKey')));
    expect(ConfigPayload.kConfigPayloadKeys,
        isNot(contains('syncCredentialsPassphrase')),
        reason: '用它加密的东西不能又带着它');
  });

  test('新车机第一次同步：拿到手机的设置和身份，不把自己的出厂默认推回去', () async {
    await usePhone();
    await setUpCar();
    final cloud = await phone.export();
    final s = await car.import(cloud);
    expect(s.skipped['settings'], isNull);

    final got = await car.settings, own = await phone.settings;
    expect((got.displayName, got.aiPersona, got.relayServerUrl, got.darkMap),
        ('老王', '你是一只猫', 'https://ej.example.com', true));
    expect((got.selfPeerId, got.leaderboardPrivateKey),
        (own.selfPeerId, '手机私钥'));
    expect(got.recordingMode, RecordingMode.balanced, reason: '只属于手机');
    expect((got.syncBackend, got.webdavUrl, got.webdavPass),
        ('webdav', 'https://nas.example.com', '外网的密码'),
        reason: '正用着的连接不能被换成家里才通的地址');

    expect(_read(await car.export()), _read(cloud), reason: '一个字节都不用往回传');
    expect((await phone.import(cloud)).imported, isEmpty);
  });

  test('还没调过的设备开机就去同步，也不会赢', () async {
    await usePhone();
    await car.settings; // 开过机，比手机最后一次改设置还晚
    await phone.import(await car.export());
    expect((await phone.settings).displayName, '老王');
    expect((await phone.settings).leaderboardPrivateKey, '手机私钥');
  });

  test('两台各改各的，都留得住；改了同一项，后改的赢', () async {
    await usePhone();
    await car.import(await phone.export());
    await phone.edit((s) => s.copyWith(aiPersona: '你是一只狗', themePref: 'dark'));
    await car.edit((s) => s.copyWith(darkMap: false, themePref: 'system'));

    await car.import(await phone.export());
    await phone.import(await car.export());
    for (final d in [phone, car]) {
      final s = await d.settings;
      expect((s.aiPersona, s.darkMap, s.themePref), ('你是一只狗', false, 'system'));
    }
    expect(_read(await phone.export()), _read(await car.export()));
  });

  test('改回出厂的样子也算改，清空也算', () async {
    await usePhone();
    await car.import(await phone.export());
    await car.edit((s) => s.copyWith(darkMap: false, relayServerUrl: ''));
    await phone.import(await car.export());
    final s = await phone.settings;
    expect((s.darkMap, s.relayServerUrl), (false, ''));
  });

  group('和旧版 App 混着用', () {
    /// 旧版写的归档：整份设置、一个总时间。
    Map<String, List<int>> oldArchive(AppSettings s, DateTime at) => {
          'settings/app_settings.json': utf8.encode(jsonEncode({
            ...s.toJson(),
            for (final k in kVaultSecretKeys) k: null,
            'autoBackup': false,
          })),
          'settings/meta.json':
              utf8.encode(jsonEncode({'updatedAt': at.toUtc().toIso8601String()})),
        };
    const old = AppSettings(
      selfPeerId: '旧手机',
      leaderboardPrivateKey: '旧私钥',
      leaderboardPublicKey: '旧公钥',
      displayName: '老王',
      themePref: 'dark',
      webdavUrl: 'http://192.168.1.5',
      recordingMode: RecordingMode.highPerformance,
      backupSelectedModules: ['journal'],
      oneDriveAccount: 'wang@example.com',
    );

    test('新车机收得到，之后改的能传回去，旧版整份替换也不丢东西', () async {
      final at = DateTime.now().subtract(const Duration(days: 3));
      await setUpCar();
      await car.import(oldArchive(old, at));
      var s = await car.settings;
      expect((s.selfPeerId, s.leaderboardPrivateKey), ('旧手机', '旧私钥'),
          reason: '用了几年的身份不能换成车机刚生成的');
      expect((s.displayName, s.themePref, s.webdavUrl, s.recordingMode),
          ('老王', 'dark', 'https://nas.example.com', RecordingMode.balanced));

      await car.edit((s) => s.copyWith(darkMap: true));
      final back = await car.export();
      final updatedAt =
          DateTime.parse((_json(back, 'meta.json') as Map)['updatedAt']);
      expect(updatedAt.isAfter(at), isTrue, reason: '不比它新，旧版就不收');
      // 旧版收下以后，盘上就是这一份。
      s = AppSettings.fromJson(
          _json(back, 'app_settings.json') as Map<String, dynamic>);
      expect((s.darkMap, s.displayName, s.themePref), (true, '老王', 'dark'));
      expect((s.selfPeerId, s.leaderboardPrivateKey), ('旧手机', '旧私钥'));
      expect((s.webdavUrl, s.recordingMode, s.oneDriveAccount),
          ('http://192.168.1.5', RecordingMode.highPerformance,
          'wang@example.com'));
      expect(s.backupSelectedModules, ['journal']);
    });

    test('旧版的手机升级上来：原来的设置照样算改过的', () async {
      final prefs = {
        'app_settings_v1': jsonEncode(old.toJson()),
        'settings_updated_at': '2026-06-01T00:00:00',
      };
      phone = _Device(prefs: prefs);
      await car.import(await phone.export());
      expect((await car.settings).displayName, '老王');
      await phone.import(await car.export());
      expect(_read(await phone.export()), _read(await car.export()));
    });
  });

  group('手动备份', () {
    test('带口令的备份恢复到新设备：设置、密码、连云端用的都有', () async {
      await usePhone();
      final zip = await phone.export(password: '口令', sync: false);
      final text = utf8.decode(zip.values.expand((b) => b).toList());
      for (final secret in ['家里的密码', '令牌', '密钥']) {
        expect(text, isNot(contains(secret)));
      }
      expect(text, contains('手机私钥'), reason: '换手机只能靠它带走排行榜的身份');
      expect(text, isNot(contains('recordingMode')));

      var s = await car.import(zip, sync: false);
      expect(s.locked, isTrue);
      expect(s.warnings.single, contains('没有填口令'));
      expect((await car.settings).webdavPass, isNull);

      s = await car.import(zip, password: '猜的', sync: false);
      expect(s.warnings.single, contains('口令不对'));
      s = await car.import(zip, password: '口令', sync: false);
      expect(s.warnings.single, contains('3 个密码'));
      final got = await car.settings;
      expect((got.webdavUrl, got.webdavPass, got.aiApiKey, got.relayToken),
          ('http://192.168.1.5', '家里的密码', '密钥', '令牌'));
    });

    test('「先清空」整个换成备份里的，密码和只属于这台设备的留着', () async {
      await usePhone();
      final zip = await phone.export(sync: false);
      await setUpCar();
      await car.edit((s) => s.copyWith(
          displayName: '车',
          themePref: 'dark',
          recordingMode: RecordingMode.batterySaver));
      await car.import(zip, sync: false, clear: true);
      final s = await car.settings;
      expect((s.displayName, s.themePref, s.webdavUrl),
          ('老王', 'light', 'http://192.168.1.5'));
      expect((s.webdavPass, s.recordingMode),
          ('外网的密码', RecordingMode.batterySaver));
    });

    test('备份里的设置坏了：本机的不动，也说出来', () async {
      await usePhone();
      final s = await phone
          .import({'settings/app_settings.json': utf8.encode('{"dis')});
      expect(s.failed, {'settings'});
      expect((await phone.settings).displayName, '老王');
    });
  });

  test('清空设置后，下次同步从云端拿回来', () async {
    await usePhone();
    final cloud = await phone.export();
    await phone.on((n) async {
      await BackupService(phone.db).clearModule('settings');
      await n.reload();
    });
    var s = await phone.settings;
    expect((s.displayName, s.aiApiKey, s.leaderboardPrivateKey),
        ('旅人', '密钥', '手机私钥'));
    await phone.import(cloud);
    s = await phone.settings;
    expect((s.displayName, s.darkMap), ('老王', true));
  });

  test('真的同步一遍：密码随口令过去，先同步后填口令也补得上，之后不再来回传',
      () async {
    final cloud = FlakyStorage();
    await usePhone();
    await phone.sync(cloud, password: '口令');
    await setUpCar();

    await car.sync(cloud);
    expect((await car.settings).displayName, '老王');
    expect((await car.settings).aiApiKey, isNull);
    expect(car.summaries.last.warnings.single, contains('填好'));

    await car.sync(cloud, password: '口令');
    final s = await car.settings;
    expect((s.aiApiKey, s.relayToken), ('密钥', '令牌'));
    expect((s.webdavUrl, s.webdavPass), ('https://nas.example.com', '外网的密码'));

    await phone.sync(cloud, password: '口令');
    expect((await phone.settings).webdavPass, '家里的密码');
    expect((await phone.settings).displayName, '老王');
    final before = cloud.puts;
    for (var i = 0; i < 2; i++) {
      await car.sync(cloud, password: '口令');
      await phone.sync(cloud, password: '口令');
    }
    expect(cloud.puts, before);
  });

  test('清掉这台设备上的密码：一把不剩；云端那份留着，填回口令又都回来', () async {
    final cloud = FlakyStorage();
    await usePhone();
    await phone.sync(cloud, password: '口令');
    await phone.on((n) async {
      await BackupService(phone.db).clearSecrets();
      await n.reload();
    });
    expect(phone._box, isEmpty);
    expect((await phone.settings).toJson().entries.where((e) =>
        kVaultSecretKeys.contains(e.key) &&
        !const ['', '{}'].contains('${e.value ?? ''}')), isEmpty);
    expect((await phone.settings).displayName, '老王');

    // 没填口令就同步：手里没有密码，不能拿空的去盖掉云端那份。
    await phone.sync(cloud);
    await car.sync(cloud, password: '口令');
    expect((await car.settings).aiApiKey, '密钥');
    await phone.sync(cloud, password: '口令');
    expect((await phone.settings).relayToken, '令牌');
  });

  group('这台剩下的不全，不能拿去换掉云端的', () {
    late FlakyStorage cloud;
    setUp(() async {
      cloud = FlakyStorage();
      await usePhone();
      await phone.edit((s) => s.copyWith(syncCredentialsPassphrase: '口令'));
      await phone.sync(cloud, password: '口令');
    });

    /// 刚装好的设备从云端能拿到什么。
    Future<(String, String?, String?)> cloudHas() async {
      final fresh = _Device();
      await fresh.sync(cloud, password: '口令');
      final s = await fresh.settings;
      await fresh.db.close();
      return (s.displayName, s.aiApiKey, s.relayToken);
    }

    test('换手机：系统搬回了数据库和设置，安全存储搬不过来', () async {
      phone._box.clear();
      final s = await phone.settings;
      expect((s.displayName, s.aiApiKey, s.syncCredentialsPassphrase),
          ('老王', null, null));

      // 还没想起来填口令就点了同步。
      await phone.sync(cloud);
      expect(phone.summaries.last.locked, isTrue);
      expect(await cloudHas(), ('老王', '密钥', '令牌'));

      await phone.sync(cloud, password: '口令');
      expect((await phone.settings).aiApiKey, '密钥');
      expect(await cloudHas(), ('老王', '密钥', '令牌'));
    });

    test('换手机之后导入自己的备份，密码也回得来', () async {
      final backup = await phone.export(password: '口令', sync: false);
      phone._box.clear();
      expect((await phone.settings).aiApiKey, isNull);
      await phone.import(backup, password: '口令', sync: false);
      expect((await phone.settings).aiApiKey, '密钥');
      expect((await phone.settings).webdavPass, '家里的密码');
    });

    test('设置文件整份没了：先从云端取回来，不拿剩下的一点点换掉云端', () async {
      for (final broken in [null, '{坏的']) {
        phone._prefs.remove('app_settings_v1');
        if (broken != null) phone._prefs['app_settings_v1'] = broken;
        expect((await phone.settings).displayName, '旅人');
        await phone.sync(cloud, password: '口令');
        final s = await phone.settings;
        expect((s.displayName, s.aiPersona, s.aiApiKey),
            ('老王', '你是一只猫', '密钥'));
        expect(await cloudHas(), ('老王', '密钥', '令牌'));
      }
    });
  });

  test('口令忘了：说过不要云端那份，才用这台的和新口令换掉它', () async {
    final cloud = FlakyStorage();
    await usePhone();
    await phone.sync(cloud, password: '忘了的口令');

    await phone.edit((s) => s.copyWith(aiApiKey: '新密钥'));
    await car.sync(cloud, password: '新口令');
    expect(car.summaries.last.locked, isTrue);
    expect((await car.settings).aiApiKey, isNull);

    await car.edit((s) => s.copyWith(aiApiKey: '车机上的密钥'));
    await car.sync(cloud, password: '新口令');
    final third = _Device();
    addTearDown(() => third.db.close());
    await third.sync(cloud, password: '新口令');
    expect(third.summaries.last.locked, isTrue, reason: '没说过不要，就还是原来那份');

    await car.on((_) => BackupService(car.db).abandonCloudSecrets());
    await car.sync(cloud, password: '新口令');
    expect(car.summaries.last.locked, isFalse);
    await third.sync(cloud, password: '新口令');
    expect((await third.settings).aiApiKey, '车机上的密钥');
  });
}
