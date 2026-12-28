import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../app/providers.dart';
import '../../app/recording_controller.dart';
import '../../core/app_version.dart';
import '../backup/backup_service.dart';
import '../device/app_update.dart';
import '../device/device_bridge.dart';
import '../device/device_report.dart' show WindowFacts;
import '../device/shared_settings.dart';
import '../media/journal_media_store.dart';
import '../sync/onedrive_sync_engine.dart';
import 'link_auth.dart' show LinkKind, LinkName, fromOtherSide;
import 'link_line.dart';
import 'link_log.dart';
import 'link_logs.dart';
import 'link_settings.dart';
import 'link_storage.dart';
import 'link_wire.dart' show kMaxLinkBody;

/// 手机和车机互相补齐的内容。设置另有一套规矩，单独走，见 [LinkSettings]。
final kLinkModules = {...BackupService.allModules}..remove('settings');

/// 接待手机的这一头是什么样：界面开着，还是只有录制服务在跑。
class LinkPlace {
  const LinkPlace({this.window, required this.recorder, required this.record});

  /// 窗口多大。没有界面就是空的，那时装不了应用，也开始不了记录。
  final WindowFacts? Function()? window;
  bool get ui => window != null;

  /// 录制近况，没在录返回 null。
  final Future<Map<String, dynamic>?> Function() recorder;

  /// 开始或停止记录，没成返回原因。
  final Future<String?> Function(bool on) record;
}

/// 做到哪一步了：说给人看的一句话，和总共做完了几成。
typedef LinkStep = ({String text, double at});

/// 车机替手机做事的地方。没做成的原因是给手机上的人看的，所以照那边的叫法说，见 [LinkKind]。
class LinkDesk {
  LinkDesk(this._ref, this._place);

  final Ref _ref;
  final LinkPlace _place;

  LinkKind get _kind => LinkKind.of(car: _ref.read(deviceProvider).isCar);
  String get _here => _kind.there;

  /// 手机正在做的事，给这边的界面看。
  final step = ValueNotifier<LinkStep?>(null);

  _Parcel? _parcel;

  /// [onlyPhone] = 只和这一台手机配过对。
  Future<LinkReply> serve(LinkAsk ask, LinkName phone,
      {bool onlyPhone = false}) async {
    if (ask.what.startsWith('file.')) {
      final reply = await serveRelay(ask, await linkRelay());
      if (reply != null) return reply;
    }
    return switch (ask.what) {
      'status' => _ok(await _status()),
      'relay.fill' => _ok(await _relay(ask, fill: true)),
      'relay.take' => _ok(await _relay(ask, fill: false)),
      'settings' => await _settings(ask, onlyPhone),
      'photo.look' => await _lookPhotos(),
      'photo.get' => await _givePhoto(ask.args['name'] as String),
      'photo.put' => _ok(await _keepPhoto(ask)),
      'synced' => _ok(_synced(ask, phone)),
      'logs' => await _logs(phone),
      // 手机自己记不记，不由另一台手机说了算。
      'record' when _kind == LinkKind.car =>
        _ok(await _record(ask.args['on'] == true, phone)),
      'app.take' => _ok(await _takeApp(ask, phone)),
      'app.part' => _ok(await _takePart(ask)),
      _ => throw StateError('$_here上的版本还不会做这件事，先把它更新到最新'),
    };
  }

  static LinkReply _ok(Map<String, Object?> data) => (data: data, body: null);
  static LinkReply _json(Object value) =>
      (data: const {}, body: utf8.encode(jsonEncode(value)));

  Future<Map<String, Object?>> _status() async {
    final info = await DeviceBridge.info();
    final facts = _ref.read(deviceProvider).facts;
    final recorder = await _place.recorder();
    final fix = recorder?['lastFixMs'] as int?;
    return {
      'version': kAppVersion,
      'ui': _place.ui,
      'now': DateTime.now().millisecondsSinceEpoch,
      'recording': recorder != null,
      // 车机的钟可能不准，所以报「多久以前」，不报几点。
      if (fix != null)
        'fixAgoMs': DateTime.now().millisecondsSinceEpoch - fix,
      if (info['freeBytes'] case final int free) 'free': free,
      if (_place.ui && facts.sdk > 0)
        'app': {
          ...await _ref.read(updateProvider.notifier).self(),
          'sdk': facts.sdk,
          'deviceAbis': facts.abis,
        },
    };
  }

