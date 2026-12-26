import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_service.dart';

/// 对话里的一条。正在生成的那条自己通知自己的气泡，不惊动整张列表。
class AiMessage extends ChangeNotifier {
  AiMessage({
    required this.role,
    this.text = '',
    this.imagePath,
    DateTime? at,
    this.problem,
  }) : at = at ?? DateTime.now();

  /// `user` 或 `assistant`。
  final String role;
  String text;
  final String? imagePath;
  final DateTime at;

  /// 没收完、没收到的原因；完好的为空。
  String? problem;
  bool streaming = false;

  bool get fromUser => role == 'user';

  /// 把模型说的接到末尾。没说完的把原因留在 [problem] 里，不往外抛。
  Future<void> fill(Stream<String> pieces,
      {void Function(String piece)? onPiece}) async {
    streaming = true;
    problem = null;
    notifyListeners();
    Timer? due;
    try {
      await for (final piece in pieces) {
        if (piece.isEmpty) continue;
        text += piece;
        onPiece?.call(piece);
        // 一秒几十个字，攒 100 毫秒再重画一次。
        due ??= Timer(const Duration(milliseconds: 100), () {
          due = null;
          notifyListeners();
        });
      }
      if (text.isEmpty) problem = '没有收到回复';
    } catch (e, st) {
      if (e is! AiException) debugPrint('[AI] $e\n$st');
      problem = e is AiException ? e.message : '没收完就中断了';
    } finally {
      due?.cancel();
      streaming = false;
      notifyListeners();
    }
  }

  Map<String, dynamic> toJson() => {
        'role': role,
        'content': text,
        'at': at.toIso8601String(),
        if (imagePath != null) 'image': imagePath,
        // 生成要几十秒，这中间也存过；应用要是没活到收完，下次打开得知道它不完整。
        if (streaming || problem != null) 'problem': problem ?? '没收完就中断了',
      };

  /// 旅伴早先存的是 `text`，出错的整条就是报错本身；规划早先不记时间，用整段的 [session]。
  factory AiMessage.fromJson(Map<String, dynamic> j, DateTime? session) {
    final text = '${j['content'] ?? j['text'] ?? ''}';
    final failed = j['error'] == true;
    return AiMessage(
      role: j['role'] == 'user' ? 'user' : 'assistant',
      text: failed ? '' : text,
      imagePath: j['image'] as String?,
      at: DateTime.tryParse('${j['at']}') ?? session,
      problem: failed ? text : j['problem'] as String?,
    );
  }
}

/// 一段对话。正在生成的回复绑在它身上：切到别的对话、离开页面，都不会写错地方。
class ChatSession {
  ChatSession({
    String? id,
    this.title = '',
    DateTime? updatedAt,
    List<AiMessage>? messages,
  })  : id = id ?? DateTime.now().microsecondsSinceEpoch.toRadixString(36),
        updatedAt = updatedAt ?? DateTime.now(),
        messages = messages ?? [];

  final String id;
  String title;
  DateTime updatedAt;
  final List<AiMessage> messages;

  /// 正在生成时非空，拿它叫停。
  CancelToken? running;
  bool get busy => running != null;

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'updatedAt': updatedAt.toIso8601String(),
        'messages': [for (final m in messages) m.toJson()],
      };

  factory ChatSession.fromJson(Map<String, dynamic> j) {
    final at = _updatedAt(j);
    return ChatSession(
      id: j['id'] as String?,
      title: '${j['title'] ?? ''}',
      updatedAt: at,
      messages: [
        for (final m in j['messages'] as List? ?? const [])
          // 早先的规划把写给模型的格式要求也存了进来，那不是对话。
          if (m is Map<String, dynamic> && m['role'] != 'system')
            AiMessage.fromJson(m, at),
      ],
    );
  }

  static DateTime? _updatedAt(Map<String, dynamic> j) =>
      DateTime.tryParse('${j['updatedAt'] ?? j['at']}');
}

