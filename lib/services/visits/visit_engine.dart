import 'dart:async';

import 'package:drift/drift.dart' show TableUpdateQuery, UpdateKind, Value;
import 'package:drift/isolate.dart';
import 'package:flutter/foundation.dart';

import '../../data/db/database.dart';
import '../geo/geocoding_service.dart' show GeocodeResult;
import 'stay_detector.dart';
import 'visit_builder.dart';

/// 查一个坐标是哪儿：没问成返回 null，问到了但那里没有名字是 [GeocodeResult.isEmpty]。
typedef PlaceLookup = Future<GeocodeResult?> Function(double lat, double lng);

/// 从轨迹认出「在哪儿待了多久」，记成到访和地点。
///
/// 这里管什么时候算、给地点查名字、用户的改动；读轨迹、写到访在 [VisitBuilder]。
class VisitEngine {
  VisitEngine(this.db,
      {required this.lookup,
      this.params = StayParams.defaults,
      this.every = const Duration(minutes: 5)});

  final AppDb db;
  final PlaceLookup lookup;
  final StayParams params;

  /// 一直在录的时候，隔多久补算一次。
  final Duration every;

  final _changes = StreamController<void>.broadcast();

  /// 到访或地点变了。
  Stream<void> get changes => _changes.stream;

  StreamSubscription<void>? _inserts;
  Timer? _timer;
  Future<void>? _running;
  bool _again = false;
  Future<void> _queue = Future.value();

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }

  /// 应用起来后调一次：补上没算过的，之后有新轨迹进库就隔一会儿接着算。车机从上电录到断电，
  /// 等不到「停止录制」那一下。
  void start() {
    _inserts ??= db
        .tableUpdates(TableUpdateQuery.onTable(db.trackPoints,
            limitUpdateKind: UpdateKind.insert))
        .listen((_) => _timer ??= Timer(every, catchUp));
    unawaited(catchUp());
  }

  /// 把还没算过的轨迹都算完。正算着的时候再叫，算完这一轮会再看一遍。
  Future<void> catchUp() {
    _timer?.cancel();
    _timer = null;
    _again = true;
    return _running ??= _catchUp();
  }

  Future<void> _catchUp() async {
    while (_again) {
      _again = false;
      try {
        if (await VisitBuilder(db, params).farBehind()) {
          // 要从几年前算起，先把最近两天的认出来，打开时间轴就有东西看。
          final now = DateTime.now();
          await detectRange(now.subtract(const Duration(days: 2)), now);
        }
        var changed = false;
        for (var more = true; more;) {
          final r = await _inBackground(_step);
          changed |= r.changed;
          more = r.more;
        }
        if (changed) _changed();
      } catch (e, st) {
        debugPrint('[VISITS] 没算完，下次接着算：$e\n$st');
      }
    }
    _running = null;
    unawaited(namePlaces());
  }

  /// 重新认一遍 [from] 到 [to]。
  Future<void> detectRange(DateTime from, DateTime to) async {
    final changed = await _inBackground(_redo(
        from.millisecondsSinceEpoch ~/ 1000, to.millisecondsSinceEpoch ~/ 1000));
    if (changed) _changed();
  }

  /// 一件一件来：两趟同时重算同一段，晚写的会拿旧轨迹盖掉新结果。
  Future<T> _inBackground<T>(Future<T> Function(VisitBuilder) job) {
    final run = _queue.then((_) => db.computeWithDatabase(
        computation: _on(params, job), connect: AppDb.attached));
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  // 这几个单独成静态函数：闭包会把所在作用域一起带去后台 isolate，而 [AppDb] 带不过去。
  static Future<T> Function(AppDb) _on<T>(
          StayParams params, Future<T> Function(VisitBuilder) job) =>
      (db) => job(VisitBuilder(db, params));

  static Future<({bool changed, bool more})> _step(VisitBuilder b) => b.step();

  static Future<bool> Function(VisitBuilder) _redo(int from, int to) =>
      (b) => b.redo(from, to);

  // ─── 地点名字 ───

  Future<void>? _naming;

  /// 别的地点查得到、偏它没问成的次数。
  final _misses = <int, int>{};

  /// 给还没查过的地点查名字，新的先查。和识别分开走：断网时一个就要等上好几秒，不能让停录
  /// 排在它后面。每个地点只问到一次为止，问到了没有名字也算；没问成的下次再试。
  Future<void> namePlaces() =>
      _naming ??= _namePlaces().whenComplete(() => _naming = null);

  Future<void> _namePlaces() async {
    final missed = <int>[];
    var named = 0, inRow = 0;
    try {
      for (final p in await db.placesToName()) {
        if ((_misses[p.id] ?? 0) >= 3) continue;
        if (_changes.isClosed || inRow == 3) break; // 接连三个没问成，多半是断网
        final r = await lookup(p.lat, p.lng);
        if (r == null) {
          missed.add(p.id);
          inRow++;
          continue;
        }
        inRow = 0;
        named++;
        await db.namePlace(p.id,
            name: r.spot.isEmpty ? kUnnamedPlace : r.spot,
            country: r.country,
            province: r.province,
            city: r.city);
        // 地图服务每秒只让问几次。
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    } catch (e) {
      debugPrint('[VISITS] 地点名字没查完，下次接着查：$e');
    }
    if (named == 0) return;
    for (final id in missed) {
      _misses[id] = (_misses[id] ?? 0) + 1;
    }
    _changed();
  }

  // ─── 用户的改动 ───

  Future<void> confirm(Visit visit) async {
    await db.updateVisit(visit.id, const VisitsCompanion(status: Value(1)));
    _changed();
  }

  /// 删掉的留着记号，以后不会再被认出来。[undo] 是反悔。
  Future<void> remove(Iterable<Visit> visits, {bool undo = false}) async {
    final at = Value(undo ? null : DateTime.now());
    for (final v in visits) {
      await db.updateVisit(v.id, VisitsCompanion(deletedAt: at));
    }
    _changed();
  }

  /// 给 [visit] 去的地点起名，也就确认了这次到访。起过名的地点算用户的，之后查到什么都不再
  /// 改它的名字。
  Future<void> namePlace(Visit visit, String name) async {
    final named = PlacesCompanion(name: Value(name), source: const Value(1));
    var place = visit.placeId;
    if (place != null) {
      await db.updatePlace(place, named);
    } else {
      place = await db.insertPlace(named.copyWith(
        lat: Value(visit.lat),
        lng: Value(visit.lng),
        createdAt: Value(DateTime.now()),
      ));
    }
    await assignPlace(visit, place);
  }

  /// 说清楚这次去的是哪个地点，也就确认了它。
  Future<void> assignPlace(Visit visit, int placeId) async {
    await db.updateVisit(visit.id,
        VisitsCompanion(placeId: Value(placeId), status: const Value(1)));
    _changed();
  }

  void dispose() {
    _timer?.cancel();
    _inserts?.cancel();
    _changes.close();
  }
}