  /// 手机说它做到哪儿了；说完了就不再显示。
  void hear(String what, Map<String, dynamic> args) {
    if (what != 'step') return;
    step.value = switch (args) {
      {'text': final String text, 'at': final num at} => (
          text: fromOtherSide(text),
          at: at.toDouble()
        ),
      _ => null,
    };
  }

  // ─── 足迹、手账这些 ─────────────────────────────────────────────────────

  Future<void> _relaying = Future.value();

  /// 断了线、手机说不要了的那一回，停下来要一会儿。手机这时已经连回来接着要了，等它停好再
  /// 开始，不说成「正忙」。
  Future<Map<String, Object?>> _relay(LinkAsk ask, {required bool fill}) {
    final work = _relaying.then((_) => _exchange(ask, fill: fill));
    _relaying = work.then((_) {}, onError: (_) {});
    return work;
  }

  /// [fill] = 把车机的内容摆进中转文件夹；否则是把手机放进来的收走。两样做的是同一件事：和
  /// 那个文件夹双向同步一次。
  Future<Map<String, Object?>> _exchange(LinkAsk ask,
      {required bool fill}) async {
    if (_ref.read(syncGateProvider).busy) {
      throw StateError('$_here正在做别的同步，过一会儿再来');
    }
    if (fill) await _ref.read(recordingControllerProvider).collect();
    final SyncUpResult r;
    try {
      r = await _ref.read(syncEngineProvider).syncUp(
          modules: kLinkModules,
          storage: await linkRelay(),
          cancelToken: ask.cancel,
          onProgress: (done, total, _) => ask.report({'at': done / total}));
    } on StateError catch (e) {
      throw StateError(_words(e.message));
    }
    final got = {
      for (final MapEntry(:key, :value) in r.pulled.imported.entries)
        if (value > 0) key: value,
    };
    if (got.isNotEmpty) contentChanged(_ref);
    return {
      'got': got,
      'failed': r.pulled.failed.toList(),
      'notes': r.pulled.warnings.map(_words).toList(),
    };
  }

  String _words(String text) =>
      linkWords(text, cloud: '中转文件夹里', here: _here);

  // ─── 设置 ───────────────────────────────────────────────────────────────

  Future<LinkReply> _settings(LinkAsk ask, bool onlyPhone) async {
    final groups = {
      for (final name in ask.args['groups'] as List)
        if (SharedGroup.values.asNameMap()[name] case final g?) g,
    };
    final who = switch (_kind) {
      // 配过几台手机时说不准该跟谁，就不动。
      LinkKind.car => onlyPhone ? LinkWho.follow : LinkWho.apart,
      LinkKind.phone =>
        ask.args['mine'] == true ? LinkWho.elder : LinkWho.apart,
    };
    final body = ask.body;
    var changed = const <SharedGroup>{};
    if (body != null) {
      changed = await LinkSettings.take(
          _ref, jsonDecode(utf8.decode(body)) as Map<String, dynamic>, groups,
          replace: ask.args['winner'] == LinkWinner.phone.name, who: who);
    }
    return (
      data: {
        'changed': [for (final g in changed) g.name],
      },
      body: utf8.encode(jsonEncode(await LinkSettings.pack(_ref, groups,
          identity: who == LinkWho.elder))),
    );
  }

  // ─── 照片 ───────────────────────────────────────────────────────────────

  Future<LinkReply> _lookPhotos() async {
    final (:here, :missing) = await _ref.read(backupServiceProvider).localPhotos();
    return _json({'here': here.keys.toList(), 'missing': missing.toList()});
  }

