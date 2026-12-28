import 'dart:async';
import 'dart:io';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

QueryExecutor openConnection() {
  // 把数据库所在 isolate 的入口一并带出去，后台任务（`computeWithDatabase`）才能直接连
  // 过去；否则它的每次读写都要经界面 isolate 转手。打不开库时这个 Future 不会完成，
  // 但那时第一条查询已经先报错了。
  final isolate = Completer<Object?>();
  return DatabaseConnection(
    LazyDatabase(() async {
      final dir = await getApplicationSupportDirectory();
      final file = File(p.join(dir.path, 'explore_journal.sqlite'));
      // 预写日志：断电只会丢掉没提交的那一条，库不会坏；每次提交也只落盘一次。
      // 录制服务替界面接待手机时也开着同一个库（见 recorder_link.dart），碰上对方在写就等一等。
      final connection = NativeDatabase.createBackgroundConnection(file,
          setup: (db) => db
            ..execute('PRAGMA busy_timeout = 10000')
            ..execute('PRAGMA journal_mode = WAL'));
      isolate.complete(connection.connectionData);
      return connection.executor;
    }),
    connectionData: isolate.future,
  );
}
