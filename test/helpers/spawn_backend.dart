// Shared helper: spawn the real `backends/` node server for integration
// tests. Skips cleanly when node isn't installed (CI without node still
// passes the rest of the suite).
import 'dart:io';

class SpawnedBackend {
  final Process process;
  final int port;
  final Directory dataDir;
  SpawnedBackend(this.process, this.port, this.dataDir);

  String get baseUrl => 'http://127.0.0.1:$port';

  Future<void> stop({bool deleteData = true}) async {
    process.kill(ProcessSignal.sigterm);
    await process.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      return -1;
    });
    if (deleteData) {
      try {
        await dataDir.delete(recursive: true);
      } catch (_) {}
    }
  }
}

Future<bool> hasNode() async {
  try {
    final r = await Process.run('node', ['--version']);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Start the backend on a free port. [port]/[dataDir] pin them instead
/// (used by restart tests that must resume the same state).
Future<SpawnedBackend> spawnBackend({
  int? port,
  Directory? dataDir,
  Map<String, String> env = const {},
}) async {
  final dir =
      dataDir ?? await Directory.systemTemp.createTemp('ej-backend-test-');
  // 空闲端口问完到 node 绑上之间，别的测试进程可能抢先占走：那时 node 会马上退出，
  // 换一个端口再来。指定了端口的重启测试不换，只重试。
  for (var attempt = 0; attempt < 5; attempt++) {
    final p = port ?? await _freePort();
    final proc = await Process.start(
      'node',
      ['backends/server/server.js'],
      environment: {
        'PORT': '$p',
        'HOST': '127.0.0.1',
        'DATA_DIR': dir.path,
        'LOG_LEVEL': 'error',
        ...env,
      },
    );
    var exited = false;
    proc.exitCode.then((_) => exited = true);
    if (await _healthy(p, () => exited)) return SpawnedBackend(proc, p, dir);
    proc.kill(ProcessSignal.sigkill);
    await proc.exitCode;
  }
  throw StateError('backend did not start');
}

Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

/// 等到 `/healthz` 应答。机器忙时 node 起得慢，给足 20 秒。
Future<bool> _healthy(int port, bool Function() exited) async {
  final client = HttpClient();
  final waited = Stopwatch()..start();
  try {
    while (!exited() && waited.elapsed < const Duration(seconds: 20)) {
      try {
        final req =
            await client.getUrl(Uri.parse('http://127.0.0.1:$port/healthz'));
        final resp = await req.close();
        await resp.drain<void>();
        // 端口若被别人占着，应答的就不是我们起的那个：我们的那个会先退出。
        if (resp.statusCode == 200 && !exited()) return true;
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return false;
  } finally {
    client.close(force: true);
  }
}
