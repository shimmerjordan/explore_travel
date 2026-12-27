import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../services/device/app_update.dart';
import '../../services/device/settings_transfer.dart';
import '../../services/device/shared_settings.dart';
import '../common/failure.dart';
import '../settings/update_screen.dart';
import '../widgets/responsive_content.dart';

/// 把设置从手机搬到车机。两台设备都开着这一页：手机上出 6 位数字，车机上输进去。
class DeviceTransferScreen extends StatefulWidget {
  const DeviceTransferScreen({super.key, required this.receive});

  /// 一开始停在「接收」还是「发送」，进来以后可以换。
  final bool receive;

  @override
  State<DeviceTransferScreen> createState() => _DeviceTransferScreenState();
}

class _DeviceTransferScreenState extends State<DeviceTransferScreen> {
  late bool _receive = widget.receive;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Text(_receive ? '从手机接收设置' : '把设置发到车机'),
          actions: [
            TextButton(
              style: _tall,
              onPressed: () => setState(() => _receive = !_receive),
              child: Text(_receive ? '改为发送' : '改为接收'),
            ),
          ],
        ),
        body: SafeArea(child: _receive ? const _Receive() : const _Send()),
      );
}

final _tall = ButtonStyle(
    minimumSize: WidgetStateProperty.all(const Size(72, 48)));

// ── 手机：出码 ──────────────────────────────────────────────────────────

class _Send extends ConsumerStatefulWidget {
  const _Send();

  @override
  ConsumerState<_Send> createState() => _SendState();
}

class _SendState extends ConsumerState<_Send> {
  SettingsSender? _sender;
  late final Map<String, dynamic> _settings =
      settingsToShare(ref.read(settingsProvider));

  @override
  void initState() {
    super.initState();
    if (_settings.isNotEmpty) _start();
  }

  Future<void> _start() async {
    Map<String, dynamic>? app;
    if (ref.read(deviceProvider).facts.sdk > 0) {
      try {
        app = await ref.read(updateProvider.notifier).self();
      } catch (e) {
        // 看不到自己的安装包，就只发设置。
        debugPrint('[Transfer] $e');
      }
    }
    if (!mounted) return;
    final s = SettingsSender(_settings,
        app: app, appFile: app == null ? null : File(app['path'] as String));
    setState(() {
      _sender?.dispose();
      _sender = s;
    });
    await s.start();
  }

  @override
  void dispose() {
    _sender?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = _sender;
    if (_settings.isEmpty) {
      return const _Notice(
          icon: Icons.inbox_outlined,
          title: '这台设备上还没有可以发的设置',
          detail: '配好云同步、组队或 AI 之后再来。');
    }
    if (s == null) return const Center(child: CircularProgressIndicator());
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) => switch (s.state) {
        SendState.starting => const Center(child: CircularProgressIndicator()),
        SendState.waiting => _waiting(context, s),
        SendState.sent => _Notice(
            icon: Icons.check_circle_outline_rounded,
            title: '车机已经收到了',
            detail: s.appProgress == null
                ? '接着在车机上选要换哪几样，选完再离开这一页。'
                : '正在把安装包也发过去，${(s.appProgress! * 100).round()}%。先别离开这一页。',
            action: s.appProgress == null ? '再发一次' : null,
            onAction: _start),
        SendState.expired => _Notice(
            icon: Icons.timer_off_outlined,
            title: '这个码过期了',
            detail: '一个码只管两分钟。',
            action: '换一个码',
            onAction: _start),
        SendState.blocked => _Notice(
            icon: Icons.block_rounded,
            title: '输错太多次，这个码作废了',
            detail: '不是你在输的话，说明同一个网络里有别人在猜，换个网络再发。',
            action: '换一个码',
            onAction: _start),
        SendState.offline => _Notice(
            icon: Icons.wifi_off_rounded,
            title: '现在发不了',
            detail: '需要的端口都被别的应用占着，重启手机后再试。',
            action: '再试一次',
            onAction: _start),
      },
    );
  }

  Widget _waiting(BuildContext context, SettingsSender s) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodyMedium
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final left = max(0, s.left.inSeconds);
    final code = Column(
      children: [
        Semantics(
          label: '配对码 ${s.code.split('').join(' ')}',
          excludeSemantics: true,
          child: FittedBox(
            child: Text('${s.code.substring(0, 3)} ${s.code.substring(3)}',
                style: theme.textTheme.displayLarge
                    ?.copyWith(fontFamily: 'PixelZh', letterSpacing: 4)),
          ),
        ),
        const SizedBox(height: 8),
        Text('${left ~/ 60}:${'${left % 60}'.padLeft(2, '0')} 后失效', style: muted),
        if (s.wrong > 0)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('输错了 ${s.wrong} 次，再错 ${SettingsSender.maxWrong - s.wrong} 次就作废',
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: theme.colorScheme.error)),
          ),
      ],
    );
    final steps = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('1. 让车机和手机连同一个 Wi‑Fi，或者让车机连手机开的热点。'),
        const SizedBox(height: 8),
        const Text('2. 在车机上打开「同步与备份 → 从手机接收设置」，输入这 6 位数字。'),
        const SizedBox(height: 16),
        Text(
          s.addresses.isEmpty
              ? '手机现在没有连 Wi‑Fi，也没有开热点。'
              : '车机说找不到手机时，再手动填这个地址：\n${s.addresses.join('\n')}',
          style: s.addresses.isEmpty
              ? TextStyle(color: theme.colorScheme.error)
              : muted,
        ),
        const SizedBox(height: 16),
        Text(
          '会发过去：${configuredGroups(_settings).map((g) => g.label).join('、')}，'
          '包括里面的密码。别让旁人看到这 6 位数字。',
          style: muted,
        ),
      ],
    );
    return _TwoSides(left: code, right: steps);
  }
}

