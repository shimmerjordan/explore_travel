import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/journal_content.dart';
import '../../core/prefs.dart';
import '../../services/imghost/imghost_service.dart';
import '../common/section_header.dart';
import '../common/setting_field.dart';
import '../common/status_palette.dart';
import '../widgets/responsive_content.dart';

/// 图床设置：手账照片传到哪里。改了就存，没有「保存」。
class ImgHostSettingsScreen extends ConsumerStatefulWidget {
  const ImgHostSettingsScreen({super.key});

  @override
  ConsumerState<ImgHostSettingsScreen> createState() =>
      _ImgHostSettingsScreenState();
}

class _ImgHostSettingsScreenState extends ConsumerState<ImgHostSettingsScreen> {
  /// 试传的结果，按公开、私有分开；为空表示正在试。
  final _tests = <String, ({bool ok, String text})?>{};

  void _set(AppSettings Function(AppSettings) change) =>
      ref.read(settingsProvider.notifier).update(change);

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(settingsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('图床')),
      body: ResponsiveContent(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text('手账里的照片先存在这台设备上。开了图床，会在后台再传一份到网上，'
                  '别的设备同步手账后就能看到照片。'),
            ),
            const SectionHeader('传到哪里'),
            for (final (kind, name, note) in const [
              ('none', '不用图床', '照片只在这台设备上'),
              ('github', 'GitHub 仓库', '免费。公开仓库里的照片谁都能看到'),
              ('custom', '自己的图床', '兰空、Chevereto、EasyImage 这类'),
            ])
              RadioListTile<String>(
                value: kind,
                groupValue: s.imgHostKind,
                title: Text(name),
                subtitle: Text(note),
                onChanged: (_) => _set((p) => p.copyWith(imgHostKind: kind)),
              ),
            if (s.imgHostKind == 'github') ..._github(s),
            if (s.imgHostKind == 'custom') ..._custom(s),
            if (s.imgHostKind != 'none')
              SwitchListTile(
                title: const Text('自动上传'),
                subtitle: Text(s.autoUploadImages
                    ? '保存手账后就在后台传'
                    : '要在手账里点「上传」才传，省流量'),
                value: s.autoUploadImages,
                onChanged: (on) =>
                    _set((p) => p.copyWith(autoUploadImages: on)),
              ),
          ],
        ),
      ),
    );
  }

  List<Widget> _github(AppSettings s) => [
        const SectionHeader('GitHub 仓库'),
        SettingField('仓库所有者（用户名或组织）', s.githubOwner,
            (p, v) => p.copyWith(githubOwner: v)),
        SettingField('仓库名', s.githubRepo,
            (p, v) => p.copyWith(githubRepo: v)),
        SettingField('访问令牌', s.githubPat,
            (p, v) => p.copyWith(githubPat: v),
            secret: true, helper: '要有这个仓库的 Contents 读写权限'),
        _test('public', '试传一张图'),
        ExpansionTile(
          title: const Text('私有仓库'),
          subtitle: const Text('标了「仅自己可见」的手账，照片传到这里'),
          children: [
            SettingField('仓库所有者', s.githubPrivateOwner,
                (p, v) => p.copyWith(githubPrivateOwner: v)),
            SettingField('仓库名', s.githubPrivateRepo,
                (p, v) => p.copyWith(githubPrivateRepo: v)),
            SettingField('访问令牌', s.githubPrivatePat,
                (p, v) => p.copyWith(githubPrivatePat: v),
                secret: true, helper: '看这些照片时也要用它'),
            _test('private', '试传一张图'),
          ],
        ),
        ExpansionTile(
          title: const Text('高级'),
          subtitle: const Text('分支、文件夹、展示地址，一般不用改'),
          children: [
            SettingField('分支', s.githubBranch,
                (p, v) => p.copyWith(githubBranch: v)),
            SettingField('存到哪个文件夹', s.githubPathPrefix,
                (p, v) => p.copyWith(githubPathPrefix: v)),
            SettingField('展示地址模板', s.githubCdnTemplate,
                (p, v) => p.copyWith(githubCdnTemplate: v),
                helper: '照片打不开时可以换一个加速地址，'
                    '比如 https://cdn.statically.io/gh/{user}/{repo}/{branch}/{path}'),
            SettingField('私有仓库的分支', s.githubPrivateBranch,
                (p, v) => p.copyWith(githubPrivateBranch: v)),
            SettingField('私有仓库的文件夹', s.githubPrivatePathPrefix,
                (p, v) => p.copyWith(githubPrivatePathPrefix: v)),
          ],
        ),
      ];

  List<Widget> _custom(AppSettings s) => [
        const SectionHeader('自己的图床'),
        SettingField('上传地址', s.customUploadUrl,
            (p, v) => p.copyWith(customUploadUrl: v)),
        SettingField('令牌（没有就空着）', s.customAuthHeader,
            (p, v) => p.copyWith(customAuthHeader: v),
            secret: true, helper: '兰空要写成「Bearer 空格 令牌」，别的直接填令牌'),
        _test('public', '试传一张图'),
        ExpansionTile(
          title: const Text('高级'),
          subtitle: const Text('照图床的接口说明填'),
          children: [
            SettingField('照片放在哪个字段', s.customFileField,
                (p, v) => p.copyWith(customFileField: v),
                helper: '兰空填 file，EasyImage 填 image，Chevereto 填 source'),
            SettingField('回复里网址在哪一项', s.customResponseUrlPath,
                (p, v) => p.copyWith(customResponseUrlPath: v),
                helper: '常见的图床会自己认出来，认不出再填，比如 data.url'),
            SettingField('展示地址模板', s.customDisplayUrlTemplate,
                (p, v) => p.copyWith(customDisplayUrlTemplate: v),
                helper: '想换个域名看照片时用，{url} 是图床给的网址'),
            SettingField('删除地址模板', s.customDeleteUrlTemplate,
                (p, v) => p.copyWith(customDeleteUrlTemplate: v),
                helper: '空着的话，删手账不会删图床上的照片'),
          ],
        ),
      ];

  // ─── 试传 ───

  Widget _test(String level, String label) {
    final running = _tests.containsKey(level) && _tests[level] == null;
    final result = _tests[level];
    final status = Theme.of(context).status;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Row(children: [
        OutlinedButton(
          onPressed: running ? null : () => _run(level),
          child: Text(running ? '正在试传' : label),
        ),
        const SizedBox(width: 12),
        if (result != null)
          Expanded(
            child: Text(result.text,
                style: TextStyle(
                    color: result.ok ? status.success : status.danger)),
          ),
      ]),
    );
  }

  /// 一个点大的透明图。
  static final _dot = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==');

  /// 传一张再删掉，不在图床上留东西。
  Future<void> _run(String level) async {
    SettingField.commit();
    setState(() => _tests[level] = null);
    ({bool ok, String text}) result;
    try {
      final host = backendFromSettings(ref.read(settingsProvider), level: level);
      if (host is NoopBackend) {
        result = (ok: false, text: '上面几项还没填全');
      } else {
        final sent = await host.upload(_dot, '.png',
            ctx: UploadContext(
                journalId: 0, level: level, titleSlug: 'connectivity-test'));
        try {
          await host.delete(sent.displayUrl, sent.deleteToken);
          result = !isRemoteImage(sent.displayUrl)
              ? (ok: false, text: '图床给的网址不能用：${sent.displayUrl}')
              : host is CustomBackend && host.deleteUrlTemplate.isEmpty
                  ? (ok: true, text: '可以用。没填删除地址，试传的小图还留在图床上')
                  : (ok: true, text: '可以用，试传的图已经删掉');
        } catch (e) {
          debugPrint('[UI] 图床试传的图没删掉：$e');
          result = (ok: true, text: '能传上去，但删不掉。检查令牌有没有删除权限');
        }
      }
    } catch (e) {
      debugPrint('[UI] 图床试传失败：$e');
      result = (ok: false, text: '试传失败 · ${whyNotUploaded(e)}');
    }
    if (!mounted) return;
    setState(() => _tests[level] = result);
    // 设置改对了，等着再试的不用等到点。
    if (result.ok) unawaited(ref.read(uploadQueueProvider).resume());
  }
}
