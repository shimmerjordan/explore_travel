import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/providers.dart';
import '../../ui/common/failure.dart' show describeFailure, failureMessage;
import '../device/shared_settings.dart';
import '../location/background_task.dart'
    if (dart.library.js_interop) '../location/background_task_stub.dart';
import '../sync/onedrive_sync_engine.dart';
import 'link_auth.dart';
import 'link_book.dart';
import 'link_car.dart';
import 'link_desk.dart' show LinkStep;
import 'link_finder.dart';
import 'link_line.dart';
import 'link_log.dart';
import 'link_logs.dart';
import 'link_net.dart';
import 'link_storage.dart';
import 'link_sync.dart';
import 'link_wire.dart';

/// 手机这头走到哪一步了。
enum LinkPhase {
  idle,

  /// 正在附近找。
  looking,

  /// 找到了，正在连。
  joining,

  /// 车机亮出了数字，等人输进来。
  pairing,
  linked,
}

/// 车机报上来的近况。
class CarStatus {
  CarStatus(this._m) : _at = DateTime.now();
  final Map<String, dynamic> _m;
  final DateTime _at;

  String get version => _m['version'] as String;

  /// 应用的界面开着；不然就是录制服务在替它应门。
  bool get ui => _m['ui'] == true;
  bool get recording => _m['recording'] == true;

  /// 最近一次定位是多久以前。
  Duration? get fixAge => switch (_m['fixAgoMs']) {
        final int ms => Duration(milliseconds: ms),
        _ => null,
      };
  int? get free => _m['free'] as int?;

  /// 车机的钟比手机快多少。两边改了同一项设置时要比谁更晚，差得多了就比不准。
  Duration get clockAhead => switch (_m['now']) {
        final int ms => DateTime.fromMillisecondsSinceEpoch(ms).difference(_at),
        _ => Duration.zero,
      };

  /// 车机上装着的版本，界面没开时没有。字段见 AppUpdate.kt。
  Map<String, dynamic>? get app => _m['app'] as Map<String, dynamic>?;
}

/// 手机一方：在附近找车机、配对、连上，要做什么都从这头发起。
///
/// 配对过的车机在附近时自己连上去，隔一阵自己同步一次，平时不用打开那一页。
///
/// 两台手机都打开那一页，也这样连。开着那一页的手机一边找、一边等着被找（见 [LinkCar]）；头一回
/// 是谁点的谁，以后就一直是谁去连谁，要做什么也都在去连的那台上点。平时既不找也不等：等着就要让
/// Wi-Fi 一直醒着听，不值得。
class LinkPhone extends ChangeNotifier {
  LinkPhone(this._ref, {LinkNet net = const LinkNet()})
      : _net = net,
        _finder = LinkFinder(net);

  final Ref _ref;
  final LinkNet _net;
  final LinkFinder _finder;

  /// 只管这台手机，不进备份和同步。
  static const kAuto = 'link.auto';

  /// 自动同步最多隔这么久一次。
  @visibleForTesting
  static Duration autoEvery = const Duration(minutes: 10);

  /// 平时隔多久悄悄找一次，那一页开着时隔多久；进度最快多久报一次。
  @visibleForTesting
  static Duration quietEvery = const Duration(seconds: 30),
      eagerEvery = const Duration(seconds: 3),
      showEvery = const Duration(milliseconds: 100);

  LinkBook? _book;
  SharedPreferences? _prefs;
  Future<void>? _opening;

  LinkPhase _phase = LinkPhase.idle;
  final _found = <String, ({FoundCar car, DateTime at})>{};

  /// 说不认得这台手机了的车机，要重新配对。
  final _forgotten = <String>{};
  LinkName? _car;
  LinkKind? _kind;
  LinkLine? _line;
  LinkWire? _wire;
  PairingTalk? _talk;
  bool _checking = false;
  CarStatus? _status;
  Map<String, dynamic>? _newer;
  LinkStep? _step;
  LinkResult? _result;
  String? _problem;
  CancelToken? _cancel;
  DateTime? _tried;
  int _watchers = 0;
  bool _front = true, _patrolling = false, _disposed = false;
  List<String>? _ips;
  Completer<void> _nudge = Completer();
  Timer? _leaving;

