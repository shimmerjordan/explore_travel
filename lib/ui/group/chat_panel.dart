import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart' show PeerOverrideX;
import '../../data/db/database.dart' show ChatMessage;
import '../../services/group/group_chat.dart';
import '../../services/group/group_session.dart' show GroupPhase;
import '../../services/group/group_voice.dart';
import '../common/adaptive.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/pixel.dart';
import '../common/status_palette.dart';

/// 队友叫什么：自己给他起的名字优先，其次是他自己报的。
final peerNameProvider = Provider.autoDispose.family<String, String>((ref, id) =>
    ref.watch(settingsProvider.select((s) => s.peerName(id))) ??
    ref.watch(groupPeersProvider.select(
        (peers) => peers.where((p) => p.id == id).firstOrNull?.name)) ??
    '队友');

/// 窄屏上单独一页的聊天。
class ChatPage extends ConsumerWidget {
  const ChatPage(this.peerId, {super.key});
  final String peerId;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
        appBar: AppBar(
            title: Text(peerId == kGroupChat
                ? '群聊'
                : ref.watch(peerNameProvider(peerId)))),
        body: SafeArea(top: false, child: ChatPanel(peerId)),
      );
}

/// 一栏聊天：上面是消息，下面打字或者按住说话。[peerId] 是 [kGroupChat] 就是群聊，
/// 否则是跟这位队友的私聊。
class ChatPanel extends ConsumerStatefulWidget {
  const ChatPanel(this.peerId, {super.key});
  final String peerId;

  @override
  ConsumerState<ChatPanel> createState() => _ChatPanelState();
}

class _ChatPanelState extends ConsumerState<ChatPanel> {
  static const _page = 200;

  final _scroll = ScrollController();
  int _limit = _page;
  late Stream<List<ChatMessage>> _messages = _watch();

  Stream<List<ChatMessage>> _watch() =>
      ref.read(groupChatProvider).watch(widget.peerId, limit: _limit);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _markRead());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _markRead() {
    if (!mounted) return;
    final unread = ref.read(groupUnreadProvider.notifier);
    if (unread.state.contains(widget.peerId)) {
      unread.state = {...unread.state}..remove(widget.peerId);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(groupUnreadProvider, (_, __) => _markRead());
    final phase = ref.watch(groupStatusProvider.select((s) => s.phase));
    final on = phase == GroupPhase.connecting || phase == GroupPhase.online;
    return Column(children: [
      Expanded(
        child: StreamBuilder(
          stream: _messages,
          builder: (context, snap) {
            final all = snap.data;
            if (all == null) return const SizedBox.shrink();
            if (all.isEmpty) return _empty(on);
            return NotificationListener<ScrollEndNotification>(
              onNotification: (n) {
                // 快翻到顶了，再多取一些。
                if (n.metrics.extentAfter < 400 && all.length == _limit) {
                  setState(() {
                    _limit += _page;
                    _messages = _watch();
                  });
                }
                return false;
              },
              child: ListView.builder(
                controller: _scroll,
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                itemCount: all.length,
                itemBuilder: (context, i) => _Message(
                  all[i],
                  older: i + 1 < all.length ? all[i + 1] : null,
                ),
              ),
            );
          },
        ),
      ),
      if (on)
        _Composer(
          to: widget.peerId == kGroupChat ? null : widget.peerId,
          onSent: () {
            if (_scroll.hasClients) _scroll.jumpTo(0);
          },
        ),
    ]);
  }

  /// 车机上弹着键盘时这块只剩一百来高，所以套一层滚动。
  Widget _empty(bool on) => Center(
        child: SingleChildScrollView(
          child: EmptyState(
            sprite: context.isShort ? null : PixelSprites.note,
            title: '还没有消息',
            hint: on
                ? '打字，或者按住说话，队友马上就能收到。'
                : '连接之后，和队友说的话都在这里。',
          ),
        ),
      );
}

// ── 一条消息 ──────────────────────────────────────────────────────────────

class _Message extends ConsumerWidget {
  const _Message(this.m, {this.older});
  final ChatMessage m;

  /// 屏幕上紧挨在它上面的那条。
  final ChatMessage? older;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final muted = text.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final author = m.uuid.split('#').first;
    final prev = older;
    final apart = prev == null ||
        m.time.difference(prev.time) > const Duration(minutes: 5);
    // 同一个人连着说的几句，名字只写一次。
    final named = !m.outbound &&
        m.peerId == kGroupChat &&
        (apart || prev.uuid.split('#').first != author);

