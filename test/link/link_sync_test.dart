import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/drift.dart' show Value;
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/device/app_update.dart';
import 'package:explore_journal/services/device/shared_settings.dart';
import 'package:explore_journal/services/link/link_auth.dart';
import 'package:explore_journal/services/link/link_car.dart';
import 'package:explore_journal/services/link/link_line.dart';
import 'package:explore_journal/services/link/link_phone.dart';
import 'package:explore_journal/services/link/link_settings.dart';
import 'package:explore_journal/services/link/link_sync.dart';
import 'package:explore_journal/services/link/link_wire.dart';
import 'package:explore_journal/services/media/journal_media_store.dart';
import 'package:explore_journal/services/sync/onedrive_sync_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/link_rig.dart';

/// 手机和车机真的连起来，把该做的事都做一遍。车机在另一个 isolate 里，见 link_rig.dart。

// 在车机上做的事。只能是顶层函数，不然带不过去。
Future<String?> _code(LinkDevice car, Object? _) async =>
    car.door.code?.digits;
Future<List<String>> _titles(LinkDevice car, Object? _) => car.titles();
Future<int> _points(LinkDevice car, Object? _) => car.points();
Future<void> _write(LinkDevice car, Object? title) async =>
    car.write(title as String);
Future<void> _walk(LinkDevice car, Object? day) =>
    car.walk(DateTime(2026, 12, day as int, 8));
Future<void> _want(LinkDevice car, Object? what) async =>
    car.door.want(what as String);
Future<void> _forget(LinkDevice car, Object? _) async {
  final c = car.door;
  await c.forget(c.known.single.id);
}

Future<int> _phones(LinkDevice car, Object? _) async =>
    car.door.guests.length;
Future<bool> _synced(LinkDevice car, Object? _) async =>
    car.door.known.single.synced != null;
Future<Map<String, dynamic>> _settings(LinkDevice car, Object? _) async =>
    car.container.read(settingsProvider).toJson();
Future<void> _setWebdav(LinkDevice car, Object? user) => car.container
    .read(settingsProvider.notifier)
    .update((s) => s.copyWith(webdavUser: user as String));
Future<void> _setMap(LinkDevice car, Object? key) => car.container
    .read(settingsProvider.notifier)
    .update((s) => s.copyWith(amapApiKey: key as String));

final _gate = Completer<void>();
Future<void> _busy(LinkDevice car, Object? _) async {
  unawaited(car.container.read(syncGateProvider).run(() => _gate.future));
}

Future<void> _free(LinkDevice car, Object? _) async => _gate.complete();

/// 做到一半断了线，还没停好，手机又连回来接着要。返回头一回是不是真的断在半路。
Future<bool> _askAgain(LinkDevice car, Object? _) async {
  final desk = car.container.read(linkDeskProvider), lost = CancelToken();
  Future<LinkReply> ask(CancelToken cancel, [void Function()? onStep]) =>
      desk.serve(
          LinkAsk('relay.fill', const {}, null, cancel, (_) => onStep?.call()),
          (id: 'x' * 32, name: '手机'));
  Future<LinkReply>? again;
  final cut = await ask(lost, () {
    if (again != null) return;
    lost.cancel();
    again = ask(CancelToken())..ignore();
  }).then((_) => false, onError: (_) => true);
  await again!;
  return cut;
}

/// 车机上拍了一张 [name]，写进一篇手账。
Future<void> _shoot(LinkDevice car, Object? name) async {
  final file = await _photo(car, name as String);
  await car.write('车上拍的', photo: file);
}

/// 存一张照片，返回手账里记的位置。两台设备上的位置写出来一样，文件却各是各的，所以这里
/// 给一个谁那儿都没有的。
Future<String> _photo(LinkDevice d, String name) async {
  await File('${(await JournalMediaStore.dir()).path}/$name')
      .writeAsBytes(utf8.encode('照片 $name' * 500));
  return '/data/user/0/ej/app_flutter/journal_media/$name';
}

Future<String?> _find(LinkDevice car, Object? name) async {
  final path = await JournalMediaStore.find('/somewhere/else/$name');
  return path == null ? null : File(path).readAsString();
}

