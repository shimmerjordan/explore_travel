import 'package:explore_journal/services/device/shared_settings.dart';
import 'package:explore_journal/services/link/link_auth.dart';
import 'package:explore_journal/services/link/link_book.dart';
import 'package:explore_journal/services/link/link_car.dart';
import 'package:explore_journal/services/link/link_desk.dart' show LinkStep;
import 'package:explore_journal/services/link/link_finder.dart';
import 'package:explore_journal/services/link/link_host.dart';
import 'package:explore_journal/services/link/link_line.dart';
import 'package:explore_journal/services/link/link_phone.dart';
import 'package:explore_journal/services/link/link_sync.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// 界面测试用的手机和车机：不联网，要什么样就摆成什么样，记下界面叫它做了什么。真正互联的
/// 测试在 test/link/。

const kCar = (id: 'c0c0c0c0c0c0c0c0', name: '坦克 400');
const kMyPhone = (id: 'f0f0f0f0f0f0f0f0', name: 'Redmi K40 Pro+');
const kOther = (id: 'a0a0a0a0a0a0a0a0', name: '小米 15');

class FakePhone extends LinkPhone {
  FakePhone(super.ref);

  final did = <String>[];
  LinkPlan? synced;

  @override
  LinkPhase phase = LinkPhase.idle;
  @override
  List<LinkPeer> known = [], visitors = [];
  @override
  List<FoundCar> found = [];
  @override
  List<String>? ips = ['192.168.43.20'];
  @override
  bool checking = false, auto = true;
  @override
  LinkName? car;
  @override
  CarStatus? status;
  @override
  PairingTalk? talk;
  @override
  LinkStep? step;
  @override
  LinkResult? result;
  @override
  String? problem;
  @override
  Map<String, dynamic>? newerApp;

  void show([VoidCallback? change]) {
    change?.call();
    notifyListeners();
  }

  @override
  bool get ready => true;
  @override
  bool get busy => step != null;
  @override
  LinkPeer? get peer => known.where((k) => k.id == car?.id).firstOrNull;
  @override
  LinkKind get kind => peer?.kind ?? found.firstOrNull?.kind ?? LinkKind.car;
  @override
  bool needsPairing(FoundCar f) => did.contains('forgotten ${f.car.id}') ||
      known.every((k) => k.id != f.car.id);

  @override
  Future<void> open() async => did.add('open');
  @override
  Future<void> watch() async => did.add('watch');
  @override
  void unwatch() => did.add('unwatch');
  @override
  Future<void> refreshStatus() async {}
  @override
  Future<void> connect(FoundCar f) async => did.add('connect ${f.car.name}');
  @override
  Future<void> connectTo(String address) async => did.add('connectTo $address');
  @override
  void cancelPairing() => did.add('cancelPairing');
  @override
  Future<void> answer(String digits) async => did.add('answer $digits');
  @override
  Future<void> forget(String id) async => did.add('forget $id');
  @override
  Future<void> setAuto(bool on) async => show(() => auto = on);
  @override
  Future<void> choose(
          {bool? data,
          bool? photos,
          Set<SharedGroup>? groups,
          bool? mine}) async =>
      show(() => known = [
            for (final k in known)
              if (k.id != choosing!.id)
                k
              else
                k.copyWith(mine: mine, data: data, photos: photos, skip: groups == null
                    ? null
                    : [
                        for (final g in SharedGroup.values)
                          if (!groups.contains(g)) g.name,
                      ]),
          ]);
  @override
  Future<void> sync(LinkPlan plan, {bool byUser = true}) async {
    did.add('sync');
    synced = plan;
  }

  @override
  void cancel() => did.add('cancel');
  @override
  void setFront(bool front) => did.add(front ? 'front' : 'back');
  @override
  void disconnect() => did.add('disconnect');
  @override
  Future<void> record(bool on) async => did.add('record $on');
  @override
  Future<bool> pushApp() async {
    did.add('pushApp');
    return true;
  }

  @override
  Future<({String name, Uint8List bytes, bool withCar})> logs() async {
    did.add('logs');
    return (name: 'x.zip', bytes: Uint8List(3), withCar: true);
  }
}

class FakeTalk extends Fake implements PairingTalk {
  @override
  Duration left = const Duration(seconds: 103);
}

class FakeLine extends Fake implements LinkLine {}

class FakeCar extends LinkCar {
  FakeCar(super.ref);

  final did = <String>[];

  @override
  bool on = true;
  @override
  LinkCode? code;
  @override
  List<LinkGuest> guests = [];
  @override
  List<LinkPeer> known = [];
  @override
  LinkStep? step;
  List<String> ips = ['192.168.43.7'];

  void show([VoidCallback? change]) {
    change?.call();
    notifyListeners();
  }

  @override
  bool get ready => true;
  @override
  bool get listening => on;
  @override
  String get name => kCar.name;
  @override
  Future<void> open() async => did.add('open');
  @override
  void close() => did.add('close');
  @override
  Future<List<String>> addresses() async => ips;
  @override
  Future<void> setOn(bool on) async => show(() => this.on = on);
  @override
  void leave() => did.add('leave');
  @override
  void deny() {
    did.add('deny');
    show(() => code = null);
  }

  @override
  Future<void> forget(String id) async => did.add('forget $id');
  @override
  void want(String what) => did.add('want $what');
}
