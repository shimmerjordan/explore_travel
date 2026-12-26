import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:explore_journal/ui/common/user_avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一张 [side] 见方、全黑的 PNG：一个像素只占一位，压完只剩原来的千分之一。
String blackPng(int side) {
  List<int> u32(int v) => (ByteData(4)..setUint32(0, v)).buffer.asUint8List();
  int crc(List<int> data) {
    var c = 0xffffffff;
    for (final b in data) {
      c ^= b;
      for (var i = 0; i < 8; i++) {
        c = c & 1 == 1 ? 0xedb88320 ^ (c >> 1) : c >> 1;
      }
    }
    return c ^ 0xffffffff;
  }

  List<int> chunk(String type, List<int> data) {
    final body = [...ascii.encode(type), ...data];
    return [...u32(data.length), ...body, ...u32(crc(body))];
  }

  return base64.encode([
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    ...chunk('IHDR', [...u32(side), ...u32(side), 1, 0, 0, 0, 0]),
    ...chunk('IDAT', ZLibEncoder(level: 9).convert(Uint8List(side * (side ~/ 8 + 1)))),
    ...chunk('IEND', const []),
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// 真的解一遍，返回解出来的宽；没解出来是 null。
  Future<int?> decode(String b64) {
    final done = Completer<int?>();
    avatarImage(b64)!.resolve(ImageConfiguration.empty).addListener(
        ImageStreamListener((i, _) => done.complete(i.image.width),
            onError: (_, __) => done.complete(null)));
    return done.future;
  }

  test('别人给的头像：几 KB 就能解出几百 MB 的不解，正常的照样解', () async {
    final bomb = blackPng(16000);
    expect(bomb.length, lessThan(48 * 1024), reason: '服务器收得下');
    final w = await decode(bomb);
    expect(w, isNull);
    expect(await decode(blackPng(256)), 256);
  });
}
