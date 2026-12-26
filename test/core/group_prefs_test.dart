import 'dart:convert';

import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/models/models.dart' show GroupTransport;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 旧版本有五种连接方式，按编号存在设置里；现在只剩两种，编号不能重排。
void main() {
  Future<AppSettings> load(Map<String, Object?> json,
      [Map<String, Object> more = const {}]) {
    SharedPreferences.setMockInitialValues(
        {'app_settings_v1': jsonEncode(json), ...more});
    return PrefsStore().load();
  }

  Future<bool?> moved() async => (await SharedPreferences.getInstance())
      .getBool(PrefsStore.kGroupTransportMoved);

  test('存着的连接方式：还在的照旧，取消了的换成能用的那种', () async {
    const url = 'https://ej.example.com';
    for (final (id, relayUrl, want, tell) in [
      (0, null, GroupTransport.lan, false),
      (1, null, GroupTransport.lan, false),
      (1, url, GroupTransport.lan, false),
      (2, null, GroupTransport.lan, true),
      (2, url, GroupTransport.relay, true),
      (3, '', GroupTransport.lan, true),
      (3, url, GroupTransport.relay, true),
      (4, url, GroupTransport.relay, false),
      (99, null, GroupTransport.lan, false),
      ('坏的', null, GroupTransport.lan, false),
    ]) {
      final s = await load({'groupTransport': id, 'relayServerUrl': relayUrl});
      expect(s.groupTransport, want, reason: '编号 $id，中继 $relayUrl');
      expect(await moved(), tell ? isTrue : isNull, reason: '编号 $id');
    }
  });

  test('说过一次就不再说；不会为了记这件事改动设置', () async {
    final s = await load(
        {'groupTransport': 3}, {PrefsStore.kGroupTransportMoved: false});
    expect(s.groupTransport, GroupTransport.lan);
    expect(await moved(), isFalse);
    final p = await SharedPreferences.getInstance();
    expect(p.getString('settings_updated_at'), isNull,
        reason: '这个时间一动，别的设备上新改的设置就会被这台盖掉');
  });

  test('存回去的编号和旧版本认的一样', () async {
    SharedPreferences.setMockInitialValues({});
    final store = PrefsStore();
    for (final (via, id) in [(GroupTransport.relay, 4), (GroupTransport.lan, 0)]) {
      await store.save(AppSettings(groupTransport: via));
      final p = await SharedPreferences.getInstance();
      expect((jsonDecode(p.getString('app_settings_v1')!) as Map)['groupTransport'],
          id);
      expect((await store.load()).groupTransport, via);
    }
  });

  test('已经取消的凭据，下次存设置时从安全存储里删掉', () async {
    FlutterSecureStorage.setMockInitialValues(
        {'frpToken': '旧的', 'relayToken': '还用'});
    final s = await load({
      'frpToken': PrefsStore.kSecureSentinel,
      'relayToken': PrefsStore.kSecureSentinel,
    }, {
      'secure_credential_keys': ['frpToken', 'relayToken']
    });
    expect(s.relayToken, '还用');
    await PrefsStore().save(s);
    const box = FlutterSecureStorage();
    expect(await box.read(key: 'frpToken'), isNull);
    expect(await box.read(key: 'relayToken'), '还用');
    final p = await SharedPreferences.getInstance();
    expect(p.getStringList('secure_credential_keys'), ['relayToken']);
  });

  test('中继和排行榜只填了一处的，另一处也用它；令牌不会发给另一台服务器', () {
    const a = (url: 'https://a.org', token: 'A');
    const b = (url: 'https://b.org/ej', token: 'B');
    const none = (url: '', token: '');
    AppSettings of(String? relay, String? board, [String? relayToken = 'A']) =>
        AppSettings(
            relayServerUrl: relay,
            relayToken: relayToken,
            leaderboardServerUrl: board,
            leaderboardServerToken: 'B');

    var s = of(a.url, b.url);
    expect((s.relayServer, s.leaderboardServer), (a, b));
    s = of(a.url, ' ');
    expect((s.relayServer, s.leaderboardServer), (a, a));
    s = of(null, b.url);
    expect((s.relayServer, s.leaderboardServer), (b, b));
    s = of(a.url, b.url, '');
    expect(s.relayServer.token, '');
    s = of('', null);
    expect((s.relayServer, s.leaderboardServer), (none, none));

    // 中继的写法更随意，排行榜只认网址。
    for (final (typed, url) in [
      ('wss://a.org/', 'https://a.org'),
      ('a.org/group/v2/ws', 'https://a.org'),
      ('192.168.1.5:48081', 'http://192.168.1.5:48081'),
      ('https://不对 的', ''),
    ]) {
      expect(of(typed, null).leaderboardServer.url, url, reason: typed);
    }
  });
}