  /// 车机上有人点了「把日志发到手机」。
  VoidCallback? onWantLogs;

  /// 自动同步带来了新东西，而那一页没开着，看不到结果。
  void Function(LinkName car, LinkResult result)? onNews;

  bool get ready => _book != null;
  LinkPhase get phase => _phase;

  /// 从这里去连的，最近连过的在前。
  List<LinkPeer> get known => [
        for (final p in _book?.peers ?? const <LinkPeer>[])
          if (!p.guest) p,
      ];

  /// 来连这台手机的那几台。
  List<LinkPeer> get visitors => _book?.guests ?? const [];

  /// 附近找到、又没连着的。来连这台的不算：它自己会来。
  List<FoundCar> get found => [
        for (final (:car, at: _) in _found.values)
          if (!(_phase == LinkPhase.linked && car.car.id == _car?.id) &&
              !visitors.any((v) => v.id == car.car.id))
            car,
      ];

  /// 这台要不要先配对。
  bool needsPairing(FoundCar f) =>
      _book?[f.car.id] == null || _forgotten.contains(f.car.id);

  /// 正连着的、正在连的、正在配对的那台。
  LinkName? get car => _car;
  LinkKind get kind => _kind ?? LinkKind.car;
  LinkPeer? get peer => _car == null ? null : _book?[_car!.id];
  CarStatus? get status => _status;
  PairingTalk? get talk => _talk;

  /// 数字交上去了，在等车机说对不对。
  bool get checking => _checking;

  /// 正在做的事做到哪儿了；没在做就是 null。
  LinkStep? get step => _step;
  bool get busy => _step != null;

  /// 上一次同步的结果，和上一件事为什么没成（说给人看的一句话）。
  LinkResult? get result => _result;
  String? get problem => _problem;

  /// 这台手机在局域网里的地址。一个都没有，就是没连 Wi-Fi 也没开热点，怎么找都找不到。那一页
  /// 开着时才知道。
  List<String>? get ips => _ips;

  /// 手机上装着的版本，车机装得上、又比车机的新时才有。
  Map<String, dynamic>? get newerApp => _newer;

  bool get auto => _prefs?.getBool(kAuto) ?? true;

  /// 「同步哪些」是给哪一台选的：连着的那台，没连着就是最近连过的。
  LinkPeer? get choosing => peer ?? known.firstOrNull;
  bool get wantsData => choosing?.data ?? false;
  bool get wantsPhotos => choosing?.photos ?? false;
  Set<SharedGroup> get groups => switch (choosing?.skip) {
        null => {},
        final skip => {
            for (final g in SharedGroup.values)
              if (!skip.contains(g.name)) g,
          },
      };

  LinkPlan get plan =>
      LinkPlan(data: wantsData, photos: wantsPhotos, groups: groups);

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _to(LinkPhase phase) {
    _phase = phase;
    _changed();
  }

  // ─── 选项 ───────────────────────────────────────────────────────────────

  Future<void> setAuto(bool on) async {
    await _prefs?.setBool(kAuto, on);
    _changed();
    _wake();
    _maybeSync();
  }

  Future<void> choose(
      {bool? data, bool? photos, Set<SharedGroup>? groups, bool? mine}) async {
    final peer = choosing;
    if (peer == null) return;
    await _book!.update(peer.copyWith(
        mine: mine,
        data: data,
        photos: photos,
        skip: groups == null
            ? null
            : [
                for (final g in SharedGroup.values)
                  if (!groups.contains(g)) g.name,
              ]));
    _changed();
    _maybeSync();
  }

