import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/prefs.dart' show personOf;
import '../../data/db/database.dart';

/// 群聊那一栏在库里的 peerId；私聊用对方的身份。
const kGroupChat = '';

/// 聊天记录：存在本机数据库里，重启还在，也会跟着用户自己的备份走。
///
/// 语音在库里只有一行「[语音 8 秒] 文件名」，声音另存成文件、不进备份，换了设备
/// 就只剩这行字。
class GroupChat {
  GroupChat(this._db, {Future<Directory> Function() home = getApplicationDocumentsDirectory})
      : _home = home;

  final AppDb _db;
  final Future<Directory> Function() _home;

  static const _maxVoiceBytes = 50 * 1024 * 1024;
  static const _keepVoice = Duration(days: 30);

  /// 最近的 [limit] 条，新的在前。
  Stream<List<ChatMessage>> watch(String peerId, {int limit = 200}) =>
      (_db.select(_db.chatMessages)
            // 队友更新之前，编号里还没有后半段；那时聊的接着显示在这里。
            ..where((m) => m.peerId.isIn({peerId, personOf(peerId)}))
            ..orderBy([(m) => OrderingTerm.desc(m.time), (m) => OrderingTerm.desc(m.id)])
            ..limit(limit))
          .watch();

  Future<ChatMessage?> find(String id) => (_db.select(_db.chatMessages)
        ..where((m) => m.uuid.equals(id))
        ..limit(1))
      .getSingleOrNull();

  /// 存一条。这个编号存过就返回 false。
  Future<bool> save({
    required String id,
    required String peerId,
    required String author,
    required DateTime time,
    required bool mine,
    required String content,
  }) =>
      _db.transaction(() async {
        if (await find(id) != null) return false;
        // 各人的钟有快有慢，补收的又比刚说的旧。按时间排的话新来的会插到上面去，
        // 看不见；所以不让它早于这一栏里已有的最后一条。
        final last = await (_db.select(_db.chatMessages)
              ..where((m) => m.peerId.equals(peerId))
              ..orderBy([(m) => OrderingTerm.desc(m.time)])
              ..limit(1))
            .getSingleOrNull();
        await _db.into(_db.chatMessages).insert(ChatMessagesCompanion.insert(
              uuid: Value(id),
              peerId: peerId,
              author: author,
              content: content,
              time: last != null && last.time.isAfter(time) ? last.time : time,
              outbound: mine,
            ));
        return true;
      });

  // ── 语音文件 ──────────────────────────────────────────────────────────

  static final _voice = RegExp(r'^\[语音 (\d{1,4}) 秒\] ([A-Za-z0-9_-]+\.m4a)$');

  /// 这条是语音的话，返回秒数和文件名。
  static ({int seconds, String file})? voiceOf(String content) {
    final m = _voice.firstMatch(content);
    return m == null ? null : (seconds: int.parse(m[1]!), file: m[2]!);
  }

  Future<Directory> _dir() async =>
      Directory(p.join((await _home()).path, 'group_voice')).create(recursive: true);

  /// 把声音存成文件，返回写进库里的那行字。
  Future<String> keepVoice(String id, Uint8List audio, Duration length) async {
    final name = '${id.replaceAll(RegExp(r'[^A-Za-z0-9-]'), '_')}.m4a';
    await File(p.join((await _dir()).path, name)).writeAsBytes(audio);
    if (++_kept % 50 == 0) await prune();
    // 路上只带到零点一秒，这里也先取到那一位：不然 1.46 秒这头写 1 秒，那头写 2 秒。
    final seconds = ((length.inMilliseconds / 100).round() / 10).round();
    return '[语音 ${seconds < 1 ? 1 : seconds} 秒] $name';
  }

  int _kept = 0;

  /// 声音文件还在不在；清理掉了、或者是从别的设备同步来的记录，就是 null。
  Future<File?> voiceFile(String name) async {
    final f = File(p.join((await _dir()).path, name));
    return await f.exists() ? f : null;
  }

  /// 清掉太旧的，再从最旧的删起，直到总量不超。
  Future<void> prune() async {
    final files = <({File file, FileStat stat})>[];
    await for (final e in (await _dir()).list()) {
      if (e is File) files.add((file: e, stat: await e.stat()));
    }
    files.sort((a, b) => b.stat.modified.compareTo(a.stat.modified));
    final oldest = DateTime.now().subtract(_keepVoice);
    var total = 0;
    for (final f in files) {
      total += f.stat.size;
      if (total > _maxVoiceBytes || f.stat.modified.isBefore(oldest)) {
        await f.file.delete();
      }
    }
  }
}
