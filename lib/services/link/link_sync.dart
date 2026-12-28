import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../ui/common/format.dart' show fmtCount;
import '../backup/backup_service.dart';
import '../device/shared_settings.dart';
import '../media/journal_media_store.dart';
import '../sync/onedrive_sync_engine.dart' show syncEngineProvider;
import '../sync/sync_net.dart' show throwIfCancelled;
import 'link_auth.dart' show LinkKind, LinkName;
import 'link_desk.dart';
import 'link_line.dart';
import 'link_settings.dart';
import 'link_storage.dart';
import 'link_wire.dart' show kMaxLinkBody;

/// 和对方同步什么。
class LinkPlan {
  const LinkPlan({
    this.data = true,
    this.photos = true,
    this.groups = const {},
    this.winner = LinkWinner.newer,
  });

  /// 足迹、手账、图层这些。
  final bool data;

  /// 手账里没传图床的照片。
  final bool photos;

  /// 哪几组设置，和两边不一样时听谁的。
  final Set<SharedGroup> groups;
  final LinkWinner winner;

  bool get isEmpty => !data && !photos && groups.isEmpty;
}

/// 同步完两边各多了什么。
class LinkResult {
  LinkResult([this.kind = LinkKind.car]);
  final LinkKind kind;

  /// 模块 → 几条。
  final toPhone = <String, int>{}, toCar = <String, int>{};

  /// 换过的设置。
  final phoneGroups = <SharedGroup>{}, carGroups = <SharedGroup>{};
  int photosSent = 0, photosGot = 0;

  /// 有一部分没成，要告诉用户的。
  final notes = <String>{};

  bool get nothingNew =>
      _count(toPhone) == null &&
      _count(toCar) == null &&
      phoneGroups.isEmpty &&
      carGroups.isEmpty &&
      photosSent + photosGot == 0;

  /// 一件事一行。
  List<String> get lines => [
        if (nothingNew && notes.isEmpty) '两边本来就一样',
        for (final (who, got, groups, photos) in [
          (kind.here, toPhone, phoneGroups, photosGot),
          (kind.there, toCar, carGroups, photosSent),
        ])
          if ([
            if (_count(got) case final n?) n,
            if (photos > 0) '照片 $photos 张',
            if (groups.isNotEmpty) '设置（${groups.map((g) => g.label).join('、')}）',
          ]
              case final what when what.isNotEmpty)
            '$who更新了 ${what.join('、')}',
        ...notes,
      ];

  static String? _count(Map<String, int> got) {
    final parts = [
      for (final MapEntry(:key, :value) in BackupService.moduleLabels.entries)
        if (!_quiet.contains(key) && (got[key] ?? 0) > 0)
          '$value ${fmtCount(got[key]!)} 条',
    ];
    return parts.isEmpty ? null : parts.join('、');
  }

  /// 应用自己记的账，用户没见过这些东西。
  static const _quiet = {'imghost_uploads', 'geocode_cache', 'learned_regions'};
}

/// 手机一方：和车机、另一台手机同步一次。每一步都能断了重来，重来时已经一样的不再传。
///
///   1. 设置：两边各自按项并，见 [LinkSettings]；
///   2. 车机把自己的内容摆进中转文件夹；手机当它是云端，双向同步一次；车机再把手机放进去的
///      收走；
///   3. 照片：哪边缺就从另一边拿。
class LinkSync {
  LinkSync(this._ref, this._line, this._car, this._kind,
      {this.mine = false, required this.cancel, required this.onStep});

  final Ref _ref;
  final LinkLine _line;
  final LinkName _car;
  final LinkKind _kind;

  /// 对方是自己的另一台手机。
  final bool mine;
  final CancelToken cancel;
  final void Function(LinkStep step) onStep;

  late final _result = LinkResult(_kind);

  /// 两头各叫什么。
  String get _here => _kind.here;
  String get _there => _kind.there;

  /// 整个过程按耗时大致分的份数，和现在这一步占的那一段。
  int _all = 0, _before = 0, _mine = 0;
  static const _settings = 4, _fill = 26, _swap = 45, _take = 17, _photos = 12;

  void _begin(int share, String text) {
    _before += _mine;
    _mine = share;
    throwIfCancelled(cancel);
    _say(text, 0);
  }

  void _say(String text, double at) =>
      onStep((text: text, at: (_before + _mine * at.clamp(0, 1)) / _all));

  Future<LinkResult> run(LinkPlan plan) async {
    _all = (plan.groups.isEmpty ? 0 : _settings) +
        (plan.data ? _fill + _swap + _take : 0) +
        (plan.photos ? _photos : 0);
    try {
      if (plan.groups.isNotEmpty) await _swapSettings(plan);
      if (plan.data) await _swapData();
      if (plan.photos) await _swapPhotos();
    } finally {
      if (_result.toPhone.isNotEmpty || _result.photosGot > 0) {
        contentChanged(_ref);
      }
    }
    await _line.ask('synced', args: {
      'note': _result.lines.join('；'),
      'photos': _result.photosSent > 0,
    });
    return _result;
  }