  /// 另一台手机是谁的，说清楚了才知道哪些设置该带过去，和两台认不认同一个身份。带哪些之后还能
  /// 一组一组地改。
  Future<void> setMine(bool mine) => choose(mine: mine, groups: {
        for (final g in SharedGroup.values)
          if (mine || !_personal.contains(g)) g,
      });

  /// 各人用各人的。两个人连同一个云端，足迹会并到一起，再也分不开。
  static const _personal = {
    SharedGroup.cloud, SharedGroup.look, SharedGroup.profile, //
  };

  // ─── 找车机 ─────────────────────────────────────────────────────────────

  /// 打开应用时叫一次。没配对过车机的手机上什么都不做。
  Future<void> open() => _opening ??= () async {
        final book =
            await LinkBook.open(await linkName(_ref.read(deviceProvider), _net));
        _prefs = await SharedPreferences.getInstance();
        if (_disposed) return;
        _book = book;
        _changed();
        _wake();
      }();

  /// 那一页开着：找得勤一些，不认识的也找，找不到就挨个地址敲过去。也等着另一台手机来找。
  Future<void> watch() async {
    _watchers++;
    _problem = null;
    await open();
    if (_watchers > 0) unawaited(_door.open());
    _wake();
  }

  void unwatch() {
    _watchers--;
    if (_watchers > 0 || _disposed) return;
    if (_phase == LinkPhase.pairing) cancelPairing();
    _found.clear();
    _door.close();
    _part();
    _changed();
    _wake();
  }

  /// 这台手机也当一回「车机」。
  late final LinkCar _door = _ref.read(linkCarProvider)
    ..calling = (id) =>
        id == _car?.id &&
        (_phase == LinkPhase.joining || _phase == LinkPhase.pairing);

  /// 那台手机已经连过来了，或者正要连过来、数字就亮在这边。再连过去，两头会同时动手。
  bool _comes(String id) =>
      _door.code?.phone.id == id || _door.guests.any((g) => g.phone.id == id);

  /// 另一台手机只在那一页开着时连着，页面一关它多半也走了。
  void _part() {
    if (_watchers == 0 && !busy && _kind == LinkKind.phone) _line?.close();
  }

  /// 应用到前台、退到后台时叫。退到后台一分钟还没在做事就挂断：系统多半已经不让它动了。
  void setFront(bool front) {
    _front = front;
    _leaving?.cancel();
    if (front) {
      if (_watchers > 0) unawaited(_door.open());
      _wake();
    } else {
      _leaving = Timer(const Duration(minutes: 1), _leave);
    }
  }

  void _leave() {
    if (_front || busy) return;
    if (_phase == LinkPhase.pairing) cancelPairing();
    _door.close();
    _line?.close();
  }

  /// 那一页开着时，连上了一台也接着找：可能想换另一台。平时只找车机。
  bool get _looks =>
      !_disposed &&
      _front &&
      ready &&
      !busy &&
      _phase != LinkPhase.joining &&
      _phase != LinkPhase.pairing &&
      (_watchers > 0 ||
          _line == null && auto && known.any((p) => p.kind == LinkKind.car));

  /// 有变化了，马上再看一眼该不该找。
  void _wake() {
    if (!_nudge.isCompleted) _nudge.complete();
    if (_looks) unawaited(_patrol());
  }

  Future<void> _patrol() async {
    if (_patrolling) return;
    _patrolling = true;
    try {
      while (_looks) {
        _nudge = Completer();
        final eager = _watchers > 0;
        if (eager && _line == null) _to(LinkPhase.looking);
        await _round(eager);
        if (!_looks) break;
        await Future.any([
          _nudge.future,
          Future<void>.delayed(eager ? eagerEvery : quietEvery),
        ]);
      }
    } finally {
      _patrolling = false;
      if (_phase == LinkPhase.looking) _to(LinkPhase.idle);
    }
  }

