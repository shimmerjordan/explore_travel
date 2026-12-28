import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/core/settings_file.dart';
import 'package:explore_journal/models/models.dart';
import 'package:explore_journal/services/device/shared_settings.dart';
import 'package:explore_journal/services/link/link_settings.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 换设置时对方递来的东西不能全信：版本可能不一样，也可能多给了没要的。
final _ref = Provider<Ref>((ref) => ref);

void main() {
  late ProviderContainer box;
  late Ref ref;
  final later = DateTime.now().toUtc().add(const Duration(hours: 1)).toIso8601String();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    box = ProviderContainer();
    addTearDown(box.dispose);
    ref = box.read(_ref);
    await box.read(settingsProvider.notifier).reload();
  });

  AppSettings mine() => box.read(settingsProvider);

  /// 对方递来的，每一项都比这台上的新。
  Future<Set<SharedGroup>> take(
          Map<String, Object?> values, Set<SharedGroup> groups,
          {bool replace = false, LinkWho who = LinkWho.apart}) =>
      LinkSettings.take(
          ref,
          {
            'values': values,
            'times': {for (final k in values.keys) k: later},
            'updatedAt': later,
          },
          groups,
          replace: replace,
          who: who);

  test('对方的版本更新，带来这里读不懂的值：留着自己的，别的照收', () async {
    await box.read(settingsProvider.notifier).update((s) =>
        s.copyWith(mapProvider: MapProvider.osm, fogOpacity: 0.4));
    for (final replace in [false, true]) {
      final changed = await take({
        'mapProvider': 99,
        'fogOpacity': '浓',
        'amapApiKey': 'k-$replace',
        'mapHologram': true,
      }, {SharedGroup.map, SharedGroup.look}, replace: replace);
      expect(changed, {SharedGroup.map});
      expect(mine().mapProvider, MapProvider.osm);
      expect(mine().fogOpacity, 0.4);
      expect(mine().amapApiKey, 'k-$replace');
    }
    expect((await SettingsFile.open()).read(), isNot(contains('mapHologram')));
  });

  test('没选的那几组、只属于这台设备的，对方硬塞来也不收', () async {
    final before = mine().toJson();
    expect(
        await take({
          'aiApiKey': 'theirs',
          'recordingMode': RecordingMode.highPerformance.index,
          'debugMode': true,
          'selfPeerId': 'theirs',
          'leaderboardPublicKey': 'theirs',
          'leaderboardPrivateKey': 'theirs',
        }, {SharedGroup.map}),
        isEmpty);
    expect(mine().toJson(), before);
  });

  test('身份的三样一起才有意义：少一把就整套不带，也不收', () async {
    Future<Set<Object?>> packed() async => ((await LinkSettings.pack(
            ref, {SharedGroup.map}, identity: true))['values'] as Map)
        .keys
        .toSet();
    // 刚装好：编号有了，签名的钥匙还没生成。
    expect(mine().selfPeerId, isNotEmpty);
    expect((await packed()).intersection(kIdentitySettings), isEmpty);

    await box.read(settingsProvider.notifier).update((s) => s.copyWith(
        selfPeerId: 'me',
        leaderboardPublicKey: 'pub',
        leaderboardPrivateKey: 'key'));
    expect(await packed(), containsAll(kIdentitySettings));

    const you = {
      'selfPeerId': 'you',
      'leaderboardPublicKey': 'pub2',
      'leaderboardPrivateKey': 'key2',
    };
    for (final who in LinkWho.values) {
      await take({...you}..remove('leaderboardPrivateKey'), {}, who: who);
      expect(mine().selfPeerId, 'me', reason: '缺一把 $who');
    }
    // 对方的比这台的晚：自己的几台之间谁先有听谁的，车机才不管这个。
    await take(you, {}, who: LinkWho.elder);
    expect(mine().selfPeerId, 'me');
    await take(you, {}, who: LinkWho.follow);
    expect(
        (mine().selfPeerId, mine().leaderboardPrivateKey), ('you', 'key2'));
  });
}