/// 横屏左右放、竖屏上下放，放不下就滚动。
class _TwoSides extends StatelessWidget {
  const _TwoSides({required this.left, required this.right});
  final Widget left, right;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: box.maxWidth < 600
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [left, const SizedBox(height: 32), right])
              : Row(
                  children: [
                    Expanded(child: left),
                    const SizedBox(width: 32),
                    Expanded(child: right),
                  ],
                ),
        ),
      );
}

/// 一句话说完的状态，可以带一个按钮。
class _Notice extends StatelessWidget {
  const _Notice(
      {required this.icon,
      required this.title,
      required this.detail,
      this.action,
      this.onAction});
  final IconData icon;
  final String title, detail;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            Icon(icon, size: 48, color: theme.colorScheme.primary),
            const SizedBox(height: 16),
            Text(title,
                style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(detail,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            if (action != null) ...[
              const SizedBox(height: 24),
              FilledButton(
                  style: _tall, onPressed: onAction, child: Text(action!)),
            ],
          ],
        ),
      ),
    );
  }
}

// ── 车机：输码、挑、换上 ─────────────────────────────────────────────────

class _Receive extends ConsumerStatefulWidget {
  const _Receive();

  @override
  ConsumerState<_Receive> createState() => _ReceiveState();
}

class _ReceiveState extends ConsumerState<_Receive> {
  late final _finder = PhoneFinder((host, port) {
    if (mounted) setState(() => _phones[host] = port);
  });
  final _phones = <String, int>{};
  String _code = '', _address = '';
  bool _byAddress = false, _busy = false;
  String? _problem;

  PhoneLink? _link;
  Set<SharedGroup> _chosen = {};

  /// 设置这一步的结局（标题、说明）；还没走到时为空。
  (String, String)? _end;

  /// 这台设备上装着的版本；不是安卓时一直为空。
  Map<String, dynamic>? _me;

  @override
  void initState() {
    super.initState();
    _finder.start();
    if (ref.read(deviceProvider).facts.sdk > 0) {
      ref.read(updateProvider.notifier).self().then((me) {
        if (mounted) setState(() => _me = me);
      }, onError: (Object e) => debugPrint('[Transfer] $e'));
    }
  }

  @override
  void dispose() {
    _finder.stop();
    _link?.close();
    super.dispose();
  }

  void _type(String key) {
    setState(() {
      _problem = null;
      if (_byAddress) {
        if (_address.length < 21) _address += key;
      } else if (_code.length < 6) {
        _code += key;
      }
    });
    if (!_byAddress && _code.length == 6) _connect();
  }

  void _erase() => setState(() {
        String cut(String s) => s.isEmpty ? s : s.substring(0, s.length - 1);
        _byAddress ? _address = cut(_address) : _code = cut(_code);
      });

  /// 地址填好了，回去输码；码早就输好的话直接连。
  void _useAddress() {
    final m = RegExp(r'^(\d{1,3}(?:\.\d{1,3}){3})(?::(\d{1,5}))?$')
        .firstMatch(_address);
    setState(() {
      if (m == null) {
        _problem = '照着手机上的填，像 192.168.43.1:$kPairPort 这样';
        return;
      }
      _phones
        ..clear()
        ..[m[1]!] = int.parse(m[2] ?? '$kPairPort');
      _byAddress = false;
    });
    if (m != null && _code.length == 6) _connect();
  }

