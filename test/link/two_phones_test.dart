import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/core/prefs.dart';
import 'package:explore_journal/core/settings_file.dart';
import 'package:explore_journal/services/device/shared_settings.dart';
import 'package:explore_journal/services/link/link_auth.dart';
import 'package:explore_journal/services/link/link_book.dart';
import 'package:explore_journal/services/link/link_car.dart';
import 'package:explore_journal/services/link/link_host.dart';
import 'package:explore_journal/services/link/link_phone.dart';
import 'package:explore_journal/services/link/link_sync.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/link_rig.dart';

/// 两台手机互相连：都打开那一页才看得见对方，说清楚是谁的才同步设置，足迹默认不碰。另一台在
/// 另一个 isolate 里，见 link_rig.dart。

// 在另一台手机上做的事。只能是顶层函数，不然带不过去。
Future<void> _aim(LinkDevice d, Object? port) async =>
    d.net.at[RigNet.gate] = port as int;
Future<void> _close(LinkDevice d, Object? _) async => d.phone.unwatch();
Future<void> _background(LinkDevice d, Object? _) async => d.door.leave();
Future<String?> _code(LinkDevice d, Object? _) async => d.door.code?.digits;
Future<void> _write(LinkDevice d, Object? title) async =>
    d.write(title as String);
Future<List<String>> _titles(LinkDevice d, Object? _) => d.titles();
Future<void> _want(LinkDevice d, Object? what) async =>
    d.door.want(what as String);
Future<Map<String, dynamic>> _settings(LinkDevice d, Object? _) async =>
    d.container.read(settingsProvider).toJson();
Future<void> _setCloud(LinkDevice d, Object? user) => d.container
    .read(settingsProvider.notifier)
    .update((s) => s.copyWith(
        webdavUrl: 'https://theirs', webdavUser: '$user', webdavPass: 'theirs'));
Future<void> _setTile(LinkDevice d, Object? url) => d.container
    .read(settingsProvider.notifier)
    .update((s) => s.copyWith(customOsmTileUrl: url as String));

/// 它去连这边：点找到的那一台。[ms] 是连过来要多久。
Future<void> _tap(LinkDevice d, Object? ms) async {
  await until(() => d.phone.found.isNotEmpty, what: '另一台也找到了这台');
  d.net.lag = Duration(milliseconds: ms as int? ?? 0);
  await d.phone.connect(d.phone.found.single);
}

Future<void> _type(LinkDevice d, Object? digits) =>
    d.phone.answer(digits as String);
Future<void> _dialGate(LinkDevice d, Object? _) =>
    d.phone.connectTo(RigNet.gate);

/// 它这会儿怎么样了。
Future<({LinkPhase phase, int guests, int visitors, int known, String? problem})>
    _how(LinkDevice d, Object? _) async => (
          phase: d.phone.phase,
          guests: d.door.guests.length,
          visitors: d.phone.visitors.length,
          known: d.phone.known.length,
          problem: d.phone.problem,
        );

final _seen = <String>{};
Future<void> _watchSteps(LinkDevice d, Object? _) async {
  final step = d.container.read(linkDeskProvider).step;
  step.addListener(() {
    if (step.value case final s?) _seen.add(s.text);
  });
}

Future<Set<String>> _steps(LinkDevice d, Object? _) async => _seen;

/// 另开一扇门，进出的设置都记下来，返回端口。
final _passed = <String>[];
Future<int> _spy(LinkDevice d, Object? _) async {
  final desk = d.container.read(linkDeskProvider);
  final host = LinkHost(await LinkBook.open('另一台'),
      kind: LinkKind.phone, port: 0, serve: (ask, phone) async {
    final reply = await desk.serve(ask, phone);
    if (ask.what == 'settings') {
      _passed.addAll([utf8.decode(ask.body!), utf8.decode(reply.body!)]);
    }
    return reply;
  });
  await host.start();
  host.addListener(() => _spied = host.code?.digits);
  return host.port;
}

