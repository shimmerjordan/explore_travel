import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../data/iso_countries.dart';
import '../../data/iso_country_areas.dart';
import '../../services/geo/admin_regions.dart';
import '../../services/stats/explored_area.dart';
import '../common/adaptive.dart';
import '../common/atmosphere.dart';
import '../common/failure.dart';
import '../common/flag_badge.dart';
import '../common/format.dart';
import '../common/pixel.dart';
import 'figure.dart';
import 'footprint_tab.dart';
import 'lit_map_tab.dart';

/// 「足迹」页：点亮了多大一片、去过哪些地方、走了多远。
///
/// 去过哪些国家和城市只有一个来源：[AdminRegionStore] 拿走过的迷雾去比对行政区边界的
/// 结果。三个标签都用这一份，数字才不会各说各的。
class ExploreScreen extends ConsumerStatefulWidget {
  const ExploreScreen({super.key, this.store});

  /// 只给测试换。
  final AdminRegionStore? store;

  @override
  ConsumerState<ExploreScreen> createState() => _ExploreScreenState();
}

class _ExploreScreenState extends ConsumerState<ExploreScreen> {
  late final _store = widget.store ?? AdminRegionStore();

  AdminMapData? _places;
  ExploredArea? _area;

  /// 正在更新去过的地方，做到哪一步了。
  String? _updating;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final area = await ExploredArea.saved();
    final places =
        await _store.load(await ref.read(learnedRegionsProvider).all());
    if (!mounted) return;
    setState(() {
      _area = area;
      _places = places;
    });
    await _measure();
  }

  Future<void> _measure() async {
    final area =
        await ExploredArea.measure(ref.read(dbProvider), _places!.lit);
    if (mounted) setState(() => _area = area);
  }

  Future<void> _update() async {
    setState(() => _updating = '准备中…');
    try {
      final learned = await ref.read(learnedRegionsProvider).all();
      final missing = await _store.update(
          learned: learned,
          fogPoints: await litBlocks(ref.read(dbProvider)),
          onPhase: (step) {
            if (mounted) setState(() => _updating = step);
          });
      final places = await _store.load(learned);
      if (!mounted) return;
      setState(() => _places = places);
      await _measure();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(missing.isEmpty
              ? '更新好了'
              : '${missing.join('、')}没下载下来，先沿用上次的结果')));
    } catch (e, st) {
      if (mounted) {
        showFailure(context,
            action: '更新', error: e, stack: st, onRetry: _update);
      }
    } finally {
      if (mounted) setState(() => _updating = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final places = _places, updating = _updating;
    final cs = Theme.of(context).colorScheme;
    final title =
        Text('足迹', style: PixelText.headline.copyWith(color: cs.onSurface));
    // 横屏上下就五百来 dp，标签和标题挤一行。
    final oneRow = context.isShort && context.isWide;
    final tabs = TabBar(
      isScrollable: oneRow,
      tabAlignment: oneRow ? TabAlignment.start : null,
      dividerHeight: oneRow ? 0 : null,
      tabs: const [
        Tab(text: '总览'),
        // 边界要存成文件，网页版没地方存。
        if (!kIsWeb) Tab(text: '点亮地图'),
        Tab(text: '统计'),
      ],
    );
    return DefaultTabController(
      length: kIsWeb ? 2 : 3,
      child: Scaffold(
        appBar: AppBar(
          title: oneRow
              ? Row(children: [
                  title,
                  const SizedBox(width: 24),
                  Expanded(child: tabs),
                ])
              : title,
          bottom: oneRow ? null : tabs,
          actions: [
            IconButton(
              tooltip: '排行榜',
              icon: const Icon(Icons.leaderboard_rounded),
              onPressed: () => context.push('/leaderboard'),
            ),
            if (!kIsWeb && (places?.hasIndex ?? false))
              IconButton(
                tooltip: '更新去过的地方',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: updating == null ? _update : null,
              ),
          ],
        ),
        body: Column(
          children: [
            if (updating != null) ...[
              const LinearProgressIndicator(minHeight: 2),
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Text(updating,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
              ),
            ],
            Expanded(
              child: places == null
                  ? const Center(child: CircularProgressIndicator())
                  : TabBarView(children: [
                      _Overview(
                          places: places,
                          area: _area,
                          onDownload: updating == null ? _update : null),
                      if (!kIsWeb)
                        LitMapTab(
                            places: places,
                            onDownload: updating == null ? _update : null),
                      FootprintTab(places: places),
                    ]),
            ),
          ],
        ),
      ),
    );
  }
}

class _Overview extends StatelessWidget {
  const _Overview(
      {required this.places, required this.area, required this.onDownload});

