import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

/// 假的瓦片服务器，交给 `TileLoader(fetch: tiles.get)`。
class FakeTiles {
  FakeTiles(this.body);

  Uint8List body;
  bool online = true;

  /// 不为 null 时来的请求都卡着，等它完成。
  Completer<void>? gate;

  /// 这几级的图一直下不来。
  final Set<int> stuck = {};

  /// 依次来要过的网址。
  final List<String> asked = [];

  /// 其中第 [z] 级的（网址是 `…/{z}/{x}/{y}.png`）。
  Iterable<String> level(int z) => asked.where((url) => url.contains('/$z/'));

  Future<Uint8List> get(String url) async {
    asked.add(url);
    await gate?.future;
    if (!online) throw const SocketException('offline');
    // 和真的一样，这一级没有的格子不给图。
    if (RegExp(r'/(\d+)/(-?\d+)/(-?\d+)\.png$').firstMatch(url)
        case final at?) {
      final [z, x, y] = [for (var i = 1; i <= 3; i++) int.parse(at[i]!)];
      if (x < 0 || y < 0 || x >= 1 << z || y >= 1 << z) {
        throw HttpException('404', uri: Uri.parse(url));
      }
      if (stuck.contains(z)) await Completer<void>().future;
    }
    return body;
  }
}

/// 底图那么大的一张纯色图，真能解码。
Future<Uint8List> solidTile(ui.Color color) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(color, ui.BlendMode.src);
  final image = await recorder.endRecording().toImage(256, 256);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  return png!.buffer.asUint8List();
}

/// 高德给的两张纯色图，都是真的：国外、戈壁里没有地图的地方，和海。只有颜色不一样。
final Uint8List amapNoMap = _amap('X8+fL///+uwqq/'), amapSea = _amap('WjzP/////Isf+2');

Uint8List _amap(String color) => base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAQAAAAEAAQMAAABmvDolAAAABGdBTUEAALGPC/xhBQAAACBj'
    'SFJNAAB6JgAAgIQAAPoAAACA6AAAdTAAAOpgAAA6mAAAF3CculE8AAAABlBMVE${color}AAAA'
    'AWJLR0QB/wIt3gAAAB9JREFUaN7twQENAAAAwqD3T20ON6AAAAAAAAAAAL4NIQAAAX8ZnKcA'
    'AAAASUVORK5CYII=');
