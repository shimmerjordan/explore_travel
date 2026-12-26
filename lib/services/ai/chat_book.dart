import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/widgets.dart';

import '../../core/prefs.dart';
import '../media/photo_shrink.dart';
import 'ai_service.dart';
import 'chat_session.dart';

/// 发给模型的内容：[system] 加上最近 [window] 条。
///
/// 照片只带正在问的这一张，更早的只留个记号，不重复花流量。最后一条是没说完的回复时，
/// 请模型从断的地方接着说。
Future<List<Map<String, dynamic>>> buildPrompt(
  String system,
  List<AiMessage> messages, {
  int window = 24,
  Future<String> Function(String path) photo = _photoUrl,
}) async {
  final asked = messages.lastWhere((m) => m.fromUser);
  final last = messages.last;
  return [
    {'role': 'system', 'content': system},
    for (final m in messages.skip(math.max(0, messages.length - window)))
      if (identical(m, asked) && m.imagePath != null)
        {
          'role': 'user',
          'content': [
            {
              'type': 'image_url',
              'image_url': {'url': await photo(m.imagePath!)},
            },
            {'type': 'text', 'text': m.text.isEmpty ? '看看这张照片' : m.text},
          ],
        }
      else if (m.imagePath != null)
        {'role': m.role, 'content': '[照片] ${m.text}'}
      else if (m.text.isNotEmpty)
        {'role': m.role, 'content': m.text},
    if (!last.fromUser && last.text.isNotEmpty)
      const {'role': 'user', 'content': '刚才断了。从断开的那个字接着写，不要重复，也不要解释。'},
  ];
}

/// 缩到长边 1280 再发：看得清招牌和菜单，一张两百 KB 上下，弱网也传得完。
Future<String> _photoUrl(String path) async {
  try {
    final photo = await shrinkPhoto(File(path), maxSide: 1280);
    final type = photo.ext == '.gif' ? 'gif' : 'jpeg';
    return 'data:image/$type;base64,${base64Encode(photo.bytes)}';
  } catch (e) {
    debugPrint('[AI] 照片打不开：$e');
    throw const AiException('这张照片打不开，换一张试试');
  }
}

/// 一摞对话，以及正在聊的这一段。旅伴一摞，行程规划一摞，发送、叫停、接着说、历史都一样。
///
/// 只在对话增减、开始和结束生成时通知；一个字一个字往外冒的时候，由那条消息自己通知。
abstract class ChatBook extends ChangeNotifier {
  ChatBook({
    required this.ai,
    required this.settingsOf,
    required this.history,
    this.maxTokens = 1024,
  }) {
    reload();
  }

  final AiService ai;
  final AppSettings Function() settingsOf;
  final ChatHistory history;

  /// 一条回复最多写多长。
  final int maxTokens;

  String systemPrompt();

  /// 聊过的，最近的在前。
  List<ChatSession> sessions = [];
  ChatSession active = ChatSession();

  List<AiMessage> get messages => active.messages;
  bool get busy => active.busy;

  /// 没说完的那条，现在能不能接着说。
  bool get canResume => !busy;

  bool _loaded = false;
  bool _disposed = false;

  /// 从存储里重新读一遍，云同步可能带来了新的。头一次读完接着上回那段聊。
  Future<void> reload() async {
    final List<ChatSession> stored;
    try {
      stored = await history.load();
    } catch (e) {
      debugPrint('[AI] 读不出聊天记录：$e');
      return;
    }
    if (_disposed) return;
    if (!_loaded && active.messages.isEmpty && stored.isNotEmpty) {
      active = stored.first;
    }
    _loaded = true;
    // 正开着的、还在收尾的，内存里这份才是新的。
    final live = {
      for (final s in [active, ...sessions])
        if (identical(s, active) || s.busy) s.id: s
    };
    sessions = [for (final s in stored) live[s.id] ?? s];
    notifyListeners();
  }

