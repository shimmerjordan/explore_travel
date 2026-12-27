import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../models/models.dart' show GroupTransport;
import '../about/about_screen.dart' show openServerGuide;
import '../common/status_palette.dart';
import '../common/user_avatar.dart';
import '../map/profile_sheet.dart' show showProfileSheet;

typedef _Filled = ({
  String group,
  String passphrase,
  GroupTransport via,
  String server,
  String token,
});

/// 没开组队时填的那几样：和谁一队、怎么连。
///
/// 离开输入框就存下来，下次进来还在；点「连接」才真的连。
class GroupForm extends ConsumerStatefulWidget {
  const GroupForm({super.key, this.trouble});

  /// 上次停下来的原因。
  final String? trouble;

  @override
  ConsumerState<GroupForm> createState() => _GroupFormState();
}

class _GroupFormState extends ConsumerState<GroupForm> {
  late final AppSettings _start = ref.read(settingsProvider);
  late final _group = TextEditingController(text: _start.groupId);
  late final _passphrase = TextEditingController(text: _start.p2pPassphrase);
  late final _server = TextEditingController(text: _start.relayServer.url);
  late final _token = TextEditingController(text: _start.relayServer.token);
  late GroupTransport _via = _start.groupTransport;

  bool _reveal = false;
  bool _testing = false;
  ({bool ok, String text})? _result;

  @override
  void dispose() {
    for (final c in [_group, _passphrase, _server, _token]) {
      c.dispose();
    }
    super.dispose();
  }

  static _Filled _of(AppSettings s) => (
        group: s.groupId ?? '',
        passphrase: s.p2pPassphrase ?? '',
        via: s.groupTransport,
        server: s.relayServer.url,
        token: s.relayServer.token,
      );

  /// 输入法爱在词尾补一个空格，口令里多这一个空格两边就对不上了。
  _Filled get _filled => (
        group: _group.text.trim(),
        passphrase: _passphrase.text.trim(),
        via: _via,
        server: _server.text.trim(),
        token: _token.text.trim(),
      );

  String? get _missing {
    final f = _filled;
    if (f.group.isEmpty) return '先填群组 ID';
    if (f.via == GroupTransport.relay && f.server.isEmpty) return '先填服务器地址';
    return null;
  }

  Future<void> _save({required bool connect}) {
    final f = _filled;
    return ref.read(settingsProvider.notifier).update((s) => s.copyWith(
          groupId: f.group,
          p2pPassphrase: f.passphrase,
          groupTransport: f.via,
          relayServerUrl: f.server,
          relayToken: f.token,
          groupAutoConnect: connect,
        ));
  }

  /// 只存不连：改到一半的内容不能拿去连。
  void _keep() {
    if (_filled != _of(ref.read(settingsProvider))) _save(connect: false);
  }

  void _connect() {
    FocusManager.instance.primaryFocus?.unfocus();
    _save(connect: true);
    // 什么都没改、只是想再试一次时，设置没变化，得自己说一声。
    ref.read(groupLifecycleProvider).reconcile();
  }

  Future<void> _test() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final f = _filled;
    setState(() {
      _testing = true;
      _result = null;
    });
    final r = await ref.read(groupLifecycleProvider).test(
        via: f.via, group: f.group, server: f.server, token: f.token);
    if (!mounted) return;
    setState(() {
      _testing = false;
      _result = r;
    });
  }

  void _changed([String? _]) => setState(() => _result = null);

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final status = Theme.of(context).status;
    final muted = text.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final (name, photo, id) = ref.watch(settingsProvider
        .select((s) => (s.displayName, s.avatarBase64, s.selfPeerId ?? '')));
    final relay = _via == GroupTransport.relay;
    final missing = _missing;
    final trouble = widget.trouble;
    const gap = SizedBox(height: 16);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (inside) {
        if (!inside) _keep();
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (trouble != null) ...[
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.error_outline_rounded, color: status.danger),
              const SizedBox(width: 12),
              Expanded(
                child: Text(trouble,
                    style: text.bodyMedium?.copyWith(color: status.danger)),
              ),
            ]),
            gap,
          ],
          TextField(
            controller: _group,
            autocorrect: false,
            textInputAction: TextInputAction.next,
            onChanged: _changed,
            decoration: const InputDecoration(
              labelText: '群组 ID',
              helperText: '和队友约一个名字，填得一样就是一队',
            ),
          ),
          gap,
          TextField(
            controller: _passphrase,
            autocorrect: false,
            enableSuggestions: false,
            obscureText: !_reveal,
            textInputAction: TextInputAction.next,
            onChanged: _changed,
            decoration: InputDecoration(
              labelText: '群组口令（选填）',
              helperText: '填了以后，只有口令一样的人看得到内容',
              suffixIcon: _eye(),
            ),
          ),
          gap,
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: UserAvatar(radius: 20, b64: photo, name: name, id: id),
            title: Text(name),
            subtitle: const Text('队友看到的头像和昵称'),
            trailing: const Icon(Icons.edit_outlined),
            onTap: () => showProfileSheet(context),
          ),
          gap,
          SegmentedButton<GroupTransport>(
            showSelectedIcon: false,
            style: const ButtonStyle(
                minimumSize: WidgetStatePropertyAll(Size(0, 48))),
            segments: const [
              ButtonSegment(value: GroupTransport.relay, label: Text('服务器中转')),
              ButtonSegment(value: GroupTransport.lan, label: Text('同一个 Wi-Fi')),
            ],
            selected: {_via},
            onSelectionChanged: (v) {
              setState(() {
                _via = v.single;
                _result = null;
              });
              _keep();
            },
          ),
          const SizedBox(height: 8),
          Text(
            relay
                ? '离多远都行，手机流量、车机都能用。需要自己架一台服务器，或者用朋友架好的。'
                : '不用服务器。大家要连着同一个 Wi-Fi 或热点，或者都开着 ZeroTier、Tailscale。',
            style: muted,
          ),
          if (relay) ...[
            gap,
            TextField(
              controller: _server,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.next,
              onChanged: _changed,
              decoration: const InputDecoration(
                labelText: '服务器地址',
                hintText: 'https://ej-backend.example.com',
              ),
            ),
            gap,
            TextField(
              controller: _token,
              autocorrect: false,
              enableSuggestions: false,
              obscureText: !_reveal,
              textInputAction: TextInputAction.done,
              onChanged: _changed,
              decoration: InputDecoration(
                labelText: '服务器的访问口令（选填）',
                helperText: '架服务器的人设了才要填',
                suffixIcon: _eye(),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => openServerGuide(context),
                child: const Text('怎么架服务器'),
              ),
            ),
          ],
          gap,
          Row(children: [
            Expanded(
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                onPressed: missing == null ? _connect : null,
                child: Text(trouble == null ? '连接' : '重新连接'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                onPressed: missing == null && !_testing ? _test : null,
                child: Text(_testing ? '正在测试…' : '测试连接'),
              ),
            ),
          ]),
          const SizedBox(height: 8),
          if (_result case final r?)
            Text(r.text,
                style: text.bodyMedium
                    ?.copyWith(color: r.ok ? status.success : status.danger))
          else
            Text(missing ?? '连上以后，队友能看到你的昵称和位置。', style: muted),
        ],
      ),
    );
  }

  Widget _eye() => IconButton(
        tooltip: _reveal ? '隐藏口令' : '显示口令',
        icon: Icon(
            _reveal ? Icons.visibility_off_outlined : Icons.visibility_outlined),
        onPressed: () => setState(() => _reveal = !_reveal),
      );
}
