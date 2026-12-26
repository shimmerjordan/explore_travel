import 'dart:io';
import 'package:exif/exif.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

/// 照片里记着的拍摄时间和位置。别人发来的图常常只剩时间，那种可以拿当时的轨迹推算位置。
class ExifMeta {
  const ExifMeta({this.place, this.time});
  final ({double lat, double lng})? place;
  final DateTime? time;
}

abstract final class ExifService {
  /// 安卓 10 起，没有这个权限，系统给出的照片里位置已经抹掉了。要在选照片**之前**问。
  static Future<void> ensureLocationAccess() async {
    if (kIsWeb || !Platform.isAndroid) return;
    const location = Permission.accessMediaLocation;
    // 安卓 14 起单独要它会被当场驳回，连问都不问，得和「照片」一起要。
    if (!await location.isGranted) await [Permission.photos, location].request();
  }

  static Future<ExifMeta> read(String path) async {
    try {
      final tags = await readExifFromFile(File(path));
      final lat = _degrees(tags['GPS GPSLatitude'], tags['GPS GPSLatitudeRef']);
      final lng =
          _degrees(tags['GPS GPSLongitude'], tags['GPS GPSLongitudeRef']);
      return ExifMeta(
        // 没定到位的相机会写全零，不是真的在几内亚湾。
        place: lat == null ||
                lng == null ||
                lat.abs() > 90 ||
                lng.abs() > 180 ||
                lat == 0 && lng == 0
            ? null
            : (lat: lat, lng: lng),
        time: _time(tags['EXIF DateTimeOriginal'] ?? tags['Image DateTime']),
      );
    } catch (e) {
      debugPrint('[EXIF] 读不出拍摄信息：$e');
      return const ExifMeta();
    }
  }

  /// `2024:05:01 12:34:56`。没校过时的相机会写 1970 年或全零。
  static DateTime? _time(IfdTag? tag) {
    final m = RegExp(r'^(\d{4}):(\d\d):(\d\d) (\d\d:\d\d:\d\d)')
        .firstMatch(tag?.printable ?? '');
    if (m == null) return null;
    final t = DateTime.tryParse('${m[1]}-${m[2]}-${m[3]}T${m[4]}');
    return t != null && t.year > 1980 ? t : null;
  }

  static double? _degrees(IfdTag? tag, IfdTag? ref) {
    final parts = tag?.values.toList() ?? const [];
    if (parts.length < 3) return null;
    double at(int i) => switch (parts[i]) {
          final Ratio r => r.numerator / r.denominator,
          final num n => n.toDouble(),
          _ => double.nan,
        };
    final d = at(0) + at(1) / 60 + at(2) / 3600;
    if (!d.isFinite) return null; // 分母是 0 的坏数据
    final side = ref?.printable.trim().toUpperCase();
    return side == 'S' || side == 'W' ? -d : d;
  }
}