  Future<void> _round(bool eager) async {
    final began = DateTime.now(), me = _book!.me.id;
    if (eager) _ips = [for (final l in await _net.lans()) l.ip];
    final hosts = {
      for (final p in known)
        if (p.id != _car?.id && (eager || p.kind == LinkKind.car))
          if (p.host case final host?) host,
    };
    await for (final f in _finder.look(
        me: me,
        known: hosts,
        sweep: eager && _line == null && _door.guests.isEmpty)) {
      if (!_looks) return;
      if (!eager && f.kind == LinkKind.phone) continue;
      _found[f.car.id] = (car: f, at: DateTime.now());
      _changed();
      if (_line != null || needsPairing(f)) continue;
      if (visitors.any((v) => v.id == f.car.id)) continue;
      await _join(f.host, f.port, at: f);
      if (!_looks) return;
    }
    // 上一轮还在、这一轮和再前面一轮都没应声的，走了。
    _found.removeWhere((_, f) => began.difference(f.at) > eagerEvery * 4);
    _changed();
  }

  // ─── 连上、配对 ─────────────────────────────────────────────────────────

  /// 用户点了找到的一台：认识就连上，不认识就请它亮出数字。正连着别的，就换成它。
  Future<void> connect(FoundCar f) async {
    if (busy) return;
    if (_line case final line?) {
      _hungUp(line);
      line.close();
    }
    await _join(f.host, f.port, at: f, pair: true);
  }

  /// 照着地址连。找不到车机时，车机那一页上写着它的地址。
  Future<void> connectTo(String address) {
    // 中文输入法打出来的标点也认。
    final m = _address.firstMatch(
        address.replaceAll('：', ':').replaceAll('。', '.'));
    if (m == null) {
      _problem = '地址不对，照着它上面写的填，像 192.168.43.1 这样';
      _changed();
      return Future.value();
    }
    return _join(m[1]!, int.parse(m[2] ?? '$kLinkPort'), pair: true);
  }

  static final _address =
      RegExp(r'^\s*([a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+)(?::(\d{1,5}))?\s*$');

  Future<void> _join(String host, int port,
      {FoundCar? at, bool pair = false}) async {
    if (_phase.index >= LinkPhase.joining.index) return;
    _problem = null;
    _car = at?.car;
    _kind = at?.kind;
    _to(LinkPhase.joining);
    LinkWire? wire;
    Future<CarDoor> knock() async {
      wire?.close();
      final w = wire = LinkWire(
          await _net.dial(host, port, const Duration(seconds: 5)),
          car: false);
      final door = await CarDoor.knock(w);
      if (door.car.id == _book!.me.id) {
        throw StateError('这是这台手机自己的地址，要填另一台的');
      }
      if (_comes(door.car.id)) throw const LinkRefused(LinkNo.crossed);
      _car = door.car;
      _kind = door.kind;
      return door;
    }

    try {
      final book = _book!;
      var door = await knock();
      final token = _forgotten.contains(door.car.id)
          ? null
          : await book.tokenOf(door.car.id);
      if (token != null) {
        try {
          await door.enter(book.me, token);
          _forgotten.remove(door.car.id);
          await book.update(book[door.car.id]!.copyWith(
              name: door.car.name,
              guest: false,
              kind: door.kind,
              host: host,
              seen: DateTime.now()));
          return _linked(wire!, door.car);
        } on LinkRefused catch (e) {
          if (e.why == LinkNo.stranger) _forgotten.add(door.car.id);
          if (e.why != LinkNo.stranger || !pair) rethrow;
          door = await knock();
        }
      }
      if (!pair) throw const LinkRefused(LinkNo.stranger);
      final talk = _talk = await door.pair(book.me);
      _wire = wire;
      _host = host;
      _to(LinkPhase.pairing);
      unawaited(talk.over.then((why) => _endPairing(talk, why)));
      // 等它亮出数字的工夫，那一页已经关了，没人会来输。
      if (_watchers == 0) cancelPairing();
    } on Object catch (e) {
      debugPrint('[互联] 连 $host 没成: $e');
      wire?.close();
      _fail(e);
    }
  }

