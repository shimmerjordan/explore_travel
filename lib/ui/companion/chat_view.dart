import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:image_picker/image_picker.dart' show ImageSource;

import '../../services/ai/chat_book.dart';
import '../../services/ai/chat_session.dart';
import '../journal/pick_photos.dart';

/// 一段对话的气泡列表，旅伴与行程规划共用。上层在 [book] 通知时重建它；一个字一个字
/// 往外冒的时候，只有最后那条气泡自己重画。
///
/// 最近一问从顶上开始，回复往下长：边写就能边从头读，画面不会动。更早的往上翻。
class ChatView extends StatelessWidget {
  const ChatView({super.key, required this.book, this.answer});

  final ChatBook book;

  /// 回复的正文怎么画，不给就当 Markdown。
  final Widget Function(AiMessage message)? answer;

  static const _latest = ValueKey('latest');

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final messages = book.messages;
          final width = math.min(box.maxWidth * .9, 720.0);
          final asked =
              math.max(0, messages.lastIndexWhere((m) => m.fromUser));
          Widget bubble(int i) => ListenableBuilder(
                key: ObjectKey(messages[i]),
                listenable: messages[i],
                builder: (context, _) => _Bubble(
                  message: messages[i],
                  width: width,
                  answer: answer,
                  onResume: i == messages.length - 1 && book.canResume
                      ? book.resume
                      : null,
                ),
              );
          return CustomScrollView(
            // 问了新的、换了一段对话，都从最近一问看起。
            key: ObjectKey(messages.elementAtOrNull(asked)),
            center: _latest,
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(10, 12, 10, 0),
                sliver: SliverList.builder(
                  itemCount: asked,
                  itemBuilder: (_, i) => bubble(asked - 1 - i),
                ),
              ),
              SliverPadding(
                key: _latest,
                padding: const EdgeInsets.fromLTRB(10, 6, 10, 12),
                sliver: SliverList.builder(
                  itemCount: messages.length - asked,
                  itemBuilder: (_, i) => bubble(asked + i),
                ),
              ),
            ],
          );
        },
      );
}

class _Bubble extends StatelessWidget {
  const _Bubble({
    required this.message,
    required this.width,
    required this.answer,
    required this.onResume,
  });

  final AiMessage message;
  final double width;
  final Widget Function(AiMessage)? answer;
  final VoidCallback? onResume;

  void _copy(BuildContext context) {
    Clipboard.setData(ClipboardData(text: message.text));
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('已复制'), duration: Duration(seconds: 1)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final m = message, mine = m.fromUser;
    final waiting = m.streaming && m.text.isEmpty;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: m.text.isEmpty ? null : () => _copy(context),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          constraints: BoxConstraints(maxWidth: width),
          decoration: BoxDecoration(
            // 和组队聊天一样：自己说的是琥珀色。
            color: mine ? cs.secondaryContainer : cs.surfaceContainerHigh,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(10),
              topRight: const Radius.circular(10),
              bottomLeft: Radius.circular(mine ? 10 : 2),
              bottomRight: Radius.circular(mine ? 2 : 10),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (m.imagePath != null) _Photo(m.imagePath!),
              if (mine && m.text.isNotEmpty)
                Text(m.text,
                    style: TextStyle(
                        fontSize: 15,
                        height: 1.45,
                        color: cs.onSecondaryContainer)),
              if (waiting)
                Text('正在想…',
                    style: TextStyle(fontSize: 15, color: cs.onSurfaceVariant))
              else if (!mine && m.text.isNotEmpty)
                answer?.call(m) ?? ChatMarkdown(m.text, writing: m.streaming),
              if (m.problem != null) ...[
                Text(m.problem!,
                    style: TextStyle(fontSize: 14, color: cs.error)),
                if (onResume != null)
                  TextButton(
                    style: TextButton.styleFrom(
                        minimumSize: const Size(64, 48),
                        padding: EdgeInsets.zero,
                        alignment: Alignment.centerLeft),
                    onPressed: onResume,
                    child: Text(m.text.isEmpty ? '重试' : '接着说'),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 回复正文。[writing] 时末尾带一个光标，看得出还没写完。
class ChatMarkdown extends StatelessWidget {
  const ChatMarkdown(this.text, {super.key, this.writing = false});

  final String text;
  final bool writing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final body = TextStyle(
        fontSize: 15, height: 1.5, color: theme.colorScheme.onSurface);
    return MarkdownBody(
      data: writing ? '$text ▌' : text,
      // 正文里的图片链接多半是模型编的，不去下载。
      sizedImageBuilder: (_) => const SizedBox.shrink(),
      styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
        p: body,
        listBullet: body,
        h1: body.copyWith(fontSize: 18, fontWeight: FontWeight.w700),
        h2: body.copyWith(fontSize: 17, fontWeight: FontWeight.w700),
        h3: body.copyWith(fontSize: 16, fontWeight: FontWeight.w700),
      ),
    );
  }
}

class _Photo extends StatelessWidget {
  const _Photo(this.path);
  final String path;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Image.file(
            File(path),
            width: 200,
            // 按显示的大小解码，原图摊开有四十多兆。
            cacheWidth: (200 * MediaQuery.devicePixelRatioOf(context)).round(),
            errorBuilder: (_, __, ___) =>
                const Text('照片已经不在这台设备上了', style: TextStyle(fontSize: 13)),
          ),
        ),
      );
}

/// 打字的那一行。[photos] 为真时能带一张照片。
class ChatInput extends StatefulWidget {
  const ChatInput({
    super.key,
    required this.book,
    required this.hint,
    this.photos = false,
  });

