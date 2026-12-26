import 'dart:io';

import 'package:explore_journal/services/export/track_import.dart';

typedef Fix = ({double lat, double lng, double? altitude, DateTime? time});

/// 把 [content]（字符串或字节）写成文件再读回来，和用户选文件走的是同一条路。
Future<ImportedTrack> parseTrack(Directory tmp, Object content,
    [String name = 'track']) async {
  final file = File('${tmp.path}/$name');
  await (content is String
      ? file.writeAsString(content)
      : file.writeAsBytes(content as List<int>));
  return TrackImport.parseFile(file);
}

/// 一段一段的点，时间是 UTC。
List<List<Fix>> segmentsOf(ImportedTrack t) => [
      for (final (s, first) in t.starts.indexed)
        [
          for (var i = first;
              i <
                  (s + 1 < t.starts.length
                      ? t.starts[s + 1]
                      : t.pointCount);
              i++)
            (
              lat: t.fixes[i * 4],
              lng: t.fixes[i * 4 + 1],
              altitude: _orNull(t.fixes[i * 4 + 2]),
              time: switch (_orNull(t.fixes[i * 4 + 3])) {
                final ms? =>
                  DateTime.fromMillisecondsSinceEpoch(ms.toInt(), isUtc: true),
                null => null,
              }
            )
        ]
    ];

double? _orNull(double v) => v.isNaN ? null : v;