/// 车机上只剩 [free] 字节；不说剩多少，就是写着写着才发现满了。
Future<void> _squeeze(LinkDevice car, Object? free) async {
  FakeUpdater.full = free == null;
  if (free is int) FakeUpdater.free = free;
}

/// 关掉「允许手机连接」，返回还在不在等。
Future<bool> _shut(LinkDevice car, Object? _) async {
  final c = car.door;
  await c.setOn(false);
  return c.listening;
}

Future<(UpdateStep, Uint8List?, Object?)> _update(
    LinkDevice car, Object? _) async {
  final s = car.container.read(updateProvider);
  final dir = Directory('${car.dir.path}/update');
  final apk = !dir.existsSync()
      ? null
      : dir.listSync().whereType<File>().where((f) => f.path.endsWith('.apk'));
  return (
    s.step,
    apk == null || apk.isEmpty ? null : await apk.single.readAsBytes(),
    '${s.error}'
  );
}

void main() {
  late Directory tmp;
  late FarDevice car;
  late LinkDevice me;
  late LinkPhone phone;
  late RigNet net;

  setUp(() async {
    quickLink();
    tmp = await Directory.systemTemp.createTemp('link');
    car = await FarDevice.boot('${tmp.path}/car');
    net = RigNet(gateway: car.port);
    me = await LinkDevice.boot('${tmp.path}/phone', car: false, net: net);
    phone = me.container.read(linkPhoneProvider);
  });
  tearDown(() async {
    await me.close();
    await car.kill();
    await wipe(tmp);
  });

  Future<void> pair() async {
    await phone.watch();
    await until(() => phone.found.isNotEmpty, what: '找到车机');
    expect(phone.needsPairing(phone.found.single), isTrue);
    await phone.connect(phone.found.single);
    expect(phone.problem, isNull);
    expect(phone.phase, LinkPhase.pairing);
    await phone.answer((await car.run(_code))!);
    expect(phone.problem, isNull);
    expect(phone.phase, LinkPhase.linked);
  }

  Future<LinkResult> sync(
      [LinkPlan plan = const LinkPlan(photos: false)]) async {
    await phone.sync(plan);
    expect(phone.problem, isNull);
    return phone.result!;
  }

  group('足迹和手账', () {
    test('两边互相补齐，再来一次什么都不用传', () async {
      await me.write('手机写的');
      await me.walk(DateTime(2026, 12, 1, 8));
      await car.run(_write, '车上写的');
      await car.run(_walk, 9);
      await pair();
      final steps = <double>[];
      phone.addListener(() {
        if (phone.step case final s?) steps.add(s.at);
      });
      final r = await sync();
      expect(r.lines, [
        '手机更新了 旅行手账 1 条、轨迹点 50 条',
        '车机更新了 旅行手账 1 条、轨迹点 50 条',
      ]);
      expect(await me.titles(), ['手机写的', '车上写的']);
      expect(await car.run(_titles), ['手机写的', '车上写的']);
      expect(await me.points(), 100);
      expect(await car.run(_points), 100);
      expect(steps, [...steps]..sort(), reason: '进度只往前走');
      expect(steps.last, inInclusiveRange(0.7, 1));
      expect(phone.peer!.synced, isNotNull);
      expect(await car.run(_synced), isTrue);

      final again = await sync();
      expect(again.nothingNew, isTrue);
      expect(again.lines, ['两边本来就一样']);
    });

    test('一边改过、删掉的，另一边跟着', () async {
      final keep = await me.write('留着');
      final gone = await me.write('不要了');
      await pair();
      await sync();
      expect(await car.run(_titles), ['不要了', '留着']);

      await me.db.deleteJournalById(gone);
      await me.db.updateJournal(
          keep, const JournalEntriesCompanion(title: Value('改过了')));
      await car.run(_write, '车上又写了');
      await sync();
      expect(await car.run(_titles), ['改过了', '车上又写了']);
      expect(await me.titles(), ['改过了', '车上又写了']);
    });

    test('做到一半断了，重新连上接着做完，一条不多一条不少', () async {
      for (var i = 0; i < 5; i++) {
        await me.walk(DateTime(2026, 6 + i, 1, 8));
        await car.run(_walk, i + 1);
      }
      await me.write('手机写的');
      await pair();
      for (final cutAt in [0.1, 0.4, 0.6, 0.76]) {
        void cut() {
          if ((phone.step?.at ?? 0) >= cutAt) net.cut();
        }

        phone.addListener(cut);
        await phone.sync(const LinkPlan(photos: false));
        phone.removeListener(cut);
        expect('${phone.problem}', contains('和车机断开了'), reason: '断在 $cutAt');
        net.down = false;
        // 认识的车机，自己就连回去了。
        await until(() => phone.phase == LinkPhase.linked, what: '自己连回去');
      }
      await sync();
      expect(await me.points(), 500);
      expect(await car.run(_points), 500);
      expect(await car.run(_titles), ['手机写的']);
      expect((await sync()).nothingNew, isTrue);
    });

    test('中途停下，不当成出错', () async {
      await me.walk(DateTime(2026, 12, 1, 8));
      await pair();
      void stop() {
        if ((phone.step?.at ?? 0) > 0) phone.cancel();
      }

      phone.addListener(stop);
      await phone.sync(const LinkPlan(photos: false));
      phone.removeListener(stop);
      expect(phone.problem, isNull);
      expect(phone.result, isNull);
      expect(phone.busy, isFalse);
      expect(phone.phase, LinkPhase.linked);
      await sync();
      expect(await car.run(_points), 50);
    });

    test('车机正在做别的同步，说清楚', () async {
      await pair();
      await car.run(_busy);
      await phone.sync(const LinkPlan(photos: false));
      expect('${phone.problem}', contains('车机正在做别的同步'));
      await car.run(_free);
      await sync();
    });

    test('上一回断在半路、车机还没停好，又来同步：等它停好，不说成正忙', () async {
      await car.run(_walk, 9);
      expect(await car.run(_askAgain), isTrue, reason: '头一回确实断在半路');
    });

    test('手账里没上传的照片，哪边缺就从另一边补', () async {
      await me.write('手机拍的', photo: await _photo(me, 'a1.jpg'));
      await car.run(_shoot, 'b2.jpg');
      await pair();
      final r = await sync(const LinkPlan());
      expect((r.photosSent, r.photosGot), (1, 1));
      expect(r.lines.first, contains('照片 1 张'));
      expect(await car.run(_find, 'a1.jpg'), '照片 a1.jpg' * 500);
      expect(await _find(me, 'b2.jpg'), '照片 b2.jpg' * 500);
      expect((await sync(const LinkPlan())).nothingNew, isTrue);
    });
  });

  group('设置', () {
    const cloud = {SharedGroup.cloud}, map = {SharedGroup.map};
    LinkPlan only(Set<SharedGroup> groups,
            [LinkWinner winner = LinkWinner.newer]) =>
        LinkPlan(data: false, photos: false, groups: groups, winner: winner);

    test('手机上配好的，连同密码一起到车机；没选的那组不动', () async {
      await me.container.read(settingsProvider.notifier).update((s) =>
          s.copyWith(
              webdavUrl: 'https://dav.example',
              webdavUser: '我',
              webdavPass: 'secret-pass',
              amapApiKey: 'map-key'));
      await pair();
      final r = await sync(only(cloud));
      expect(r.carGroups, cloud);
      expect(r.phoneGroups, isEmpty);
      expect(r.lines, ['车机更新了 设置（云同步和图床）']);
      final theirs = await car.run(_settings);
      expect(theirs['webdavUrl'], 'https://dav.example');
      expect(theirs['webdavPass'], 'secret-pass');
      expect(theirs['amapApiKey'], isNull);
      // 认同一个身份：排行榜和组队里不会冒出两个自己。
      expect(theirs['selfPeerId'],
          me.container.read(settingsProvider).selfPeerId);
    });

    test('各改各的都留得住；同一项听后改的', () async {
      await me.container
          .read(settingsProvider.notifier)
          .update((s) => s.copyWith(amapApiKey: '先'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await car.run(_setMap, '后');
      await me.container
          .read(settingsProvider.notifier)
          .update((s) => s.copyWith(customOsmTileUrl: 'https://t/{z}/{x}/{y}'));
      await pair();
      final r = await sync(only(map));
      expect(r.phoneGroups, map);
      expect(r.carGroups, map);
      final mine = me.container.read(settingsProvider);
      final theirs = await car.run(_settings);
      expect(mine.amapApiKey, '后');
      expect(theirs['amapApiKey'], '后');
      expect(theirs['customOsmTileUrl'], 'https://t/{z}/{x}/{y}');
    });

    test('车机正在用的云端地址，平时不动；说了以手机为准才换', () async {
      await me.container.read(settingsProvider.notifier).update((s) => s.copyWith(
          webdavUrl: 'https://a', webdavUser: '手机', webdavPass: 'aaaaaa'));
      await pair();
      expect((await sync(only(cloud))).notes, isEmpty);
      await car.run(_setWebdav, '车机');
      await me.container
          .read(settingsProvider.notifier)
          .update((s) => s.copyWith(webdavUser: '新的'));
      expect((await sync(only(cloud))).notes, isNotEmpty, reason: '没换要说一声');
      expect((await car.run(_settings))['webdavUser'], '车机');
      final r = await sync(only(cloud, LinkWinner.phone));
      expect(r.carGroups, cloud);
      expect(r.notes, isEmpty);
      expect((await car.run(_settings))['webdavUser'], '新的');
    });

    test('以车机为准：手机上选中的几组整个换掉', () async {
      await car.run(_setMap, '车机的');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await me.container.read(settingsProvider.notifier).update((s) =>
          s.copyWith(amapApiKey: '手机的', customOsmTileUrl: 'https://t'));
      final id = me.container.read(settingsProvider).selfPeerId;
      await pair();
      final r = await sync(only(map, LinkWinner.car));
      expect(r.phoneGroups, map);
      expect(r.carGroups, isEmpty);
      final mine = me.container.read(settingsProvider);
      expect(mine.amapApiKey, '车机的');
      expect(mine.customOsmTileUrl, isNull);
      expect(mine.selfPeerId, id, reason: '手机的身份从来不听车机的');
    });
  });

  group('别的事', () {
    test('车机的近况；让它开始、停止记录', () async {
      await pair();
      await phone.refreshStatus();
      expect(phone.status!.ui, isTrue);
      expect(phone.status!.recording, isFalse);
      expect(phone.status!.clockAhead.inSeconds.abs(), lessThan(5));
      await phone.record(true);
      expect(phone.problem, isNull);
      expect(phone.status!.recording, isTrue);
      await phone.record(false);
      expect(phone.status!.recording, isFalse);
    });

    test('日志两台一起打包，密码和位置都抹掉了', () async {
      await me.container
          .read(settingsProvider.notifier)
          .update((s) => s.copyWith(webdavPass: 'secret-pass'));
      debugPrint('mine');
      await pair();
      final logs = await phone.logs();
      expect(logs.withCar, isTrue);
      expect(logs.name, matches(RegExp(r'^足迹日志-\d{8}-\d{4}\.zip$')));
      final zip = ZipDecoder().decodeBytes(logs.bytes);
      final names = [for (final f in zip.files) f.name];
      expect(names, containsAll(['手机/设备.txt', '车机/设备.txt', '车机/互联大事记.txt']));
      final theirs = utf8.decode(zip.files
          .firstWhere((f) => f.name == '车机/互联大事记.txt')
          .content as List<int>);
      expect(theirs, contains('和「Redmi K40 Pro+」配对好了'));

      // 没连着，手机自己的照样给。
      phone.unwatch();
      net.cut();
      await until(() => phone.phase != LinkPhase.linked);
      final alone = await phone.logs();
      expect(alone.withCar, isFalse);
      expect(
          ZipDecoder().decodeBytes(alone.bytes).files.map((f) => f.name),
          everyElement(startsWith('手机/')));
    });

    test('手机上的新版本一字不差地送到车机，等着人点安装', () async {
      final bytes = Uint8List.fromList(
          [for (var i = 0; i < 3500001; i++) (i * 7 + (i >> 9)) & 255]);
      await File('${me.dir.path}/base.apk').writeAsBytes(bytes);
      FakeUpdater.build = 2;
      await pair();
      await until(() => phone.newerApp != null, what: '看出车机上的旧');
      expect(await phone.pushApp(), isTrue);
      final (step, apk, _) = await car.run(_update);
      expect(step, UpdateStep.ready);
      expect(listEquals(apk, bytes), isTrue);
    });

    test('安装包送到一半断了，车机上不留半个', () async {
      await File('${me.dir.path}/base.apk')
          .writeAsBytes(Uint8List(12 << 20));
      FakeUpdater.build = 2;
      await pair();
      await until(() => phone.newerApp != null);
      void cut() {
        if ((phone.step?.at ?? 0) > 0.4) net.cut();
      }

      phone.addListener(cut);
      expect(await phone.pushApp(), isFalse);
      phone.removeListener(cut);
      expect('${phone.problem}', contains('和车机断开了'));
      await until(() async => (await car.run(_update)).$1 == UpdateStep.none);
      final (_, apk, error) = await car.run(_update);
      expect(apk, isNull);
      expect(error, contains('再发一次'));
    });

    test('车机空间不够：不开始传，说清楚是哪一台', () async {
      await File('${me.dir.path}/base.apk').writeAsBytes(Uint8List(5 << 20));
      FakeUpdater.build = 2;
      await pair();
      await until(() => phone.newerApp != null);
      await car.run(_squeeze, 30 << 20);
      expect(await phone.pushApp(), isFalse);
      expect('${phone.problem}', contains('车机空间不够，还差 35 MB'));
      expect((await car.run(_update)).$1, UpdateStep.none);
    });

    test('车机写到一半写不进去：手机马上知道，车机照样关得掉互联', () async {
      await File('${me.dir.path}/base.apk').writeAsBytes(Uint8List(5 << 20));
      FakeUpdater.build = 2;
      await pair();
      await until(() => phone.newerApp != null);
      await car.run(_squeeze);
      expect(await phone.pushApp().timeout(const Duration(seconds: 5)), isFalse);
      expect('${phone.problem}', contains('车机没有收完，再发一次'));
      expect(await car.run(_shut).timeout(const Duration(seconds: 5)), isFalse);
    });

    test('版本一样、签名不同、车机系统太老，都不提送安装包', () {
      final mine = {'build': 5, 'signer': 'a', 'minSdk': 24, 'abis': ['arm64-v8a', 'x86_64']};
      final car = {'build': 4, 'signer': 'a', 'sdk': 28, 'deviceAbis': ['arm64-v8a']};
      expect(canPushApp(mine, car), isTrue);
      expect(canPushApp(mine, {...car, 'build': 5}), isFalse);
      expect(canPushApp(mine, {...car, 'signer': 'b'}), isFalse);
      expect(canPushApp(mine, {...car, 'sdk': 23}), isFalse);
      expect(canPushApp(mine, {...car, 'deviceAbis': ['armeabi-v7a']}), isFalse);
    });
  });

  group('自己连、自己同步', () {
    test('同步过一次以后，隔一阵自己同步；收到新东西说一声', () async {
      LinkPhone.autoEvery = const Duration(milliseconds: 600);
      await pair();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(phone.result, isNull, reason: '头一次要人自己点');
      await sync();
      phone.unwatch();
      final news = <String>[];
      phone.onNews = (car, r) => news.addAll(r.lines);
      await car.run(_write, '路上写的');
      await until(() => news.isNotEmpty, what: '自动同步');
      expect(news.single, '手机更新了 旅行手账 1 条');
      expect(await me.titles(), ['路上写的']);
    });

    test('到点时正好切出去了、开关关着：回来以后接着自己同步', () async {
      LinkPhone.autoEvery = const Duration(milliseconds: 400);
      await pair();
      await sync();
      for (final (title, off, on) in [
        (
          '切出去时写的',
          () async => phone.setFront(false),
          () async => phone.setFront(true)
        ),
        ('关着时写的', () => phone.setAuto(false), () => phone.setAuto(true)),
      ]) {
        await off();
        await until(() => !phone.busy);
        await car.run(_write, title);
        await Future<void>.delayed(const Duration(milliseconds: 900));
        expect(await me.titles(), isNot(contains(title)));
        await on();
        await until(() async => (await me.titles()).contains(title),
            what: '自动同步「$title」');
      }
    });

    test('认得的车机进不去：隔一阵才再敲，不会一刻不停', () async {
      await pair();
      phone.unwatch();
      LinkPhone.quietEvery = const Duration(milliseconds: 500);
      final k = phone.known.single;
      var knocks = 0;
      final door = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(door.close);
      door.listen((s) async {
        knocks++;
        try {
          (await PhoneKnock.hear(
                  LinkWire(s, car: true), (id: k.id, name: k.name)))
              .refuse(LinkNo.closed);
        } on Object catch (_) {
          // 只是来看看谁在，看完就走了。
        }
      });
      net.at[RigNet.gate] = door.port;
      net.cut();
      net.down = false;
      await until(() => knocks > 0);
      await Future<void>.delayed(const Duration(milliseconds: 1600));
      // 每一轮敲两下：看看谁在，再请它开门。
      expect(knocks, lessThanOrEqualTo(12));
      await until(() => knocks >= 4, what: '隔一阵又来敲');
      await until(() => phone.phase == LinkPhase.idle);
    });

    test('车机上点「现在同步」「把日志发到手机」，手机照做', () async {
      var logs = 0;
      phone.onWantLogs = () => logs++;
      await pair();
      await car.run(_write, '车上写的');
      await car.run(_want, 'sync');
      await until(() => phone.result != null);
      expect(await me.titles(), ['车上写的']);
      await car.run(_want, 'logs');
      await until(() => logs == 1);
    });

    test('断了自己连回去；关掉自动连接就不连了', () async {
      await pair();
      phone.unwatch();
      net.cut();
      await until(() => phone.phase == LinkPhase.idle);
      net.down = false;
      await until(() => phone.phase == LinkPhase.linked, what: '自己连回去');
      await until(() async => await car.run(_phones) == 1, what: '车机也认了');

      await phone.setAuto(false);
      net.cut();
      net.down = false;
      await until(() => phone.phase == LinkPhase.idle);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(phone.phase, LinkPhase.idle);
      // 打开那一页就是要连。
      await phone.watch();
      await until(() => phone.phase == LinkPhase.linked);
    });

    test('车机忘了这台手机：不会反复去连，点一下就重新配对', () async {
      await pair();
      await car.run(_forget);
      await until(() =>
          phone.phase == LinkPhase.looking &&
          phone.found.any(phone.needsPairing));
      expect(phone.known, hasLength(1));
      await phone.connect(phone.found.single);
      expect(phone.phase, LinkPhase.pairing);
      await phone.answer((await car.run(_code))!);
      expect(phone.phase, LinkPhase.linked);
      expect(phone.known, hasLength(1));
    });

    test('数字输错能接着输；不配了，车机上的数字收起来', () async {
      await phone.watch();
      await until(() => phone.found.isNotEmpty);
      await phone.connect(phone.found.single);
      final digits = (await car.run(_code))!;
      final wrong = '${(int.parse(digits) + 1) % 1000000}'.padLeft(6, '0');
      await phone.answer(wrong);
      expect(phone.phase, LinkPhase.pairing);
      expect('${phone.problem}', contains('还能再试 4 次'));
      phone.cancelPairing();
      expect(phone.problem, isNull);
      await until(() async => await car.run(_code) == null);
      await until(() => phone.found.isNotEmpty);
      await phone.connect(phone.found.single);
      await phone.answer(digits);
      expect(phone.phase, LinkPhase.linked);
    });

    test('照地址连：连不上时说该看什么', () async {
      await phone.watch();
      await phone.connectTo('不是 地址');
      expect('${phone.problem}', contains('地址不对'));
      net.down = true;
      await phone.connectTo('192.168.43.1');
      expect('${phone.problem}', contains('同一个 Wi-Fi 或热点'));
      net.down = false;
      await phone.connectTo('192.168.43.1');
      expect(phone.phase, LinkPhase.pairing);
    });
  });
}
