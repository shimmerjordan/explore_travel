import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart' show PeerOverrideX, PrefsStore;
import '../../models/models.dart' show GroupTransport;
import '../../services/group/group_chat.dart' show kGroupChat;
import '../../services/group/group_music.dart' show groupSongProvider;
import '../../services/group/group_session.dart' show GroupPeer, GroupPhase;
import '../common/adaptive.dart';
import '../common/empty_state.dart';
import '../common/format.dart';
import '../common/status_palette.dart';
import 'chat_panel.dart';
import 'group_form.dart';
import 'peer_sheet.dart';

/// 组队的全部：没开时填和谁一队、怎么连；开着时看谁在、和他们说话。
///
/// 宽屏（车机、平板）左边是队伍，右边一直开着聊天；窄屏点进去才是聊天。
class GroupScreen extends ConsumerStatefulWidget {
  const GroupScreen({super.key});

  @override
  ConsumerState<GroupScreen> createState() => _GroupScreenState();
}

class _GroupScreenState extends ConsumerState<GroupScreen> {
  /// 宽屏右边开着的是哪一栏聊天。
  String _chat = kGroupChat;

  /// 存着的连接方式取消了、换成了别的，这一次要说一声。
  bool _moved = false;

  @override
  void initState() {
    super.initState();
    _checkMoved();
  }

  Future<void> _checkMoved() async {
    // 读设置的时候才会记下换过连接方式。
    await ref.read(settingsProvider.notifier).ready;
    final p = await SharedPreferences.getInstance();
    if (p.getBool(PrefsStore.kGroupTransportMoved) != true) return;
    await p.setBool(PrefsStore.kGroupTransportMoved, false);
    if (mounted) setState(() => _moved = true);
  }

  void _open(String peerId) {
    if (context.isWide) {
      setState(() => _chat = peerId);
    } else {
      Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => ChatPage(peerId)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(groupStatusProvider);
    final on = status.phase == GroupPhase.connecting ||
        status.phase == GroupPhase.online;
    final loaded = ref.watch(settingsProvider.select((s) => s.loaded));
    final wide = context.isWide;
    final team = !loaded
        ? const LoadingState()
        : ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            children: [
              if (_moved) const _Moved(),
              if (on)
                _Team(selected: wide ? _chat : null, onOpen: _open)
              else
                GroupForm(trouble: status.note),
            ],
          );
    return Scaffold(
      appBar: AppBar(title: const Text('组队')),
      body: SafeArea(
        top: false,
        child: !wide
            ? team
            : Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SizedBox(width: 380, child: team),
                const VerticalDivider(width: 1),
                Expanded(child: ChatPanel(_chat, key: ValueKey(_chat))),
              ]),
      ),
      bottomNavigationBar: wide || !on
          ? null
          : const SafeArea(
              child: Padding(
                padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: PttBar(),
              ),
            ),
    );
  }
}

class _Moved extends ConsumerWidget {
  const _Moved();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final relay = ref.watch(settingsProvider
        .select((s) => s.groupTransport == GroupTransport.relay));
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.info_outline_rounded,
            color: Theme.of(context).colorScheme.onSurfaceVariant),
        const SizedBox(width: 12),
        Expanded(
          child: Text(relay
              ? '你原来用的连接方式取消了，已经换成「服务器中转」，用的是你填过的服务器。'
              : '你原来用的连接方式取消了，已经换成「同一个 Wi-Fi」。不在一起的时候要用'
                  '「服务器中转」。'),
        ),
      ]),
    );
  }
}

/// 开着组队时的左边一栏。
class _Team extends ConsumerWidget {
  const _Team({required this.selected, required this.onOpen});

  /// 右边开着哪一栏聊天；窄屏没有右边，是 null。
  final String? selected;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final peers = ref.watch(groupPeersProvider);
    final unread =
        ref.watch(groupUnreadProvider.select((ids) => ids.contains(kGroupChat)));
    final (via, follow) = ref.watch(settingsProvider
        .select((s) => (s.groupTransport, s.groupFollowMusic)));
    final song = ref.watch(groupSongProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _Status(),
        const SizedBox(height: 16),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          selected: selected == kGroupChat,
          selectedTileColor:
              Theme.of(context).colorScheme.surfaceContainerHigh,
          leading: const SizedBox.square(
              dimension: 40, child: Icon(Icons.forum_outlined)),
          title: const Text('群聊'),
          trailing: unread ? const _Unread() : null,
          onTap: () => onOpen(kGroupChat),
        ),
        for (final p in peers)
          _PeerTile(
            p,
            selected: selected == p.id,
            onTap: () => onOpen(p.id),
          ),
        if (peers.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '还没有队友。让他们填一样的群组 ID 和口令，再点「连接」。',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
        const Divider(height: 32),
        SwitchListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          title: const Text('跟着队友听歌'),
          subtitle: Text(song ?? '队友在歌单里分享播放时，这边放同一首'),
          value: follow,
          onChanged: (v) => ref
              .read(settingsProvider.notifier)
              .update((s) => s.copyWith(groupFollowMusic: v)),
        ),
        if (via == GroupTransport.lan) const _LanHelp(),
      ],
    );
  }
}

