import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/prefs.dart';
import '../../services/vault/admin_config_client.dart' show AdminAuthException;
import '../../services/vault/auth_controller.dart'
    show defaultPasswordWarningProvider, kConsoleLogoutNotNotifiedNotice;
import '../../services/vault/config_sync_controller.dart'
    show ConfigSyncController;
import '../auth/login_screen.dart' show humanizeLoginError, validateLoginInput;
import '../common/failure.dart';
import '../common/section_header.dart';
import 'backup_task.dart' show PasswordField;

/// 「网页版」：把这台设备的同步配置推到自己搭的网页服务，浏览器打开就能只读查看足迹。
/// 登录、推送、退出都在这里。
class ConsolePushSection extends ConsumerStatefulWidget {
  const ConsolePushSection({super.key});

  @override
  ConsumerState<ConsolePushSection> createState() => _ConsolePushSectionState();
}

class _ConsolePushSectionState extends ConsumerState<ConsolePushSection> {
  final _server = TextEditingController();
  final _username = TextEditingController(text: 'admin');

  /// 只在这个框里，不存盘、不写日志：服务器上那份配置就是用它加密的，密文旁边放着钥匙
  /// 等于没锁。
  final _password = TextEditingController();

  bool _busy = false;
  String? _message;
  bool _failed = false;

  /// 推送时服务器说登录过期了。
  bool _expired = false;
  DateTime? _pushedAt;

  @override
  void initState() {
    super.initState();
    _server
      ..text = ref.read(settingsProvider).nasServerUrl ?? ''
      ..addListener(_onServerEdited);
    // 冷启动直接进这页时设置还没读完，读到了再填；已经在打字的不去动它。
    ref.listenManual<AppSettings>(settingsProvider, (_, next) {
      final url = next.nasServerUrl ?? '';
      if (url.isNotEmpty && _server.text.isEmpty) _server.text = url;
    });
  }