  final AdminMapData places;
  final ExploredArea? area;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final card = _AreaCard(places: places, area: area, onDownload: onDownload);
    final wide = context.isWide;
    final countries = CustomScrollView(
      slivers: [
        if (!wide) SliverToBoxAdapter(child: card),
        for (final MapEntry(key: name, value: all) in kContinents.entries)
          ..._continent(context, name, all),
        const SliverToBoxAdapter(child: SizedBox(height: 32)),
      ],
    );
    if (!wide) return countries;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 380, child: SingleChildScrollView(child: card)),
        Expanded(child: countries),
      ],
    );
  }

  List<Widget> _continent(
      BuildContext context, String name, List<CountryEntry> all) {
    bool been(CountryEntry c) => places.countries.contains(c.name);
    final sorted = [...all.where(been), ...all.where((c) => !been(c))];
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        sliver: SliverToBoxAdapter(
          child: Text.rich(TextSpan(
            text: name,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            children: [
              TextSpan(
                text: '  ${all.where(been).length} / ${all.length}',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w400,
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ],
          )),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverGrid.builder(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 56,
            mainAxisExtent: 48,
            crossAxisSpacing: 4,
            mainAxisSpacing: 4,
          ),
          itemCount: sorted.length,
          itemBuilder: (context, i) => _Country(
            sorted[i],
            been: been(sorted[i]),
            onTap: () => showAppSheet<void>(
              context: context,
              title: sorted[i].name,
              builder: (_) => _CountrySheet(
                  sorted[i].name, places, area?.places[sorted[i].name]),
            ),
          ),
        ),
      ),
    ];
  }
}

/// 点亮了多大一片、去过几个地方。
class _AreaCard extends StatelessWidget {
  const _AreaCard(
      {required this.places, required this.area, required this.onDownload});

  final AdminMapData places;
  final ExploredArea? area;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    const soft = TextStyle(color: Colors.white70, fontSize: 13, height: 1.5);
    final km2 = area?.total;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: PixelPanel(
        color: const Color(0xFF00695C),
        borderColor: const Color(0xFF26A69A),
        step: 4,
        steps: 2,
        clipChild: true,
        child: Stack(
          children: [
            const Positioned.fill(child: Atmosphere(intensity: 0.9)),
            Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('点亮了', style: soft),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(km2 == null ? '…' : fmtArea(km2),
                        style: PixelText.display.copyWith(color: Colors.white)),
                  ),
                  if (km2 != null)
                    Text('占全球陆地 ${fmtPercent(km2 / kLandAreaKm2)}',
                        style: soft),
                  const SizedBox(height: 14),
                  if (places.hasIndex) ...[
                    const Text('去过', style: soft),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final (n, what) in places.counts)
                          Figure(n, what,
                              color: Colors.white, soft: Colors.white70)
                      ],
                    ),
                  ] else if (!kIsWeb) ...[
                    const Text('去过哪些国家、省、市，要下载地图边界才数得出来。', style: soft),
                    const SizedBox(height: 8),
                    FilledButton.tonal(
                        onPressed: onDownload, child: const Text('下载')),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Country extends StatelessWidget {
  const _Country(this.entry, {required this.been, required this.onTap});

  final CountryEntry entry;
  final bool been;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '${entry.name}，${been ? '去过' : '还没去过'}',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          // 没去过的蒙一层底色，旗子就暗下去；用透明度的话两百面旗子各要单独画一遍。
          decoration: BoxDecoration(
            color: been ? null : cs.surface.withValues(alpha: 0.65),
            border: Border.all(
                color: been ? cs.primary : cs.outlineVariant,
                width: been ? 2 : 1),
          ),
          child: Center(
            child: MediaQuery.withNoTextScaling(
                child: FlagBadge(country: entry.name, size: 28)),
          ),
        ),
      ),
    );
  }
}

/// 一个国家里去过哪些地方。
class _CountrySheet extends StatelessWidget {
  const _CountrySheet(this.country, this.places, this.km2);

  final String country;
  final AdminMapData places;

  /// 省 → 点亮了多大。
  final Map<String, double>? km2;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final cities = <String, List<String>>{};
    for (final r in places.lit) {
      if (r.country == country) (cities[r.province] ??= []).add(r.name);
    }
    double lit(String province) => km2?[province] ?? 0;
    final provinces = cities.keys.toList()
      ..sort((a, b) => lit(b).compareTo(lit(a)));
    final total = provinces.fold(0.0, (sum, p) => sum + lit(p));
    final size = kCountryAreasKm2[country];
    final share = size == null ? '' : '，占全境 ${fmtPercent(total / size)}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            FlagBadge(country: country, size: 36),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                !places.countries.contains(country)
                    ? '还没去过'
                    : total == 0
                        ? '去过'
                        : '点亮 ${fmtArea(total)}$share',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          ]),
          const SizedBox(height: 8),
          for (final p in provinces)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(p.isEmpty ? cities[p]!.join('、') : p),
              subtitle: p.isEmpty || cities[p]!.contains(p)
                  ? null
                  : Text(cities[p]!.join('、')),
              trailing: lit(p) == 0 ? null : Text(fmtArea(lit(p))),
            ),
        ],
      ),
    );
  }
}
