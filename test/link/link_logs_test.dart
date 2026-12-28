import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:explore_journal/services/link/link_logs.dart';
import 'package:flutter_test/flutter_test.dart';

/// 日志要发给别人看：密码、令牌、位置不能在里面，查问题用得上的要留着。
void main() {
  test('位置：坐标、底图的第几格都抹掉，层级和钟点留着', () {
    for (final (raw, clean) in const [
      ('LatLng(latitude:41.712345, longitude:123.456789)',
          'LatLng(latitude:***, longitude:***)'),
      ('Location[gps 41.712345,123.456789 hAcc=20 et=+1h2m]',
          'Location[gps ***,*** hAcc=20 et=+1h2m]'),
      ('{"lat":-41.71234,"lng":123.45678}', '{"lat":-***,"lng":***}'),
      // 底图没下来时的那几种写法。
      ('[TILE] TileCoordinate(27455, 12345, 15) failed: timeout',
          '[TILE] TileCoordinate(***, 15) failed: timeout'),
      ('Connection closed, uri = https://wprd01.is.autonavi.com/appmaptile?style=7&x=27455&y=12345&z=15',
          'Connection closed, uri = https://wprd01.is.autonavi.com/appmaptile?***'),
      ('uri = https://tile.openstreetmap.org/15/27455/12345.png',
          'uri = https://tile.openstreetmap.org/15/***.png'),
      ('uri = http://192.168.1.2:9999/getomap_202_15_27455_12345_0_0.png',
          'uri = http://192.168.1.2:9999/getomap_202_15_***_0_0.png'),
      ('[HEAT] bake 15/27455/12345 failed: x', '[HEAT] bake 15/*** failed: x'),
    ]) {
      expect(scrubLog(raw), clean);
    }
    for (final kept in const [
      '2026-12-28 19:20:42.514386 首次定位，精度 20 米',
      '[2026-12-28T19:20:42.514386] ok',
      '12-28 19:20:42 和「Redmi K40 Pro+」同步完：手机更新了 轨迹点 17 条',
      '2026/12/28 192.168.43.7:47841 版本 2.1.0，延迟 0.35 秒，空间 12.5 GB',
      'ApplicationExitInfo(timestamp=12/28/26, 7:47 PM pid=4743 reason=6 (ANR)',
      '#1 _Foo.bar (package:explore_journal/ui/map/map_screen.dart:340:12)',
    ]) {
      expect(scrubLog(kept), kept);
    }
  });

  test('密码和令牌：存着的原样找出来抹掉，没见过的看样子抹', () {
    expect(scrubLog('登录 hunter22 失败；重试 hunter22', ['hunter22', '1', '']),
        '登录 *** 失败；重试 ***');
    expect(scrubLog('第 1 次', ['1']), '第 1 次', reason: '太短的不当密码找');
    for (final (raw, clean) in const [
      ('https://me:p%40ss@dav.example/dav/', 'https://***@dav.example/dav/'),
      ('GET https://a.example/v3/place?keywords=%E5%AE%B6&key=k123 403',
          'GET https://a.example/v3/place?*** 403'),
      ('Authorization: Bearer eyJhbGciOi', 'Authorization: Bearer ***'),
      ('{"refresh_token":"M.C5_BAY","expires_in":3600}',
          '{"refresh_token":"***","expires_in":3600}'),
      ('webdavPass=abc&x', 'webdavPass=***&x'),
      ("apiKey: 'sk-1'", "apiKey: '***'"),
    ]) {
      expect(scrubLog(raw), clean);
    }
  });

  test('压缩包里的中文名字，在 Windows 上也不会变成乱码', () {
    final bytes = LinkLogs.pack({
      '手机': {'设备.txt': '甲'},
      '车机': {'设备.txt': '乙', '互联大事记.txt': '丙'},
    });
    final files = ZipDecoder().decodeBytes(bytes).files;
    expect({for (final f in files) f.name: utf8.decode(f.content as List<int>)},
        {'手机/设备.txt': '甲', '车机/设备.txt': '乙', '车机/互联大事记.txt': '丙'});
    // 文件头里要写明名字是 UTF-8（第 11 位），不然资源管理器按 GBK 读。
    final heads = [
      for (var i = 0; i + 10 < bytes.length; i++)
        if (bytes[i] == 0x50 && bytes[i + 1] == 0x4b)
          if (bytes[i + 2] == 1 && bytes[i + 3] == 2)
            bytes[i + 9]
          else if (bytes[i + 2] == 3 && bytes[i + 3] == 4)
            bytes[i + 7],
    ];
    expect(heads, hasLength(6));
    expect(heads.every((b) => b & 0x08 != 0), isTrue);
  });
}
