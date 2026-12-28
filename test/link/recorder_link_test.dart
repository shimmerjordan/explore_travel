import 'dart:io';

import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/link/link_desk.dart';
import 'package:explore_journal/services/link/link_phone.dart';
import 'package:explore_journal/services/link/link_sync.dart';
import 'package:explore_journal/services/link/recorder_link.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/link_rig.dart';

/// 车机上没打开应用、只有录制服务在跑，手机照样连得上、做得成事。车机在另一个 isolate 里。

late RecorderLink _recorder;
bool _stopped = false;

Future<String?> _code(LinkDevice car, Object? _) async =>
    car.door.code?.digits;
Future<void> _write(LinkDevice car, Object? title) async =>
    car.write(title as String);

/// 界面开着，录制服务也在跑。它自己的心跳是 9 秒，这里由测试来跳。
Future<void> _recorderBeside(LinkDevice car, Object? _) async {
  final port = car.door.port;
  _recorder = RecorderLink(
      LinkPlace(
        recorder: () async => {'runningMs': 60000, 'lastFixMs': 1000},
        record: (on) async {
          _stopped = !on;
          return null;
        },
      ),
      port: port,
      db: () => AppDb.existing(LinkDevice.openFile(car.dir.path)),
      device: () async => LinkDevice.profile(true));
}

/// 从最近任务里划掉应用，只剩录制服务。
Future<void> _leave(LinkDevice car, Object? _) async {
  await _recorderBeside(car, null);
  await car.close();
}

/// 心跳一下，回来的是它在不在等手机。
Future<bool> _beat(LinkDevice car, Object? _) async {
  await _recorder.beat();
  return _recorder.listening;
}

Future<void> _away(LinkDevice car, Object? _) => _recorder.away();
Future<bool> _isClear(LinkDevice car, Object? _) async => _recorder.clear;
Future<bool> _isStopped(LinkDevice car, Object? _) async => _stopped;
Future<void> _switchOff(LinkDevice car, Object? _) =>
    car.door.setOn(false);

/// 别人占得到那个端口吗。
Future<bool> _portFree(LinkDevice car, Object? port) async {
  try {
    await (await ServerSocket.bind(InternetAddress.anyIPv4, port as int))
        .close();
    return true;
  } on SocketException catch (_) {
    return false;
  }
}

/// 库里的手账，另开一份库来看。
Future<List<String>> _titles(LinkDevice car, Object? _) async {
  final db = AppDb.forTesting(LinkDevice.openFile(car.dir.path));
  final all = await db.select(db.journalEntries).get();
  await db.close();
  return [for (final e in all) e.title]..sort();
}

/// 应用刚更新过、还没打开过：库还是老样子。
Future<void> _makeOld(LinkDevice car, Object? _) async {
  final db = AppDb.forTesting(LinkDevice.openFile(car.dir.path));
  await db.customStatement('PRAGMA user_version = 11');
  await db.close();
}

Future<int> _version(LinkDevice car, Object? _) async {
  final db = AppDb.existing(LinkDevice.openFile(car.dir.path));
  try {
    await db.allLayers();
    return db.schemaVersion;
  } on Object catch (_) {
    return -1;
  } finally {
    await db.close();
  }
}

void main() {
  late Directory tmp;
  late FarDevice car;
  late LinkDevice me;
  late LinkPhone phone;
  late RigNet net;

  setUp(() async {
    quickLink();
    tmp = await Directory.systemTemp.createTemp('recorder_link');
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
    await phone.connect(phone.found.single);
    await phone.answer((await car.run(_code))!);
    expect(phone.phase, LinkPhase.linked);
  }

  /// 车机的界面关掉，录制服务接手，手机自己连回来。
  Future<void> handOver() async {
    await car.run(_leave);
    await until(() => car.run(_beat), what: '录制服务接手');
    await until(
        () => phone.phase == LinkPhase.linked && phone.status?.ui == false,
        what: '手机连回来');
  }

  test('应用关掉以后录制服务接着等，手机照样同步、拿日志', () async {
    await pair();
    await car.run(_write, '车上写的');
    await me.write('手机写的');
    await handOver();
    expect(phone.status!.recording, isTrue);

    await phone.sync(const LinkPlan(photos: false));
    expect(phone.problem, isNull);
    expect(await me.titles(), ['手机写的', '车上写的']);
    expect((await phone.logs()).withCar, isTrue);

    // 做完了、手机也走了，库就关掉；端口还占着，手机随时能再来。
    net.cut();
    await until(() async {
      await car.run(_beat);
      return car.run(_isClear);
    }, what: '收拾干净');
    expect(await car.run(_titles), ['手机写的', '车上写的']);
    expect(await car.run(_portFree, car.port), isFalse);
    expect(phone.status, isNull);
    net.down = false;
    await until(() => phone.status != null, what: '手机又连上来');
  });

  test('装应用要在车机上点，配对要看屏幕：都说得清该怎么办', () async {
    await pair();
    await handOver();
    await phone.record(false);
    expect(phone.problem, isNull);
    expect(await car.run(_isStopped), isTrue);

    final other = await LinkDevice.boot('${tmp.path}/other',
        car: false, net: RigNet(gateway: car.port));
    addTearDown(other.close);
    final stranger = other.container.read(linkPhoneProvider);
    await stranger.watch();
    await until(() => stranger.found.isNotEmpty, what: '找到车机');
    await stranger.connect(stranger.found.single);
    expect(stranger.phase, isNot(LinkPhase.pairing));
    expect('${stranger.problem}', contains('打开'));
  });

  test('界面一打开，端口马上让出来，过一会儿才又来接手', () async {
    await pair();
    await handOver();
    await car.run(_away);
    expect(await car.run(_portFree, car.port), isTrue);
    expect(await car.run(_beat), isFalse);
  });

  test('界面占着端口、不让手机连、没配过手机：都不去等', () async {
    await car.run(_recorderBeside);
    expect(await car.run(_beat), isFalse);

    await car.run(_leave);
    await until(() => car.run(_portFree, car.port), what: '界面放开端口');
    expect(await car.run(_beat), isFalse, reason: '还没配过手机');
  });

  test('关了「允许手机连接」，录制服务也不等', () async {
    await pair();
    await car.run(_switchOff);
    await car.run(_leave);
    await until(() => car.run(_portFree, car.port), what: '界面放开端口');
    expect(await car.run(_beat), isFalse);
  });

  test('应用更新后还没打开过：库留给界面去升级，这边说清楚', () async {
    await pair();
    await car.run(_leave);
    await until(() => car.run(_portFree, car.port), what: '界面放开端口');
    await car.run(_makeOld);
    await until(() => car.run(_beat), what: '录制服务接手');
    await until(
        () => phone.phase == LinkPhase.linked && phone.status?.ui == false,
        what: '手机连回来，近况照样问得到');
    await phone.sync(const LinkPlan(photos: false));
    expect('${phone.problem}', contains(AppDb.openFirst));
    expect(await car.run(_version), -1, reason: '没有动过它');
  });
}