  /// 问一句，回复收完（或断掉、被叫停）才返回。正在回复时不接新的。
  ///
  /// [title] 是历史里显示的名字，不给就用第一句话。[onPiece] 收到回复里新冒出来的字。
  Future<AiMessage?> send(
    String text, {
    String? imagePath,
    String? title,
    int? maxTokens,
    void Function(String piece)? onPiece,
  }) async {
    final s = active, question = text.trim();
    if (s.busy || (question.isEmpty && imagePath == null)) return null;
    s.messages
        .add(AiMessage(role: 'user', text: question, imagePath: imagePath));
    if (s.title.isEmpty) {
      final name = title ?? question.split('\n').first;
      s.title = name.length > 24 ? '${name.substring(0, 24)}…' : name;
    }
    final reply = AiMessage(role: 'assistant');
    s.messages.add(reply);
    await _answer(s, reply, maxTokens, onPiece);
    return reply;
  }

  /// 最后一条没收完：有内容就从断的地方接着说，一个字都没有就重来。
  Future<void> resume() async {
    final last = messages.lastOrNull;
    if (!canResume || last == null || last.fromUser || last.problem == null) {
      return;
    }
    await _answer(active, last, null, null);
  }

  void stop() => active.running?.cancel();

  /// 换一段聊，或者开一段新的。正在生成的先停下，写了多少留多少。
  void open([ChatSession? session]) {
    if (identical(session, active)) return;
    stop();
    active = session ?? ChatSession();
    notifyListeners();
  }

  Future<void> remove(ChatSession session) => _remove([session]);

  Future<void> clearHistory() => _remove([...sessions, active]);

  Future<void> _remove(List<ChatSession> gone) async {
    for (final s in gone) {
      s.running?.cancel();
    }
    sessions = [...sessions.where((s) => !gone.contains(s))];
    if (gone.contains(active)) active = ChatSession();
    notifyListeners();
    // 有一段还没收完也不会再存回来：存之前要看它还在不在这一摞里。
    await history.delete([for (final s in gone) s.id]);
  }

  Future<void> _answer(ChatSession s, AiMessage reply, int? maxTokens,
      void Function(String)? onPiece) async {
    final cancel = s.running = CancelToken();
    s.updatedAt = DateTime.now();
    sessions = [s, ...sessions.where((o) => o != s)];
    notifyListeners();
    // 生成要几十秒。先把问题存下，退到后台时再存一次，中途被系统杀掉也接得上。
    unawaited(save(s));
    final away = AppLifecycleListener(onHide: () => save(s));
    try {
      await reply.fill(_ask(s, maxTokens, cancel), onPiece: onPiece);
    } finally {
      away.dispose();
      if (cancel.isCancelled) reply.problem = '已停止';
      s.running = null;
      s.updatedAt = DateTime.now();
      notifyListeners();
      await save(s);
    }
  }

  Stream<String> _ask(ChatSession s, int? maxTokens, CancelToken cancel) async* {
    final settings = settingsOf();
    final looking = s.messages.lastWhere((m) => m.fromUser).imagePath != null;
    final vision = settings.aiVisionModel.trim();
    yield* ai.chatStream(
      settings: settings,
      messages: await buildPrompt(systemPrompt(), s.messages),
      model: looking && vision.isNotEmpty ? vision : null,
      maxTokens: maxTokens ?? this.maxTokens,
      cancelToken: cancel,
    );
  }

  /// 存下这一段；已经删掉的不会再存回来。
  @protected
  Future<void> save(ChatSession s) async {
    if (!sessions.any((o) => o.id == s.id)) return;
    // 一段聊得太长，最早的那些不会再发给模型，也不留着占地方。
    if (s.messages.length > 200) {
      s.messages.removeRange(0, s.messages.length - 200);
    }
    try {
      await history.put(s);
    } catch (e) {
      debugPrint('[AI] 聊天记录没存下：$e');
    }
  }

  /// 回复可能在整个应用收摊之后才收尾。
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    stop();
    super.dispose();
  }
}
