import 'dart:convert';
import 'dart:ui' show TargetImageSize;

import 'package:flutter/material.dart';

/// 头像 base64 → 已解码 [MemoryImage] 的进程级缓存。
///
/// MemoryImage 按字节数组**实例**比较：每次 build 都 base64.decode 出一份新数组的话，
/// 图片缓存必定落空，头像就会一遍遍重解 JPEG（组队时每来一条位置就一轮）。键用
/// 「串长:哈希」；超过 64 张整个清掉，队友数远到不了这个量级。
final Map<String, MemoryImage> _images = {};

/// 坏的 base64 返回 null，由调用方退回到名字的首字：一条畸形的队友记录不能把界面打崩。
MemoryImage? avatarImage(String b64) {
  if (b64.isEmpty) return null;
  final key = '${b64.length}:${b64.hashCode}';
  final hit = _images[key];
  if (hit != null) return hit;
  try {
    final img = _Avatar(base64.decode(b64));
    if (_images.length >= 64) _images.clear();
    return _images[key] = img;
  } on FormatException {
    return null;
  }
}

/// 头像是别人给的（榜单、队友），先看一眼有多大再解：几十 KB 的图能解出上亿个像素，
/// 一张就把内存占光，而且每次打开榜单都来一遍。App 自己存的头像最多 256 见方。
class _Avatar extends MemoryImage {
  const _Avatar(super.bytes);

  @override
  ImageStreamCompleter loadImage(
          MemoryImage key, ImageDecoderCallback decode) =>
      super.loadImage(
          key,
          (buffer, {getTargetSize}) => decode(buffer, getTargetSize: (w, h) {
                if (w > 1024 || h > 1024) throw FormatException('头像 $w×$h');
                return const TargetImageSize();
              }));
}

/// 圆头像。没设照片时写 [name] 的第一个字，颜色由 [id] 定，同一个人在各处一样。
class UserAvatar extends StatelessWidget {
  const UserAvatar(
      {super.key,
      required this.radius,
      required this.b64,
      required this.name,
      required this.id});

  final double radius;
  final String b64;
  final String name;

  /// 还没有编号的（没组过队、没上过榜）是空的，颜色跟着名字走。
  final String? id;

  @override
  Widget build(BuildContext context) {
    final photo = avatarImage(b64);
    if (photo != null) {
      return CircleAvatar(
          radius: radius,
          backgroundImage: photo,
          onBackgroundImageError: (_, __) {});
    }
    final first = name.trim().characters.firstOrNull;
    final seed = switch (id) { null || '' => name, final id => id };
    final hue = (seed.hashCode % 360).abs().toDouble();
    return CircleAvatar(
      radius: radius,
      backgroundColor: HSLColor.fromAHSL(1, hue, 0.55, 0.55).toColor(),
      // 旁边总有完整的昵称；不排除的话读屏会先念一个孤零零的字。
      child: ExcludeSemantics(
        child: Text(
          first?.toUpperCase() ?? '?',
          textScaler: TextScaler.noScaling,
          style: TextStyle(
              color: Colors.white,
              fontSize: radius * 0.8,
              fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}
