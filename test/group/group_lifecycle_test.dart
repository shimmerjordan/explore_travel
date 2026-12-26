// 要真的起一个服务器来连，机器忙的时候花得久一点。
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/models/models.dart' show GroupTransport;
import 'package:explore_journal/services/group/group_chat.dart';
import 'package:explore_journal/services/group/group_session.dart';
import 'package:explore_journal/services/group/group_voice.dart';
import 'package:explore_journal/services/group/group_wire.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/spawn_backend.dart';

/// 一台设备上的整个组队：真的生命周期、会话、中继传输、聊天库，连真的服务端。
/// 只有设置和放声音是假的。
class Phone {
  Phone(this.id, this.server, {AppDb? db, Directory? home, String token = ''})
      : db = db ?? AppDb.forTesting(NativeDatabase.memory()),
        home = home ?? Directory.systemTemp.createTempSync('group_$id') {
    final prefs = _Prefs(AppSettings(
      selfPeerId: id,
      displayName: id.toUpperCase(),
      groupId: '川藏线',
      p2pPassphrase: '芝麻开门',
      groupTransport: GroupTransport.relay,
      relayServerUrl: server,
      relayToken: token,
    ));
    app = ProviderContainer(overrides: [
      prefsStoreProvider.overrideWithValue(prefs),
      dbProvider.overrideWithValue(this.db),
      groupChatProvider
          .overrideWith((ref) => GroupChat(this.db, home: () async => this.home)),
      voicePlayerProvider.overrideWith((_) => player),
    ]);
    app.listen(groupStatusProvider, (_, s) => phases.add(s.phase));
    app.read(groupLifecycleProvider);
  }

  final String id, server;
  final AppDb db;
  final Directory home;
  late final ProviderContainer app;
  final player = _Player();
  final phases = <GroupPhase>[];

  GroupLifecycle get life => app.read(groupLifecycleProvider);
  GroupStatus get status => app.read(groupStatusProvider);
  List<GroupPeer> get peers => app.read(groupPeersProvider);
  int get online => peers.where((p) => p.online).length;
  Map<String, bool> get unsent => app.read(groupUnsentProvider);

  Future<void> set(AppSettings Function(AppSettings) f) =>
      app.read(settingsProvider.notifier).update(f);

  /// [person] 在队里的完整编号（人~设备）。
  String idOf(String person) =>
      peers.firstWhere((p) => personOf(p.id) == person).id;

  /// 从旧到新，库里那一栏的内容。
  Future<List<String>> chat([String peer = kGroupChat]) async => [
        for (final m in (await GroupChat(db).watch(peer).first).reversed)
          m.content
      ];

  /// 像被系统杀掉一样消失，库和文件留着。
  void kill() => app.dispose();
}

class _Prefs implements PrefsStore {
  _Prefs(this.saved);
  AppSettings saved;

  @override
  Future<AppSettings> load() async => saved;

  @override
  Future<void> save(AppSettings s, {bool byUser = true}) async => saved = s;
}

class _Player extends StateNotifier<String?> implements VoicePlayer {
  _Player() : super(null);
  final played = <String>[];

  @override
  void enqueue(String path) => played.add(path);
  @override
  Future<void> hold(bool on) async {}
  @override
  Future<void> toggle(String path) async {}
}

