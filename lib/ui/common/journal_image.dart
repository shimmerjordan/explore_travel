import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/journal_content.dart';
import '../../services/imghost/imghost_service.dart';
import '../../services/media/journal_media_store.dart';

/// 从图床下载过的手账照片，留在磁盘上，下次离线也看得到。
final _downloads = CacheManager(Config(
  'journal_images',
  stalePeriod: const Duration(days: 90),
  maxNrOfCacheObjects: 300,
));

/// 手账里的一张图：在本机、在图床、在只有自己能看的私有仓，或者只在别的设备上，都用它显示。
///
/// 按显示宽度解码，不整张展开：一张 1200 万像素的原图摊开占 48 MB，列表滚过几张就会把地图和
/// 迷雾从图片缓存里挤光。已经传到图床的，本机原图还在就直接用，不去下载。
class JournalImage extends ConsumerStatefulWidget {
  const JournalImage(
    this.src, {
    super.key,
    required this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.zoom = 1,
    this.fallback,
  });

  final String src;

  /// 显示宽度（逻辑像素）。
  final double width;

  /// 不给就按图片自己的比例，[width] 只是上限。
  final double? height;
  final BoxFit fit;

  /// 会被放大看的，多解码几倍免得糊。
  final double zoom;

  /// 显示不出来时用什么代替，默认是一块写明原因的底色。
  final Widget? fallback;

  @override
  ConsumerState<JournalImage> createState() => _JournalImageState();
}

class _JournalImageState extends ConsumerState<JournalImage> {
  ImageProvider? _image;
  String? _missing;

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void didUpdateWidget(JournalImage old) {
    super.didUpdateWidget(old);
    if (old.src == widget.src) return;
    _image = _missing = null;
    _find();
  }

  Future<void> _find() async {
    final src = widget.src;
    final remote = isRemoteImage(src);
    if (!kIsWeb && !remote && File(src).existsSync()) {
      // 最常见的情况当场就能定，列表来回滚、图钉重建时不会先闪一下空白。
      _image = FileImage(File(src));
      return;
    }
    final file = remote
        ? await ref.read(uploadQueueProvider).localCopyOf(src)
        : await JournalMediaStore.find(src);
    if (!mounted || src != widget.src) return;
    setState(() {
      if (file != null) {
        _image = FileImage(File(file));
      } else if (!remote) {
        _missing = '原图在另一台设备';
      } else if (privateImageUrl(src) case final url?) {
        final token = ref.read(settingsProvider).githubPrivatePat ?? '';
        if (token.isEmpty) {
          _missing = '这台设备还没设置私有图床';
          return;
        }
        _image = _online(url, headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/vnd.github.raw+json',
        });
      } else {
        _image = _online(src);
      }
    });
  }

  /// 网页端交给浏览器自己缓存。
  ImageProvider _online(String url, {Map<String, String>? headers}) => kIsWeb
      ? NetworkImage(url, headers: headers)
      : CachedNetworkImageProvider(url,
          cacheKey: widget.src, cacheManager: _downloads, headers: headers);

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (_missing case final why?) return _instead(why);
    if (image == null) {
      return SizedBox(width: widget.width, height: widget.height);
    }
    // 铺满方框会裁掉两边，只按框宽解码，横着拍的照片会糊。
    final crop = widget.fit == BoxFit.cover ? 4 / 3 : 1;
    final pixels = widget.width *
        MediaQuery.devicePixelRatioOf(context) *
        widget.zoom *
        crop;
    return Image(
      image: ResizeImage(image, width: pixels.ceil()),
      width: widget.height == null ? null : widget.width,
      height: widget.height,
      fit: widget.fit,
      gaplessPlayback: true,
      semanticLabel: '照片',
      loadingBuilder: (_, child, progress) => progress == null
          ? child
          : SizedBox(
              width: widget.width,
              height: widget.height ?? 120,
              child: const Center(
                child: SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
      errorBuilder: (_, e, __) {
        debugPrint('[JournalImage] 显示不出来：$e');
        return _instead(isRemoteImage(widget.src) ? '没加载出来' : '这张照片打不开');
      },
    );
  }

  Widget _instead(String why) {
    if (widget.fallback case final w?) return w;
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      label: why,
      excludeSemantics: true,
      child: Container(
        width: widget.width,
        height: widget.height ?? 80,
        color: cs.surfaceContainerHighest,
        alignment: Alignment.center,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.image_not_supported_outlined, color: cs.onSurfaceVariant),
          // 小格子里放不下字，读屏仍然听得到原因。
          if (widget.width >= 140)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(why,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ),
        ]),
      ),
    );
  }
}