  Future<void> _connect() async {
    if (_busy) return;
    setState(() => _busy = true);
    // 码输得比找得快：再等一等。
    for (var i = 0; i < 40 && _phones.isEmpty && mounted; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    PhoneLink? link;
    Object? failed;
    // 同一个网络里碰巧有两台手机都亮着码：码不对就换下一台试。
    for (final MapEntry(key: host, value: port) in _phones.entries.toList()) {
      try {
        link = await PhoneLink.open(host, port, _code);
        break;
      } catch (e) {
        debugPrint('[Transfer] $host: $e');
        if (failed is! WrongPairingCode) failed = e;
      }
    }
    if (!mounted) return link?.close();
    setState(() {
      _busy = false;
      if (link != null) {
        _finder.stop();
        _link = link;
        final mine = ref.read(settingsProvider).toJson();
        _chosen = {
          for (final g in configuredGroups(link.settings))
            if (!g.sameIn(mine, link.settings)) g
        };
        if (_chosen.isEmpty) _end = ('两边的设置已经一样', '没有要换的。');
        return;
      }
      _code = '';
      _problem = switch (failed) {
        null => '没找到手机。看看两台设备是不是连着同一个 Wi‑Fi 或热点，'
            '或者点「手动填地址」',
        WrongPairingCode(left: 0) => '输错太多次，让手机换一个码',
        WrongPairingCode(:final left) => '数字不对，还能再试 $left 次',
        SocketException() || TimeoutException() => '连不上手机。看看手机是不是还停在'
            '「把设置发到车机」那一页，码过期了没有',
        _ => describeFailure(failed) ?? '没有收到，再试一次',
      };
    });
  }

  Future<void> _apply() async {
    final link = _link!;
    setState(() => _busy = true);
    try {
      await ref
          .read(settingsProvider.notifier)
          .update((mine) => withShared(mine, link.settings, _chosen));
      if (mounted) setState(() => _end = ('换好了', '已经生效，不用重启。'));
    } catch (e) {
      if (mounted) showFailure(context, action: '换设置', error: e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 手机上的版本比这里新、也装得上时，返回它。
  AppRelease? _newerApp() {
    final app = _link?.app;
    final me = _me;
    if (app == null || me == null) return null;
    final facts = ref.read(deviceProvider).facts;
    final abis = [for (final a in app['abis'] as List? ?? const []) '$a'];
    if ((app['build'] as int) <= (me['build'] as int) ||
        app['signer'] != me['signer'] ||
        (app['minSdk'] as int) > facts.sdk ||
        !facts.abis.any(abis.contains)) {
      return null;
    }
    return releaseFromPhone(app);
  }

  void _takeApp(AppRelease release) {
    final link = _link!;
    _link = null; // 交给下载那边，用完由它关
    final updater = ref.read(updateProvider.notifier);
    updater
        .adopt(release, (f) => link.fetchApp(f, updater.received))
        .whenComplete(link.close);
    Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const UpdateScreen()));
  }

  @override
  Widget build(BuildContext context) {
    if (_end case final end?) return _finished(context, end);
    if (_link case final link?) return _review(context, link);
    return LayoutBuilder(builder: (context, box) {
      final side = box.maxWidth >= 600;
      final pad = _Keypad(
        marks: _byAddress,
        height: side ? min(box.maxHeight - 32, 360) : 288,
        onKey: _busy ? null : _type,
      );
      final entry = _entry(context);
      return side
          ? Row(children: [
              Expanded(
                  child: Center(
                      child: SingleChildScrollView(
                          padding: const EdgeInsets.all(24), child: entry))),
              SizedBox(width: min(360, box.maxWidth * .45), child: pad),
              const SizedBox(width: 16),
            ])
          : SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(children: [entry, const SizedBox(height: 16), pad]));
    });
  }

  Widget _entry(BuildContext context) {
    final theme = Theme.of(context);
    final digits = theme.textTheme.displaySmall?.copyWith(fontFamily: 'PixelZh');
    final erase = IconButton(
      tooltip: '删掉一位',
      constraints: const BoxConstraints(minWidth: 56, minHeight: 56),
      icon: const Icon(Icons.backspace_outlined),
      onPressed: _busy ? null : _erase,
    );
    return Column(
      children: [
        Text(
          _byAddress ? '填手机上写的地址' : '输入手机上的 6 位数字',
          style: theme.textTheme.titleLarge,
        ),
        const SizedBox(height: 16),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Flexible(
              child: FittedBox(
                child: Text(
                  _byAddress
                      ? (_address.isEmpty ? '192.168.' : _address)
                      : [
                          for (var i = 0; i < 6; i++)
                            '${i < _code.length ? _code[i] : '_'}${i == 2 ? ' ' : ''}'
                        ].join(' '),
                  style: _byAddress && _address.isEmpty
                      ? digits?.copyWith(color: theme.colorScheme.outline)
                      : digits,
                ),
              ),
            ),
            erase,
          ],
        ),
        const SizedBox(height: 16),
        if (_busy)
          const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: CircularProgressIndicator())
        else
          Text(
            _problem ??
                (_byAddress
                    ? '在手机那一页的下面，像 192.168.43.1:$kPairPort'
                    : _phones.isEmpty
                        ? '正在找手机…两台设备要连同一个 Wi‑Fi，或者连手机开的热点'
                        : '手机在 ${_phones.keys.join('、')}'),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
                color: _problem != null
                    ? theme.colorScheme.error
                    : theme.colorScheme.onSurfaceVariant),
          ),
        const SizedBox(height: 16),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [
            if (_byAddress)
              FilledButton(
                  style: _tall,
                  onPressed: _busy ? null : _useAddress,
                  child: const Text('就用这个地址')),
            TextButton(
              style: _tall,
              onPressed: _busy
                  ? null
                  : () => setState(() {
                        _byAddress = !_byAddress;
                        _problem = null;
                      }),
              child: Text(_byAddress ? '回去输数字' : '手动填地址'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _review(BuildContext context, PhoneLink link) {
    final theme = Theme.of(context);
    final mine = ref.watch(settingsProvider).toJson();
    final had = configuredGroups(mine);
    return ResponsiveContent(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text('收到了，选要换上的', style: theme.textTheme.titleLarge),
          ),
          Expanded(
            child: ListView(
              children: [
                for (final g in configuredGroups(link.settings))
                  if (g.sameIn(mine, link.settings))
                    ListTile(
                      title: Text(g.label),
                      subtitle: const Text('两边一样，不用换'),
                      trailing: const Icon(Icons.check_rounded),
                    )
                  else
                    CheckboxListTile(
                      title: Text(g.label),
                      subtitle: Text(had.contains(g)
                          ? '会换掉这台设备上现在的'
                          : '这台设备上还没有配过'),
                      value: _chosen.contains(g),
                      onChanged: _busy
                          ? null
                          : (v) => setState(
                              () => v! ? _chosen.add(g) : _chosen.remove(g)),
                    ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 12,
              children: [
                TextButton(
                    style: _tall,
                    onPressed: _busy
                        ? null
                        : () => _newerApp() == null
                            ? Navigator.of(context).maybePop()
                            : setState(() => _end = ('设置没有动', '')),
                    child: const Text('都不换')),
                FilledButton(
                    style: _tall,
                    onPressed: _busy || _chosen.isEmpty ? null : _apply,
                    child: Text('换上这 ${_chosen.length} 样')),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _finished(BuildContext context, (String, String) end) {
    final app = _newerApp();
    return _Notice(
      icon: Icons.check_circle_outline_rounded,
      title: end.$1,
      detail: app == null
          ? end.$2
          : '${end.$2}手机上装着更新的 ${app.version}，可以直接拿过来装上，不用流量。',
      action: app == null ? '完成' : '拿过来更新',
      onAction: () =>
          app == null ? Navigator.of(context).maybePop() : _takeApp(app),
    );
  }
}

/// 自带的数字键盘。车机的输入法会占掉大半屏，还不一定有数字页。
class _Keypad extends StatelessWidget {
  const _Keypad({required this.marks, required this.height, required this.onKey});

  /// 填地址时才有点和冒号。
  final bool marks;
  final double height;
  final ValueChanged<String>? onKey;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: height,
        child: Column(
          children: [
            for (final row in ['123', '456', '789', '.0:'])
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final key in row.split(''))
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: '.:'.contains(key) && !marks
                              ? null
                              : FilledButton.tonal(
                                  style: FilledButton.styleFrom(
                                      padding: EdgeInsets.zero,
                                      shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(8)),
                                      textStyle: Theme.of(context)
                                          .textTheme
                                          .headlineSmall),
                                  onPressed:
                                      onKey == null ? null : () => onKey!(key),
                                  child: Text(key),
                                ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      );
}
