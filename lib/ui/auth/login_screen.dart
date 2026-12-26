import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/vault/admin_config_client.dart';
import '../../services/vault/auth_controller.dart';
import '../../services/vault/config_sync_controller.dart';
import '../common/failure.dart';

/// Pre-flight check on what the user typed, or null when it's worth sending.
///
/// The login bucket is 10 requests per minute for the whole console, so an empty
/// password or a typo'd address must not spend one: a few blank submits and the
/// user is rate-limited out of their own server. The browser talks to the server
/// that sent it this page, so only a phone pushing its config has an address to
/// check ([needsServer]).
///
/// Pure and top-level so it can be tested without a widget tree.
String? validateLoginInput({
  required bool needsServer,
  required String server,
  required String username,
  required String password,
}) {
  if (needsServer) {
    if (server.trim().isEmpty) {
      return '请填写服务器地址，例如 http://192.168.1.9:48080';
    }
    try {
      ConfigSyncController.normalizeServerUrl(server);
    } on ArgumentError catch (e) {
      return e.message?.toString() ?? '服务器地址无效';
    }
  }
  if (username.trim().isEmpty) return '请填写用户名';
  if (password.isEmpty) return '请填写密码';
  return null;
}

/// The one line shown under the login form for a failed attempt.
///
/// Pure and top-level so the exact strings a user reads are pinned by tests
/// rather than discovered in production.
String humanizeLoginError(Object e) {
  // The server answers "no such user" and "wrong password" identically on
  // purpose, so neither may this.
  if (e is AdminAuthException) return '用户名或密码错误';
  if (e is AdminConfigException) {
    // 429 is the one status a login screen must phrase itself. The bucket is
    // 10/min, so trying three passwords hits it — and a bare "rate limited"
    // reads as "try again", which is exactly what keeps the bucket full.
    if (e.statusCode == 429) {
      return '登录过于频繁，请 ${e.retryAfterSeconds ?? 60} 秒后再试'
          '（服务端每分钟只接受 10 次登录）';
    }
    return e.message;
  }
  if (e is ArgumentError) return e.message?.toString() ?? '输入有误';
  return failureMessage('登录', e);
}

/// 网页版的登录页。账号是服务端唯一的那个管理员，由服务端核对，发回一个登录记录。
/// 手机上没有这一页：那边在「同步与备份 → 高级 → 网页版」里登录。
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _username = TextEditingController(text: 'admin');
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final wrong = validateLoginInput(
      needsServer: false,
      server: '',
      username: _username.text,
      password: _password.text,
    );
    setState(() {
      _error = wrong;
      _busy = wrong == null;
    });
    if (wrong != null) return;
    try {
      // 登录好了由路由带去首页；还在用默认密码的提醒在页面外壳上。
      await ref.read(authControllerProvider).login(
          username: _username.text.trim(), password: _password.text);
    } catch (e) {
      if (mounted) setState(() => _error = humanizeLoginError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 372),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Icon(Icons.travel_explore, size: 56),
                const SizedBox(height: 12),
                Text('Explore Journal · 回忆',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall),
                const SizedBox(height: 4),
                Text('登录以查看你的足迹',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium),
                const SizedBox(height: 24),
                TextField(
                  controller: _username,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '用户名',
                    prefixIcon: Icon(Icons.person_outline),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _password,
                  obscureText: true,
                  onSubmitted: (_) => _submit(),
                  decoration: const InputDecoration(
                    labelText: '密码',
                    prefixIcon: Icon(Icons.lock_outline),
                  ),
                ),
                if (_error case final error?) ...[
                  const SizedBox(height: 12),
                  Text(error, style: TextStyle(color: theme.colorScheme.error)),
                ],
                const SizedBox(height: 20),
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: _busy ? null : _submit,
                  child: Text(_busy ? '正在登录…' : '登录'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
