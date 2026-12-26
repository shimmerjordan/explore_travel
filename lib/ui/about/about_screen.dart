import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../../app/providers.dart';
import '../../core/app_version.dart';
import '../common/failure.dart';
import '../common/section_header.dart';
import '../common/share_file.dart';
import '../settings/update_screen.dart';
import '../widgets/responsive_content.dart';

const _repoUrl = 'https://github.com/shimmerjordan/explore_travel';

/// 随安装包带着的文档。加一篇：放进 `docs/`，在 `pubspec.yaml` 的 assets 里登记，
/// 再在这里加一行。
const _docs = [
  (
    path: 'docs/self-host.md',
    title: '自己架服务器',
    summary: '组队、排行榜和网页版架在自己的机器上，再从手机连过去',
  ),
  (
    path: 'docs/leaderboard-server-api.md',
    title: '排行榜服务器的接口',
    summary: '想自己写一个兼容的服务时看',
  ),
];

/// 组队、排行榜那边「怎么架服务器」也开这一篇。
Future<void> openServerGuide(BuildContext context) =>
    _openDoc(context, _docs.first.path, _docs.first.title);

/// 关于：版本、更新、源代码、文档、作者和许可证。
class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('关于')),
        body: ResponsiveContent(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              const _Version(),
              if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
                ListTile(
                  leading: const Icon(Icons.system_update_outlined),
                  title: const Text('检查更新'),
                  onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                          builder: (_) => const UpdateScreen())),
                ),
              ListTile(
                leading: const Icon(Icons.code_rounded),
                title: const Text('源代码'),
                subtitle: Text(_repoUrl.substring('https://'.length)),
                trailing: const Icon(Icons.open_in_new_rounded),
                onTap: () => _openWeb(context, _repoUrl),
              ),
              const SectionHeader('文档'),
              for (final d in _docs)
                ListTile(
                  leading: const Icon(Icons.article_outlined),
                  title: Text(d.title),
                  subtitle: Text(d.summary),
                  onTap: () => _openDoc(context, d.path, d.title),
                ),
              const SectionHeader('作者和许可证'),
              const ListTile(
                leading: Icon(Icons.person_outline_rounded),
                title: Text('shimmerjordan'),
                subtitle: Text('想一起做的，在源代码那边提修改就行'),
              ),
              ListTile(
                leading: const Icon(Icons.balance_rounded),
                title: const Text('CC BY-NC-SA 4.0'),
                subtitle: const Text('可以随意使用和修改，但不能用来赚钱；改过再发布的，要用同样的'
                    '许可证公开。商用请联系作者。'),
                trailing: const Icon(Icons.open_in_new_rounded),
                onTap: () => _openWeb(context,
                    'https://creativecommons.org/licenses/by-nc-sa/4.0/'),
              ),
            ],
          ),
        ),
      );
}

/// 版本号连点 10 下开关调试模式。每点一下都写着点到第几下了，不然不知道有没有点中。
class _Version extends ConsumerStatefulWidget {
  const _Version();
  @override
  ConsumerState<_Version> createState() => _VersionState();
}

class _VersionState extends ConsumerState<_Version> {
  int _taps = 0;
  DateTime _last = DateTime(0);

  void _tap() {
    final now = DateTime.now();
    if (now.difference(_last) > const Duration(seconds: 2)) _taps = 0;
    _last = now;
    setState(() => _taps++);
    if (_taps < 10) return;
    _taps = 0;
    ref
        .read(settingsProvider.notifier)
        .update((s) => s.copyWith(debugMode: !s.debugMode));
  }

  @override
  Widget build(BuildContext context) {
    final debug = ref.watch(settingsProvider.select((s) => s.debugMode));
    return ListTile(
      leading: Icon(Icons.explore_outlined,
          size: 40, color: Theme.of(context).colorScheme.primary),
      title: Text('Explore Journal',
          style: Theme.of(context).textTheme.titleLarge),
      subtitle: Text([
        kAppVersion,
        if (_taps > 0) '$_taps / 10' else if (debug) '调试模式开着',
      ].join(' · ')),
      onTap: _tap,
    );
  }
}

/// 车机上多半没有浏览器：打不开就把网址亮出来，可以拿手机照着打。
Future<void> _openWeb(BuildContext context, String url) async {
  try {
    if (await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication)) {
      return;
    }
  } catch (e) {
    debugPrint('[UI] 打不开 $url: $e');
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('这台设备打不开网页'),
      content: SelectableText('可以用手机访问：\n$url'),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了')),
      ],
    ),
  );
}

Future<void> _openDoc(BuildContext context, String path, String title) async {
  try {
    final body = await DefaultAssetBundle.of(context).loadString(path);
    if (!context.mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => _DocScreen(title: title, body: body, path: path)));
  } catch (e) {
    debugPrint('[UI] 读不到 $path: $e');
    if (context.mounted) {
      await _openWeb(context, '$_repoUrl/blob/main/$path');
    }
  }
}

class _DocScreen extends StatelessWidget {
  const _DocScreen(
      {required this.title, required this.body, required this.path});
  final String title, body, path;

  Future<void> _share(BuildContext context) async {
    try {
      final file = await exportFile(p.basename(path));
      await file.writeAsString(body);
      if (context.mounted) await shareFile(context, file, subject: title);
    } catch (e, st) {
      if (context.mounted) {
        showFailure(context, action: '分享', error: e, stack: st);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tint = theme.colorScheme.surfaceContainerHighest;
    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: [
          IconButton(
            tooltip: '复制全文',
            icon: const Icon(Icons.copy_outlined),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: body));
              if (context.mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('已复制')));
              }
            },
          ),
          if (!kIsWeb)
            IconButton(
              tooltip: '分享',
              icon: const Icon(Icons.ios_share),
              onPressed: () => _share(context),
            ),
        ],
      ),
      body: Scrollbar(
        child: Markdown(
          data: body,
          selectable: true,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          onTapLink: (_, href, __) {
            if (href != null) _openWeb(context, href);
          },
          styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
            code: TextStyle(
                fontFamily: 'monospace', fontSize: 13, backgroundColor: tint),
            codeblockDecoration: BoxDecoration(
                color: tint, borderRadius: BorderRadius.circular(8)),
            codeblockPadding: const EdgeInsets.all(10),
            blockquoteDecoration: BoxDecoration(
              color: tint,
              border: Border(
                  left:
                      BorderSide(color: theme.colorScheme.primary, width: 3)),
            ),
            h1: theme.textTheme.titleLarge,
            h2: theme.textTheme.titleMedium,
            h3: theme.textTheme.titleSmall,
          ),
        ),
      ),
    );
  }
}
