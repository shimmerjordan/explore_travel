import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../services/ai/companion_controller.dart';
import '../common/pixel.dart';
import 'call_strip.dart';
import 'chat_history_list.dart';
import 'chat_view.dart';
import 'companion_avatar.dart';

export 'companion_avatar.dart' show CompanionAvatarButton;

/// 从左缘滑入的旅伴卡片，悬在地图上，地图始终露着。
class CompanionCard extends ConsumerStatefulWidget {
  const CompanionCard({super.key, required this.onClosed});

  final VoidCallback onClosed;

  @override
  ConsumerState<CompanionCard> createState() => CompanionCardState();
}

class CompanionCardState extends ConsumerState<CompanionCard>
    with SingleTickerProviderStateMixin {
  late final _slide = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 220));
  bool _entered = false;
  bool _history = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_entered) return;
    _entered = true;
    if (MediaQuery.of(context).disableAnimations) {
      _slide.value = 1;
    } else {
      _slide.forward();
    }
  }

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  /// 收起（带滑出动画）。通话照常，头像接着呼吸。
  Future<void> close() async {
    FocusScope.of(context).unfocus();
    try {
      await _slide.reverse();
    } catch (_) {}
    widget.onClosed();
  }

  void _settings() => context.push('/settings/ai');

  Future<void> _dial(CompanionController c) async {
    if (c.inCall) return c.call.hangUp();
    final why = await c.call.start();
    if (why == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(why),
      duration: const Duration(seconds: 6),
      action: SnackBarAction(label: '去设置', onPressed: _settings),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = ref.watch(companionProvider);
    final cs = Theme.of(context).colorScheme;
    return SlideTransition(
      position: Tween(begin: const Offset(-1.05, 0), end: Offset.zero).animate(
          CurvedAnimation(parent: _slide, curve: Curves.easeOutQuart)),
      child: FadeTransition(
        opacity: _slide,
        child: DecoratedBox(
          // 悬在花花绿绿的地图上，要一层影子才分得开。
          decoration: BoxDecoration(boxShadow: [
            BoxShadow(
                color: Colors.black.withValues(alpha: .30),
                blurRadius: 18,
                offset: const Offset(2, 6)),
          ]),
          child: PixelPanel(
            color: cs.surface,
            borderColor: cs.outlineVariant.withValues(alpha: .55),
            clipChild: true,
            child: Material(
              type: MaterialType.transparency,
              child: Padding(
                // 卡片向左越界 6px 藏掉贴边侧的阶梯角，这里补回内容内距。
                padding: const EdgeInsets.only(left: 6),
                child: LayoutBuilder(builder: (context, box) {
                  // 横屏弹出键盘后只剩一百来 dp：先保证看得见最近一句和输入框，
                  // 标题、标签行等收起键盘再回来。
                  final cramped = box.maxHeight < 300;
                  return Column(children: [
                    if (!cramped) ...[
                      _header(c, cs),
                      _tabs(c, cs),
                      Divider(
                          height: 1,
                          color: cs.outlineVariant.withValues(alpha: .4)),
                    ],
                    Expanded(
                      child: _history
                          ? ChatHistoryList(
                              book: c,
                              empty: '还没聊过',
                              locked: c.inCall ? '正在通话，挂断后才能换对话' : null,
                              onOpen: () => setState(() => _history = false),
                            )
                          : c.messages.isEmpty
                              ? _hello(cs)
                              : ChatView(book: c),
                    ),
                    // 通话条在历史页也看得见；打字只在对话里。
                    if (c.inCall)
                      CallStrip(c.call)
                    else ...[
                      if (c.call.ended != null && !cramped)
                        CallEndedNote(c.call),
                      if (!_history)
                        ChatInput(book: c, hint: '和旅伴聊聊…', photos: true),
                    ],
                  ]);
                }),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header(CompanionController c, ColorScheme cs) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 2, 0),
        child: Row(children: [
          CustomPaint(
              size: const Size(26, 26),
              painter: PixelFacePainter(pulse: c.inCall ? 0.5 : 0)),
          const SizedBox(width: 8),
          const Expanded(
            child: Text('AI 旅伴',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          ),
          IconButton(
            tooltip: c.inCall ? '挂断' : '语音通话',
            onPressed: () => _dial(c),
            icon: Icon(c.inCall ? Icons.call_end_rounded : Icons.call_rounded,
                color: c.inCall ? cs.error : cs.primary),
          ),
          IconButton(
            tooltip: 'AI 服务设置',
            onPressed: _settings,
            icon: const Icon(Icons.settings_rounded),
          ),
          IconButton(
            tooltip: '收起（通话继续）',
            onPressed: close,
            icon: const Icon(Icons.first_page_rounded),
          ),
        ]),
      );

  Widget _tabs(CompanionController c, ColorScheme cs) {
    Widget tab(String label, bool history) {
      final on = _history == history;
      return Semantics(
        selected: on,
        child: InkWell(
          onTap: () => setState(() => _history = history),
          child: Container(
            height: 48,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              // 像素语言：选中是 2px 硬边下划线，不用圆角胶囊。
              border: Border(
                  bottom: BorderSide(
                      width: 2,
                      color: on ? cs.primary : Colors.transparent)),
            ),
            child: Text(label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                  color: on ? cs.primary : cs.onSurfaceVariant,
                )),
          ),
        ),
      );
    }

    return Row(children: [
      tab('对话', false),
      tab('历史', true),
      const Spacer(),
      if (!c.inCall && c.messages.isNotEmpty)
        TextButton.icon(
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: () {
            c.open();
            setState(() => _history = false);
          },
          icon: const Icon(Icons.add_comment_outlined, size: 20),
          label: const Text('新对话'),
        ),
    ]);
  }

  Widget _hello(ColorScheme cs) {
    final ready = ref.watch(
        settingsProvider.select((s) => (s.aiApiKey ?? '').isNotEmpty));
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CustomPaint(size: const Size(52, 52), painter: PixelFacePainter()),
            const SizedBox(height: 12),
            Text('嗨，我是小岚！',
                style: PixelText.headline.copyWith(color: cs.onSurface)),
            const SizedBox(height: 8),
            Text(
              '路线怎么走、这是什么建筑、附近吃什么，打字、发照片，或者点右上角打电话都行。',
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 14, height: 1.6, color: cs.onSurfaceVariant),
            ),
            if (!ready) ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: _settings,
                icon: const Icon(Icons.settings_rounded, size: 18),
                label: const Text('先去配置 AI 服务'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
