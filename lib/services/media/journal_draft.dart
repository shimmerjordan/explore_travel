import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../core/journal_content.dart';

/// 手账的位置是怎么来的。照片里的位置只能顶替「此刻所在」，自己选的谁也不能改。
enum PlaceFrom { here, photo, picked, saved }

typedef JournalPlace = ({
  double lat,
  double lng,
  PlaceFrom from,

  /// 需要向用户说明的来历，比如「由当时轨迹推算」。
  String? note,
});

/// 写到一半还没保存的手账，存在本机偏好里：误触返回、接电话、进程被系统杀掉、车一熄火断了电，
/// 回来都能接着写。新写的留一份，改旧手账的每篇各留一份。
class JournalDraft {
  const JournalDraft({
    required this.title,
    required this.body,
    required this.photos,
    required this.level,
    required this.time,
    this.place,
  });

  final String title;

  /// 正文，富文本 JSON。
  final String body;
  final List<String> photos;
  final String level;
  final DateTime time;
  final JournalPlace? place;

  static const _prefix = 'journal_draft_v1';
  static String _key(String? of) => of == null ? _prefix : '$_prefix:$of';

  /// [of] 是正在改的那篇手账的 uuid，新写的不给。
  static Future<JournalDraft?> load({String? of}) async =>
      _parse((await SharedPreferences.getInstance()).getString(_key(of)));

  /// 所有草稿里用到的图，清理存储时不能删。
  static Future<List<String>> images() async {
    final p = await SharedPreferences.getInstance();
    return [
      for (final key in p.getKeys())
        if (key.startsWith(_prefix))
          if (_parse(p.getString(key)) case final d?)
            ...journalImages(d.photos.join('\n'), d.body),
    ];
  }

  static JournalDraft? _parse(String? raw) {
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return JournalDraft(
        title: j['title'] as String,
        body: j['body'] as String,
        photos: (j['photos'] as List).cast<String>(),
        level: j['level'] as String,
        time: DateTime.parse(j['time'] as String),
        place: switch (j['place']) {
          {'lat': final num lat, 'lng': final num lng, 'from': final String f} =>
            (
              lat: lat.toDouble(),
              lng: lng.toDouble(),
              from: PlaceFrom.values.byName(f),
              note: j['place']['note'] as String?,
            ),
          _ => null,
        },
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> save({String? of}) async {
    final p = place;
    await (await SharedPreferences.getInstance()).setString(
        _key(of),
        jsonEncode({
          'title': title,
          'body': body,
          'photos': photos,
          'level': level,
          'time': time.toIso8601String(),
          if (p != null)
            'place': {
              'lat': p.lat,
              'lng': p.lng,
              'from': p.from.name,
              'note': p.note,
            },
        }));
  }

  static Future<void> clear({String? of}) async =>
      (await SharedPreferences.getInstance()).remove(_key(of));
}