  String? _host;

  /// 没连上、没配成。
  void _fail(Object e) {
    // 自己悄悄连的没连上，不用告诉谁，过一会儿会再试。
    if (_watchers > 0) {
      final there = _kind?.there ?? '它';
      _problem = switch (e) {
        // 它连过来了，这头等着就行。
        LinkRefused(why: LinkNo.crossed) => null,
        LinkRefused() => e.text(there),
        SocketException() ||
        TimeoutException() =>
          '连不上$there。看看两台设备是不是在同一个 Wi-Fi 或热点里'
              '${_kind == LinkKind.phone ? '，它上面是不是开着这一页' : ''}'
              '。公共 Wi-Fi 常常不让设备互连，换成热点再试',
        _ => failureMessage('连$there', e),
      };
    }
    _car = null;
    _to(LinkPhase.idle);
    // 正一轮轮找着的那一位自己会隔一阵再来。叫它马上再来，连不进去的时候就会一刻不停地敲。
    if (!_patrolling) _wake();
  }

  void _endPairing(PairingTalk talk, Object why) {
    if (_talk != talk) return;
    _talk = null;
    _checking = false;
    _wire?.close();
    _wire = null;
    _fail(why);
  }

  /// 不配了。
  void cancelPairing() {
    if (_talk == null) return;
    _talk = null;
    _checking = false;
    _wire?.close();
    _wire = null;
    _car = null;
    _problem = null;
    _to(LinkPhase.idle);
    _wake();
  }

  /// 把对方屏幕上的数字交上去。对了就连上；不对，[problem] 里说还能试几次。
  Future<void> answer(String digits) async {
    final talk = _talk, car = _car;
    if (talk == null || car == null || _checking) return;
    _checking = true;
    _problem = null;
    _changed();
    try {
      final token = await talk.answer(digits);
      if (_talk != talk) return;
      final isCar = kind == LinkKind.car;
      await _book!.add(
          LinkPeer(car.id, car.name,
              kind: kind,
              host: _host,
              seen: DateTime.now(),
              // 车机总是自己的，全都同步。另一台手机可能是别人的：足迹并进去就分不开了，要
              // 自己打开；设置带哪几组，先问是谁的，见 [setMine]。
              data: isCar,
              photos: isCar,
              skip: isCar ? const [] : null),
          token);
      _forgotten.remove(car.id);
      LinkLog.add('和「${car.name}」配对好了');
      _talk = null;
      _checking = false;
      final wire = _wire!;
      _wire = null;
      _linked(wire, car);
    } on Object catch (e) {
      if (_talk != talk) return;
      if (e is LinkRefused && e.left > 0) {
        _checking = false;
        _problem = e.text(kind.there);
        _changed();
      } else {
        _endPairing(talk, e);
      }
    }
  }

  void _linked(LinkWire wire, LinkName car) {
    if (_disposed) return wire.close();
    final line = _line = LinkLine(wire, peer: kind.there, onTell: _hear);
    _car = car;
    _problem = null;
    _result = null;
    _status = null;
    _newer = null;
    LinkLog.add('连上了「${car.name}」');
    _to(LinkPhase.linked);
    unawaited(line.done.then((_) {
      _hungUp(line);
      _wake();
    }));
    unawaited(refreshStatus().then((_) => _maybeSync()));
    _part();
    // 输数字要好几秒，一轮轮找着的那一位早停了。
    if (!_patrolling) _wake();
  }

  void _hungUp(LinkLine line) {
    if (!identical(_line, line)) return;
    LinkLog.add('和「${_car?.name}」断开了');
    _line = null;
    _car = null;
    _status = null;
    _newer = null;
    _to(LinkPhase.idle);
  }

  void disconnect() => _line?.close();

