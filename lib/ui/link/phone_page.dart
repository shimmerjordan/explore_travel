import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_version.dart';
import '../../services/device/shared_settings.dart';
import '../../services/link/link_auth.dart' show LinkKind;
import '../../services/link/link_book.dart';
import '../../services/link/link_car.dart';
import '../../services/link/link_finder.dart' show FoundCar;
import '../../services/link/link_host.dart' show LinkGuest;
import '../../services/link/link_phone.dart';
import '../../services/link/link_settings.dart';
import '../../services/link/link_sync.dart';
import '../../services/playback/keep_awake.dart';
import '../backup/backup_task.dart' show MainAction;
import '../common/adaptive.dart';
import '../common/confirm.dart';
import '../common/format.dart';
import '../common/section_header.dart';
import '../widgets/two_columns.dart';
import 'export_logs.dart';
import 'link_widgets.dart';

/// 手机上的样子：左边找车机或者另一台手机、配对、同步，右边挑同步哪些，和要对方做的几件事。
class PhonePage extends ConsumerStatefulWidget {
  const PhonePage({super.key});

  @override
  ConsumerState<PhonePage> createState() => _PhonePageState();
}

class _PhonePageState extends ConsumerState<PhonePage> {
  late final LinkPhone _phone = ref.read(linkPhoneProvider);
  late final LinkCar _host = ref.read(linkCarProvider);
  late final Timer _tick;
  bool _watching = false, _awake = false;

  /// 手头的事都在这一块里报进度、说结果。
  final _now = GlobalKey();

