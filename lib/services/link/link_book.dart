import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import '../security/secure_credentials.dart';
import 'link_auth.dart';
import 'pairing.dart';

/// 配对过的一台设备。
class LinkPeer {
  const LinkPeer(this.id, this.name,
      {this.guest = false,
      this.kind = LinkKind.car,
      this.mine = false,
      this.host,
      this.seen,
      this.synced,
      this.data = false,
      this.photos = false,
      this.skip});

  final String id, name;

  /// 是它来连这台设备。为假就是从这里去连它，下面这些只在这时有用。
  final bool guest;
  final LinkKind kind;

  /// 是自己的另一台手机，见 `LinkPhone.setMine`。
  final bool mine;

  /// 上次连上时的地址，下次先试它。
  final String? host;

  /// 上次连上、上次同步完各是什么时候。
  final DateTime? seen, synced;

  /// 和它同步哪些，见 `LinkPhone.choose`。[skip] 是不要的那几组设置：以后新加的组默认也同步。
  /// 空着 = 还没选过，什么都先不同步。
  final bool data, photos;
  final List<String>? skip;

  LinkPeer copyWith(
          {String? name,
          bool? guest,
          LinkKind? kind,
          bool? mine,
          String? host,
          DateTime? seen,
          DateTime? synced,
          bool? data,
          bool? photos,
          List<String>? skip}) =>
      LinkPeer(id, name ?? this.name,
          guest: guest ?? this.guest,
          kind: kind ?? this.kind,
          mine: mine ?? this.mine,
          host: host ?? this.host,
          seen: seen ?? this.seen,
          synced: synced ?? this.synced,
          data: data ?? this.data,
          photos: photos ?? this.photos,
          skip: skip ?? this.skip);

  static LinkPeer _read(Map<String, dynamic> j) => LinkPeer(
        j['id'] as String,
        j['name'] as String,
        guest: j['guest'] == true,
        kind: LinkKind.values.asNameMap()[j['kind']] ?? LinkKind.car,
        mine: j['mine'] == true,
        host: j['host'] as String?,
        seen: DateTime.tryParse('${j['seen']}'),
        synced: DateTime.tryParse('${j['synced']}'),
        data: j['data'] == true,
        photos: j['photos'] == true,
        skip: (j['skip'] as List?)?.cast(),
      );

  Map<String, Object?> _write() => {
        'id': id,
        'name': name,
        if (guest) 'guest': true,
        'kind': kind.name,
        if (mine) 'mine': true,
        if (host != null) 'host': host,
        if (seen != null) 'seen': '$seen',
        if (synced != null) 'synced': '$synced',
        if (data) 'data': true,
        if (photos) 'photos': true,
        if (skip != null) 'skip': skip,
      };
}

/// 这台设备在互联里叫什么，和配对过谁。只属于这台设备，不进备份和同步。
///
/// 认人用的钥匙放在系统的安全存储里；那里用不了的设备（有的车机就是）才和名单放在一起。
class LinkBook {
  LinkBook._(this._p, this._creds, this.me);

  final SharedPreferences _p;
  final SecureCredentials _creds;
  final LinkName me;

  static const _kId = 'link.id', _kPeers = 'link.peers';

  /// 再多就把最久没连过的忘掉。
  static const _max = 8;

  static Future<LinkBook> open(String name, {SecureCredentials? creds}) async {
    final p = await SharedPreferences.getInstance();
    var id = p.getString(_kId);
    if (id == null) {
      id = _hex(randomBytes(16));
      await p.setString(_kId, id);
    }
    return LinkBook._(
        p, creds ?? SecureCredentials(), (id: id, name: tidyName(name)));
  }

  static String _hex(List<int> bytes) =>
      [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

  /// 界面和录制服务各有一份缓存，换了谁来接手就要重新读一遍。
  Future<void> reload() => _p.reload();

  List<Map<String, dynamic>> _all() {
    try {
      return [
        for (final j in jsonDecode(_p.getString(_kPeers) ?? '[]') as List)
          j as Map<String, dynamic>,
      ];
    } on Object catch (_) {
      return [];
    }
  }

  /// 最近连过的在前。
  List<LinkPeer> get peers => [for (final j in _all()) LinkPeer._read(j)]
    ..sort((a, b) => (b.seen ?? _never).compareTo(a.seen ?? _never));

  /// 连到这里来的。
  List<LinkPeer> get guests => [
        for (final p in peers)
          if (p.guest) p,
      ];

  static final _never = DateTime.fromMillisecondsSinceEpoch(0);

  LinkPeer? operator [](String id) =>
      peers.where((p) => p.id == id).firstOrNull;

  Future<Uint8List?> tokenOf(String id) async {
    final j = _all().where((j) => j['id'] == id).firstOrNull;
    if (j == null) return null;
    final text = j['token'] ?? await _creds.read(_token(id));
    return text is String ? base64Decode(text) : null;
  }

  static String _token(String id) => 'link_token_$id';

  /// 记下刚配对好的 [peer]。
  Future<void> add(LinkPeer peer, Uint8List token) async {
    final text = base64Encode(token);
    final kept = await _creds.write(_token(peer.id), text);
    await _save({...peer._write(), if (!kept) 'token': text});
    for (final old in peers.skip(_max).toList()) {
      await forget(old.id);
    }
  }

  /// 改名单里已有的一台；已经忘掉的不会又冒出来。
  Future<void> update(LinkPeer peer) async {
    final old = _all().where((j) => j['id'] == peer.id).firstOrNull;
    if (old == null) return;
    await _save({
      ...peer._write(),
      if (old['token'] case final token?) 'token': token,
    });
  }

  Future<void> _save(Map<String, Object?> peer) => _p.setString(
      _kPeers,
      jsonEncode([
        ..._all().where((j) => j['id'] != peer['id']),
        peer,
      ]));

  Future<void> forget(String id) async {
    await _p.setString(_kPeers,
        jsonEncode(_all().where((j) => j['id'] != id).toList()));
    await _creds.write(_token(id), null);
  }
}