String? _spied;
Future<String?> _spyCode(LinkDevice d, Object? _) async => _spied;
Future<List<String>> _spyBag(LinkDevice d, Object? _) async {
  final all = [..._passed];
  _passed.clear();
  return all;
}

/// 别人占得到那个端口吗。
Future<bool> _free(int port) async {
  try {
    await (await ServerSocket.bind(InternetAddress.anyIPv4, port)).close();
    return true;
  } on SocketException catch (_) {
    return false;
  }
}

void main() {
  late Directory tmp;
  late LinkDevice me;
  late FarDevice other;
  late LinkPhone phone;

  setUp(() async {
    quickLink();
    tmp = await Directory.systemTemp.createTemp('two_phones');
  });

  /// 开两台手机。编号给了就用它，不然随机。[first] = 这台先装好的。
  Future<void> boot({String? mine, String? theirs, bool first = false}) async {
    Future<void> here() async => me = await LinkDevice.boot('${tmp.path}/me',
        car: false, prefs: {if (mine != null) 'link.id': mine});
    if (first) await here();
    other = await FarDevice.boot('${tmp.path}/other',
        car: false, prefs: {if (theirs != null) 'link.id': theirs});
    if (!first) await here();
    phone = me.phone;
    addTearDown(() async {
      await me.close();
      await other.kill();
      await wipe(tmp);
    });
  }

  /// 两台都打开那一页，返回另一台等着的端口。
  Future<int> bothOpen() async {
    final theirs = await other.run(openPage);
    await other.run(_aim, await openPage(me, theirs));
    return theirs;
  }

  Future<int> pair() async {
    final port = await bothOpen();
    await until(() => phone.found.isNotEmpty, what: '找到另一台');
    expect(phone.found.single.kind, LinkKind.phone);
    await phone.connect(phone.found.single);
    expect(phone.problem, isNull);
    expect(phone.phase, LinkPhase.pairing);
    await phone.answer((await other.run(_code))!);
    expect(phone.problem, isNull);
    expect(phone.phase, LinkPhase.linked);
    return port;
  }

  Future<LinkResult> sync() async {
    await phone.sync(phone.plan);
    expect(phone.problem, isNull);
    return phone.result!;
  }

  AppSettings mine() => me.container.read(settingsProvider);
  Future<void> change(AppSettings Function(AppSettings s) to) =>
      me.container.read(settingsProvider.notifier).update(to);

  test('都打开那一页就看得见对方；没说是谁的手机，什么都不同步', () async {
    await boot();
    await change((s) => s.copyWith(amapApiKey: '我的'));
    await openPage(me, await other.run(openPage));
    await other.run(_aim, me.door.port);
    await until(() => phone.found.isNotEmpty);
    // 自己也在等着，听得见自己喊，不能把自己列进来。
    me.net.heard.add((host: RigNet.mine, text: await answerOf(me, null)));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect([for (final f in phone.found) f.car.name], ['另一台']);

    await phone.connect(phone.found.single);
    await phone.answer((await other.run(_code))!);
    expect(phone.phase, LinkPhase.linked);
    expect(phone.kind, LinkKind.phone);
    expect(phone.peer!.skip, isNull);
    expect(phone.plan.isEmpty, isTrue);
    // 那头点「现在同步」也一样，先等这边说清楚。
    await other.run(_want, 'sync');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect((phone.result, phone.problem, phone.busy), (null, null, false));
    expect((await other.run(_settings))['amapApiKey'], isNull);
    final how = await other.run(_how);
    expect((how.guests, how.visitors, how.known), (1, 1, 0));
  });

  Object? who(Map<String, dynamic> s) =>
      [for (final k in kIdentitySettings) s[k]].join(' ');

  test('也是我的：设置两边都全，连同云端的账号；足迹各是各的', () async {
    await boot();
    await change((s) => s.copyWith(
        webdavUrl: 'https://mine', webdavUser: '我', webdavPass: 'secret-pass'));
    await other.run(_setTile, 'https://t/{z}/{x}/{y}');
    await me.write('我写的');
    await other.run(_write, '那台写的');
    await pair();
    await phone.setMine(true);
    expect(phone.groups, SharedGroup.values.toSet());
    expect((phone.wantsData, phone.wantsPhotos), (false, false));

    final r = await sync();
    expect(r.phoneGroups, {SharedGroup.map});
    expect(r.carGroups, {SharedGroup.cloud});
    expect(r.lines, ['这台手机更新了 设置（地图）', '那台手机更新了 设置（云同步和图床）']);
    expect(mine().customOsmTileUrl, 'https://t/{z}/{x}/{y}');
    final theirs = await other.run(_settings);
    expect((theirs['webdavUser'], theirs['webdavPass']), ('我', 'secret-pass'));
    expect(await me.titles(), ['我写的']);
    expect(await other.run(_titles), ['那台写的']);
    expect((await sync()).nothingNew, isTrue);
  });

  for (final first in [false, true]) {
    test('也是我的：两台认同一个身份，听先装好的那台（${first ? '这台' : '那台'}先）', () async {
      await boot(first: first);
      final ours = who(mine().toJson());
      final theirs = who(await other.run(_settings));
      expect(ours, isNot(theirs));
      await pair();
      await phone.setMine(true);
      expect((await sync()).nothingNew, isTrue, reason: '身份不当成换了设置来报');
      final winner = first ? ours : theirs;
      expect(who(mine().toJson()), winner);
      expect(who(await other.run(_settings)), winner);
    });
  }

  test('换手机：新手机上点一下旧的，旧的配好的全都过来，旧的原样不动', () async {
    await boot();
    await other.run(_setCloud, '用了三年');
    await other.run(_setTile, 'https://t/{z}/{x}/{y}');
    final before = await other.run(_settings);
    await pair();
    await phone.setMine(true);
    final r = await sync();
    expect(r.phoneGroups, {SharedGroup.cloud, SharedGroup.map});
    expect(r.carGroups, isEmpty);
    expect(await other.run(_settings), before);
    final now = mine().toJson();
    for (final g in SharedGroup.values) {
      expect(g.sameIn(now, before), isTrue, reason: g.label);
    }
    expect(mine().webdavPass, 'theirs');
    expect(who(now), who(before));
  });

  test('别人的：云端的账号、外观、个人资料、身份都不带，别的照样同步', () async {
    await boot();
    await change((s) => s.copyWith(
        webdavUrl: 'https://mine', webdavUser: '我', amapApiKey: 'map-key'));
    final ours = who(mine().toJson());
    final was = who(await other.run(_settings));
    await pair();
    await phone.setMine(false);
    expect(SharedGroup.values.toSet().difference(phone.groups),
        {SharedGroup.cloud, SharedGroup.look, SharedGroup.profile});
    final r = await sync();
    expect(r.carGroups, {SharedGroup.map});
    expect(r.phoneGroups, isEmpty);
    final theirs = await other.run(_settings);
    expect(theirs['amapApiKey'], 'map-key');
    expect((theirs['webdavUrl'] ?? '', theirs['webdavUser'] ?? ''), ('', ''));
    expect((who(mine().toJson()), who(theirs)), (ours, was));
    // 选过的下次还在；和车机选的各记各的。
    expect((await LinkBook.open('')).peers.single.skip,
        unorderedEquals(['cloud', 'look', 'profile']));
  });

  test('身份的钥匙只在自己的两台之间传：说是别人的，两头都不拿出来', () async {
    await boot();
    await openPage(me, await other.run(_spy));
    await until(() => phone.found.isNotEmpty);
    await phone.connect(phone.found.single);
    await phone.answer((await other.run(_spyCode))!);
    for (final isMine in [false, true]) {
      await phone.setMine(isMine);
      await sync();
      final passed = await other.run(_spyBag);
      expect(passed, hasLength(2), reason: '去一份，回一份');
      for (final doc in passed) {
        for (final k in kIdentitySettings) {
          expect(doc.contains(k), isMine, reason: '$k，$isMine');
        }
      }
    }
  });

  test('两台连着不同的云端：不动它，说一声', () async {
    await boot();
    await change((s) => s.copyWith(
        webdavUrl: 'https://mine', webdavUser: '我', webdavPass: 'mine-pass'));
    await other.run(_setCloud, '那台');
    await pair();
    await phone.setMine(true);
    final r = await sync();
    expect(r.notes.single, contains('两边连的云端不一样'));
    expect(mine().webdavUser, '我');
    expect((await other.run(_settings))['webdavUser'], '那台');
  });

  test('足迹自己打开了才并到一起；做到哪一步，两边都说得清是哪一台', () async {
    await boot();
    await me.write('我写的');
    await me.walk(DateTime(2026, 12, 1, 8));
    await other.run(_write, '那台写的');
    await other.run(_watchSteps);
    await pair();
    await phone.setMine(false);
    await phone.choose(data: true);
    final here = <String>{};
    phone.addListener(() {
      if (phone.step case final s?) here.add(s.text);
    });
    final r = await sync();
    expect(r.lines, contains('这台手机更新了 旅行手账 1 条'));
    expect(r.lines, contains('那台手机更新了 旅行手账 1 条、轨迹点 50 条'));
    expect(await me.titles(), ['我写的', '那台写的']);
    expect(await other.run(_titles), ['我写的', '那台写的']);
    expect(here, contains('那台手机正在整理它的内容…'));
    expect(here, contains('那台手机正在收下这台手机的内容…'));
    final there = await other.run(_steps);
    expect(there, contains('这台手机正在整理它的内容…'));
    expect(there, contains('这台手机正在收下那台手机的内容…'));
    expect({...here, ...there}.where((s) => s.contains('车机')), isEmpty);
  });

  test('日志两台都拿得到；记不记录是那台自己的事，这边说了不算', () async {
    await boot();
    await pair();
    final logs = await phone.logs();
    expect(logs.withCar, isTrue);
    final names = [
      for (final f in ZipDecoder().decodeBytes(logs.bytes).files) f.name,
    ];
    expect(names, containsAll(['这台手机/设备.txt', '那台手机/设备.txt']));
    final theirs = utf8.decode(ZipDecoder()
        .decodeBytes(logs.bytes)
        .files
        .firstWhere((f) => f.name == '那台手机/互联大事记.txt')
        .content as List<int>);
    expect(theirs, contains('和「Redmi K40 Pro+」配对好了'));

    await phone.record(true);
    expect('${phone.problem}', contains('那台手机'));
    expect(phone.status!.recording, isFalse);
  });

  for (final (who, mine, theirs) in [
    ('这台', '1' * 32, 'e' * 32),
    ('那台', 'e' * 32, '1' * 32),
  ]) {
    test('两台同时点了对方：$who接着连，另一台亮数字，只连成一条', () async {
      await boot(mine: mine, theirs: theirs);
      await bothOpen();
      await until(() => phone.found.isNotEmpty);
      // 都在路上走一会儿，对方来敲门时，两边都已经点过了。
      me.net.lag = const Duration(milliseconds: 500);
      await Future.wait([
        other.run(_tap, 500),
        phone.connect(phone.found.single),
      ]);
      if (who == '这台') {
        expect(phone.phase, LinkPhase.pairing);
        await until(() async => (await other.run(_how)).phase == LinkPhase.looking);
        expect((await other.run(_how)).problem, isNull);
        expect(me.door.code, isNull);
        await phone.answer((await other.run(_code))!);
        await until(() => phone.phase == LinkPhase.linked);
        expect((await other.run(_how)).guests, 1);
      } else {
        await until(() => me.door.code != null);
        await until(() => phone.phase == LinkPhase.looking);
        expect(phone.problem, isNull);
        expect(await other.run(_code), isNull);
        await other.run(_type, me.door.code!.digits);
        expect((await other.run(_how)).phase, LinkPhase.linked);
        await until(() => me.door.guests.length == 1);
      }
      // 再过几轮，也还是只有这一条。
      await Future<void>.delayed(const Duration(milliseconds: 700));
      final how = await other.run(_how);
      expect(phone.phase == LinkPhase.linked, who == '这台');
      expect(how.phase == LinkPhase.linked, who == '那台');
      expect(me.door.guests.length + how.guests, 1);
    });
  }

  test('配过的两台再打开那一页就自己连上，还是原来那台去连', () async {
    await boot();
    await pair();
    phone.unwatch();
    await other.run(_close);
    await until(() => phone.phase == LinkPhase.idle);
    await bothOpen();
    await until(() => phone.phase == LinkPhase.linked, what: '自己连上');
    expect(phone.found, isEmpty);
    final how = await other.run(_how);
    expect((how.phase == LinkPhase.linked, how.guests), (false, 1));
  });

  test('这边关上那一页就断开，也不再等着；那边关上，端口马上放开', () async {
    await boot();
    final theirs = await pair();
    expect(await _free(me.door.port), isFalse);
    phone.unwatch();
    await until(() => phone.phase == LinkPhase.idle, what: '断开');
    await until(() => _free(me.door.port), what: '这台不等了');
    await until(() async => (await other.run(_how)).guests == 0);

    expect(await _free(theirs), isFalse);
    await other.run(_close);
    await until(() => _free(theirs), what: '那台不等了');
    // 再打开还是这个门。
    expect(await other.run(openPage), theirs);
  });

  test('还没连上就关了那一页：对方亮出来的数字收回去，配过的也不挂着', () async {
    await boot();
    final theirs = await bothOpen();
    await until(() => phone.found.isNotEmpty);
    me.net.lag = const Duration(milliseconds: 300);
    final asking = phone.connect(phone.found.single);
    phone.unwatch();
    await asking;
    expect(phone.phase, LinkPhase.idle);
    await until(() async => await other.run(_code) == null, what: '数字收回去');

    await openPage(me, theirs);
    await until(() => phone.found.isNotEmpty);
    await phone.connect(phone.found.single);
    await phone.answer((await other.run(_code))!);
    phone.unwatch();
    await until(() => phone.phase == LinkPhase.idle);
    await openPage(me, theirs);
    await until(() => phone.phase == LinkPhase.joining, what: '自己去连');
    phone.unwatch();
    await until(() => phone.phase == LinkPhase.idle, what: '连上也散了');
    await until(() async => (await other.run(_how)).guests == 0);
  });

  test('正同步着，哪边先关上那一页，都先做完再散', () async {
    await boot();
    await me.walk(DateTime(2026, 12, 1, 8));
    await other.run(_write, '那台写的');
    final theirs = await pair();
    await phone.setMine(false);
    await phone.choose(data: true);
    var left = false;
    void leave() {
      if (left || (phone.step?.at ?? 0) < .2) return;
      left = true;
      other.run(_close);
      phone.unwatch();
    }

    phone.addListener(leave);
    await phone.sync(phone.plan);
    phone.removeListener(leave);
    expect(left, isTrue);
    expect(phone.problem, isNull);
    expect(phone.result!.toPhone, isNotEmpty);
    expect(await me.titles(), ['那台写的']);
    await until(() => phone.phase == LinkPhase.idle, what: '做完就散');
    await until(() => _free(theirs), what: '那台不等了');
  });

  test('应用从最近任务里划掉：正同步着也当场放开端口', () async {
    await boot();
    await other.run(_write, '那台写的');
    final theirs = await pair();
    await phone.setMine(false);
    await phone.choose(data: true);
    var left = false;
    phone.addListener(() {
      if (left || (phone.step?.at ?? 0) < .1) return;
      left = true;
      other.run(_background);
    });
    await phone.sync(phone.plan);
    expect('${phone.problem}', contains('和那台手机断开了'));
    await until(() => _free(theirs));
  });

  test('没开着那一页时，不去找另一台手机，也不连', () async {
    await boot();
    await pair();
    phone.unwatch();
    await until(() => phone.phase == LinkPhase.idle);
    var before = me.net.dials;
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(me.net.dials, before, reason: '只配过手机，平时不用找');

    // 还配过车机的，平时要找车机。碰巧敲到了那台手机，也当没看见。
    await (await LinkBook.open('')).add(
        LinkPeer('c' * 32, '坦克 400', host: '192.168.43.7', skip: const []),
        Uint8List(32));
    phone.setFront(true);
    before = me.net.dials;
    await until(() => me.net.dials > before + 3, what: '找车机');
    expect(phone.found, isEmpty);
    expect(phone.phase, LinkPhase.idle);
    expect((await other.run(_how)).guests, 0);
  });

  test('连着车机时点一下另一台手机，就换成它；各选各的', () async {
    await boot();
    final car = await FarDevice.boot('${tmp.path}/car');
    addTearDown(car.kill);
    await openPage(me, car.port);
    await until(() => phone.found.isNotEmpty);
    await phone.connect(phone.found.single);
    // 人输数字要好几秒。
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await phone.answer((await car.run(_code))!);
    expect((phone.phase, phone.kind), (LinkPhase.linked, LinkKind.car));
    expect(phone.wantsData, isTrue);

    // 连着车机，也还看得见旁边那台手机。
    const at = '192.168.43.30';
    me.net.at[at] = await other.run(openPage);
    me.net.heard.add((host: at, text: await other.run(answerOf)));
    await until(() => phone.found.isNotEmpty, what: '看见另一台手机');
    expect(phone.found.single.car.name, '另一台');
    await phone.connect(phone.found.single);
    await phone.answer((await other.run(_code))!);
    expect((phone.phase, phone.kind), (LinkPhase.linked, LinkKind.phone));
    await until(() async => (await car.run(_how)).guests == 0);
    expect(phone.wantsData, isFalse);
    expect(phone.groups, isEmpty);
    await phone.setMine(false);

    // 车机也认得，点一下再换回去，选过的还在。
    await until(() => phone.found.any((f) => f.kind == LinkKind.car));
    await phone.connect(phone.found.single);
    expect((phone.phase, phone.kind), (LinkPhase.linked, LinkKind.car));
    expect(phone.wantsData, isTrue);
    expect(phone.groups, SharedGroup.values.toSet());
    await until(() async => (await other.run(_how)).guests == 0);
  });

  test('照地址连：填成自己的说清楚；已经连过来的那台不会连出两条', () async {
    await boot();
    await pair();
    await other.run(_dialGate);
    final how = await other.run(_how);
    expect((how.phase == LinkPhase.linked, how.problem), (false, null));
    expect(phone.phase, LinkPhase.linked);
    expect(me.door.guests, isEmpty);

    await phone.forget(phone.known.single.id);
    await until(() => phone.phase == LinkPhase.looking);
    me.net.at[RigNet.mine] = me.door.port;
    await phone.connectTo(RigNet.mine);
    expect('${phone.problem}', contains('这台手机自己的地址'));
    expect(phone.known, isEmpty);
  });

  test('那台忘掉了这台：点一下重新配，还是一台', () async {
    await boot();
    await pair();
    await other.run(_forgetGuests);
    await until(() => phone.found.any(phone.needsPairing));
    await phone.connect(phone.found.single);
    expect(phone.phase, LinkPhase.pairing);
    await phone.answer((await other.run(_code))!);
    expect(phone.phase, LinkPhase.linked);
    expect(phone.known, hasLength(1));
    final how = await other.run(_how);
    expect((how.visitors, how.known), (1, 0));
  });

  test('这台忘掉了那台，换那台来连：两边都换了位置，不会各记各的', () async {
    await boot();
    await pair();
    await other.run(_forgetGuests);
    await phone.forget(phone.known.single.id);
    await other.run(_tap);
    await until(() => me.door.code != null);
    await other.run(_type, me.door.code!.digits);
    final how = await other.run(_how);
    expect((how.phase, how.known, how.visitors), (LinkPhase.linked, 1, 0));
    expect((phone.known.length, phone.visitors.length), (0, 1));
    expect(phone.found, isEmpty, reason: '它自己会来，不列成能点的');
  });
}

Future<void> _forgetGuests(LinkDevice d, Object? _) async {
  for (final v in d.door.known) {
    await d.door.forget(v.id);
  }
}
