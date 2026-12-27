import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../services/leaderboard/leaderboard_model.dart';
import '../../services/leaderboard/leaderboard_server.dart';
import '../../services/stats/explored_area.dart';
import '../about/about_screen.dart' show openServerGuide;
import '../common/adaptive.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/format.dart';
import '../common/pixel.dart';
import '../common/setting_field.dart';
import '../common/user_avatar.dart';

/// 排行榜，按点亮的面积排。
///
/// 进来自己更新一次：算一遍自己的，填了服务器就和它来回同步一次。队友的成绩在组队时已经
/// 合进来了。网页版只看云同步带来的，不算也不连：它手上的迷雾可能还没下完，算出来的小数
/// 会把手机交的换掉。
class LeaderboardScreen extends ConsumerStatefulWidget {
  const LeaderboardScreen({super.key});
  @override
  ConsumerState<LeaderboardScreen> createState() => _LeaderboardScreenState();
}

class _LeaderboardScreenState extends ConsumerState<LeaderboardScreen> {
  /// 正在进行的是第几次。换了服务器地址会马上再来一次，先前那次的结果就不看了。
  int _run = 0;
  bool _busy = false;
  Object? _trouble;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) return;
    // 等页面滑进来再动：算面积要先从库里读几万块迷雾，会卡住动画。
    Future.delayed(const Duration(milliseconds: 400), () {
      if (mounted) _refresh();
    });
  }

  Future<void> _refresh() async {
    final run = ++_run;
    setState(() {
      _busy = true;
      _trouble = null;
    });
    // 页面关了也让它做完，所以不能用 ref。
    final app = ProviderScope.containerOf(context, listen: false);
    Object? trouble;
    try {
      await app.read(settingsProvider.notifier).ready;
      final s = app.read(settingsProvider);
      final (:url, :token) = s.leaderboardServer;
      if (url.isEmpty) {
        await _publish(app);
      } else {
        await app.read(leaderboardServerProvider).sync(url,
            token: token,
            me: s.selfPeerId ?? '',
            publish: () => _publish(app));
      }
    } catch (e, st) {
      debugPrint('[Leaderboard] 更新失败: $e\n$st');
      trouble = e;
    }
    if (!mounted || run != _run) return;
    setState(() {
      _busy = false;
      _trouble = trouble;
    });
  }

  /// 算出自己点亮了多大一片，放上榜。只算看得见的图层，和地图上亮着的是同一片。
  static Future<void> _publish(ProviderContainer app) async {
    final db = app.read(dbProvider);
    final layers = await visibleLayers(db);
    if (layers.isEmpty) return;
    final km2 = (await litArea(db, layers)).total;
    final board = app.read(leaderboardServiceProvider);
    await board.load();
    final s = app.read(settingsProvider);
    final me = s.selfPeerId ?? '';
    if (me.isEmpty || s.leaderboardPrivateKey.isEmpty) return;
    // 哪儿都还没去过，就先不上榜。
    if (km2 == 0 && board[me] == null) return;
    await board.publishSelf(
      peerId: me,
      publicKeyB64: s.leaderboardPublicKey,
      privateKeyB64: s.leaderboardPrivateKey,
      displayName: s.displayName,
      avatarBase64: s.avatarBase64,
      km2: km2,
    );
  }

  Future<void> _editServer() async {
    (String?, String?) filled() {
      final s = ref.read(settingsProvider);
      return (s.leaderboardServerUrl, s.leaderboardServerToken);
    }

    final before = filled();
    await showAppSheet<void>(
      context: context,
      title: '排行榜服务器',
      builder: (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingField(
            '服务器地址',
            before.$1,
            (s, v) => s.copyWith(leaderboardServerUrl: v),
            hint: 'https://ej-backend.example.com',
            helper: '空着就用组队填的那台。不是网页版的地址',
            keyboardType: TextInputType.url,
          ),
          SettingField(
            '访问口令（选填）',
            before.$2,
            (s, v) => s.copyWith(leaderboardServerToken: v),
            helper: '架服务器的人设了才要填',
            secret: true,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
            child: TextButton(
              onPressed: () => openServerGuide(context),
              child: const Text('怎么架服务器'),
            ),
          ),
        ],
      ),
    );
    SettingField.commit();
    if (mounted && filled() != before) await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final me = ref.watch(settingsProvider.select((s) => s.selfPeerId));
    final hasServer = ref.watch(settingsProvider
        .select((s) => s.leaderboardServer.url.isNotEmpty));
    final entries = [
      ...ref.watch(leaderboardEntriesProvider).valueOrNull ??
          ref.read(leaderboardServiceProvider).current
    ]..sort((a, b) => b.globalKm2.compareTo(a.globalKm2));
    final mine = entries.indexWhere((e) => e.peerId == me);
    final server = ref.read(leaderboardServerProvider);
    // 前一百名以外的没取回来，自己真正排第几、一共多少人，听服务器的。
    int rankOf(int i) =>
        (hasServer && i == mine && i >= LeaderboardServer.top
            ? server.rank
            : null) ??
        i + 1;
    final total = math.max(entries.length, hasServer ? server.total ?? 0 : 0);

    return Scaffold(
      appBar: AppBar(
        title: Text('排行榜',
            style: PixelText.headline.copyWith(color: cs.onSurface)),
        actions: [
          if (!kIsWeb) ...[
            IconButton(
              tooltip: '刷新',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: _busy ? null : _refresh,
            ),
            IconButton(
              tooltip: '排行榜服务器',
              icon: const Icon(Icons.dns_outlined),
              onPressed: _editServer,
            ),
          ],
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(2),
          child: _busy
              ? const LinearProgressIndicator(minHeight: 2)
              : const SizedBox(height: 2),
        ),
      ),
      body: Column(
        children: [
          if (_trouble != null)
            ColoredBox(
              color: cs.errorContainer,
              child: Padding(
                padding: const EdgeInsets.only(left: 16, right: 8),
                child: Row(children: [
                  Expanded(
                    child: Text(failureMessage('更新', _trouble),
                        style: TextStyle(color: cs.onErrorContainer)),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                        foregroundColor: cs.onErrorContainer,
                        minimumSize: const Size(64, 48)),
                    onPressed: _refresh,
                    child: const Text('重试'),
                  ),
                ]),
              ),
            ),
          if (mine >= 0)
            _Me(entry: entries[mine], rank: rankOf(mine), total: total),
          Expanded(
            child: entries.isEmpty
                ? _busy
                    ? const LoadingState(label: '正在取榜单…')
                    : _Empty(onFill: kIsWeb || hasServer ? null : _editServer)
                : ListView.builder(
                    padding: _sides(context),
                    itemCount: entries.length + 1,
                    itemBuilder: (context, i) => i < entries.length
                        ? _Row(
                            rank: rankOf(i),
                            entry: entries[i],
                            isMe: i == mine)
                        : kIsWeb || hasServer
                            ? const SizedBox(height: 24)
                            : ListTile(
                                leading: const Icon(Icons.dns_outlined),
                                title: const Text('填一个排行榜服务器，和更多人比'),
                                onTap: _editServer,
                              ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 宽屏上内容收在中间：名字和面积离得太远，眼睛对不上是哪一行。
EdgeInsets _sides(BuildContext context) => EdgeInsets.symmetric(
    horizontal: math.max(0, (MediaQuery.sizeOf(context).width - 720) / 2));

/// 自己那一行，一直停在最上面，不用在榜单里翻。
class _Me extends StatelessWidget {
  const _Me({required this.entry, required this.rank, required this.total});

  final LeaderboardEntry entry;
  final int rank;
  final int total;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ColoredBox(
      color: cs.primaryContainer,
      child: Padding(
        padding: _sides(context) +
            const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: MergeSemantics(
          child: Row(children: [
            UserAvatar(
                radius: 18,
                b64: entry.avatarBase64,
                name: entry.displayName,
                id: entry.peerId),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('我排第 $rank 名，共 $total 人',
                      style: TextStyle(
                          color: cs.onPrimaryContainer,
                          fontWeight: FontWeight.w700)),
                  Text(
                      '点亮了 ${fmtArea(entry.globalKm2)}，'
                      '占地球的 ${fmtPercent(entry.globalPercent)}',
                      style: TextStyle(
                          color: cs.onPrimaryContainer, fontSize: 12)),
                ],
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// 前三名的奖牌色。**不是状态色**（金牌不等于"成功"），所以不进
/// `StatusPalette`；但它被当成**文字色**用，仍要过正文的 4.5:1。
///
/// Material 直出的 `amber.shade600` / `grey.shade400` 只在暗色主题里成立：
/// 压在亮色脚手架 `#F3FAF8` 上分别只有 1.70:1 / 1.78:1，等于看不见；
/// `brown.shade300` 连暗色主题里"这是我"那一行（primaryContainer 0.45 的
/// 底）也只有 3.96:1。所以按明暗各给一套——**色相不变**，只是亮色压深、
/// 暗色提亮。`test/ui/contrast_test.dart` 对普通行与"这是我"行各断言一次。
Color medalColor(int rank, ColorScheme cs) {
  final dark = cs.brightness == Brightness.dark;
  return switch (rank) {
    1 => dark ? const Color(0xFFFFB300) : const Color(0xFF8A5A00), // 金
    2 => dark ? const Color(0xFFBDBDBD) : const Color(0xFF5C6670), // 银
    _ => dark ? const Color(0xFFD7A48A) : const Color(0xFF8A4B2A), // 铜
  };
}

class _Row extends StatelessWidget {
  const _Row({required this.rank, required this.entry, required this.isMe});

  final int rank;
  final LeaderboardEntry entry;
  final bool isMe;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      tileColor: isMe ? cs.primaryContainer.withValues(alpha: 0.45) : null,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 32,
            // 名次可能有三四位，字又可能放大过。
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              // 名次是收集时刻：前三名用像素展示字 + 奖牌色。
              child: Text('$rank',
                  style: rank <= 3
                      ? PixelText.label
                          .copyWith(fontSize: 14, color: medalColor(rank, cs))
                      : null),
            ),
          ),
          UserAvatar(
              radius: 16,
              b64: entry.avatarBase64,
              name: entry.displayName,
              id: entry.peerId),
        ],
      ),
      title: Text(isMe ? '我 · ${entry.displayName}' : entry.displayName,
          maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Text(fmtArea(entry.globalKm2),
          style: Theme.of(context).textTheme.bodyMedium),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.onFill});

  final VoidCallback? onFill;

  @override
  Widget build(BuildContext context) => Center(
        // 横屏只剩三百来 dp 高，放不下时能滚。
        child: SingleChildScrollView(
          child: EmptyState(
            expand: false,
            title: '榜单上还没有人',
            hint: '出门走走，点亮的面积会自动上榜。和队友组队，或者填一个排行榜服务器，'
                '就能看到别人的成绩。',
            sprite: PixelSprites.compass,
            actionLabel: onFill == null ? null : '填服务器地址',
            onAction: onFill,
          ),
        ),
      );
}
