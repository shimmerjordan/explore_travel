import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart' show ImageSource;
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../services/geo/track_interpolator.dart';
import '../../services/imghost/upload_queue.dart';
import '../../services/media/exif_service.dart';
import '../../services/media/journal_media_store.dart';
import '../common/failure.dart';
import '../common/progress.dart';
import 'pick_photos.dart';

/// 选一批照片，每张建一篇手账。
Future<void> journalsFromPhotos(BuildContext context, WidgetRef ref) async {
  final db = ref.read(dbProvider);
  final uploads = ref.read(uploadQueueProvider);
  final location = ref.read(locationServiceProvider);
  final refresh = ref.read(journalRefreshProvider.notifier);
  final layer = ref.read(effectiveActiveLayerIdProvider);

  final photos = await pickPhotos(context, ImageSource.gallery, many: true);
  if (photos.isEmpty || !context.mounted) return;
  String? result;
  try {
    result = await withProgress(
      context,
      '正在建手账',
      (report) => createJournals(photos,
          db: db,
          uploads: uploads,
          layer: layer,
          report: report,
          here: () async {
            final fix = await location.currentOnce();
            return fix == null ? null : (lat: fix.latitude, lng: fix.longitude);
          }),
    );
  } catch (e, st) {
    if (context.mounted) {
      showFailure(context, action: '从照片新建', error: e, stack: st);
    }
  }
  // 中途失败时，前面几篇也已经建好了。
  refresh.state++;
  if (result != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(result), duration: const Duration(seconds: 8)));
  }
}

/// 标题先用拍摄时间。位置依次取：照片里记的、拍摄那会儿的轨迹、[here]（此刻所在，整批只问
/// 一次）；都没有就不建。返回给用户看的结果。
@visibleForTesting
Future<String> createJournals(
  List<String> photos, {
  required AppDb db,
  required UploadQueue uploads,
  required int layer,
  required Future<({double lat, double lng})?> Function() here,
  void Function(int done, int total)? report,
}) async {
  late final Future<({double lat, double lng})?> now = here();
  var guessed = 0, atHere = 0, nowhere = 0;
  for (final (i, path) in photos.indexed) {
    report?.call(i, photos.length);
    final meta = await ExifService.read(path);
    var at = meta.place;
    if (at == null && meta.time != null) {
      final guess = await TrackInterpolator.positionAt(db, meta.time!);
      if (guess != null) {
        at = (lat: guess.lat, lng: guess.lng);
        guessed++;
      }
    }
    if (at == null) {
      at = await now;
      at == null ? nowhere++ : atHere++;
    }
    if (at == null) continue;
    final time = meta.time ?? await File(path).lastModified();
    final id = await db.insertJournal(JournalEntriesCompanion.insert(
      time: time,
      lat: at.lat,
      lng: at.lng,
      title: DateFormat('yyyy-MM-dd HH:mm').format(time),
      mediaPaths: Value(await JournalMediaStore.persist(path)),
      layerId: layer,
    ));
    final entry = await db.journalById(id);
    if (entry != null) await uploads.enqueue(entry);
  }
  return [
    '新建了 ${photos.length - nowhere} 篇手账',
    if (guessed > 0) '$guessed 张的位置由当时的轨迹推算',
    if (atHere > 0) '$atHere 张没记位置，用了你现在的位置',
    if (nowhere > 0) '$nowhere 张不知道在哪拍的，没有建',
  ].join('。');
}