  final ChatBook book;
  final String hint;
  final bool photos;

  @override
  State<ChatInput> createState() => _ChatInputState();
}

class _ChatInputState extends State<ChatInput> {
  final _text = TextEditingController();
  String? _photo;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _pick(ImageSource source) async {
    final picked = await pickPhotos(context, source);
    if (picked.isNotEmpty && mounted) setState(() => _photo = picked.first);
  }

  void _send() {
    if (_text.text.trim().isEmpty && _photo == null) return;
    widget.book.send(_text.text, imagePath: _photo);
    _text.clear();
    // 接下来是读回复。车机上键盘不收，只剩一条缝能看。
    FocusScope.of(context).unfocus();
    setState(() => _photo = null);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final photo = _photo;
    return ColoredBox(
      color: cs.surfaceContainerLow,
      child: Padding(
        padding: EdgeInsets.fromLTRB(widget.photos ? 2 : 8, 4, 6, 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          if (photo != null)
            Tooltip(
              message: '不发这张照片了',
              child: InkWell(
                onTap: () => setState(() => _photo = null),
                child: Stack(alignment: Alignment.topRight, children: [
                  Image.file(File(photo),
                      width: 48, height: 48, cacheWidth: 144, fit: BoxFit.cover),
                  const ColoredBox(
                    color: Colors.black54,
                    child: Icon(Icons.close, size: 20, color: Colors.white),
                  ),
                ]),
              ),
            )
          else if (widget.photos)
            PopupMenuButton(
              tooltip: '发照片',
              icon: const Icon(Icons.add_photo_alternate_outlined),
              onSelected: _pick,
              itemBuilder: (_) => const [
                PopupMenuItem(value: ImageSource.camera, child: Text('拍一张')),
                PopupMenuItem(value: ImageSource.gallery, child: Text('从相册选')),
              ],
            ),
          if (widget.photos) const SizedBox(width: 2),
          Expanded(
            child: TextField(
              controller: _text,
              minLines: 1,
              maxLines: 4,
              style: const TextStyle(fontSize: 15),
              decoration: InputDecoration(
                hintText: widget.hint,
                hintMaxLines: 1,
                filled: true,
                fillColor: cs.surface,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (widget.book.busy)
            IconButton.filledTonal(
              tooltip: '停下',
              onPressed: widget.book.stop,
              icon: const Icon(Icons.stop_rounded),
            )
          else
            IconButton.filled(
              tooltip: '发送',
              onPressed: _send,
              icon: const Icon(Icons.arrow_upward_rounded),
            ),
        ]),
      ),
    );
  }
}
