import 'dart:convert';
import 'dart:typed_data';

import 'package:explore_journal/services/link/link_auth.dart' show LinkKind;
import 'package:explore_journal/services/link/link_book.dart';
import 'package:explore_journal/services/security/secure_credentials.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 有的车机就是没有能用的安全存储。
class _NoVault extends SecureCredentials {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<bool> write(String key, String? value) async => false;
}

Uint8List _token(int n) => Uint8List.fromList(List.filled(32, n));
LinkPeer _peer(int n, {DateTime? seen}) =>
    LinkPeer('$n'.padLeft(32, '0'), '设备 $n', seen: seen);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  /// 存在明文里的全部内容。
  Future<String> plain() async {
    final p = await SharedPreferences.getInstance();
    return jsonEncode({for (final k in p.getKeys()) k: p.get(k)});
  }

  test('编号头一次就定下来，改了名还是同一台；太长、带换行的名字收拾好', () async {
    final a = await LinkBook.open('坦克 400');
    final b = await LinkBook.open('我的\n车  机${'长' * 40}');
    expect(a.me.id, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(b.me.id, a.me.id);
    expect(b.me.name, '我的 车 机${'长' * 17}…');
  });

  for (final (what, creds, hidden) in [
    ('放在系统的安全存储里，明文里找不到', () => SecureCredentials(), true),
    ('安全存储用不了，就和名单放在一起', _NoVault.new, false),
  ]) {
    test('钥匙：$what', () async {
      final book = await LinkBook.open('坦克 400', creds: creds());
      await book.add(_peer(1), _token(7));
      expect(await plain(),
          hidden ? isNot(contains(base64Encode(_token(7)))) : contains(base64Encode(_token(7))));
      // 之后更新名单，钥匙不能丢。
      await book.update(_peer(1, seen: DateTime(2026, 12, 28)));
      final again = await LinkBook.open('坦克 400', creds: creds());
      expect(again.peers.single.seen, DateTime(2026, 12, 28));
      expect(await again.tokenOf(_peer(1).id), _token(7));

      await again.forget(_peer(1).id);
      expect(again.peers, isEmpty);
      expect(await again.tokenOf(_peer(1).id), isNull);
      expect(await plain(), isNot(contains(base64Encode(_token(7)))));
      // 忘掉以后才收尾的那件事，不会把它又带回来。
      await again.update(_peer(1, seen: DateTime(2026, 12, 29)));
      expect(again.peers, isEmpty);
    });
  }

  test('最近连过的在前；记满八台，最久没连过的先忘掉，钥匙一起删', () async {
    final book = await LinkBook.open('手机');
    for (final n in [3, 1, 9, 2, 8, 4, 7, 5, 6]) {
      await book.add(_peer(n, seen: DateTime(2026, 12, n)), _token(n));
    }
    expect([for (final p in book.peers) p.name],
        [for (var n = 9; n > 1; n--) '设备 $n']);
    expect(await book.tokenOf(_peer(1).id), isNull);
    expect(await const FlutterSecureStorage().readAll(), hasLength(8));
  });

  test('来连这台的和从这里去连的分得清；和每一台同步哪些各记各的', () async {
    final book = await LinkBook.open('手机');
    LinkPeer named(String name) =>
        book.peers.firstWhere((p) => p.name == name);
    await book.add(
        LinkPeer('1' * 32, '车机', data: true, photos: true, skip: const []),
        _token(1));
    await book.add(LinkPeer('2' * 32, '没问过', kind: LinkKind.phone), _token(2));
    await book.add(
        LinkPeer('3' * 32, '来连的', guest: true, kind: LinkKind.phone),
        _token(3));
    await book.update(named('没问过').copyWith(host: '192.168.43.7'));
    expect([for (final p in book.guests) p.name], ['来连的']);
    expect((named('来连的').kind, named('来连的').skip), (LinkKind.phone, null));
    final car = named('车机'), phone = named('没问过');
    expect((car.kind, car.data, car.photos, car.guest),
        (LinkKind.car, true, true, false));
    expect(car.skip, isEmpty);
    expect((phone.kind, phone.data, phone.photos, phone.skip, phone.host),
        (LinkKind.phone, false, false, null, '192.168.43.7'));

    expect(phone.mine, isFalse);
    await book.update(phone.copyWith(mine: true, data: true, skip: ['cloud']));
    await book.update(car.copyWith(photos: false));
    expect(named('没问过').data, isTrue);
    expect(named('没问过').skip, ['cloud']);
    expect(named('没问过').mine, isTrue);
    expect(named('车机').photos, isFalse);
    expect(named('车机').skip, isEmpty);
  });

  test('同一台重新配对，换成新钥匙，不会列两遍', () async {
    final book = await LinkBook.open('手机');
    await book.add(_peer(1), _token(1));
    await book.add(_peer(1), _token(2));
    expect(book.peers, hasLength(1));
    expect(await book.tokenOf(_peer(1).id), _token(2));
  });

  test('名单坏了当成没配过，还能重新配', () async {
    SharedPreferences.setMockInitialValues({'link.peers': '[{"id":'});
    final book = await LinkBook.open('手机');
    expect(book.peers, isEmpty);
    await book.add(_peer(1), _token(1));
    expect(book.peers, hasLength(1));
  });
}
