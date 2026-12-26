import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:exif/exif.dart';
import 'package:explore_journal/services/media/jpeg_encoder.dart';
import 'package:explore_journal/services/media/photo_shrink.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/exif_jpeg.dart';

/// 像照片一样有渐变、有边缘、有细节噪声的画面。
Uint8List scene(int width, int height) {
  final rnd = math.Random(7);
  final out = Uint8List(width * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final i = (y * width + x) * 4;
      final hill = y > height * (0.6 + 0.1 * math.sin(x / width * 9));
      final n = rnd.nextInt(8);
      out[i] = (hill ? 60 : 120 + 100 * y ~/ height) + n;
      out[i + 1] = (hill ? 110 : 160) + n;
      out[i + 2] = (hill ? 40 : 230) + n;
      out[i + 3] = 255;
    }
  }
  return out;
}

Future<(int, int, Uint8List)> decode(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  final data = await image.toByteData();
  return (image.width, image.height, data!.buffer.asUint8List());
}

double meanError(Uint8List a, Uint8List b) {
  var sum = 0;
  for (var i = 0; i < a.length; i += 4) {
    for (var c = 0; c < 3; c++) {
      sum += (a[i + c] - b[i + c]).abs();
    }
  }
  return sum / (a.length / 4 * 3);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('shrink'));
  tearDown(() => dir.deleteSync(recursive: true));

  File file(String name, List<int> bytes) =>
      File('${dir.path}/$name')..writeAsBytesSync(bytes);

  test('编出来的图解得开，颜色对得上，宽高不是 16 的倍数也行', () async {
    for (final (w, h) in [(64, 48), (37, 23), (1, 1), (17, 16)]) {
      final pixels = Uint8List.fromList([
        for (var y = 0; y < h; y++)
          for (var x = 0; x < w; x++) ...[
            40 + 3 * x,
            200 - 3 * y,
            90 + x + y,
            255
          ],
      ]);
      final (gotW, gotH, got) = await decode(encodeJpeg(pixels, w, h));
      expect((gotW, gotH), (w, h));
      expect(meanError(pixels, got), lessThan(2), reason: '$w×$h');
    }
  });

  test('纯色不偏色，透明的地方是白底', () async {
    for (final (rgb, name) in [
      ([255, 0, 0], '红'),
      ([0, 255, 0], '绿'),
      ([0, 0, 255], '蓝'),
      ([255, 255, 255], '白'),
      ([0, 0, 0], '黑'),
    ]) {
      final flat = Uint8List.fromList(
          [for (var i = 0; i < 256; i++) ...[...rgb, 255]]);
      final (_, _, got) = await decode(encodeJpeg(flat, 16, 16));
      expect(meanError(flat, got), lessThan(3), reason: name);
    }
    final (_, _, clear) = await decode(encodeJpeg(Uint8List(1024), 16, 16));
    expect(clear.take(3), everyElement(greaterThan(250)));
  });

  test('传出去的图：长边 2560、已转正、不带位置和拍摄时间', () async {
    const w = 4000, h = 3000;
    final original = file(
        'IMG.jpg',
        withExif(encodeJpeg(scene(w, h), w, h, quality: 95),
            orientation: 6,
            taken: '2026:08:01 09:30:00',
            lat: [(1, 1), (2, 1), (3, 1)],
            lng: [(4, 1), (5, 1), (6, 1)]));
    expect(await readExifFromBytes(original.readAsBytesSync()),
        contains('GPS GPSLatitude'),
        reason: '先确认原图里确实有位置');

    final clock = Stopwatch()..start();
    final small = await shrinkPhoto(original);
    clock.stop();
    // ignore: avoid_print
    print('1200 万像素：${clock.elapsedMilliseconds} ms，'
        '${original.lengthSync() ~/ 1024} KB → ${small.bytes.length ~/ 1024} KB');

    expect(small.ext, '.jpg');
    final (gotW, gotH, _) = await decode(small.bytes);
    expect((gotW, gotH), (1920, 2560), reason: '方向 6：横着存的，竖着看');
    expect(await readExifFromBytes(small.bytes), isEmpty);
    expect(latin1.decode(small.bytes), isNot(contains('Exif')));
  });

  test('小图不放大；动图原样传；解不开的抛错而不是传原图', () async {
    final little = file('a.jpg', encodeJpeg(scene(80, 60), 80, 60));
    final (w, h, _) = await decode((await shrinkPhoto(little)).bytes);
    expect((w, h), (80, 60));

    final gif = file('b.gif', [...ascii.encode('GIF89a'), 1, 0, 1, 0, 0, 0, 0]);
    final sent = await shrinkPhoto(gif);
    expect(sent.ext, '.gif');
    expect(sent.bytes, gif.readAsBytesSync());

    await expectLater(
        shrinkPhoto(file('c.heic', utf8.encode('not an image'))),
        throwsA(anything));
  });
}
