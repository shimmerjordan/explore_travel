// 换掉目录只能从它自己的平台接口下手，为一处测试不值得多一条依赖。
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:drift/drift.dart' show QueryExecutor, Value;
import 'package:drift/native.dart';
import 'package:explore_journal/app/providers.dart';
import 'package:explore_journal/app/device_controller.dart';
import 'package:explore_journal/data/db/database.dart';
import 'package:explore_journal/services/device/app_update.dart';
import 'package:explore_journal/services/device/device_profile.dart';
import 'package:explore_journal/services/link/link_book.dart';
import 'package:explore_journal/services/link/link_car.dart';
import 'package:explore_journal/services/link/link_desk.dart';
import 'package:explore_journal/services/link/link_finder.dart';
import 'package:explore_journal/services/link/link_host.dart';
import 'package:explore_journal/services/link/link_net.dart';
import 'package:explore_journal/services/link/link_phone.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 互联测试用的几台设备。一台手机就在测试这个 isolate 里；车机、另一台手机各在自己的 isolate
/// 里，设置、库、文件夹都是自己的，彼此只靠网络说话，跟真的几台设备一样。

/// 一台设备：真实的 provider、真实的（内存里的）库、自己的文件夹。
class LinkDevice {
  LinkDevice._(this.db, this.dir, this.container, this.net);

  final AppDb db;
  final Directory dir;
  final ProviderContainer container;
  final RigNet net;

  LinkPhone get phone => container.read(linkPhoneProvider);

  /// 等着别的设备连进来的那一头。
  LinkCar get door => container.read(linkCarProvider);

  /// 录制开着没有，和它报的近况。
  static bool recording = false;

  static Future<LinkDevice> boot(String dir,
      {required bool car,
      Map<String, Object> prefs = const {},
      RigNet? net}) async {
    final nearby = net ?? RigNet();
    await Directory(dir).create(recursive: true);
    SharedPreferences.setMockInitialValues(prefs);
    // 车机上不装：有的车机就是没有能用的安全存储，密码要能退回去和设置放在一起。
    if (!car) FlutterSecureStorage.setMockInitialValues({});
    PathProviderPlatform.instance = _Dirs(dir);
    // 这里没有原生一侧，凡是要问安卓的都当作没有。
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    // 车机的库在文件里：界面和录制服务会轮流打开它。
    final db =
        AppDb.forTesting(car ? openFile(dir) : NativeDatabase.memory());
    final container = ProviderContainer(overrides: [
      dbProvider.overrideWithValue(db),
      deviceProvider.overrideWith((ref) => DeviceNotifier(ref, profile(car))),
      updateProvider.overrideWith((ref) => FakeUpdater(dir, car: car)),
      linkPlaceProvider.overrideWithValue(LinkPlace(
        window: () => null,
        recorder: () async => recording ? {'lastFixMs': 1000, 'fixes': 3} : null,
        record: (on) async {
          recording = on;
          return null;
        },
      )),
      // 端口由系统挑，几个测试文件能同时跑。
      linkCarProvider.overrideWith((ref) =>
          LinkCar(ref, port: 0, net: car ? const LinkNet() : nearby)),
      linkPhoneProvider.overrideWith((ref) => LinkPhone(ref, net: nearby)),
    ]);
    // 排行榜的钥匙头一次用到时才生成，等它好。
    container.read(leaderboardServiceProvider);
    await until(() =>
        container.read(settingsProvider).leaderboardPrivateKey.isNotEmpty);
    return LinkDevice._(db, Directory(dir), container, nearby);
  }

  static DeviceProfile profile(bool car) => DeviceProfile(
      carChoice: car,
      facts: DeviceFacts(
          sdk: car ? 28 : 33,
          model: car ? '坦克 400' : 'Redmi K40 Pro+',
          abis: const ['arm64-v8a']));

  /// 再打开一次 [dir] 里的那个库，和应用里打开的方式一样（见 connection/native.dart）。
  static QueryExecutor openFile(String dir) =>
      NativeDatabase(File('$dir/ej.sqlite'),
          setup: (db) => db
            ..execute('PRAGMA busy_timeout = 10000')
            ..execute('PRAGMA journal_mode = WAL'));

