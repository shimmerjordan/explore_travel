import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/providers.dart';
import '../../services/stats/explore_level.dart';
import '../../services/stats/explored_area.dart';
import '../common/adaptive.dart';
import '../common/failure.dart';
import '../common/format.dart' show fmtArea;
import '../common/pixel.dart';
import '../common/user_avatar.dart';
import '../widgets/top_toast.dart';

/// 个人资料：头像、昵称、等级，以及进足迹页的入口。地图右上角和「更多」页的头像都开它。
///
/// 改动先留在弹层里，点「保存」才写：昵称会跟着队伍和排行榜发出去，边打字边写等于
/// 每个字都发一遍。
Future<void> showProfileSheet(BuildContext context) => showAppSheet<void>(
      context: context,
      title: '个人资料',
      builder: (_) => const _ProfileSheet(),
    );

/// 上一次算出的探索面积。先拿它画，新的算好了再换，弹层一点就开。
double? _lastKm2;

class _ProfileSheet extends ConsumerStatefulWidget {
  const _ProfileSheet();
  @override
  ConsumerState<_ProfileSheet> createState() => _ProfileSheetState();
}

class _ProfileSheetState extends ConsumerState<_ProfileSheet> {
  late final _name =
      TextEditingController(text: ref.read(settingsProvider).displayName);
  late String _photo = ref.read(settingsProvider).avatarBase64;
  double? _km2 = _lastKm2;

  @override
  void initState() {
    super.initState();
    unawaited(_measure());
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _measure() async {
    final db = ref.read(dbProvider);
    _lastKm2 = (await litArea(db, await visibleLayers(db))).total;
    if (mounted) setState(() => _km2 = _lastKm2);
  }

  bool get _dirty {
    final s = ref.read(settingsProvider);
    final name = _name.text.trim();
    return (name.isNotEmpty && name != s.displayName) ||
        _photo != s.avatarBase64;
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    await ref.read(settingsProvider.notifier).update((p) => p.copyWith(
        displayName: name.isEmpty ? p.displayName : name,
        avatarBase64: _photo));
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _pickPhoto() async {
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 256,
        maxHeight: 256,
        imageQuality: 70,
      );
      if (picked == null) return;
      final b64 = base64.encode(await picked.readAsBytes());
      if (!mounted) return;
      // 头像跟着每条排行榜记录一起发，太大的不收。
      if (b64.length > 40000) {
        TopToast.show(context, '这张照片太大，换一张小点的');
        return;
      }
      setState(() => _photo = b64);
    } catch (e) {
      debugPrint('[UI] 选择头像失败: $e');
      // 不用 SnackBar：它在页面底部，正好被这个弹层挡住。
      if (mounted) TopToast.show(context, failureMessage('选择照片', e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final id = ref.watch(settingsProvider.select((s) => s.selfPeerId)) ?? '';
    final km2 = _km2;
    final level = ExploreLevel.forArea(km2 ?? 0);
    final hint = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Semantics(
                button: true,
                label: '更换头像',
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: _pickPhoto,
                  child: ExcludeSemantics(
                    child: Stack(
                      alignment: Alignment.bottomRight,
                      children: [
                        UserAvatar(
                            radius: 32, b64: _photo, name: _name.text, id: id),
                        CircleAvatar(
                          radius: 11,
                          backgroundColor: cs.primary,
                          child: Icon(Icons.photo_camera_outlined,
                              size: 13, color: cs.onPrimary),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: TextField(
                  controller: _name,
                  maxLength: 20,
                  decoration: const InputDecoration(
                    labelText: '昵称',
                    counterText: '',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _dirty ? _save() : null,
                ),
              ),
            ],
          ),
          if (_photo.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(() => _photo = ''),
                child: const Text('移除头像'),
              ),
            ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            children: [
              Text(km2 == null ? 'Lv …' : 'Lv ${level.level}',
                  style: PixelText.label
                      .copyWith(fontSize: 16, color: cs.onSurface)),
              Text(km2 == null ? '正在统计…' : '再走 ${fmtArea(level.remaining)} 升级',
                  style: hint),
            ],
          ),
          const SizedBox(height: 8),
          PixelBlockBar(
            value: km2 == null ? 0 : level.progress,
            cells: 20,
            cellHeight: 8,
            color: cs.primary,
            emptyColor: cs.surfaceContainerHighest,
          ),
          const SizedBox(height: 6),
          Text(km2 == null ? '' : '已点亮 ${fmtArea(km2)}', style: hint),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style:
                      OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: () {
                    Navigator.of(context).pop();
                    context.push('/explore');
                  },
                  child: const Text('看足迹'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: _dirty ? _save : null,
                  child: const Text('保存'),
                ),
              ),
            ],
          ),
          if (id.isNotEmpty) ...[
            const SizedBox(height: 16),
            SelectableText('我的编号 $id', style: hint),
          ],
        ],
      ),
    );
  }
}
