import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/services/media/exif_service.dart';
import 'package:explore_journal/services/media/jpeg_encoder.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/exif_jpeg.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('exif'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<ExifMeta> read(Uint8List bytes) {
    final f = File('${dir.path}/a.jpg')..writeAsBytesSync(bytes);
    return ExifService.read(f.path);
  }

  final plain = encodeJpeg(Uint8List(64 * 4), 8, 8);
  const north = [(31, 1), (14, 1), (2400, 100)];
  const east = [(121, 1), (29, 1), (0, 1)];

  test('读出位置和拍摄时间', () async {
    final m = await read(withExif(plain,
        taken: '2026:08:01 09:30:00', lat: north, lng: east));
    expect(m.place!.lat, closeTo(31.24, 1e-6));
    expect(m.place!.lng, closeTo(121.48333, 1e-5));
    expect(m.time, DateTime(2026, 8, 1, 9, 30));
  });

  test('南纬、西经是负的', () async {
    final m = await read(withExif(plain,
        lat: north, latRef: 'S', lng: east, lngRef: 'W'));
    expect(m.place!.lat, lessThan(-31));
    expect(m.place!.lng, lessThan(-121));
    expect(m.time, isNull);
  });

  test('坏位置当作没有：分母是零、全是零、只有一半、超出范围', () async {
    for (final (lat, lng, why) in [
      ([(0, 0), (0, 0), (0, 0)], east, '分母是零'),
      ([(0, 1), (0, 1), (0, 1)], [(0, 1), (0, 1), (0, 1)], '全是零'),
      (null, east, '只有经度'),
      ([(200, 1), (0, 1), (0, 1)], east, '超出范围'),
    ]) {
      final m = await read(
          withExif(plain, taken: '2026:08:01 09:30:00', lat: lat, lng: lng));
      expect(m.place, isNull, reason: why);
      expect(m.time, isNotNull, reason: '$why：时间照样能用');
    }
  });

  test('没校过时的相机、没有拍摄信息的图、不是图片的文件', () async {
    for (final taken in ['0000:00:00 00:00:00', '1970:01:01 00:00:00']) {
      expect((await read(withExif(plain, taken: taken))).time, isNull);
    }
    final none = await read(plain);
    expect((none.place, none.time), (null, null));
    final junk = await read(Uint8List.fromList([1, 2, 3]));
    expect((junk.place, junk.time), (null, null));
  });
}