class _Status extends ConsumerWidget {
  const _Status();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = Theme.of(context).textTheme;
    final colors = Theme.of(context).status;
    final (:phase, :note) = ref.watch(groupStatusProvider);
    final others = ref.watch(groupPeersProvider
        .select((peers) => peers.where((p) => p.online).length));
    final (group, via) = ref
        .watch(settingsProvider.select((s) => (s.groupId, s.groupTransport)));
    final online = phase == GroupPhase.online;
    final relay = via == GroupTransport.relay;
    // 局域网里没有服务器告诉你谁在，找人要花一会儿，「还在找」不能说成「没有人」。
    final searching = online && !relay && others == 0;
    return Row(children: [
      Icon(
          online && !searching
              ? Icons.check_circle_outline_rounded
              : Icons.sync_rounded,
          color: online && !searching ? colors.success : colors.warning),
      const SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
              !online
                  ? '连接中'
                  : searching
                      ? '正在找队友'
                      : others > 0
                          ? '已连接，${others + 1} 人在线'
                          : '已连接，只有你在线',
              style: text.titleMedium),
          Text(
              note ?? '「$group」，${relay ? '走服务器中转' : '走同一个 Wi-Fi'}',
              style: text.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ]),
      ),
      const SizedBox(width: 12),
      OutlinedButton(
        style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
        onPressed: () => ref
            .read(settingsProvider.notifier)
            .update((s) => s.copyWith(groupAutoConnect: false)),
        child: const Text('断开'),
      ),
    ]);
  }
}

class _Unread extends StatelessWidget {
  const _Unread();

  @override
  Widget build(BuildContext context) => Semantics(
        label: '有新消息',
        child: const Padding(
          padding: EdgeInsets.all(8),
          child: Badge(smallSize: 10),
        ),
      );
}

class _PeerTile extends ConsumerWidget {
  const _PeerTile(this.peer, {required this.selected, required this.onTap});
  final GroupPeer peer;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final name = ref.watch(peerNameProvider(peer.id));
    final color = Color(
        ref.watch(settingsProvider.select((s) => s.peerColor(peer.id))) ??
            peer.color);
    final unread =
        ref.watch(groupUnreadProvider.select((ids) => ids.contains(peer.id)));
    final fix = peer.fix;
    return ListTile(
      contentPadding: const EdgeInsets.only(left: 8),
      selected: selected,
      selectedTileColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      leading: _Avatar(name: name, color: color, online: peer.online),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(peer.locked
          ? '群组口令和你不一样，互相看不到内容'
          : [
              peer.online ? '在线' : '已离线',
              if (fix != null) '${fmtClock(fix.time)} 的位置',
            ].join('，')),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (unread) const _Unread(),
        IconButton(
          tooltip: '改名字和颜色',
          icon: const Icon(Icons.palette_outlined),
          onPressed: () => showPeerSheet(context, peer),
        ),
      ]),
      onTap: onTap,
    );
  }
}

class _Avatar extends StatelessWidget {
  const _Avatar({required this.name, required this.color, required this.online});
  final String name;
  final Color color;
  final bool online;

  @override
  Widget build(BuildContext context) {
    final shown = online
        ? color
        : Color.alphaBlend(color.withValues(alpha: 0.45),
            Theme.of(context).colorScheme.surface);
    // 名字和在不在线旁边都写着，这里只是给眼睛看的。
    return ExcludeSemantics(
      child: Badge(
        isLabelVisible: online,
        smallSize: 12,
        alignment: const Alignment(0.8, 0.8),
        backgroundColor: Theme.of(context).status.success,
        child: CircleAvatar(
          backgroundColor: shown,
          // 颜色是用户挑的，深浅都有，字用看得清的那种。
          foregroundColor:
              shown.computeLuminance() > 0.18 ? Colors.black : Colors.white,
          child: Text(name.characters.first),
        ),
      ),
    );
  }
}

/// 找不到队友时能做的事：再找一遍，或者照着地址直接连。
class _LanHelp extends ConsumerStatefulWidget {
  const _LanHelp();

  @override
  ConsumerState<_LanHelp> createState() => _LanHelpState();
}

class _LanHelpState extends ConsumerState<_LanHelp> {
  final _host = TextEditingController();
  bool _busy = false;
  ({bool ok, String text})? _result;

  @override
  void dispose() {
    _host.dispose();
    super.dispose();
  }

  Future<void> _run(Future<({bool ok, String text})?> Function() job) async {
    setState(() {
      _busy = true;
      _result = null;
    });
    final r = await job();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _result = r;
    });
  }

  Future<void> _add() => _run(() async {
        final r = await ref.read(groupLifecycleProvider).addHost(_host.text);
        if (r.ok && mounted) _host.clear();
        return r;
      });

  Future<void> _scan() => _run(() async {
        await ref.read(groupLifecycleProvider).scanLan();
        if (ref.read(groupPeersProvider).any((p) => p.online)) return null;
        return (ok: false, text: '没找到。确认大家连着同一个网络，或者填队友的地址');
      });

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final status = Theme.of(context).status;
    ref.watch(groupStatusProvider); // 换了网络，自己的地址也跟着变
    final mine = ref.watch(groupLifecycleProvider).lanIps;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 16),
        Text('找不到队友？', style: text.titleSmall),
        const SizedBox(height: 4),
        Text(mine.isEmpty
            ? '这台设备没有连上 Wi-Fi 或热点。'
            : '让队友填这台设备的地址：${mine.join('、')}'),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(
            child: TextField(
              controller: _host,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.done,
              onSubmitted: _busy ? null : (_) => _add(),
              decoration: const InputDecoration(
                  labelText: '队友的地址', hintText: '192.168.1.5'),
            ),
          ),
          const SizedBox(width: 12),
          FilledButton.tonal(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            onPressed: _busy ? null : _add,
            child: const Text('添加'),
          ),
        ]),
        const SizedBox(height: 4),
        Row(children: [
          TextButton(
            onPressed: _busy ? null : _scan,
            child: Text(_busy ? '正在找…' : '再找一遍'),
          ),
          Expanded(
            child: Text(_result?.text ?? '',
                style: text.bodySmall?.copyWith(
                    color: _result?.ok ?? true
                        ? status.success
                        : status.danger)),
          ),
        ]),
      ],
    );
  }
}
