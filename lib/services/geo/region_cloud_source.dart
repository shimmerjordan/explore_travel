import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/db/database.dart';
import '../stats/off_main.dart';
import '../stats/sample_points.dart';
import 'geocoding_service.dart';
import 'region_stats.dart';

/// Loads the 区域点云: track points → ~5 km cells → named administrative
/// regions, offline-first.
///
/// The naming is the expensive part, so it is cached forever under
/// [_prefsKey] (grid-aligned, so it survives new points landing in a cell
/// that is already named). 没名字的从去得多的认起，边认边画。断网时先照国界猜个国家画出来，
/// 猜的不存，下次进来再问。
///
/// Cancel by calling [dispose] — the network pass checks between cells.
class RegionCloudSource extends ChangeNotifier {
  static const _prefsKey = 'region_cell_names_v2';

  /// 这一份里断网时猜的国家和真问到的混在一起，只有带省市的信得过。
  static const _oldKey = 'region_cell_names_v1';

  /// 打开一次页面最多联网问这么多格，两次之间隔这么久。国内照边界认，不算在里面。
  static const _askLimit = 180;
  static const _askGap = Duration(milliseconds: 140);

  final AppDb db;
  final GeocodingService geocoder;

  RegionCloudSource({required this.db, required this.geocoder});

  List<CellAgg> _cells = const [];
  List<RegionStat> _regions = const [];
  Map<String, String> _names = {};

  /// 没问成、照国界猜的，不存。
  final _guesses = <String, String>{};
  bool _loading = false;

  /// 又开始读一遍时加一，前一遍读完了也不作数。
  int _turn = 0;
  bool _naming = false;
  int _pending = 0;
  bool _disposed = false;

  List<CellAgg> get cells => _cells;
  List<RegionStat> get regions => _regions;
  bool get loading => _loading;

  /// True while the background naming pass is still running.
  bool get naming => _naming;

  /// Cells still waiting for a name (shown as a progress hint).
  int get pending => _pending;

  /// Busiest region's day count — the scale every label size is relative to.
  int get maxDayCount => _regions.isEmpty ? 0 : _regions.first.dayCount;

  Future<void> load({
    required List<int> layerIds,
    DateTime? from,
    DateTime? to,
    bool name = true,
  }) async {
    final turn = ++_turn;
    _loading = true;
    notifyListeners();
    try {
      final cells = await offMain(db, _cellsJob(layerIds, from, to));
      if (_names.isEmpty) _names = await _loadNames();
      if (_disposed || turn != _turn) return;
      _cells = cells;
      _refold();
      _loading = false;
      notifyListeners();
      if (name) unawaited(_nameMissing());
    } finally {
      if (turn == _turn) _loading = false;
    }
  }

  void _refold() {
    _regions = foldRegions(_cells, {..._guesses, ..._names});
    _pending = _cells.where((c) => !_names.containsKey(c.key)).length;
  }

  Future<void> _nameMissing() async {
    if (_naming) return;
    final cells = _cells;
    final todo = cells.where((c) => !_names.containsKey(c.key)).toList();
    if (todo.isEmpty) return;
    _naming = true;
    notifyListeners();
    var asked = 0, named = 0, failures = 0;
    final sinceShown = Stopwatch()..start(), busy = Stopwatch()..start();
    try {
      for (final c in todo) {
        // 接连三个没问成多半是断网，剩下的不再问，直接猜。
        final r = await geocoder.resolve(c.lat, c.lng,
            ask: failures < 3 && asked < _askLimit);
        if (_disposed) return;
        final name = '${r.country}|${r.province}|${r.city}';
        if (r.guessed) {
          failures++;
          _guesses[c.key] = name;
        } else {
          named++;
          _names[c.key] = name;
        }
        if (sinceShown.elapsedMilliseconds >= 400) {
          _refold();
          notifyListeners();
          sinceShown.reset();
        }
        if (r.asked) {
          failures = 0;
          asked++;
          await Future<void>.delayed(_askGap);
        } else if (busy.elapsedMilliseconds >= 8) {
          // 照边界认得飞快，几千格一口气认完，中间得让界面画几帧。
          await Future<void>.delayed(Duration.zero);
        } else {
          continue;
        }
        busy.reset();
      }
    } finally {
      _naming = false;
      if (named > 0) await _saveNames();
      if (!_disposed) {
        _refold();
        notifyListeners();
        // 认的当口换了时间范围，又多出来一些。
        if (!identical(cells, _cells)) unawaited(_nameMissing());
      }
    }
  }

  Future<Map<String, String>> _loadNames() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_prefsKey) ?? p.getString(_oldKey);
    if (raw == null) return {};
    try {
      final old = !p.containsKey(_prefsKey);
      return {
        for (final MapEntry(:key, :value)
            in (jsonDecode(raw) as Map<String, dynamic>).entries)
          if (!old || !'$value'.endsWith('||')) key: '$value',
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveNames() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_prefsKey, jsonEncode(_names));
    await p.remove(_oldKey);
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 每半分钟看一个点就够：一格五公里多，坐高铁穿过去也要一分钟。
const _gapSec = 30;

Future<List<CellAgg>> Function(AppDb) _cellsJob(
        List<int> layers, DateTime? from, DateTime? to) =>
    (db) async {
      final lats = <double>[], lngs = <double>[], times = <int>[];
      for (final layer in layers) {
        await for (final rows in samplePoints(db, layer, _gapSec,
            from: _sec(from) ?? 0, to: _sec(to) ?? 1 << 40)) {
          for (final r in rows) {
            lats.add(r.data['lat'] as double);
            lngs.add(r.data['lng'] as double);
            times.add((r.data['time'] as int) * 1000);
          }
        }
      }
      return aggregateCells(
        lats: lats,
        lngs: lngs,
        times: times,
        tzOffsetMs: DateTime.now().timeZoneOffset.inMilliseconds,
      );
    };

int? _sec(DateTime? t) => t == null ? null : t.millisecondsSinceEpoch ~/ 1000;
