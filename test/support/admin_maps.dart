import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:explore_journal/services/geo/china_outlines.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假的边界下载站：国内有四川（成都、绵阳）、北京、香港，国外有日本（涩谷、横滨）。
/// 每块地都是一度见方，左下角见 [corners]。
class AdminMaps implements HttpClientAdapter {
  /// 网址里带这几个字的下不下来。
  final broken = <String>{};

  /// 网址里带这几个字的不给文件，回一句报错。
  final refused = <String>{};

  /// 被要过哪些文件。
  final asked = <String>[];

  static const corners = {
    '四川省': (30, 103),
    '成都市': (30, 103),
    '绵阳市': (31, 104),
    '北京市': (39, 116),
    '香港特别行政区': (22, 113),
    'Shibuya': (35, 139),
    'Yokohama': (34, 139),
  };

  static Map<String, Object> _square(String name, Map<String, Object> props,
      {String? id, int size = 1}) {
    final (lat, lng) = corners[name] ?? (34, 139);
    return {
      if (id != null) 'id': id,
      'properties': props,
      'geometry': {
        'type': 'Polygon',
        'coordinates': [
          [
            [lng, lat],
            [lng + size, lat],
            [lng + size, lat + size],
            [lng, lat + size],
            [lng, lat],
          ]
        ]
      }
    };
  }

  static Map<String, Object> _cn(String name, int adcode, {int size = 1}) =>
      _square(name, {'name': name, 'adcode': adcode}, size: size);

  static Map<String, Object> _jp(String name, String province, String gid) =>
      _square(name, {'NAME_1': province, 'NAME_2': name, 'GID_2': gid});

  static final _files = {
    '100000_full.json': [
      _cn('四川省', 510000, size: 2),
      _cn('北京市', 110000),
      _cn('香港特别行政区', 810000),
    ],
    '510000_full.json': [_cn('成都市', 510100), _cn('绵阳市', 510700)],
    'countries.geo.json': [
      _square('Japan', {'name': 'Japan'}, id: 'JPN', size: 2),
    ],
    'gadm41_JPN_2.json': [
      _jp('Shibuya', 'Tokyo', 'JPN.41.15_1'),
      _jp('Yokohama', 'Kanagawa', 'JPN.19.33_1'),
    ],
  };

  @override
  Future<ResponseBody> fetch(
      RequestOptions o, Stream<Uint8List>? _, Future<void>? __) async {
    final url = '${o.uri}';
    asked.add(o.uri.pathSegments.last);
    if (refused.any(url.contains)) {
      return ResponseBody.fromString('{"code":404,"msg":"没有这个文件"}', 200);
    }
    final file = _files.entries
        .where((f) => url.endsWith(f.key) && !broken.any(url.contains))
        .firstOrNull;
    if (file == null) {
      throw DioException.connectionError(requestOptions: o, reason: '断网');
    }
    return ResponseBody.fromString(jsonEncode({'features': file.value}), 200);
  }

  @override
  void close({bool force = false}) {}

  /// [name] 这块地正中间的一个点。
  static List<double> inside(String name) =>
      [corners[name]!.$1 + 0.5, corners[name]!.$2 + 0.5];
}

/// 哪儿都不认得，也不碰文件和网络：假时钟里读文件永远等不到。
class NoOutlines extends ChinaOutlines {
  NoOutlines() : super(OutlineFiles());

  @override
  Future<({String country, String province, String city})?> find(
          double lat, double lng,
          {bool near = false}) async =>
      null;
}

/// 把应用的文件夹换成一个用完就删的空文件夹。
Directory useTempDocuments() {
  final root = Directory.systemTemp.createTempSync('ej_docs');
  addTearDown(() => root.deleteSync(recursive: true));
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (_) async => root.path);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return root;
}