  /// 默认图层的编号。
  Future<int> get layer async => (await db.allLayers()).first.id;

  Future<int> write(String title, {String? photo}) async =>
      db.insertJournal(JournalEntriesCompanion.insert(
        layerId: await layer,
        lat: 41.7,
        lng: 123.4,
        time: DateTime(2026, 12, 20, 9),
        title: title,
        mediaPaths: Value(photo ?? ''),
      ));

  Future<void> walk(DateTime from, {int points = 50}) async {
    final id = await layer;
    await db.insertPoints([
      for (var i = 0; i < points; i++)
        TrackPointsCompanion.insert(
            layerId: id,
            lat: 41.7 + i * 2e-4,
            lng: 123.4,
            time: from.add(Duration(seconds: i * 5))),
    ]);
  }

  Future<List<String>> titles() async => [
        for (final e in await db.select(db.journalEntries).get()) e.title,
      ]..sort();

  Future<int> points() async =>
      (await db.select(db.trackPoints).get()).length;

  Future<void> close() async {
    container.dispose();
    await db.close();
  }
}

class _Dirs extends PathProviderPlatform {
  _Dirs(this.root);
  final String root;

  /// 上一层没了就让它失败：收摊以后才落下的那笔大事记，会把删掉的文件夹又建回来。
  Future<String> _dir(String name) async =>
      (await Directory('$root/$name').create()).path;

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
  @override
  Future<String?> getApplicationDocumentsPath() => _dir('docs');
  @override
  Future<String?> getTemporaryPath() => _dir('tmp');
}

/// 装着的版本由测试定，别的都是真的。
class FakeUpdater extends AppUpdater {
  FakeUpdater(String dir, {required bool car})
      : _car = car,
        _apk = File('$dir/base.apk'),
        super(
            server: () => null,
            abis: const ['arm64-v8a'],
            sdk: car ? 28 : 33,
            dir: () async => Directory('$dir/update'));

  final bool _car;
  final File _apk;
  static int build = 1, free = 1 << 30;

  /// 真写起来才发现盘满了。
  static bool full = false;

  @override
  Future<void> adopt(AppRelease release, Future<void> Function(File) fill) =>
      super.adopt(release, full ? (_) => fill(File('/dev/full')) : fill);

  @override
  Future<Map<String, dynamic>> self() async => {
        'package': 'com.explorejournal.explore_journal',
        'version': '2.$build.0',
        'build': build,
        'minSdk': 24,
        'signer': 'ab',
        'path': _apk.path,
        'size': _apk.existsSync() ? _apk.lengthSync() : 0,
        'abis': ['arm64-v8a'],
        'free': free,
        'online': !_car,
        'metered': false,
      };
}

/// 一台手机眼里的局域网：[at] 是谁在哪个地址上、其实是本机的哪个端口，没写的地址上没人。
class RigNet extends LinkNet {
  RigNet({this.name = 'Redmi K40 Pro+', int? gateway})
      : at = {if (gateway != null) gate: gateway};

  /// 网关，和这台手机自己的地址。
  static const gate = '192.168.43.1', mine = '192.168.43.20';

  final String name;
  final Map<String, int> at;

  /// 喊一声，会应的那几台。
  final heard = <LinkHeard>[];

  /// 掐断网络：连不上，已经连着的也断。
  bool down = false;

  /// 连一个地址要多久。
  Duration lag = Duration.zero;

  /// 敲过几次门。
  int dials = 0;
  final _open = <Socket>{};

  @override
  Future<List<LinkLan>> lans() async => const [LinkLan(mine, gateway: gate)];

  @override
  Future<Socket> dial(String host, int port, Duration patience) async {
    dials++;
    await Future<void>.delayed(lag);
    final to = at[host];
    if (down || to == null) throw const SocketException('unreachable');
    final s = await Socket.connect(InternetAddress.loopbackIPv4, to);
    _open.add(s);
    return s;
  }

  void cut() {
    down = true;
    for (final s in _open) {
      s.destroy();
    }
    _open.clear();
  }

  @override
  Stream<LinkHeard> shout(List<LinkLan> lans) => Stream.fromIterable(heard);
  @override
  Future<String?> deviceName() async => name;
  @override
  Future<String?> systemLog() async => null;
}