  @override
  void dispose() {
    _server.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  /// 按钮上写什么跟着地址走；「已推送」说的是改之前那台服务器，地址一动就撤掉。
  void _onServerEdited() => setState(() {
        if (!_failed) _message = null;
      });

  void _say(String message, {bool failed = false}) => setState(() {
        _message = message;
        _failed = failed;
      });

  /// 推送当前配置，[login] 为真时先登录。
  Future<void> _push({required bool login}) async {
    // 按钮变灰要等下一帧，这之前的第二下也会进来：多花一次登录（每分钟只有十次），
    // 还会传两遍。
    if (_busy) return;
    if (login) {
      final wrong = validateLoginInput(
        needsServer: true,
        server: _server.text,
        username: _username.text,
        password: _password.text,
      );
      if (wrong != null) return _say(wrong, failed: true);
    }
    setState(() {
      _busy = true;
      _message = null;
      _failed = false;
      _expired = false;
    });
    final sync = ref.read(configSyncControllerProvider);
    final settings = ref.read(settingsProvider.notifier);
    // 登录途中离开这一页，登录照样会成功，那句「还在用默认密码」也得记下来；那时已经
    // 不能再问 ref 要了，先拿在手里。
    final warn = ref.read(defaultPasswordWarningProvider.notifier);
    var loggedIn = !login;
    try {
      if (login) {
        final url = ConfigSyncController.normalizeServerUrl(_server.text);
        warn.state = await sync.login(
          serverUrl: url,
          username: _username.text.trim(),
          password: _password.text,
        );
        loggedIn = true;
        await settings.update((p) => p.copyWith(nasServerUrl: url));
        if (!mounted) return;
      }
      // 点了就一定要传：不强制的话，「和上次一样」会被跳过，看着却像传成功了。
      if (!await sync.pushNow(force: true)) {
        if (mounted) _say('还没有登录，配置没有推送', failed: true);
        return;
      }
      if (!mounted) return;
      // 用完就清掉。只在全部成功后清：推送时登录过期了，重试还要用它。
      _password.clear();
      _pushedAt = DateTime.now();
      _say('已推送，浏览器里刷新一下就能看到');
    } catch (e) {
      debugPrint('[UI] 推送网页配置: $e');
      if (!mounted) return;
      // 登录时说没有权限是密码错了，推送时说没有权限是登录过期了。
      _expired = e is AdminAuthException && loggedIn;
      _say(
          _expired ? '登录过期了，配置没有推送。填好密码再试一次' : humanizeLoginError(e),
          failed: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _logout() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    final warn = ref.read(defaultPasswordWarningProvider.notifier);
    try {
      final outcome = await ref.read(configSyncControllerProvider).logout();
      if (!mounted) return;
      _say(outcome.serverNotified ? '已退出' : kConsoleLogoutNotNotifiedNotice,
          failed: !outcome.serverNotified);
    } catch (e) {
      if (!mounted) return;
      _say('已在本机退出，但登录记录没有删干净：${describeFailure(e) ?? '原因不明'}',
          failed: true);
    } finally {
      // 登录信息最先就丢掉了，后面出什么岔子都算退出了。
      warn.state = false;
      if (mounted) {
        _password.clear();
        setState(() {
          _busy = false;
          _expired = false;
          _pushedAt = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sync = ref.watch(configSyncControllerProvider);
    // 一次登录只属于一台服务器。拿它自己记着的地址比，不能拿设置里存的比：恢复备份会把
    // 设置里的换成别的设备的，那样就会把密钥推去错的地方。
    final session = sync.sessionBaseUrl;
    final moved = sync.isLoggedIn &&
        session != null &&
        _server.text.trim().isNotEmpty &&
        !_sameServer(_server.text, session);
    final login = !sync.isLoggedIn || moved;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('网页版'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text('把云同步、图床和 AI 的配置推到自己搭的网页服务，浏览器打开就能看足迹，只能看不能改。',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant)),
        ),
        _field(_server, '服务器地址',
            hint: 'http://192.168.1.9:48080', keyboard: TextInputType.url),
        _field(_username, '用户名'),
        Padding(
          padding: _around,
          child: PasswordField(_password,
              label: '密码',
              helper: '不会存在这台设备上',
              onSubmitted: (_) => _push(login: login)),
        ),
        ListTile(
          leading: _busy
              ? const SizedBox.square(
                  dimension: 24,
                  child: CircularProgressIndicator(strokeWidth: 2.4))
              : Icon(login ? Icons.login_rounded : Icons.cloud_upload_rounded),
          title: Text(_expired
              ? '重新登录并推送'
              : login
                  ? '登录并推送当前配置'
                  : '推送当前配置'),
          subtitle: Text(moved
              ? '服务器地址改过了，要重新登录'
              : login
                  ? '这台设备上没设过的，会先用服务器上存的补齐'
                  : _pushedAt == null
                      ? '已登录'
                      : '已登录 · 上次推送 ${TimeOfDay.fromDateTime(_pushedAt!).format(context)}'),
          enabled: !_busy,
          onTap: () => _push(login: login),
        ),
        if (sync.isLoggedIn)
          ListTile(
            leading: const Icon(Icons.logout_rounded),
            title: const Text('退出登录'),
            enabled: !_busy,
            onTap: _logout,
          ),
        if (_message != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(_message!,
                style:
                    TextStyle(color: _failed ? cs.error : cs.onSurfaceVariant)),
          ),
        if (ref.watch(defaultPasswordWarningProvider))
          Container(
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.errorContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '网页服务还在用默认密码，连得上它的人都能读走刚推上去的密钥。'
              '请在浏览器打开 ${session ?? _server.text} 改掉。',
              style: TextStyle(color: cs.onErrorContainer),
            ),
          ),
      ],
    );
  }

  static const _around = EdgeInsets.fromLTRB(16, 6, 16, 6);

  Widget _field(TextEditingController controller, String label,
          {String? hint, TextInputType? keyboard}) =>
      Padding(
        padding: _around,
        child: TextField(
          controller: controller,
          enabled: !_busy,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: keyboard,
          decoration: InputDecoration(
            labelText: label,
            hintText: hint,
            border: const OutlineInputBorder(),
          ),
        ),
      );
}

/// 是不是同一台服务器：协议、主机名不分大小写，末尾有没有斜杠不要紧。
bool _sameServer(String a, String b) {
  (String, String, int, String)? key(String s) {
    final u = Uri.tryParse(s.trim());
    return u == null
        ? null
        : (
            u.scheme.toLowerCase(),
            u.host.toLowerCase(),
            u.port,
            u.path.endsWith('/') ? u.path.substring(0, u.path.length - 1) : u.path
          );
  }

  return key(a) == key(b);
}
