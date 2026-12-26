import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/journal_content.dart';
import '../../data/db/database.dart';
import '../common/adaptive.dart';
import '../common/confirm.dart';
import '../common/empty_state.dart';
import '../common/failure.dart';
import '../common/journal_image.dart';
import '../common/pixel.dart';
import 'journal_page.dart';
import 'photo_batch.dart';
import 'upload_status.dart';

/// 手账列表：从新到旧，滚到底接着取；可以搜标题和正文，可以多选删除。
class JournalScreen extends ConsumerStatefulWidget {
  const JournalScreen({super.key});

  @override
  ConsumerState<JournalScreen> createState() => _JournalScreenState();
}

class _JournalScreenState extends ConsumerState<JournalScreen> {
  static const _pageSize = 50;

  final _search = TextEditingController();
  Timer? _typing;

  /// 要搜的词，和眼前这份列表对应的词。结果回来之前，列表还是上一个词的。
  String _query = '', _shown = '';

  /// 已经取到的；第一页没回来之前为空。
  List<JournalEntry>? _entries;
  bool _hasMore = false;
  bool _loading = false;
  Object? _error;
  int _request = 0;

  /// 多选时勾中的；不在多选时为空。
  Set<int>? _picked;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _typing?.cancel();
    _search.dispose();
    super.dispose();
  }

  /// 从头取，或者接着取下一页（[more]）。重取时照旧取那么多篇，人才不会被弹回开头。
  Future<void> _load({bool more = false}) async {
    if (more && _loading) return;
    final request = ++_request;
    final query = _query;
    final had = query == _shown ? _entries ?? const [] : const <JournalEntry>[];
    final limit = more ? _pageSize : math.max(_pageSize, had.length);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await ref.read(dbProvider).journalPage(
          query: query, after: more ? had.last : null, limit: limit);
      if (!mounted || request != _request) return; // 词又变了，这份不要
      setState(() {
        _entries = more ? [...had, ...page] : page;
        _shown = query;
        _hasMore = page.length == limit;
        _loading = false;
      });
    } catch (e, st) {
      debugPrint('[Journal] 列表读不出来：$e\n$st');
      if (!mounted || request != _request) return;
      setState(() {
        if (query != _shown) _entries = null; // 上一个词的结果，别让人当真
        _error = e;
        _loading = false;
      });
    }
  }

  void _searchFor(String text) {
    _typing?.cancel();
    final query = text.trim();
    if (query == _query) return;
    _query = query;
    _load();
  }

  void _toggle(int id) => setState(() {
        final picked = _picked ??= {};
        if (!picked.remove(id)) picked.add(id);
      });

  Future<void> _deletePicked() async {
    final picked = [
      for (final e in _entries ?? const <JournalEntry>[])
        if (_picked!.contains(e.id)) e,
    ];
    if (!await confirmAction(context,
        title: '删除 ${picked.length} 篇手账？',
        message: '会从所有同步的设备上删掉，不能恢复。',
        action: '删除')) {
      return;
    }
    if (!mounted) return;
    setState(() => _picked = null);
    await deleteJournals(ref, picked);
  }

  @override
  Widget build(BuildContext context) {
    // 手账在哪里增删改（详情页、上传换地址、同步、恢复备份）都会拨这个记号。
    ref.listen(journalRefreshProvider, (_, __) => _load());
    final readOnly = ref.watch(viewOnlyProvider);
    final picking = _picked != null;
    return PopScope(
      canPop: !picking,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _picked = null);
      },
      child: Scaffold(
        appBar: picking ? _pickingBar() : _bar(readOnly),
        floatingActionButton: picking || readOnly
            ? null
            : FloatingActionButton.extended(
                onPressed: () => showJournalEditor(context, ref),
                icon: const Icon(Icons.add_rounded),
                label: const Text('新建'),
              ),
        body: Stack(children: [
          _list(readOnly),
          if (_loading && _query != _shown)
            const LinearProgressIndicator(minHeight: 3),
        ]),
      ),
    );
  }

  // ─── 顶栏 ───

  AppBar _pickingBar() => AppBar(
        leading: IconButton(
          tooltip: '退出选择',
          icon: const Icon(Icons.close_rounded),
          onPressed: () => setState(() => _picked = null),
        ),
        title: Text('已选 ${_picked!.length} 篇'),
        actions: [
          IconButton(
            tooltip: '删除所选',
            icon: const Icon(Icons.delete_outline_rounded),
            onPressed: _picked!.isEmpty ? null : _deletePicked,
          ),
          SizedBox(width: context.isWide ? 72 : 8),
        ],
      );

  AppBar _bar(bool readOnly) {
    final wide = context.isWide;
    final title = Text('旅行手账',
        style: PixelText.headline
            .copyWith(color: Theme.of(context).colorScheme.onSurface));
    final field = _searchField();
    return AppBar(
      // 横屏本来就矮，搜索框并到标题这一行，给列表多留一行。
      title: wide
          ? Row(children: [
              title,
              const SizedBox(width: 24),
              Flexible(
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: field),
              ),
            ])
          : title,
      bottom: wide
          ? null
          : PreferredSize(
              preferredSize: const Size.fromHeight(56),
              child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                  child: field),
            ),
      actions: [
        if (!readOnly)
          PopupMenuButton<VoidCallback>(
            tooltip: '更多',
            onSelected: (act) => act(),
            itemBuilder: (_) => [
              for (final (label, act) in [
                ('从照片批量新建', () => journalsFromPhotos(context, ref)),
                ('选择多篇', () => setState(() => _picked = {})),
                ('照片上传', () => showUploadQueue(context)),
              ])
                PopupMenuItem(value: act, child: Text(label)),
            ],
          ),
        // 车机的悬浮球常停在右上角，按钮让开它。
        SizedBox(width: wide ? 72 : 8),
      ],
    );
  }

  Widget _searchField() => ValueListenableBuilder(
        valueListenable: _search,
        builder: (context, value, _) => TextField(
          controller: _search,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: '搜标题和正文',
            prefixIcon: const Icon(Icons.search_rounded, size: 20),
            suffixIcon: value.text.isEmpty
                ? null
                : IconButton(
                    tooltip: '清除',
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: _clearSearch,
                  ),
            filled: true,
            fillColor: Theme.of(context)
                .colorScheme
                .surfaceContainerHigh
                .withValues(alpha: 0.5),
            contentPadding: EdgeInsets.zero,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(6),
              borderSide: BorderSide.none,
            ),
          ),
          onChanged: (text) {
            _typing?.cancel();
            _typing = Timer(
                const Duration(milliseconds: 250), () => _searchFor(text));
          },
          onSubmitted: _searchFor,
        ),
      );

  void _clearSearch() {
    _search.clear();
    _searchFor('');
  }

  // ─── 列表 ───

  Widget _list(bool readOnly) {
    final entries = _entries;
    if (entries == null || entries.isEmpty) {
      return _blank(
        _error != null
            ? EmptyState(
                expand: false,
                title: failureMessage('读取手账', _error),
                actionLabel: '重试',
                onAction: _load)
            : entries == null
                ? const LoadingState(expand: false)
                : _shown.isNotEmpty
                    ? EmptyState(
                        expand: false,
                        title: '没搜到「$_shown」',
                        hint: '标题和正文里都没有。换个词试试',
                        actionLabel: '清除搜索',
                        onAction: _clearSearch)
                    : EmptyState(
                        expand: false,
                        sprite: PixelSprites.book,
                        title: '还没有手账',
                        hint: readOnly
                            ? '在手机上写好，同步后这里就能看到'
                            : '拍张照、写两句，就会钉在地图上',
                        actionLabel: readOnly ? null : '写第一篇',
                        onAction: () => showJournalEditor(context, ref)),
      );
    }
    final columns = context.isWide ? 2 : 1;
    final lines = (entries.length / columns).ceil();
    return ListView.builder(
      key: ValueKey(_shown), // 换了词从头看起
      // 底下留出「新建」按钮的位置，最后一篇才不会被它盖住。
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 88),
      itemCount: lines + 1,
      itemBuilder: (context, line) {
        if (line == lines) return _tail();
        final from = line * columns;
        return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (var i = from; i < from + columns; i++)
            Expanded(
              child: i < entries.length
                  ? _card(entries[i], readOnly)
                  : const SizedBox.shrink(),
            ),
        ]);
      },
    );
  }

  /// 键盘弹出来时车机上只剩一百来 dp 高，放不下就滚。
  Widget _blank(Widget child) =>
      Center(child: SingleChildScrollView(child: child));

  /// 最后一行：露头就去取下一页。
  Widget _tail() {
    if (_error != null) {
      return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        const Text('后面的没读出来'),
        TextButton(onPressed: _load, child: const Text('重试')),
      ]);
    }
    if (!_hasMore) return const SizedBox.shrink();
    if (!_loading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _load(more: true);
      });
    }
    return const LoadingState(expand: false);
  }

  Widget _card(JournalEntry e, bool readOnly) {
    final picked = _picked?.contains(e.id);
    return _Card(
      e,
      picked: picked,
      onTap: () =>
          picked == null ? openJournalDetail(context, ref, e) : _toggle(e.id),
      onLongPress: readOnly || picked != null ? null : () => _toggle(e.id),
    );
  }
}

