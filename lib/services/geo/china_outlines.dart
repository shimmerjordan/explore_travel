import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../security/http_guard.dart';
import 'coord_converter.dart';

/// 边界文件，下载一次就一直用：几年才变一回。放在 `<docs>/admin_regions`，清理存储时整个
/// 删掉，用到再下载。
class OutlineFiles {
  OutlineFiles([Dio? dio])
      : dio = dio ??
            guardedDio(BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 30),
            ));

  final Dio dio;

  static Future<File> _file(String name) async {
    final docs = await getApplicationDocumentsDirectory();
    return File('${docs.path}/admin_regions/$name');
  }

  /// 存到一半断了电，就只有前半截。
  static bool _whole(String text) => text.trimRight().endsWith('}');

  /// 没有，或者不完整，返回 null。
  Future<String?> read(String name) async {
    try {
      final text = await (await _file(name)).readAsString();
      return _whole(text) ? text : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> write(String name, String text) async {
    final to = await _file(name);
    await to.parent.create(recursive: true);
    final part = File('${to.path}.part');
    await part.writeAsString(text);
    await part.rename(to.path);
  }

  /// 正在下载的。几个页面同时要同一份时只下载一次，也免得抢着写同一个文件。
  static final _fetching = <String, Future<String>>{};

  Future<String> fetch(String name, String url) =>
      _fetching[name] ??= _fetch(name, url).whenComplete(() {
        _fetching.remove(name);
      });

  Future<String> _fetch(String name, String url) async {
    final had = await read(name);
    if (had != null) return had;
    final r = await dio.get<String>(url,
        options: Options(responseType: ResponseType.plain));
    return keep(name, r.data ?? '');
  }

  /// 存下刚下载的，返回它。没有这份文件时，有的站照样说成功，给一句报错或者一张网页，
  /// 那种存下来就再也不会重新下载了。
  Future<String> keep(String name, String text) async {
    if (!await compute(_isOutline, text)) {
      throw FormatException('边界文件不完整：$name');
    }
    await write(name, text);
    return text;
  }

  static bool _isOutline(String text) {
    try {
      return ((jsonDecode(text) as Map)['features'] as List).isNotEmpty;
    } catch (_) {
      return false;
    }
  }
}

/// 一圈坐标挨着放，经度在前。
Float64List flatRing(List<dynamic> ring) {
  final flat = Float64List(ring.length * 2);
  for (final (i, p) in ring.indexed) {
    flat[i * 2] = ((p as List)[0] as num).toDouble();
    flat[i * 2 + 1] = (p[1] as num).toDouble();
  }
  return flat;
}

/// [rings] 围没围住这一点。所有的圈一起数，挖掉的洞自然就不算在里面。
bool ringsHold(List<Float64List> rings, double lat, double lng) {
  var inside = false;
  for (final r in rings) {
    for (var i = 0, j = r.length - 2; i < r.length; j = i, i += 2) {
      final yi = r[i + 1], yj = r[j + 1];
      if ((yi > lat) != (yj > lat) &&
          lng < (r[j] - r[i]) * (lat - yi) / (yj - yi) + r[i]) {
        inside = !inside;
      }
    }
  }
  return inside;
}

/// 一个省或者市。坐标经度在前，每圈一个数组。
typedef _Area = ({int code, String name, Float64List box, List<Float64List> rings});

/// 国内各省各市的边界（阿里 DataV，国测局坐标）：全国的省界压缩后 200 KB，一个省的市界几十 KB。
/// 照着它就认得出一个坐标在哪个市，不用密钥，也不靠系统自带的地名服务，车机上没有那个。
class ChinaOutlines {
  ChinaOutlines(this.files);

  final OutlineFiles files;

  static const _nation = 100000;

  /// 直辖市和港澳台自己就算一个市：前者没有地级市，后者没有市级边界可下。
  static const municipalities = {
    110000, 120000, 310000, 500000, 710000, 810000, 820000, //
  };

  static int provinceOf(int code) => code ~/ 10000 * 10000;

  /// 港澳台在「去过几个国家和地区」里单列。
  static String countryOf(int code) => switch (code ~/ 10000) {
        71 => '台湾',
        81 => '香港',
        82 => '澳门',
        _ => '中国',
      };

  /// [province] 各市的边界，不说是哪个省就是全国各省的。
  Future<String> json([int province = _nation]) => files.fetch(_name(province),
      'https://geo.datav.aliyun.com/areas_v3/bound/${_name(province)}');

  static String _name(int province) => '${province}_full.json';

  final _areas = <int, List<_Area>>{};
  final _loading = <int, Future<List<_Area>?>>{};

  /// 从上次没下载成算起，没失败过就不走。断网时别每认一个点都等一遍超时。
  final _sinceFailure = Stopwatch();

  /// 一个 GPS 坐标在哪个市。不在国内，或者边界还没下载下来，返回 null。
  ///
  /// [near] 是 true 时，边界外五公里以内的也算：环岛路、码头、跨海大桥常常画在省界外面。
  /// 国境外面几公里也会算进来，没有别的办法知道那是哪儿时才用。
  Future<({String country, String province, String city})?> find(
      double lat, double lng,
      {bool near = false}) async {
    // 网页的安全策略不让连第三方；明显在国外的不为它下载省界。
    if (kIsWeb || lat < 3 || lat > 54 || lng < 73 || lng > 136) return null;
    final at = CoordConverter.wgs84ToGcj02(lat, lng);
    final nation = await _load(_nation) ?? const [];
    final province = _at(nation, at.lat, at.lng) ??
        (near ? _nearest(nation, at.lat, at.lng, within: 5 / 111) : null);
    if (province == null) return null;
    var city = province;
    if (!municipalities.contains(province.code)) {
      final cities = await _load(province.code);
      if (cities == null) return null;
      // 两个市之间画得不够细，漏出一条缝。
      city = _at(cities, at.lat, at.lng) ??
          _nearest(cities, at.lat, at.lng) ??
          province;
    }
    return (
      country: countryOf(province.code),
      province: province.name,
      city: city.name
    );
  }

  Future<List<_Area>?> _load(int code) async {
    final had = _areas[code];
    if (had != null) return had;
    final doing = _loading[code] ??= _parsed(code);
    final got = await doing;
    _loading.remove(code);
    return got;
  }

  Future<List<_Area>?> _parsed(int code) async {
    final rest = _sinceFailure.isRunning && _sinceFailure.elapsed.inMinutes < 2;
    try {
      final text = rest ? await files.read(_name(code)) : await json(code);
      return text == null ? null : _areas[code] = await compute(_parse, text);
    } catch (e) {
      debugPrint('[Outlines] $code: ${e.runtimeType}');
      _sinceFailure
        ..reset()
        ..start();
      return null;
    }
  }

  static List<_Area> _parse(String text) => [
        for (final f in (jsonDecode(text) as Map)['features'] as List)
          // 南海诸岛那一条的代码是「100000_JD」。
          if (f
              case {
                'properties': {'adcode': final int code, 'name': final String name},
                'geometry': {'type': final String type, 'coordinates': final List at},
              })
            _area(code, name, type == 'Polygon' ? [at] : at),
      ];

  static _Area _area(int code, String name, List<dynamic> polygons) {
    final box = Float64List.fromList([180, 90, -180, -90]);
    final rings = <Float64List>[];
    for (final ring in polygons.expand((p) => p as List)) {
      final flat = flatRing(ring as List);
      for (var i = 0; i < flat.length; i += 2) {
        final x = flat[i], y = flat[i + 1];
        if (x < box[0]) box[0] = x;
        if (y < box[1]) box[1] = y;
        if (x > box[2]) box[2] = x;
        if (y > box[3]) box[3] = y;
      }
      rings.add(flat);
    }
    return (code: code, name: name, box: box, rings: rings);
  }

  static _Area? _at(List<_Area> areas, double lat, double lng) {
    for (final a in areas) {
      if (lng < a.box[0] || lat < a.box[1] || lng > a.box[2] || lat > a.box[3]) {
        continue;
      }
      if (ringsHold(a.rings, lat, lng)) return a;
    }
    return null;
  }

  /// 边离这一点最近的那块，都比 [within] 度远就是 null。一条边有几公里长，只比顶点不准。
  static _Area? _nearest(List<_Area> areas, double lat, double lng,
      {double within = double.infinity}) {
    final squeeze = math.cos(lat * math.pi / 180);
    _Area? best;
    var least = within * within;
    for (final a in areas) {
      for (final r in a.rings) {
        for (var i = 0, j = r.length - 2; i < r.length; j = i, i += 2) {
          final x = (r[j] - lng) * squeeze, y = r[j + 1] - lat;
          final dx = (r[i] - lng) * squeeze - x, dy = r[i + 1] - lat - y;
          final long = dx * dx + dy * dy;
          final t =
              long == 0 ? 0.0 : (-(x * dx + y * dy) / long).clamp(0.0, 1.0);
          final px = x + dx * t, py = y + dy * t;
          final d = px * px + py * py;
          if (d < least) (best, least) = (a, d);
        }
      }
    }
    return best;
  }
}