  @override
  void initState() {
    super.initState();
    _phone.addListener(_keepAwake);
    _host.addListener(_keepAwake);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _watching = true;
      _phone.watch();
    });
    _tick = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!_phone.busy) _phone.refreshStatus();
    });
  }

  /// 屏幕一熄，系统就不让应用接着传了。另一台手机正从这里同步也一样。
  void _keepAwake() {
    final busy = _phone.busy || _host.step != null;
    if (busy != _awake) KeepAwake.hold(_awake = busy);
  }

  @override
  void dispose() {
    _tick.cancel();
    _phone.removeListener(_keepAwake);
    _host.removeListener(_keepAwake);
    if (_awake) KeepAwake.hold(false);
    // 正在拆页面，这会儿惊动别的页面会出错，等拆完。
    if (_watching) scheduleMicrotask(_phone.unwatch);
    super.dispose();
  }

  /// 下面的按钮引起的事，把进度滚到眼前。
  void _lookUp() {
    final at = _now.currentContext;
    if (at == null) return;
    Scrollable.ensureVisible(at,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
  }

  @override
  Widget build(BuildContext context) {
    final p = ref.watch(linkPhoneProvider), host = ref.watch(linkCarProvider);
    final linked = p.phase == LinkPhase.linked;
    final guest = host.guests.firstOrNull;
    if (p.phase == LinkPhase.pairing) {
      return TwoColumns([
        _Pairing(p)
      ], [
        const SizedBox(height: 8),
        ...p.kind == LinkKind.car
            ? const [
                LinkNote('车机上没有弹出数字，就把那边的 Explore Journal 切到前面。'),
                LinkNote('配好以后，两台设备会互相同步足迹、手账和设置，包括里面的密码。只和自己的车机配。'),
              ]
            : const [
                LinkNote('那台手机上没有弹出数字，就在它上面也打开这一页。'),
                LinkNote('配好以后，它拿得到这台手机上的足迹、手账和设置，包括里面的密码，反过来也一样。只和信得过的人配。'),
              ],
      ]);
    }
    final choosing = p.choosing;
    return TwoColumns(
      [
        const SectionHeader('附近的设备'),
        ..._devices(p, host),
        if (host.step case final step?) LinkProgress(step),
        if (linked) _work(p) else ..._away(p, host, guest),
      ],
      [
        if (choosing != null && choosing.skip != null) ...[
          SectionHeader('和「${choosing.name}」同步哪些'),
          ..._choices(p, choosing.kind),
        ],
        const SectionHeader('更多'),
        ListTile(
          leading: const Icon(Icons.receipt_long_outlined),
          title: const Text('导出日志'),
          subtitle: Text([
            if (linked)
              '两台设备的打成一个压缩包'
            else if (guest != null)
              '这里只有这台手机的，要两台一起的，在「${guest.phone.name}」上导出'
            else
              '现在只有这台手机的，连上另一台设备就带上它那份',
            '不含密码和位置',
          ].join('；')),
          enabled: !p.busy,
          onTap: () {
            if (linked) _lookUp();
            exportLogs(context, p);
          },
        ),
        if (linked) ..._jobs(p),
      ],
    );
  }

  // ─── 有哪些设备 ─────────────────────────────────────────────────────────

  List<Widget> _devices(LinkPhone p, LinkCar host) {
    final near = {for (final f in p.found) f.car.id: f};
    final known = p.known;
    return [
      for (final k in known) _known(p, k, near[k.id]),
      for (final v in p.visitors) LinkVisitor(host, v),
      for (final f in near.values)
        if (known.every((k) => k.id != f.car.id))
          ListTile(
            leading: LinkIcon(f.kind),
            title: Text(f.car.name),
            subtitle: const Text('找到了，点一下配对'),
            trailing: const Icon(Icons.chevron_right_rounded),
            enabled: !p.busy,
            onTap: () => p.connect(f),
          ),
    ];
  }

  Widget _known(LinkPhone p, LinkPeer k, FoundCar? near) {
    final linked = p.phase == LinkPhase.linked;
    final here = linked && p.car?.id == k.id;
    final again = near != null && p.needsPairing(near);
    // 没连着别的时，认得的自己就会连上，不用点。
    final swap = near != null && linked;
    return ListTile(
      leading: LinkIcon(k.kind, lit: here),
      title: Text(k.name),
      subtitle: Text(here
          ? _status(k.kind, p.status)
          : again
              ? '它不认得这台手机了，点一下重新配对'
              : swap
                  ? '也在附近，点一下换成它'
                  : '没连着 · ${lastSynced(k.synced)}'),
      onTap: (again || swap) && !p.busy ? () => p.connect(near) : null,
      trailing: LinkForget(k, what: '不再自己连上', onYes: p.forget),
    );
  }

  static String _status(LinkKind kind, CarStatus? s) => s == null
      ? '连上了'
      : [
          kind == LinkKind.phone
              ? '连着'
              : s.recording
                  ? '正在记录'
                  : '没在记录',
          if (s.free case final free? when free < 1 << 30)
            '空间快满了，只剩 ${fmtBytes(free)}',
          '版本 ${s.version}',
        ].join(' · ');

  // ─── 没连着 ─────────────────────────────────────────────────────────────

  List<Widget> _away(LinkPhone p, LinkCar host, LinkGuest? guest) {
    final joining = p.phase == LinkPhase.joining;
    return [
      if (joining)
        _waiting(p.car == null ? '正在连…' : '正在连「${p.car!.name}」…')
      else if (guest == null && (p.ips?.isEmpty ?? false))
        const LinkNote('这台手机现在没有连 Wi-Fi，也没有开热点。先让两台设备连在一起。', wrong: true)
      // 认得的不用点，自己会连；刚走的那台，头十来秒也还算「找到了」。
      else if (guest == null && !p.found.any(p.needsPairing))
        _waiting('正在找…'),
      if (p.problem case final why?) LinkNote(why, wrong: true),
      if (guest != null) ...[
        // 另一台手机连过来了，要做什么在那边点，这里能请它来同步。
        if (host.step == null)
          MainAction(
            icon: const Icon(Icons.sync_rounded),
            label: '现在同步',
            note: '同步哪些，在「${guest.phone.name}」上选',
            onPressed: () => host.want('sync'),
          ),
      ] else ...[
        if (p.found.isEmpty && p.known.isEmpty && p.visitors.isEmpty)
          const LinkSteps([
            '让两台设备连在一起：连同一个 Wi-Fi，或者一台连另一台开的热点。在车上，车机连手机开的热点最省事。',
            '车机上打开 Explore Journal 就行；另一台手机要也打开到这一页。',
            '它出现在上面以后点一下，再输入它屏幕上的 6 位数字。',
          ])
        else if (!p.found.any(p.needsPairing)) ...[
          if (p.known.any((k) => k.kind == LinkKind.car))
            const LinkNote('车机和手机连着同一个热点或 Wi-Fi，车机上开着应用或者正在记录，就会自己连上。'),
          if (p.visitors.isNotEmpty ||
              p.known.any((k) => k.kind == LinkKind.phone))
            const LinkNote('两台手机连着同一个热点或 Wi-Fi，都打开这一页，就会自己连上。'),
        ],
        ListTile(
          leading: const Icon(Icons.pin_outlined),
          title: const Text('填对方的地址'),
          subtitle: Text([
            '一直找不到时用，对方的这一页上写着',
            if (p.ips case final ips? when ips.isNotEmpty)
              '这台手机是 ${ips.join('、')}',
          ].join('。')),
          enabled: p.ready && !joining,
          onTap: () async {
            final address = await showDialog<String>(
                context: context, builder: (_) => const _AddressDialog());
            if (address != null) await p.connectTo(address);
          },
        ),
      ],
    ];
  }

  Widget _waiting(String text) => ListTile(
        leading: const SizedBox.square(
          dimension: 24,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        ),
        title: Text(text),
      );

  // ─── 连着 ───────────────────────────────────────────────────────────────

  Widget _work(LinkPhone p) {
    final off = p.status?.clockAhead ?? Duration.zero;
    final step = p.step, synced = p.peer?.synced, there = p.kind.there;
    return AnimatedSize(
      key: _now,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (off.abs() > const Duration(minutes: 2))
            LinkNote(
              '$there的时间${off.isNegative ? '慢' : '快'}了 ${fmtDuration(off.abs())}。'
              '两边改过同一项时会留错，先在$there的系统设置里把时间调准。',
              wrong: true,
            ),
          if (step != null)
            LinkProgress(step, onStop: p.cancel)
          else if (p.peer != null && p.peer!.skip == null)
            ..._whose(p)
          else
            MainAction(
              icon: const Icon(Icons.sync_rounded),
              label: '现在同步',
              note: p.plan.isEmpty
                  ? '「同步哪些」里一样都没有选'
                  : synced != null
                      ? lastSynced(synced)
                      : '${p.wantsData ? '头一次要把两边整个对一遍，可能要几分钟。' : ''}'
                          '先看看「同步哪些」合不合适',
              onPressed: p.plan.isEmpty ? null : () => p.sync(p.plan),
            ),
          if (p.problem case final why?) LinkNote(why, wrong: true),
          if (p.result case final r?) LinkNote(r.lines.join('\n')),
        ],
      ),
    );
  }

  /// 头一回连上另一台手机：带不带云端的账号，要看它是谁的。
  List<Widget> _whose(LinkPhone p) => [
        SectionHeader('「${p.car?.name}」是谁的手机？'),
        ListTile(
          leading: const Icon(Icons.person_rounded),
          title: const Text('也是我的'),
          subtitle: const Text('设置全都同步，连同云同步的账号；组队和排行榜里算同一个人'),
          onTap: () => p.setMine(true),
        ),
        ListTile(
          leading: const Icon(Icons.group_rounded),
          title: const Text('别人的'),
          subtitle: const Text('只同步服务器、组队、AI、地图这些。'
              '不带云同步的账号：两个人连同一个云端，足迹会并到一起'),
          onTap: () => p.setMine(false),
        ),
      ];

  List<Widget> _choices(LinkPhone p, LinkKind kind) => [
        SwitchListTile(
          secondary: const Icon(Icons.route_rounded),
          title: const Text('足迹、手账和图层'),
          subtitle: Text(kind == LinkKind.car
              ? '两边走过的路、写过的手账互相补齐'
              : '两台手机走过的路、写过的手账并到一起'),
          value: p.wantsData,
          onChanged: (on) async {
            if (on &&
                kind == LinkKind.phone &&
                !await confirmAction(context,
                    title: '两台手机的足迹并到一起？',
                    message: '同步以后，两台上都是两个人走过的路、写过的手账，再也分不开。'
                        '两台都是你自己的，就放心打开。',
                    action: '并到一起')) {
              return;
            }
            await p.choose(data: on);
          },
        ),
        SwitchListTile(
          secondary: const Icon(Icons.photo_library_outlined),
          title: const Text('手账里的照片'),
          subtitle: const Text('只补没传到图床的'),
          value: p.wantsPhotos,
          onChanged: (on) => p.choose(photos: on),
        ),
        ListTile(
          leading: const Icon(Icons.tune_rounded),
          title: const Text('设置'),
          subtitle: Text(_groups(p.groups)),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: _chooseGroups,
        ),
        SwitchListTile(
          secondary: const Icon(Icons.autorenew_rounded),
          title: const Text('连上就自动同步'),
          subtitle: Text('${kind == LinkKind.car ? '打开应用时自己连' : '两台都打开这一页时自己连'}'
              '，每十分钟同步一次；头一次要自己点'),
          value: p.auto,
          onChanged: p.setAuto,
        ),
      ];

  static String _groups(Set<SharedGroup> groups) =>
      groups.length == SharedGroup.values.length
          ? '全部，连同密码'
          : groups.isEmpty
              ? '不同步'
              : groups.map((g) => g.label).join('、');

  void _chooseGroups() => showAppSheet<void>(
        context: context,
        title: '同步哪些设置',
        builder: (_) => Consumer(builder: (_, ref, __) {
          final p = ref.watch(linkPhoneProvider);
          final chosen = p.groups;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const LinkNote('两边改了同一项，用改得晚的那个。密码也跟着走，只在两台设备之间加密传。'),
              for (final g in SharedGroup.values)
                CheckboxListTile(
                  title: Text(g.label),
                  value: chosen.contains(g),
                  onChanged: (on) => p.choose(
                      groups: on == true
                          ? {...chosen, g}
                          : ({...chosen}..remove(g))),
                ),
              const SizedBox(height: 8),
            ],
          );
        }),
      );

  // ─── 要对方做的 ─────────────────────────────────────────────────────────

  List<Widget> _jobs(LinkPhone p) {
    final s = p.status, newer = p.newerApp;
    final LinkKind(:here, :there) = p.kind;
    return [
      if (s != null && p.kind == LinkKind.car)
        SwitchListTile(
          secondary: const Icon(Icons.radio_button_checked_rounded),
          title: const Text('车机记录足迹'),
          subtitle: Text(!s.recording
              ? '没在记录'
              : switch (s.fixAge) {
                  null => '还没有定到位',
                  final age when age < const Duration(seconds: 5) => '刚刚定过位',
                  final age => '最近一次定位在 ${fmtDuration(age)}前',
                }),
          value: s.recording,
          onChanged: p.busy ? null : (on) => _record(p, on),
        ),
      if (newer != null)
        ListTile(
          leading: const Icon(Icons.system_update_rounded),
          title: Text('更新$there上的应用'),
          subtitle: Text('$there ${s!.app!['version']}（${s.app!['build']}）→ '
              '$here ${newer['version']}（${newer['build']}）。直接传过去，不用流量'),
          enabled: !p.busy,
          onTap: () => _pushApp(p),
        )
      else if (s != null && !s.ui && s.version != kAppVersion)
        ListTile(
          leading: const Icon(Icons.system_update_rounded),
          title: const Text('更新车机上的应用'),
          subtitle: Text('车机上是 ${s.version}，手机上是 $kAppVersion。'
              '先在车机上打开 Explore Journal，才收得下'),
          enabled: false,
        ),
      ListTile(
        leading: const Icon(Icons.rule_rounded),
        title: const Text('以一边的设置为准'),
        subtitle: const Text('两边的设置对不上时，整个换成其中一台的'),
        enabled: !p.busy && p.groups.isNotEmpty,
        onTap: () => _overrule(p),
      ),
    ];
  }

  Future<void> _record(LinkPhone p, bool on) async {
    if (!on && p.status?.ui == false) {
      if (!await confirmAction(context,
          title: '停止车机的记录？',
          message: '车机上没有打开应用，停了以后手机就连不上它了。要接着记，得到车机上打开。',
          action: '停止')) {
        return;
      }
    }
    _lookUp();
    await p.record(on);
  }

  Future<void> _pushApp(LinkPhone p) async {
    _lookUp();
    if (!await p.pushApp() || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('送到了'),
        content: Text('${p.kind.there}上已经弹出来问要不要装，在那里点「现在安装」。'
            '装的时候应用会关掉几秒。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('知道了')),
        ],
      ),
    );
  }

  Future<void> _overrule(LinkPhone p) async {
    final LinkKind(:here, :there) = p.kind;
    final winner = await showAppSheet<LinkWinner>(
      context: context,
      title: '以谁的设置为准',
      builder: (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinkNote('只换这几类：${p.groups.map((g) => g.label).join('、')}。足迹和手账不动。'),
          for (final (kind, text, who) in [
            (LinkKind.phone, '$there换成$here的', LinkWinner.phone),
            (p.kind, '$here换成$there的', LinkWinner.car),
          ])
            ListTile(
              leading: LinkIcon(kind),
              title: Text(text),
              onTap: () => Navigator.of(context).pop(who),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
    if (winner == null || !mounted) return;
    final loser = winner == LinkWinner.phone ? there : here;
    if (!await confirmAction(context,
        title: '换掉$loser的设置？',
        message: '$loser上这几类现在的设置和密码都会没掉，撤不回来。',
        action: '换掉')) {
      return;
    }
    _lookUp();
    await p.sync(LinkPlan(
        data: false, photos: false, groups: p.groups, winner: winner));
  }
}

/// 对方弹出了 6 位数字，在这里输进去。
class _Pairing extends StatefulWidget {
  const _Pairing(this.phone);
  final LinkPhone phone;

  @override
  State<_Pairing> createState() => _PairingState();
}

class _PairingState extends State<_Pairing> {
  final _digits = TextEditingController();

  @override
  void dispose() {
    _digits.dispose();
    super.dispose();
  }

  Future<void> _typed(String text) async {
    if (text.length < 6) return;
    await widget.phone.answer(text);
    // 还在这一页，就是没输对。
    if (mounted) _digits.clear();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.phone, theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader('和「${p.car?.name}」配对'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: TextField(
            controller: _digits,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(6),
            ],
            textAlign: TextAlign.center,
            style: theme.textTheme.displaySmall?.copyWith(letterSpacing: 8),
            decoration: InputDecoration(
              labelText: '${p.kind.there}屏幕上的 6 位数字',
              border: const OutlineInputBorder(),
              errorText: p.problem,
              errorMaxLines: 3,
            ),
            onChanged: _typed,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
          child: Row(
            children: [
              Expanded(
                child: EverySecond((_) => Text(
                      p.checking || p.talk == null
                          ? '正在核对…'
                          : expiresIn(p.talk!.left),
                      style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant),
                    )),
              ),
              TextButton(
                style: TextButton.styleFrom(minimumSize: const Size(72, 48)),
                onPressed: p.cancelPairing,
                child: const Text('不配了'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _AddressDialog extends StatefulWidget {
  const _AddressDialog();

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  final _address = TextEditingController();

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _done() => Navigator.of(context).pop(_address.text);

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('填对方的地址'),
        content: SingleChildScrollView(
          child: TextField(
            controller: _address,
            autofocus: true,
            autocorrect: false,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              hintText: '192.168.43.1',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => _done(),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消')),
          FilledButton(onPressed: _done, child: const Text('连接')),
        ],
      );
}
