import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:geocoding/geocoding.dart' as gc;
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/prefs.dart';
import 'china_outlines.dart';
import 'coord_converter.dart';
import 'country_lookup.dart';
import 'learned_regions.dart';
import '../security/http_guard.dart';

/// 一个坐标是哪儿。
class GeocodeResult {
  final String country;
  final String province;
  final String city;

  /// 楼、小区或者哪条街，给到访的地点起名用。不进格缓存：一格有一公里宽，隔壁不叫这个名字。
  final String spot;

  /// 'cache' | 'outline'（照边界认的）| 'amap' | 'system' | 'none'（问到了，那里没有名字）|
  /// 'bbox'（没问成，按国界猜的）
  final String source;
  const GeocodeResult({
    required this.country,
    required this.province,
    required this.city,
    this.spot = '',
    required this.source,
  });

  /// 问到了，但那里没有名字（海上、无人区）。
  static const nowhere =
      GeocodeResult(country: '', province: '', city: '', source: 'none');

  bool get isEmpty => country.isEmpty;

  /// 只是照国界猜的，等有网了还要再问。
  bool get guessed => source == 'bbox';

  /// 联网问来的，问多了要歇一歇。
  bool get asked => const {'amap', 'system', 'none'}.contains(source);

  Map<String, dynamic> toJson() => {
        'country': country,
        'province': province,
        'city': city,
        'source': source,
      };
  static GeocodeResult fromJson(Map<String, dynamic> j) => GeocodeResult(
        country: j['country']?.toString() ?? '',
        province: j['province']?.toString() ?? '',
        city: j['city']?.toString() ?? '',
        source: j['source']?.toString() ?? 'cache',
      );
}

/// 查坐标是哪儿：先看格缓存，国内再照 [ChinaOutlines] 认，然后才问高德（填了密钥时）和系统
/// 自带的地名服务，都没问成就照国界猜一个国家。问到的省市记进格缓存，也记进
/// [LearnedRegionsStore]。
class GeocodingService {
  static const _cellPrefsKey = 'geocode_cell_cache_v1';
  static const _grid = 0.01; // ~1.1 km on a side at the equator

  /// 格缓存写回的合并窗口。预热 / 到访检测里网络反查常成串到来，每格都整包
  /// jsonEncode + 落盘一次太浪费，攒一会儿一起写。
  static const cacheWriteDelay = Duration(seconds: 2);

  final LearnedRegionsStore learned;
  final ChinaOutlines outlines;
  final Dio _dio = guardedDio();
  AppSettings _settings;

  // 格缓存的内存权威副本：首次用到时才从 prefs 解码一次，之后只改内存、延迟
  // 写回。原先每次 resolve() 都 getString + 整包 jsonDecode，_persist 再解一次
  // 编一次，缓存几千格后每个点都要付这笔钱。
  Map<String, GeocodeResult>? _cells;
  // 上次解码 / 写出的 prefs 原文。备份恢复、「清除地理编码缓存」按钮都绕过本类
  // 直接改 prefs，靠它察觉外部改写：getString 返回的是同一个 String 对象，
  // 比较走 identical 快路径，不用真的逐字符比。
  String? _cellsRaw;
  // 还没落盘的新格。外部改写触发重解时要叠回去，别把它们丢了。
  final Map<String, GeocodeResult> _pending = {};
  Timer? _flushTimer;

  GeocodingService(AppSettings settings, this.learned,
      [ChinaOutlines? outlines])
      : _settings = settings,
        outlines = outlines ?? ChinaOutlines(OutlineFiles());

  void updateSettings(AppSettings s) {
    _settings = s;
  }

  // ─── Cache ─────────────────────────────────────────────────────────────

  String _cellKey(double lat, double lng) {
    final qLat = (lat / _grid).floor();
    final qLng = (lng / _grid).floor();
    return '$qLat,$qLng';
  }

