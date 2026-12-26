import 'dart:io';

import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../../services/media/exif_service.dart';
import '../common/failure.dart';

/// 手账选照片、拍照的唯一入口，返回选中的文件（在应用缓存里，要留下的得自己搬走）。
/// 没选、选不了都返回空；选不了时已经告诉用户该怎么办。
Future<List<String>> pickPhotos(
  BuildContext context,
  ImageSource source, {
  bool many = false,
}) async {
  final gallery = source == ImageSource.gallery;
  String? why;
  try {
    if (!kIsWeb && Platform.isAndroid && gallery) {
      // 车机上可能没有相册应用。直接去选，插件会抛错并一直卡在「正在选」，此后拍照、选图全都
      // 没反应，直到杀掉应用。所以先问系统有没有能打开的。
      const album = AndroidIntent(
          action: 'android.intent.action.GET_CONTENT', type: 'image/*');
      if (await album.canResolveActivity() == false) {
        throw PlatformException(code: 'no_available_gallery');
      }
      await ExifService.ensureLocationAccess();
    }
    final picker = ImagePicker();
    final files = many
        ? await picker.pickMultiImage()
        : [await picker.pickImage(source: source)];
    return [for (final f in files) if (f != null) f.path];
  } on PlatformException catch (e) {
    debugPrint('[pickPhotos] $e');
    final what = gallery ? '相册' : '相机';
    why = switch (e.code) {
      'no_available_gallery' ||
      'no_available_camera' =>
        '这台设备上没有$what应用。在手机上添加照片，同步后这里就能看到',
      'camera_access_denied' ||
      'photo_access_denied' =>
        '没有$what权限，去系统设置里打开',
      'already_active' => '上一次还没选完',
      _ => '打不开$what',
    };
  } catch (e, st) {
    if (context.mounted) {
      showFailure(context, action: gallery ? '选照片' : '拍照', error: e, stack: st);
    }
  }
  if (why != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(why), duration: const Duration(seconds: 6)));
  }
  return const [];
}

/// 拍照、选图时本应用可能被系统杀掉腾内存，拍好的那张由系统留着，重新打开后在这里取回。
Future<List<String>> photosLeftBehind() async {
  if (kIsWeb || !Platform.isAndroid) return const [];
  try {
    final lost = await ImagePicker().retrieveLostData();
    return [for (final f in lost.files ?? const <XFile>[]) f.path];
  } catch (e) {
    debugPrint('[pickPhotos] 取不回上次的照片：$e');
    return const [];
  }
}
