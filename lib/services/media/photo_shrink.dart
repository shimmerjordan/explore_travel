import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'jpeg_encoder.dart';

/// 传到图床之前把照片变小：长边最多 [maxSide]，转正，重新编成 JPEG。
///
/// 重新编码顺带去掉了拍摄信息 —— 公开图床上谁都能下载，原图里的位置不能跟着出去。
/// 所以解不开时直接抛错，由调用方记成「没传上去」，绝不退回去传原图。
/// 动图例外：重新编码只剩第一帧，而 GIF 里本来就没有位置，原样传。
Future<({Uint8List bytes, String ext})> shrinkPhoto(File file,
    {int maxSide = 2560}) async {
  final head = await file.openRead(0, 4).expand((b) => b).toList();
  if (String.fromCharCodes(head) == 'GIF8') {
    return (bytes: await file.readAsBytes(), ext: '.gif');
  }
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromFilePath(file.path),
    getTargetSize: (width, height) {
      final k = maxSide / math.max(width, height);
      return k >= 1
          ? const ui.TargetImageSize()
          : ui.TargetImageSize(
              width: math.max(1, (width * k).round()),
              height: math.max(1, (height * k).round()));
    },
  );
  try {
    final image = (await codec.getNextFrame()).image;
    final width = image.width, height = image.height;
    final ByteData? pixels;
    try {
      pixels = await image.toByteData();
    } finally {
      image.dispose();
    }
    // 跨 isolate 交接不拷贝：缩过之后仍有二十来兆。
    final moved = TransferableTypedData.fromList([pixels!]);
    return (bytes: await _encodeOffThread(moved, width, height), ext: '.jpg');
  } finally {
    codec.dispose();
  }
}

/// 单独成函数，闭包里才不会把上面的解码器一起捕获进去（它不能跨 isolate）。
Future<Uint8List> _encodeOffThread(
        TransferableTypedData pixels, int width, int height) =>
    Isolate.run(() =>
        encodeJpeg(pixels.materialize().asUint8List(), width, height));
