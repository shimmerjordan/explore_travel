import 'package:flutter/material.dart';

import '../common/journal_image.dart';

/// 全屏看照片：左右翻，双指放大。
Future<void> showPhotoGallery(
        BuildContext context, List<String> photos, int index) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => _PhotoGallery(photos, index),
    ));

class _PhotoGallery extends StatefulWidget {
  const _PhotoGallery(this.photos, this.index);

  final List<String> photos;
  final int index;

  @override
  State<_PhotoGallery> createState() => _PhotoGalleryState();
}

class _PhotoGalleryState extends State<_PhotoGallery> {
  late final _pages = PageController(initialPage: widget.index);
  late int _index = widget.index;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final insets = MediaQuery.paddingOf(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(children: [
        PageView.builder(
          controller: _pages,
          itemCount: widget.photos.length,
          onPageChanged: (i) => setState(() => _index = i),
          itemBuilder: (_, i) => InteractiveViewer(
            maxScale: 5,
            child: JournalImage(
              widget.photos[i],
              width: size.width,
              height: size.height,
              fit: BoxFit.contain,
              zoom: 2,
            ),
          ),
        ),
        Positioned(
          top: insets.top + 8,
          left: 8,
          child: IconButton.filled(
            tooltip: '关闭',
            style: IconButton.styleFrom(
                backgroundColor: Colors.black54, foregroundColor: Colors.white),
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
        if (widget.photos.length > 1)
          Positioned(
            bottom: insets.bottom + 16,
            left: 0,
            right: 0,
            child: Center(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Text('${_index + 1} / ${widget.photos.length}',
                      style: const TextStyle(color: Colors.white)),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}
