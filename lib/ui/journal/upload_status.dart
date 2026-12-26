import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/imghost/upload_queue.dart';
import '../common/adaptive.dart';
import '../common/journal_image.dart';

/// 一篇手账还有照片没传到图床时，用一行说明；没开图床、都传完了就什么也不显示。
/// 点文字看整个队列；[action] 为真时右边带「上传」「重试」。
class UploadStatusLine extends ConsumerStatefulWidget {
  const UploadStatusLine(this.entry, {super.key, this.action = false});

  final JournalEntry entry;
  final bool action;

  @override
  ConsumerState<UploadStatusLine> createState() => _UploadStatusLineState();
}

class _UploadStatusLineState extends ConsumerState<UploadStatusLine> {
  /// 在列表里滚出去又滚回来的，先用上次数好的，免得行高跳一下。
  static final _counted = Expando<({int waiting, int failed, int idle})>();

  late final UploadQueue _queue = ref.read(uploadQueueProvider);
  late ({int waiting, int failed, int idle}) _todo =
      _counted[widget.entry] ?? (waiting: 0, failed: 0, idle: 0);

  @override
  void initState() {
    super.initState();
    _queue.revision.addListener(_count);
    _count();
  }

  @override
  void didUpdateWidget(UploadStatusLine old) {
    super.didUpdateWidget(old);
    if (old.entry != widget.entry) _count();
  }

  @override
  void dispose() {
    _queue.revision.removeListener(_count);
    super.dispose();
  }

  Future<void> _count() async {
    final entry = widget.entry;
    final photos = await _queue.unsent(entry);
    int count(String? status) =>
        photos.where((p) => p.record?.status == status).length;
    final waiting = count('pending'), failed = count('failed');
    final todo = _counted[entry] = (
      waiting: waiting,
      failed: failed,
      idle: photos.length - waiting - failed
    );
    if (mounted && entry == widget.entry) setState(() => _todo = todo);
  }

  @override
  Widget build(BuildContext context) {
    final (on, auto) = ref.watch(settingsProvider
        .select((s) => (s.imgHostKind != 'none', s.autoUploadImages)));
    final (:waiting, :failed, :idle) = _todo;
    final trouble = _queue.trouble;
    if (!on || ref.watch(viewOnlyProvider) || waiting + failed + idle == 0) {
      return const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    final (icon, color, text, action) = switch (_todo) {
      _ when waiting > 0 && _queue.isUploading => (
          Icons.cloud_upload_outlined,
          cs.primary,
          '正在上传，还剩 $waiting 张',
          null
        ),
      _ when failed > 0 => (
          Icons.cloud_off_outlined,
          cs.error,
          '$failed 张照片没传上去',
          '重试'
        ),
      _ when waiting > 0 && (auto || trouble != null) => (
          Icons.schedule,
          cs.onSurfaceVariant,
          trouble == null
              ? '$waiting 张照片排着队'
              : '$waiting 张照片过会儿再传 · $trouble',
          '现在传'
        ),
      _ => (
          Icons.cloud_upload_outlined,
          cs.onSurfaceVariant,
          '${waiting + idle} 张照片还没上传',
          '上传'
        ),
    };
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(
        child: TextButton.icon(
          style: TextButton.styleFrom(
              foregroundColor: color, padding: const EdgeInsets.only(right: 8)),
          icon: Icon(icon, size: 18),
          label: Text(text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          onPressed: () => showUploadQueue(context),
        ),
      ),
      if (widget.action && action != null)
        TextButton(
          onPressed: () => _queue.enqueue(widget.entry, now: true),
          child: Text(action),
        ),
    ]);
  }
}

/// 哪些照片还没传、为什么，一键全部传。
Future<void> showUploadQueue(BuildContext context) => showAppSheet<void>(
      context: context,
      title: '照片上传',
      scrollable: false,
      builder: (_) => const _UploadQueueList(),
    );

class _UploadQueueList extends ConsumerStatefulWidget {
  const _UploadQueueList();

  @override
  ConsumerState<_UploadQueueList> createState() => _UploadQueueListState();
}

class _UploadQueueListState extends ConsumerState<_UploadQueueList> {
  late final UploadQueue _queue = ref.read(uploadQueueProvider);
  List<({JournalEntry entry, String src, UploadRecord? record})>? _unsent;
  int _done = 0;

  @override
  void initState() {
    super.initState();
    _queue.revision.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    _queue.revision.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final unsent = await _queue.unsent();
    final records = await _queue.records();
    if (!mounted) return;
    setState(() {
      _unsent = unsent;
      _done = records.where((r) => r.isDone).length;
    });
  }

  @override
  Widget build(BuildContext context) {
    final unsent = _unsent;
    if (unsent == null) return const SizedBox(height: 120);
    final cs = Theme.of(context).colorScheme;
    final (on, auto) = ref.watch(settingsProvider
        .select((s) => (s.imgHostKind != 'none', s.autoUploadImages)));
    final summary = [
      if (!on) '没有开启图床，照片只在这台设备上，别的设备同步后看不到',
      if (on && unsent.isEmpty) '没有等着上传的照片',
      if (on && unsent.isNotEmpty) '还有 ${unsent.length} 张没传',
      if (on && unsent.isNotEmpty && !auto) '自动上传关着，点「全部上传」才会传',
      if (_done > 0) '已经传好 $_done 张',
    ].join('。');
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        Text(summary, style: TextStyle(color: cs.onSurfaceVariant)),
        const SizedBox(height: 8),
        if (!on)
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              onPressed: () => context.push('/imghost'),
              child: const Text('开启图床'),
            ),
          ),
        if (on && unsent.isNotEmpty)
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: _queue.isUploading ? null : _queue.uploadAll,
              icon: const Icon(Icons.upload_rounded, size: 18),
              label: Text(_queue.isUploading ? '正在上传' : '全部上传'),
            ),
          ),
        if (on)
          for (final (:entry, :src, :record) in unsent.take(50))
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: JournalImage(src, width: 44, height: 44),
              ),
              title: Text(entry.title,
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: switch (record?.status) {
                'failed' => Text(record!.error ?? '没传上去',
                    style: TextStyle(color: cs.error)),
                'pending' => Text(switch (_queue.trouble) {
                    final why? => '$why，过会儿再试',
                    null => '排着队',
                  }),
                _ => const Text('还没上传'),
              },
            ),
      ],
    );
  }
}