    return Column(
      crossAxisAlignment:
          m.outbound ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      children: [
        if (apart)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Center(child: Text(fmtClock(m.time), style: muted)),
          ),
        if (named)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 2),
            child: Text(
                ref.watch(settingsProvider.select((s) => s.peerName(author))) ??
                    m.author,
                style: muted),
          ),
        LayoutBuilder(
          builder: (context, box) => ConstrainedBox(
            constraints: BoxConstraints(maxWidth: box.maxWidth * 0.8),
            child: Material(
              color:
                  m.outbound ? cs.secondaryContainer : cs.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(8),
              clipBehavior: Clip.antiAlias,
              child: DefaultTextStyle.merge(
                style: text.bodyLarge?.copyWith(
                    color:
                        m.outbound ? cs.onSecondaryContainer : cs.onSurface),
                child: switch (GroupChat.voiceOf(m.content)) {
                  final voice? => _Voice(voice),
                  null => Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      child: SelectableText(m.content),
                    ),
                },
              ),
            ),
          ),
        ),
        if (m.outbound) _Delivery(m),
        const SizedBox(height: 6),
      ],
    );
  }
}

class _Voice extends ConsumerWidget {
  const _Voice(this.voice);
  final ({int seconds, String file}) voice;

  Future<void> _play(BuildContext context, WidgetRef ref) async {
    final player = ref.read(voicePlayerProvider.notifier);
    final file = await ref.read(groupChatProvider).voiceFile(voice.file);
    if (file != null) return player.toggle(file.path);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这段声音不在这台设备上，或者放太久清掉了')));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playing = ref.watch(
        voicePlayerProvider.select((path) => path?.endsWith(voice.file) ?? false));
    return InkWell(
      onTap: () => _play(context, ref),
      child: Padding(
        // 说得越久这一条越长，扫一眼就知道哪段是长篇大论。
        padding: EdgeInsets.fromLTRB(
            12, 12, 12 + voice.seconds.clamp(0, 60) * 2, 12),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(
              playing ? Icons.stop_circle_outlined : Icons.play_circle_outlined,
              color: DefaultTextStyle.of(context).style.color,
              semanticLabel: playing ? '停止播放' : '播放语音'),
          const SizedBox(width: 8),
          Text('${voice.seconds} 秒'),
        ]),
      ),
    );
  }
}

/// 自己说的话送到哪一步了。
class _Delivery extends ConsumerWidget {
  const _Delivery(this.m);
  final ChatMessage m;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sending = ref.watch(groupUnsentProvider.select((ids) => ids[m.uuid]));
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final small = Theme.of(context).textTheme.bodySmall;
    if (sending == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Icon(Icons.done_rounded,
            size: 16, color: muted, semanticLabel: '已发出'),
      );
    }
    if (sending) {
      return Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text('发送中', style: small?.copyWith(color: muted)),
      );
    }
    return TextButton(
      style: TextButton.styleFrom(
          foregroundColor: Theme.of(context).status.danger,
          minimumSize: const Size(0, 48)),
      onPressed: () async {
        try {
          await ref.read(groupLifecycleProvider).resend(m);
        } catch (e, st) {
          if (context.mounted) {
            showFailure(context, action: '重发', error: e, stack: st);
          }
        }
      },
      child: const Text('没发出去，点这里重发'),
    );
  }
}

// ── 说话 ──────────────────────────────────────────────────────────────────

class _Composer extends ConsumerStatefulWidget {
  const _Composer({required this.to, required this.onSent});

  /// 为空是说给全队。
  final String? to;
  final VoidCallback onSent;

  @override
  ConsumerState<_Composer> createState() => _ComposerState();
}

class _ComposerState extends ConsumerState<_Composer> {
  final _input = TextEditingController();

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    _input.clear();
    try {
      await ref.read(groupLifecycleProvider).sendText(text, to: widget.to);
      widget.onSent();
    } catch (e, st) {
      if (!mounted) return;
      if (_input.text.isEmpty) _input.text = text; // 字还给他
      showFailure(context, action: '发送', error: e, stack: st);
    }
  }

  @override
  Widget build(BuildContext context) {
    final to = widget.to;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const _Talking(),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Expanded(
            child: TextField(
              controller: _input,
              minLines: 1,
              maxLines: context.isShort ? 2 : 4,
              keyboardType: TextInputType.text,
              textInputAction: TextInputAction.send,
              // 不写的话发完一句键盘就收起来了。
              onEditingComplete: () {},
              onSubmitted: (_) => _send(),
              decoration: InputDecoration(
                hintText:
                    to == null ? '说给全队' : '私聊 ${ref.watch(peerNameProvider(to))}',
              ),
            ),
          ),
          const SizedBox(width: 4),
          SizedBox.square(
            dimension: 56,
            child: IconButton(
              tooltip: '发送',
              icon: const Icon(Icons.send_rounded),
              onPressed: _send,
            ),
          ),
          const SizedBox(width: 4),
          SizedBox(
            width: context.isWide ? 160 : 56,
            child: PttButton(to: to, compact: !context.isWide),
          ),
        ]),
      ]),
    );
  }
}