  Future<LinkReply> _givePhoto(String name) async {
    final path = await JournalMediaStore.find(p.basename(name));
    final file = path == null ? null : File(path);
    return (
      data: const <String, Object?>{},
      body: file == null || await file.length() > kMaxLinkBody
          ? null
          : await file.readAsBytes(),
    );
  }

  Future<Map<String, Object?>> _keepPhoto(LinkAsk ask) async {
    await JournalMediaStore.restore(ask.args['name'] as String, ask.body!);
    return const {};
  }

  Map<String, Object?> _synced(LinkAsk ask, LinkName phone) {
    LinkLog.add('和「${phone.name}」同步完：'
        '${fromOtherSide('${ask.args['note']}')}');
    if (ask.args['photos'] == true) contentChanged(_ref);
    return const {};
  }

  // ─── 日志、记录 ─────────────────────────────────────────────────────────

  Future<LinkReply> _logs(LinkName phone) async {
    LinkLog.add('「${phone.name}」拿走了日志');
    return _json(await LinkLogs.gather(_ref.read(deviceProvider),
        recorder: await _place.recorder(), window: _place.window?.call()));
  }

  Future<Map<String, Object?>> _record(bool on, LinkName phone) async {
    LinkLog.add('「${phone.name}」让${on ? '开始' : '停止'}记录');
    if (await _place.record(on) case final why?) throw StateError(why);
    return const {};
  }

  // ─── 安装包 ─────────────────────────────────────────────────────────────

  /// 手机把它装着的那个版本送过来，收完了才回话；内容由 [_takePart] 一块块地收。装还是要在
  /// 车机上点。
  Future<Map<String, Object?>> _takeApp(LinkAsk ask, LinkName phone) async {
    if (!_place.ui) throw StateError('先在$_here上打开 Explore Journal，再来一次');
    if (_ref.read(updateProvider).busy) {
      throw StateError('$_here正在下载更新，等它下完再说');
    }
    final app = ask.args['app'] as Map<String, dynamic>;
    final size = app['size'] as int;
    final updater = _ref.read(updateProvider.notifier);
    final parcel = _parcel = _Parcel();
    unawaited(ask.cancel.whenCancel.then((_) {
      if (!parcel.over.isCompleted) {
        parcel.parts.addError(StateError('和手机断开了'));
      }
    }));
    LinkLog.add('「${phone.name}」送来 ${app['version']} 的安装包');
    try {
      await updater.adopt(releaseFromPhone(app), (file) async {
        final out = await file.open(mode: FileMode.write);
        try {
          var have = 0;
          await for (final part in parcel.parts.stream) {
            await out.writeFrom(part.bytes);
            updater.received(have += part.bytes.length);
            part.kept.complete();
            if (have >= size) break;
          }
          await out.flush();
        } finally {
          await out.close();
        }
      });
    } on StateError catch (e) {
      throw StateError('$_here${e.message}');
    } finally {
      _parcel = null;
      parcel.over.complete();
      unawaited(parcel.parts.close());
    }
    if (_ref.read(updateProvider).step != UpdateStep.ready) throw _short;
    return const {};
  }

  StateError get _short => StateError('$_here没有收完，再发一次');

  Future<Map<String, Object?>> _takePart(LinkAsk ask) async {
    final parcel = _parcel;
    if (parcel == null) throw _short;
    final part = _Part(ask.body!);
    parcel.parts.add(part);
    // 写不进去、断开了，就再没有人来收这一块，不能一直等着。
    await Future.any([part.kept.future, parcel.over.future]);
    if (!part.kept.isCompleted) throw _short;
    return const {};
  }
}

/// 正收着的那一包，[over] = 不管成没成，不再收了。
class _Parcel {
  final parts = StreamController<_Part>();
  final over = Completer<void>();
}

class _Part {
  _Part(this.bytes);
  final Uint8List bytes;
  final kept = Completer<void>();
}

/// 足迹、手账换过了，让地图和各个页面重新读一遍。
void contentChanged(Ref ref) {
  ref.read(journalRefreshProvider.notifier).state++;
  ref.read(fogRefreshProvider.notifier).state++;
  ref.read(visitsRefreshProvider.notifier).state++;
}
