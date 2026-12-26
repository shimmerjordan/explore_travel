import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;

import '../../core/prefs.dart' show personOf;
import '../group/group_session.dart';
import '../group/group_wire.dart';
import 'leaderboard_model.dart';
import 'leaderboard_service.dart';

/// 组队时互相交换排行榜成绩：各人只发布自己那一条，变了才发。条目自带签名，收到后
/// 由 [LeaderboardService] 验过才采用。
class LeaderboardSync {
  LeaderboardSync(this.leaderboard);

  final LeaderboardService leaderboard;
  StreamSubscription<List<LeaderboardEntry>>? _sub;

  void attach(GroupSession group) {
    detach();
    void publish(_) {
      final mine = leaderboard.current
          .where((e) => e.peerId == personOf(group.selfId))
          .firstOrNull;
      if (mine != null) {
        group.publish(StateKey.leaderboard, encode(mine));
      }
    }

    _sub = leaderboard.watch.listen(publish);
    publish(null);
  }

  void detach() {
    _sub?.cancel();
    _sub = null;
  }

  Future<void> onState(Uint8List data) async {
    final entry = decode(data);
    if (entry != null) await leaderboard.mergeBatch([entry]);
  }

  /// 条目里带着头像，能有二十几 KB，压一压。
  static Uint8List encode(LeaderboardEntry e) =>
      Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(e.toJson()))));

  static LeaderboardEntry? decode(Uint8List data) {
    final out = _Capped();
    try {
      gzip.decoder.startChunkedConversion(out)
        ..add(data)
        ..close();
      return LeaderboardEntry.fromJson(
          jsonDecode(utf8.decode(out.bytes.takeBytes())) as Map<String, dynamic>);
    } catch (e) {
      debugPrint('[Leaderboard] 队友的成绩读不出来: $e');
      return null;
    }
  }
}

/// 几十 KB 的压缩包能解出几十 MB，超过正常大小就不解了。
class _Capped extends ByteConversionSink {
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > 256 * 1024) {
      throw const FormatException('太大');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}