/// 刚才那一下为什么没录成。写在按钮上方，几秒后自己消失——用底部的提示条，正好盖住
/// 要再按一次的那个按钮。
class _Trouble extends StateNotifier<String?> {
  _Trouble() : super(null);
  Timer? _fade;

  void say(String? why) {
    _fade?.cancel();
    state = why;
    if (why != null) _fade = Timer(const Duration(seconds: 6), () => state = null);
  }

  @override
  void dispose() {
    _fade?.cancel();
    super.dispose();
  }
}

final _troubleProvider =
    StateNotifierProvider.autoDispose<_Trouble, String?>((ref) => _Trouble());

/// 按住说话。手指按下就开始录，松手发出去；读屏时点一下开始、再点一下发送。
class PttButton extends ConsumerWidget {
  const PttButton({super.key, this.to, this.compact = false});

  /// 为空是说给全队。
  final String? to;

  /// 只放一个图标。
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final phase = ref.watch(pttProvider);
    final ptt = ref.read(pttProvider.notifier);

    final trouble = ref.read(_troubleProvider.notifier);
    Future<void> tell(Future<String?> step) async {
      final why = await step;
      if (why != null && context.mounted) trouble.say(why);
    }

    Future<void> press() async {
      trouble.say(null);
      await tell(ptt.press(to: to));
      // 开车时眼睛不看屏幕，震一下就知道可以说了。
      if (context.mounted && ref.read(pttProvider) == PttPhase.talking) {
        await HapticFeedback.mediumImpact();
      }
    }

    void release() => tell(ptt.release());

    final idle = phase == PttPhase.idle;
    final talking = phase == PttPhase.talking;
    final ink = talking ? cs.onTertiary : cs.onPrimary;
    return Semantics(
      button: true,
      label: talking ? '正在说话' : '对讲',
      onTapHint: idle ? '开始说话' : '发送',
      onTap: idle ? press : release,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) => press(),
        onPointerUp: (_) => release(),
        onPointerCancel: (_) => release(),
        child: ExcludeSemantics(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            height: 56,
            decoration: BoxDecoration(
              color: talking ? cs.tertiary : cs.primary,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(talking ? Icons.graphic_eq_rounded : Icons.mic_rounded,
                  color: ink),
              if (!compact) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    talking ? '松手发送' : '按住说话',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(color: ink),
                  ),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

/// 队伍那一页底下的对讲键：不用先点进聊天就能跟全队说话。
class PttBar extends StatelessWidget {
  const PttBar({super.key});

  @override
  Widget build(BuildContext context) =>
      const Column(mainAxisSize: MainAxisSize.min, children: [
        _Talking(),
        PttButton(),
      ]);
}

/// 按钮上方的一行：现在录没录、说了多久，刚才为什么没录成。
class _Talking extends ConsumerWidget {
  const _Talking();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = Theme.of(context).textTheme.bodyMedium;
    final trouble = ref.watch(_troubleProvider);
    final line = switch (ref.watch(pttProvider)) {
      PttPhase.idle => trouble == null
          ? null
          : Semantics(
              liveRegion: true,
              child: Text(trouble,
                  style: style?.copyWith(
                      color: Theme.of(context).colorScheme.error)),
            ),
      PttPhase.starting => Text('稍等，正在打开麦克风', style: style),
      PttPhase.talking => _Seconds(style: style),
    };
    return line == null
        ? const SizedBox.shrink()
        : Padding(padding: const EdgeInsets.only(bottom: 8), child: line);
  }
}

/// 从出现那一刻数起的秒数。
class _Seconds extends StatefulWidget {
  const _Seconds({this.style});
  final TextStyle? style;

  @override
  State<_Seconds> createState() => _SecondsState();
}

class _SecondsState extends State<_Seconds> {
  late final Timer _timer;
  int _n = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(
        const Duration(seconds: 1), (_) => setState(() => _n++));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Text('正在说话 $_n 秒，松手发送，最长 60 秒', style: widget.style);
}
