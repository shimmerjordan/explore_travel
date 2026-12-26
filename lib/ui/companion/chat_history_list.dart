import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../services/ai/chat_book.dart';
import '../../services/ai/chat_session.dart';
import '../common/confirm.dart';
import '../common/empty_state.dart';

/// 聊过的对话：点开接着聊，删一段，全部清空。旅伴与行程规划共用。
class ChatHistoryList extends StatefulWidget {
  const ChatHistoryList({
    super.key,
    required this.book,
    required this.onOpen,
    required this.empty,
    this.deleteNote = '删掉就找不回来了。',
    this.locked,
  });

  final ChatBook book;

  /// 点开了某一段。
  final VoidCallback onOpen;

  /// 一段都没有时说什么。
  final String empty;
  final String deleteNote;

  /// 现在不能换、不能删的原因（比如正在通话），没有就为空。
  final String? locked;

  @override
  State<ChatHistoryList> createState() => _ChatHistoryListState();
}

class _ChatHistoryListState extends State<ChatHistoryList> {
  ChatBook get _book => widget.book;

  @override
  void initState() {
    super.initState();
    // 云同步可能带来了别的设备上的。
    unawaited(_book.reload());
  }

  static String _name(ChatSession s) => s.title.isEmpty ? '照片' : s.title;

  Future<void> _remove(ChatSession s) async {
    if (await confirmAction(context,
        title: '删除「${_name(s)}」？',
        message: widget.deleteNote,
        action: '删除')) {
      await _book.remove(s);
    }
  }

  Future<void> _clear() async {
    if (await confirmAction(context,
        title: '清空全部 ${_book.sessions.length} 段对话？',
        message: widget.deleteNote,
        action: '清空')) {
      await _book.clearHistory();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _book,
        builder: (context, _) {
          final cs = Theme.of(context).colorScheme;
          final sessions = _book.sessions, locked = widget.locked != null;
          if (sessions.isEmpty) {
            return SingleChildScrollView(
              child: EmptyState(title: widget.empty, expand: false),
            );
          }
          return ListView(
            padding: const EdgeInsets.only(bottom: 8),
            children: [
              if (locked)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Text(widget.locked!,
                      style: TextStyle(
                          fontSize: 14, color: cs.onSurfaceVariant)),
                ),
              for (final s in sessions)
                ListTile(
                  enabled: !locked,
                  selected: identical(s, _book.active),
                  contentPadding: const EdgeInsets.only(left: 16, right: 4),
                  title: Text(_name(s),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 15)),
                  subtitle: Text(
                      '${DateFormat('M月d日 HH:mm').format(s.updatedAt)}'
                      ' · ${s.messages.length} 条',
                      style: const TextStyle(fontSize: 13)),
                  trailing: IconButton(
                    tooltip: '删除这段对话',
                    icon: const Icon(Icons.delete_outline_rounded),
                    onPressed: locked ? null : () => _remove(s),
                  ),
                  onTap: () {
                    _book.open(s);
                    widget.onOpen();
                  },
                ),
              if (!locked)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(
                        foregroundColor: cs.error,
                        minimumSize: const Size(48, 48)),
                    onPressed: _clear,
                    icon: const Icon(Icons.delete_sweep_outlined),
                    label: const Text('全部清空'),
                  ),
                ),
            ],
          );
        },
      );
}