  Future<void> _swapSettings(LinkPlan plan) async {
    _begin(_settings, '交换设置…');
    final ours = plan.winner == LinkWinner.car
        ? null
        : utf8.encode(jsonEncode(await LinkSettings.pack(_ref, plan.groups,
            identity: mine || _kind == LinkKind.car)));
    final r = await _line.ask('settings',
        args: {
          'groups': [for (final g in plan.groups) g.name],
          'winner': plan.winner.name,
          if (mine) 'mine': true,
        },
        body: ours,
        cancel: cancel);
    _result.carGroups.addAll([
      for (final name in r.head['changed'] as List)
        if (SharedGroup.values.asNameMap()[name] case final g?) g,
    ]);
    final theirs = jsonDecode(utf8.decode(r.body!)) as Map<String, dynamic>;
    _result.phoneGroups.addAll(await LinkSettings.take(
        _ref, theirs, plan.groups,
        replace: plan.winner == LinkWinner.car,
        who: mine ? LinkWho.elder : LinkWho.apart));
    if (plan.winner == LinkWinner.newer &&
        plan.groups.contains(SharedGroup.cloud) &&
        LinkSettings.cloudDiffers(_ref, theirs)) {
      _result.notes.add('两边连的云端不一样，没有动；要换成同一个，用「以一边的设置为准」');
    }
  }

  Future<void> _swapData() async {
    await _relay('fill', _fill, '$_there正在整理它的内容…');

    _begin(_swap, '对照两边的内容…');
    final storage = LinkStorage(_line, _car.id);
    try {
      final r = await _ref.read(syncEngineProvider).syncUp(
          modules: kLinkModules,
          storage: storage,
          cancelToken: cancel,
          onProgress: (done, total, label) =>
              _say(_words(label), done / total));
      _add(_result.toPhone, r.pulled.imported);
      _failed(_here, r.pulled.failed);
      _result.notes.addAll(r.pulled.warnings.map(_words));
    } on StateError catch (e) {
      throw StateError(_words(e.message));
    }

    if (storage.touched) {
      await _relay('take', _take, '$_there正在收下$_here的内容…');
    }
  }

  String _words(String text) => linkWords(text, cloud: _there, here: _here)
      .replaceFirst('下载', '从$_there取来')
      .replaceFirst('上传轨迹', '把轨迹送到$_there')
      .replaceFirst('上传', '送到$_there')
      .replaceFirst(RegExp('^导出'), '整理');

  Future<void> _relay(String what, int share, String text) async {
    _begin(share, text);
    final r = await _line.ask('relay.$what',
        cancel: cancel,
        onStep: (step) => _say(text, (step['at'] as num).toDouble()));
    _add(_result.toCar, {
      for (final MapEntry(:key, :value) in (r.head['got'] as Map).entries)
        '$key': value as int,
    });
    _failed(_there, {for (final m in r.head['failed'] as List) '$m'});
    _result.notes.addAll([for (final n in r.head['notes'] as List) '$n']);
  }

  static void _add(Map<String, int> all, Map<String, int> more) =>
      more.forEach((k, n) => all[k] = (all[k] ?? 0) + n);

  void _failed(String who, Set<String> modules) {
    if (modules.isEmpty) return;
    final names = modules.map((m) => BackupService.moduleLabels[m] ?? m);
    _result.notes.add('$who没能收下${names.join('、')}，再同步一次试试');
  }

  Future<void> _swapPhotos() async {
    _begin(_photos, '看看照片缺哪些…');
    final mine = await _ref.read(backupServiceProvider).localPhotos();
    final r = await _line.ask('photo.look', cancel: cancel);
    final car = jsonDecode(utf8.decode(r.body!)) as Map<String, dynamic>;
    Set<String> names(String key) => {for (final n in car[key] as List) '$n'};
    final send = names('missing').where(mine.here.containsKey).toList(),
        get = names('here').where(mine.missing.contains).toList();
    final total = send.length + get.length;
    var done = 0, skipped = 0;
    void next() => _say('补照片 ${++done}/$total', (done - 1) / total);

    for (final name in send) {
      next();
      final Uint8List bytes;
      try {
        bytes = await File(mine.here[name]!).readAsBytes();
      } on FileSystemException catch (e) {
        debugPrint('[互联] 照片读不出来，没带上: $e');
        skipped++;
        continue;
      }
      if (bytes.length > kMaxLinkBody) {
        skipped++;
        continue;
      }
      await _line.ask('photo.put',
          args: {'name': name}, body: bytes, cancel: cancel);
      _result.photosSent++;
    }
    for (final name in get) {
      next();
      final got = await _line
          .ask('photo.get', args: {'name': name}, cancel: cancel);
      final bytes = got.body;
      if (bytes == null) {
        skipped++;
        continue;
      }
      await JournalMediaStore.restore(name, bytes);
      _result.photosGot++;
    }
    if (skipped > 0) _result.notes.add('有 $skipped 张照片太大或者读不出来，没有带上');
  }
}