  Future<void> forget(String id) async {
    if (_car?.id == id) disconnect();
    await _book?.forget(id);
    _forgotten.remove(id);
    await _ref.read(syncEngineProvider).forget(LinkStorage.idOf(id));
    _changed();
  }

  // ─── 连着的时候 ─────────────────────────────────────────────────────────

  void _hear(String what, Map<String, dynamic> args) {
    if (what != 'want') return;
    switch (args['what']) {
      case 'sync':
        unawaited(sync(plan));
      case 'logs':
        onWantLogs?.call();
    }
  }

  Future<void> refreshStatus() async {
    final line = _line;
    if (line == null) return;
    try {
      final r = await line.ask('status');
      if (!identical(_line, line)) return;
      final status = _status = CarStatus(r.head);
      _changed();
      _newer = await _newerApp(status.app);
      _changed();
    } on Object catch (e) {
      debugPrint('[互联] 没问到对方的近况: $e');
    }
  }

  /// 车机装得上这台手机上的版本，而且确实更新。
  Future<Map<String, dynamic>?> _newerApp(Map<String, dynamic>? car) async {
    if (car == null || _ref.read(deviceProvider).facts.sdk == 0) return null;
    final mine = await _ref.read(updateProvider.notifier).self();
    return canPushApp(mine, car) ? mine : null;
  }

  /// 该自己同步了就同步，还没到时候就定个钟。
  void _maybeSync() {
    _again?.cancel();
    final peer = this.peer, tried = _tried;
    // 头一次要人自己点：换哪些设置，得先让人看一眼。
    if (_line == null || !auto || peer?.synced == null || plan.isEmpty) return;
    final last = [peer!.synced!, if (tried != null) tried]
        .reduce((a, b) => a.isAfter(b) ? a : b);
    var wait = autoEvery - DateTime.now().difference(last);
    // 手机的钟被人往回拨过，也别等到猴年马月。
    if (wait > autoEvery) wait = Duration.zero;
    // 到点了却正忙着，或者刚切出去：过一会儿再看。
    if (wait <= Duration.zero &&
        (busy || !_front || _ref.read(syncGateProvider).busy)) {
      wait = quietEvery;
    }
    if (wait > Duration.zero) {
      _again = Timer(wait, _maybeSync);
    } else {
      unawaited(sync(plan, byUser: false));
    }
  }

  Timer? _again;

  /// 同步一次。做到哪儿了看 [step]，做完看 [result] 或 [problem]。
  Future<void> sync(LinkPlan plan, {bool byUser = true}) async {
    final car = _car;
    if (car == null || plan.isEmpty) return;
    _tried = DateTime.now();
    final result = await _work('同步', (line, cancel) async {
      _result = null;
      final r = await LinkSync(_ref, line, car, kind,
          mine: peer?.mine ?? false, cancel: cancel, onStep: _show).run(plan);
      final book = _book!, now = book[car.id];
      if (now != null) await book.update(now.copyWith(synced: DateTime.now()));
      LinkLog.add('和「${car.name}」同步完：${r.lines.join('；')}');
      return _result = r;
    });
    if (result != null && !byUser && !result.nothingNew && _watchers == 0) {
      onNews?.call(car, result);
    }
    _maybeSync();
  }

  /// 停下手头的事。
  void cancel() => _cancel?.cancel();

  Future<T?> _work<T>(String what,
      Future<T> Function(LinkLine line, CancelToken cancel) body) async {
    final line = _line;
    if (line == null || busy) return null;
    final cancel = _cancel = CancelToken();
    _problem = null;
    _show((text: '准备中…', at: 0));
    try {
      return await body(line, cancel);
    } on Object catch (e, st) {
      debugPrint('[互联] $what没做完: $e\n$st');
      if (!cancel.isCancelled) {
        LinkLog.add('$what没做完：${describeFailure(e) ?? e.runtimeType}');
        _problem = failureMessage(what, e);
      }
      return null;
    } finally {
      _cancel = null;
      _step = null;
      line.tell('step');
      _changed();
      if (!_front) setFront(false);
      _part();
      _wake();
    }
  }