/// 列表里的一篇：首图、标题、正文开头、日期。照片还没传完的多一行说明。
class _Card extends StatelessWidget {
  const _Card(this.entry,
      {this.picked, required this.onTap, this.onLongPress});

  final JournalEntry entry;

  /// 多选时有没有勾中；不在多选时为空。
  final bool? picked;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final preview = previewUnder(entry.title, entry.richContent);
    final t = entry.time;
    final day = '${t.month}月${t.day}日';
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Material(
        color: picked == true ? cs.primaryContainer : cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(6),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (picked case final on?)
                  Padding(
                    padding: const EdgeInsets.only(right: 10, top: 26),
                    child: Icon(
                      on
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      color: on ? cs.primary : cs.onSurfaceVariant,
                    ),
                  ),
                _Cover(photoStrip(entry.mediaPaths)),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.title.isEmpty ? '（没有标题）' : entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tt.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        t.year == DateTime.now().year ? day : '${t.year}年$day',
                        style:
                            tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      if (preview.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          preview,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: tt.bodyMedium
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                      UploadStatusLine(entry),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 首图，几张就标几；没有照片画一本书。
class _Cover extends StatelessWidget {
  const _Cover(this.photos);

  final List<String> photos;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: SizedBox.square(
        dimension: 76,
        child: photos.isEmpty
            ? ColoredBox(
                color: cs.primaryContainer,
                child: Center(
                  child: PixelSprite(
                    rows: PixelSprites.book,
                    color: cs.onPrimaryContainer,
                    cell: 4,
                  ),
                ),
              )
            : Stack(children: [
                JournalImage(photos.first, width: 76, height: 76),
                if (photos.length > 1)
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: ColoredBox(
                      color: Colors.black54,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text('${photos.length} 张',
                            style: const TextStyle(
                                fontSize: 12, color: Colors.white)),
                      ),
                    ),
                  ),
              ]),
      ),
    );
  }
}