  /// 当前格表（内存副本）。prefs 原文若被别处改了，就以 prefs 为准重解，再叠上
  /// 本实例尚未落盘的格。
  Future<Map<String, GeocodeResult>> _cache() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_cellPrefsKey);
    final cells = _cells;
    if (cells != null && raw == _cellsRaw) return cells;
    final fresh =
        raw == null ? <String, GeocodeResult>{} : decodeCellCache(raw);
    fresh.addAll(_pending);
    _cells = fresh;
    _cellsRaw = raw;
    return fresh;
  }

  /// prefs 原文 → 格表。单独拆出来是给测试数解码次数用的。
  @protected
  Map<String, GeocodeResult> decodeCellCache(String raw) {
    final m = jsonDecode(raw) as Map<String, dynamic>;
    return m.map((k, v) =>
        MapEntry(k, GeocodeResult.fromJson(v as Map<String, dynamic>)));
  }

  /// 把内存里的格表立刻写回 prefs。平时由 [cacheWriteDelay] 的定时器触发；
  /// 显式调用用于收尾 / 测试。
  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_pending.isEmpty) return;
    final cells = await _cache();
    final wrote = Map.of(_pending);
    final raw = jsonEncode(cells.map((k, v) => MapEntry(k, v.toJson())));
    try {
      final p = await SharedPreferences.getInstance();
      // 先记原文再写：setString 会同步更新 prefs 的内存表，之后 _cache() 比对
      // 就认得出这是自己写的。
      _cellsRaw = raw;
      await p.setString(_cellPrefsKey, raw);
    } catch (e) {
      debugPrint('[Geocoding] cache write failed: $e');
      return; // 留在 _pending 里，下次再试
    }
    // 只清掉本次确实写进去的；写的当口又进来的新格留给下一轮。
    for (final e in wrote.entries) {
      if (identical(_pending[e.key], e.value)) _pending.remove(e.key);
    }
  }

  // ─── Main resolve ──────────────────────────────────────────────────────

  /// [ask] 是 false 时不去问高德和系统，别的都照做。
  Future<GeocodeResult> resolve(double lat, double lng,
      {bool ask = true}) async {
    final cache = await _cache();
    final k = _cellKey(lat, lng);
    final cached = cache[k];
    if (cached != null && !cached.isEmpty) {
      return GeocodeResult(
        country: cached.country,
        province: cached.province,
        city: cached.city,
        source: 'cache',
      );
    }

    GeocodeResult named(
            ({String country, String province, String city}) at, String source) =>
        GeocodeResult(
            country: at.country,
            province: at.province,
            city: at.city,
            source: source);

    final here = await outlines.find(lat, lng);
    if (here != null) return named(here, 'outline');

    final online = ask ? await lookup(lat, lng) : null;
    if (online != null && !online.isEmpty) return online;

    final shore = await outlines.find(lat, lng, near: true);
    if (shore != null) {
      // 没处可问，再问也还是它，这就算认得了；只是没问成的，下次再问。
      final alone = _hasSystem == false && (_settings.amapApiKey ?? '').isEmpty;
      return named(shore, online?.source ?? (alone ? 'outline' : 'bbox'));
    }

    // 猜的国家不进缓存，下次有网再问。
    var country = '未知';
    try {
      country = (await CountryLookup.instance).lookup(lat, lng).country;
    } catch (_) {}
    return GeocodeResult(
        country: country,
        province: '',
        city: '',
        source: online == null ? 'bbox' : online.source);
  }

  /// 在线问一次，省市记进格缓存。没问成（断网、没有能用的服务）返回 null，问到了但那里没有
  /// 名字是 [GeocodeResult.nowhere]。
  Future<GeocodeResult?> lookup(double lat, double lng) async {
    final r = await lookupOnline(lat, lng);
    if (r == null || r.isEmpty) return r;
    try {
      await _persist(lat, lng, r);
    } catch (e) {
      debugPrint('[Geocoding] cache/learned write failed: $e');
    }
    return r;
  }

  /// 挨个服务问，返回第一个有名字的。拆成可覆写的方法是给测试一个不走网络的口子。
  @protected
  Future<GeocodeResult?> lookupOnline(double lat, double lng) async {
    GeocodeResult? answer;
    for (final ask in [
      if ((_settings.amapApiKey ?? '').isNotEmpty) _amap,
      if (await _systemReady()) _system,
    ]) {
      try {
        final r = await ask(lat, lng);
        if (r != null && !r.isEmpty) return r;
        answer ??= r;
      } catch (e) {
        // 不打印整个错误：里面可能带着坐标和 key。
        debugPrint('[Geocoding] lookup failed: ${e.runtimeType}');
      }
    }
    return answer;
  }

  Future<void> _persist(double lat, double lng, GeocodeResult r) async {
    final cells = await _cache();
    final k = _cellKey(lat, lng);
    cells[k] = r;
    _pending[k] = r;
    // 只改内存，落盘攒到一起（见 cacheWriteDelay）。
    _flushTimer ??= Timer(cacheWriteDelay, () => unawaited(flush()));
    await learned.upsert(
      country: r.country,
      province: r.province,
      city: r.city,
      lat: lat,
      lng: lng,
    );
  }

  /// 直辖市、特别行政区没有「市」这一级，省名就是市名；省里直管的县市再往下取一级。
  static String _cityIn(String province, String city, [String district = '']) =>
      city.isNotEmpty
          ? city
          : province.endsWith('市') || province.endsWith('特别行政区')
              ? province
              : district;

  static String _firstNamed(List<String?> names) =>
      names.firstWhere((n) => n != null && n.isNotEmpty, orElse: () => '')!;

  // ─── 高德 ─────────────────────────────────────────────────────────────

  /// https://restapi.amap.com/v3/geocode/regeo
  Future<GeocodeResult?> _amap(double lat, double lng) async {
    // 高德只认国测局坐标，直接拿 GPS 坐标去问会偏几百米，落到隔壁街区。
    final at = CoordConverter.wgs84ToGcj02(lat, lng);
    final resp = await _dio.get(
      'https://restapi.amap.com/v3/geocode/regeo',
      queryParameters: {
        'key': _settings.amapApiKey,
        'location': '${at.lng.toStringAsFixed(6)},${at.lat.toStringAsFixed(6)}',
        'extensions': 'base',
        'output': 'json',
      },
      options: Options(
        receiveTimeout: const Duration(seconds: 8),
        sendTimeout: const Duration(seconds: 8),
      ),
    );
    return parseAmap(resp.data);
  }

  /// 高德的回答 → 地名。额度用完、key 不对都算没问成，返回 null。
  @visibleForTesting
  static GeocodeResult? parseAmap(Object? data) {
    if (data is! Map || data['status'] != '1') return null;
    final ac = data['regeocode']?['addressComponent'];
    if (ac is! Map) return GeocodeResult.nowhere;
    // 没有的字段，高德给的是空数组而不是空串。
    String text(Object? v) => v is String ? v : '';
    String inside(String key, String field) {
      final v = ac[key];
      return v is Map ? text(v[field]) : '';
    }

    final province = text(ac['province']);
    return GeocodeResult(
      country: text(ac['country']),
      province: province,
      city: _cityIn(province, text(ac['city']), text(ac['district'])),
      spot: _firstNamed([
        inside('building', 'name'),
        inside('neighborhood', 'name'),
        inside('streetNumber', 'street') + inside('streetNumber', 'number'),
        text(ac['township']),
      ]),
      source: 'amap',
    );
  }

  // ─── 系统自带的地名服务 ───────────────────────────────────────────────

  bool? _hasSystem;

  /// 从上次没问成算起，没失败过就不走。
  final _sinceFailure = Stopwatch();

  /// 没有谷歌服务的手机和车机上根本没有这个服务；有的话，刚失败过就先歇两分钟。
  Future<bool> _systemReady() async {
    try {
      _hasSystem ??= await gc.isPresent();
    } catch (_) {
      _hasSystem = false;
    }
    return _hasSystem! &&
        (!_sinceFailure.isRunning || _sinceFailure.elapsed.inMinutes >= 2);
  }

  Future<GeocodeResult?> _system(double lat, double lng) async {
    final List<gc.Placemark> found;
    try {
      found = await gc
          .placemarkFromCoordinates(lat, lng)
          .timeout(const Duration(seconds: 8));
    } on PlatformException catch (e) {
      if (e.code == 'NOT_FOUND') return GeocodeResult.nowhere;
      _sinceFailure
        ..reset()
        ..start();
      return null;
    } on TimeoutException {
      _sinceFailure
        ..reset()
        ..start();
      return null;
    }
    if (found.isEmpty) return GeocodeResult.nowhere;
    final p = found.first;
    final province = p.administrativeArea ?? '';
    return GeocodeResult(
      country: p.country ?? '',
      province: province,
      city: _cityIn(province, _firstNamed([p.locality, p.subAdministrativeArea])),
      spot: _firstNamed([p.thoroughfare, p.subLocality]),
      source: 'system',
    );
  }
}