/// 在另一个 isolate 里的那台：车机，或者另一台手机。
class FarDevice {
  FarDevice._(this._isolate, this._to, this.port);
  final Isolate _isolate;
  final SendPort _to;

  /// 车机在等手机的端口。手机平时不等，打开那一页才有，见 [openPage]。
  final int port;

  static Future<FarDevice> boot(String dir,
      {bool car = true, Map<String, Object> prefs = const {}}) async {
    final from = ReceivePort();
    final isolate = await Isolate.spawn(
        _main, (from.sendPort, dir, car, prefs),
        debugName: car ? 'car' : 'other phone');
    final hello = await from.first;
    if (hello is! (SendPort, int)) throw StateError('那台没起来：$hello');
    return FarDevice._(isolate, hello.$1, hello.$2);
  }

  /// 在那台设备上跑 [body]。它要是顶层函数，带得进去的只有 [arg]。
  Future<R> run<R>(Future<R> Function(LinkDevice device, Object? arg) body,
      [Object? arg]) async {
    final reply = ReceivePort();
    _to.send((body, arg, reply.sendPort));
    final r = await reply.first;
    if (r is _Threw) throw StateError(r.what);
    return r as R;
  }

  static Future<void> _main(
      (SendPort, String, bool, Map<String, Object>) boot) async {
    final (up, dir, car, prefs) = boot;
    try {
      _hurry();
      final device = await LinkDevice.boot(dir,
          car: car, prefs: prefs, net: car ? null : RigNet(name: '另一台'));
      if (car) await device.door.open();
      final inbox = ReceivePort();
      inbox.listen((m) async {
        final (body, arg, reply) = m as (Function, Object?, SendPort);
        try {
          reply.send(await body(device, arg));
        } catch (e, st) {
          reply.send(_Threw('$e\n$st'));
        }
      });
      up.send((inbox.sendPort, device.door.port));
    } catch (e, st) {
      up.send('$e\n$st');
    }
  }

  /// 拔掉电源。等它真的停了才返回，不然还会往正要删的文件夹里写。
  Future<void> kill() async {
    final gone = ReceivePort();
    _isolate
      ..addOnExitListener(gone.sendPort)
      ..kill(priority: Isolate.immediate);
    await gone.first;
  }
}

class _Threw {
  const _Threw(this.what);
  final String what;
}

/// 手机打开互联那一页，返回它等着的端口。[at] 给了，就是网关那里有这么一台在等着。
Future<int> openPage(LinkDevice phone, Object? at) async {
  if (at != null) phone.net.at[RigNet.gate] = at as int;
  await phone.phone.watch();
  await until(() => phone.door.listening, what: '手机开始等着');
  return phone.door.port;
}

/// 等着的这一头，喊一声会听见它应什么。
Future<String> answerOf(LinkDevice device, Object? _) async => answerShout(
    (await LinkBook.open(device.door.name!)).me,
    device.door.port,
    device.door.kind);

/// 每次测试前把互联里等人、隔一阵再来的那些时间都放回测试用的值。
void quickLink() {
  _hurry();
  LinkPhone.autoEvery = const Duration(minutes: 10);
  LinkHost.cooldown = const Duration(seconds: 30);
  LinkDevice.recording = false;
  FakeUpdater.build = 1;
}

/// 找得勤一点，每一步进度都报。
void _hurry() {
  LinkPhone.quietEvery = const Duration(milliseconds: 200);
  LinkPhone.eagerEvery = const Duration(milliseconds: 200);
  LinkPhone.showEvery = Duration.zero;
}

/// 删掉 [dir]。大事记是写了就不管的，收摊时可能还有一笔没落下，删一次不一定删得干净。
Future<void> wipe(Directory dir) async {
  for (var i = 0;; i++) {
    try {
      await dir.delete(recursive: true);
      return;
    } on FileSystemException catch (_) {
      if (i == 20) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

/// 等到 [done] 为止。流水线上的机器慢，[most] 要放得宽；早做完早回来，不多花时间。
Future<void> until(FutureOr<bool> Function() done,
    {Duration most = const Duration(seconds: 20), String? what}) async {
  final since = Stopwatch()..start();
  while (!await done()) {
    if (since.elapsed > most) fail('等不到：${what ?? done}');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