void main() async {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true; // 每台设备一个库
  // 排行榜要一个放文件的目录。
  final docs = Directory.systemTemp.createTempSync('group_docs');
  TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => docs.path);
  tearDownAll(() => docs.deleteSync(recursive: true));
  final skip = await hasNode() ? false : '没有 node';
  late SpawnedBackend server;
  final phones = <Phone>[];

  Phone phone(String id, {AppDb? db, Directory? home, String token = ''}) {
    final p = Phone(id, server.baseUrl, db: db, home: home, token: token);
    phones.add(p);
    return p;
  }

  Future<Map<String, dynamic>> stats() async {
    final client = HttpClient();
    try {
      final r = await (await client
              .getUrl(Uri.parse('${server.baseUrl}/api/status')))
          .close();
      final j = jsonDecode(await utf8.decodeStream(r)) as Map<String, dynamic>;
      return (j['modules'] as Map)['group'] as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  setUp(() => HttpOverrides.global = null); // 测试框架会把真的网络请求换成 400
  tearDown(() async {
    for (final p in phones) {
      try {
        p.kill();
      } catch (_) {} // 用例里已经杀掉了
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    for (final p in phones) {
      await p.db.close();
      if (p.home.existsSync()) p.home.deleteSync(recursive: true);
    }
    phones.clear();
    await server.stop();
  });

  test('群聊、私聊、语音、位置：各到各的地方，都存下来', () async {
    server = await spawnBackend();
    final a = phone('jia'), b = phone('yi'), c = phone('bing');
    await until(() => [a, b, c].every((p) => p.online == 2));
    await until(() => b.peers.any((p) => p.name == 'JIA'));

    await a.life.sendText('出发');
    await a.life.sendText('悄悄话', to: a.idOf('yi'));
    final clip = Uint8List.fromList(List.generate(30000, (i) => i * 7 & 0xFF));
    await a.life.sendVoice(clip, const Duration(seconds: 8));
    a.life.addFix(GroupFix(time: DateTime.now(), lat: 30.5, lng: 103.5));

    await until(() => a.unsent.isEmpty && b.player.played.isNotEmpty);
    await until(() => b.app.read(groupTrailsProvider)[b.idOf('jia')]?.length == 1);
    final group = await b.chat();
    expect(group.first, '出发');
    expect(GroupChat.voiceOf(group.last)!.seconds, 8);
    expect(await File(b.player.played.single).readAsBytes(), clip);
    expect(await b.chat(b.idOf('jia')), ['悄悄话']);
    expect(await c.chat(c.idOf('jia')), isEmpty);
    expect(await a.chat(a.idOf('yi')), ['悄悄话'], reason: '自己说的也要留着');
    expect(b.app.read(groupUnreadProvider), {kGroupChat, b.idOf('jia')});
    expect(await b.db.select(b.db.peerLocations).get(), hasLength(1));
  }, skip: skip);

  test('手机和车机恢复了同一份备份：同时在队里，互不踢下线', () async {
    server = await spawnBackend();
    final mine = phone('jia'), car = phone('jia'), mate = phone('yi');
    await until(() => [mine, car, mate].every((p) => p.online == 2));
    // 名字随后才到，满负载时会晚一点。
    await until(() =>
        mine.peers.map((p) => p.name).toSet().containsAll({'我的另一台设备', 'YI'}));
    expect(mate.peers.map((p) => personOf(p.id)), ['jia', 'jia']);
    expect(mate.peers.map((p) => p.color).toSet(), hasLength(1),
        reason: '队友眼里是同一个人');

    mine.phases.clear();
    car.phases.clear();
    await Future<void>.delayed(const Duration(seconds: 3));
    expect([...mine.phases, ...car.phases], isEmpty, reason: '被踢掉两秒后就会重连');

    // 在手机上说的，车机上算自己说的：不提醒，更不在车里又放一遍。
    await mine.life.sendText('到哪了');
    await mine.life.sendVoice(Uint8List(3000), const Duration(seconds: 2));
    mine.life.addFix(GroupFix(time: DateTime.now(), lat: 30.5, lng: 103.5));
    await until(() => mate.player.played.isNotEmpty && mine.unsent.isEmpty);
    await until(() => car.app.read(groupTrailsProvider).isNotEmpty);
    final heard = await GroupChat(car.db).watch(kGroupChat).first;
    expect(heard.map((m) => m.outbound), [true, true]);
    expect(car.player.played, isEmpty);
    expect(car.app.read(groupUnreadProvider), isEmpty);
    expect(await car.db.select(car.db.peerLocations).get(), isEmpty);

    // 重启后还是原来那台，不会越来越多。
    final before = mate.peers.map((p) => p.id).toSet();
    mine.kill();
    final again = phone('jia', db: mine.db, home: mine.home);
    await until(() => again.online == 2);
    expect(mate.peers.map((p) => p.id).toSet(), before);
  }, skip: skip);

  test('没信号时说的话：应用被杀掉重开以后接着发，对方只收到一次', () async {
    server = await spawnBackend();
    var a = phone('jia'), b = phone('yi');
    await until(() => a.online == 1 && b.online == 1);
    await a.life.sendText('1');
    await until(() => a.unsent.isEmpty && b.app.read(groupUnreadProvider).isNotEmpty);

    final port = server.port, dir = server.dataDir;
    await server.stop(deleteData: false);
    await until(() => a.status.phase == GroupPhase.connecting);
    await a.life.sendText('2');
    await a.life.sendVoice(
        Uint8List.fromList(List.filled(20000, 9)), const Duration(seconds: 5));
    expect(a.unsent.values, [true, true]);
    await until(() async => (await a.db.readMeta('group_unsent')) != null);
    a.kill();
    b.kill();

    server = await spawnBackend(port: port, dataDir: dir);
    a = phone('jia', db: a.db, home: a.home);
    b = phone('yi', db: b.db, home: b.home);
    await until(() => a.online == 1 && a.unsent.isEmpty);
    await until(() async => (await b.chat()).length == 3);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final got = await b.chat();
    expect(got.take(2), ['1', '2']);
    expect(GroupChat.voiceOf(got.last)!.seconds, 5);
    expect(await a.db.readMeta('group_unsent'), isNull);
  }, skip: skip);

  test('离线时队友说的话，回来以后补上；收过的不会再来一遍', () async {
    server = await spawnBackend();
    final a = phone('jia');
    var b = phone('yi');
    await until(() => a.online == 1 && b.online == 1);
    await a.life.sendText('1');
    await until(() async => (await b.chat()).length == 1);
    await until(() async => (await b.db.readMeta('group_resume')) != null);
    b.kill();
    await until(() => a.online == 0);
    await a.life.sendText('2');
    b = phone('yi', db: b.db, home: b.home);
    await until(() async => (await b.chat()).length == 2);
    expect(await b.chat(), ['1', '2']);
    expect((await stats())['messages'], 2);
  }, skip: skip);

  test('连着开开关关：最后停在最后一次的样子，服务器上不多出连接', () async {
    server = await spawnBackend();
    final a = phone('jia'), b = phone('yi');
    await until(() => a.online == 1 && b.online == 1);
    for (var i = 0; i < 6; i++) {
      a.set((s) => s.copyWith(groupAutoConnect: i.isOdd));
      a.set((s) => s.copyWith(groupId: i.isOdd ? '川藏线' : '别的群'));
      if (i == 2) await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    await until(() => a.online == 1 && b.online == 1);
    await until(() async => (await stats())['clients'] == 2);

    await a.set((s) => s.copyWith(groupAutoConnect: false));
    await until(() => a.status == kGroupOff && b.online == 0);
    expect(a.peers, isEmpty);
    expect(() => a.life.sendText('x'), throwsStateError);
    expect((await stats())['clients'], 1);
  }, skip: skip);

  test('改昵称、改别的设置都不断线，新名字队友看得到', () async {
    server = await spawnBackend();
    final a = phone('jia'), b = phone('yi');
    await until(() => a.online == 1 && b.online == 1);
    a.phases.clear();
    await a.set((s) => s.copyWith(aiModel: '别的设置'));
    await a.set((s) => s.copyWith(displayName: '老'));
    await a.set((s) => s.copyWith(displayName: '老王'));
    await until(() => b.peers.single.name == '老王');
    expect(a.phases.where((p) => p != GroupPhase.online), isEmpty);
  }, skip: skip);

  test('服务器不让进：停下说原因，改对了再点一次就连上', () async {
    server = await spawnBackend(env: {'GROUP_TOKEN': '开门'});
    final a = phone('jia', token: '不对');
    await until(() => a.status.phase == GroupPhase.stopped);
    expect(a.status.note, contains('访问口令'));
    await a.set((s) => s.copyWith(relayToken: '开门'));
    await until(() => a.status.phase == GroupPhase.online);
  }, skip: skip);

  test('口令不一样：说得出是口令的问题，内容互相看不到', () async {
    server = await spawnBackend();
    final a = phone('jia'), b = phone('yi');
    await until(() => a.online == 1 && b.online == 1);
    await b.set((s) => s.copyWith(p2pPassphrase: '西瓜开门'));
    await until(() => a.peers.single.locked);
    await until(() => b.peers.singleOrNull?.locked ?? false);
    await a.life.sendText('看得到吗');
    await until(() => a.unsent.isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await b.chat(), isEmpty);

    await b.set((s) => s.copyWith(p2pPassphrase: '芝麻开门'));
    await until(() => !a.peers.single.locked && b.peers.singleOrNull?.name == 'JIA');
  }, skip: skip);
}

Future<void> until(dynamic Function() ok,
    {Duration limit = const Duration(seconds: 30)}) async {
  final end = DateTime.now().add(limit);
  while (await ok() != true) {
    if (DateTime.now().isAfter(end)) fail('等了 $limit 还没等到');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