/// 对话存在哪里。每次都是读出来、改一段、写回去：云同步会在背后往里加东西，拿内存里的
/// 整份盖上去就把它们弄丢了。
class ChatHistory {
  ChatHistory({
    required this.read,
    required this.write,
    this.keep,
    this.maxAge,
    this.onDelete,
  });

  /// 旅伴：应用目录里的一个文件，只在本机，留最近 30 段。
  factory ChatHistory.file(String name) {
    Future<File> file() async =>
        File('${(await getApplicationDocumentsDirectory()).path}/$name');
    return ChatHistory(
      keep: 30,
      read: () async {
        final f = await file();
        if (!await f.exists()) return null;
        // 断电留下的半个汉字不能让它从此读不出、也存不进。
        return utf8.decode(await f.readAsBytes(), allowMalformed: true);
      },
      write: (sessions) async {
        final f = await file();
        // 车上随时会断电：先写到旁边再换上去，写到一半也不会毁掉原来的。
        final part = File('${f.path}.part');
        await part.writeAsString(jsonEncode({'v': 2, 'sessions': sessions}),
            flush: true);
        await part.rename(f.path);
      },
    );
  }

  /// 行程规划：设置存储里的一项，备份和同步认这里；留 30 天，两边的期限要一致。
  factory ChatHistory.prefs(String key,
          {required Future<void> Function(List<String> ids) onDelete}) =>
      ChatHistory(
        maxAge: const Duration(days: 30),
        onDelete: onDelete,
        read: () async =>
            (await SharedPreferences.getInstance()).getString(key),
        write: (sessions) async => (await SharedPreferences.getInstance())
            .setString(key, jsonEncode(sessions)),
      );

  final Future<String?> Function() read;
  final Future<void> Function(List<Map<String, dynamic>> sessions) write;

  /// 最多留几段，多出来的丢掉最早的。
  final int? keep;
  final Duration? maxAge;

  /// 删掉的要留个记号，不然下次同步又会把它拿回来。
  final Future<void> Function(List<String> ids)? onDelete;

  Future<void> _last = Future.value();

  /// 最近聊的在前。
  Future<List<ChatSession>> load() => _inTurn(
      () async => [for (final s in await _read()) ChatSession.fromJson(s)]);

  /// 存下这一段，别的原样不动。
  Future<void> put(ChatSession session) => _inTurn(() async {
        final others = (await _read()).where((s) => s['id'] != session.id);
        await write(_live([session.toJson(), ...others]));
      });

  /// 删掉这几段；[ids] 不给就全部清空。
  Future<void> delete([List<String>? ids]) => _inTurn(() async {
        final all = await _read();
        final gone = ids ?? [for (final s in all) '${s['id']}'];
        await onDelete?.call(gone);
        await write([...all.where((s) => !gone.contains(s['id']))]);
      });

  /// 一个做完再做下一个，免得两次「读出来改了写回去」互相盖掉。
  Future<T> _inTurn<T>(Future<T> Function() work) {
    final result = _last.then((_) => work());
    _last = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<List<Map<String, dynamic>>> _read() async {
    final raw = await read();
    if (raw == null) return [];
    final Object? json;
    try {
      json = jsonDecode(raw);
    } on FormatException {
      return [];
    }
    final list = json is Map ? json['sessions'] : json;
    if (list is! List) return [];
    // 旅伴最早只有一条消息流，整个当成一段。
    if (list.firstOrNull case {'role': _, 'at': final String at}) {
      return [
        {'id': at, 'updatedAt': at, 'messages': list}
      ];
    }
    return _live([...list.whereType<Map<String, dynamic>>()]);
  }

  /// 去掉过期和多出来的，最近聊的排在前面。
  List<Map<String, dynamic>> _live(List<Map<String, dynamic>> sessions) {
    final now = DateTime.now();
    final live = [
      for (final s in sessions)
        if ((at: ChatSession._updatedAt(s) ?? now, json: s) case final dated
            when maxAge == null || now.difference(dated.at) < maxAge!)
          dated
    ]..sort((a, b) => b.at.compareTo(a.at));
    return [for (final s in live.take(keep ?? live.length)) s.json];
  }
}