  final _shown = Stopwatch()..start();

  void _show(LinkStep step) {
    _step = step;
    // 一秒几十次的进度，画出来也看不出差别，还占着线路。
    if (step.at > 0 && step.at < 1 && _shown.elapsed < showEvery) return;
    _shown.reset();
    _line?.tell('step', {'text': step.text, 'at': step.at});
    _changed();
  }

  /// 让车机开始或停止记录。
  Future<void> record(bool on) async {
    await _work(on ? '开始记录' : '停止记录',
        (line, cancel) => line.ask('record', args: {'on': on}));
    await refreshStatus();
  }

  /// 把手机上装着的这个版本送到车机上，车机收完会自己弹出来问要不要装。成了返回 true。
  Future<bool> pushApp() async {
    final app = _newer;
    if (app == null) return false;
    final done = await _work('送安装包', (line, cancel) async {
      final size = app['size'] as int;
      final file = await File(app['path'] as String).open();
      try {
        final taken = line.ask('app.take', args: {'app': app}, cancel: cancel);
        // 车机那头先出了错，下面正送着的那一块会跟着报，原因以它的为准。
        Object? why;
        taken.then<void>((_) {}, onError: (Object e) {
          why = e;
        });
        try {
          for (var at = 0; at < size;) {
            final part = await file.read(1 << 20);
            if (part.isEmpty) throw const FileSystemException('short apk');
            await line.ask('app.part', body: part, cancel: cancel);
            at += part.length;
            _show((
              text: '送到${kind.there} ${at >> 20}/${size >> 20} MB',
              at: at / size,
            ));
          }
        } on StateError catch (_) {
          await Future<void>.delayed(Duration.zero);
          if (why != null) throw why!;
          rethrow;
        }
        await taken;
        return true;
      } finally {
        await file.close();
      }
    });
    return done ?? false;
  }

  /// 收齐日志，打成一个压缩包。连着车机就把它那份也拿来；没拿到的话 [problem] 里有原因，手机
  /// 自己的那份照样给。
  Future<({String name, Uint8List bytes, bool withCar})> logs() async {
    final kind = _line == null ? LinkKind.car : this.kind;
    final theirs = _line == null
        ? null
        : await _work('拿${kind.there}的日志', (line, cancel) async {
            _show((text: '正在拿${kind.there}的日志…', at: 0));
            final r = await line.ask('logs', cancel: cancel);
            return (jsonDecode(utf8.decode(r.body!)) as Map)
                .cast<String, String>();
          });
    final mine = await LinkLogs.gather(_ref.read(deviceProvider),
        recorder: await BackgroundLocation.status(),
        window: LinkLogs.window(_ref.read(deviceProvider)));
    final now = DateTime.now().toIso8601String().substring(0, 16);
    return (
      name: '足迹日志-${now.replaceAll(RegExp('[-:]'), '').replaceFirst('T', '-')}.zip',
      bytes: LinkLogs.pack({
        kind.here: mine,
        if (theirs != null) kind.there: theirs,
      }),
      withCar: theirs != null,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _leaving?.cancel();
    _again?.cancel();
    if (!_nudge.isCompleted) _nudge.complete();
    _cancel?.cancel();
    _wire?.close();
    _line?.close();
    super.dispose();
  }
}

/// 手机上装着的 [mine] 能不能装到车机上去：比车机的新，签名一样，系统和处理器也都合适。
bool canPushApp(Map<String, dynamic> mine, Map<String, dynamic> car) =>
    (mine['build'] as int) > (car['build'] as int) &&
    mine['signer'] == car['signer'] &&
    (mine['minSdk'] as int) <= (car['sdk'] as int) &&
    (car['deviceAbis'] as List).any((mine['abis'] as List).contains);

final linkPhoneProvider =
    ChangeNotifierProvider<LinkPhone>((ref) => LinkPhone(ref));
