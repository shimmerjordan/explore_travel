// 从 map_screen.dart 拆出（纯搬迁，无行为改动）。
// 手账在地图上的呈现：列表卡、缩略图、图钉。
part of 'map_screen.dart';

class _JournalCard extends StatelessWidget {
  final db_t.JournalEntry entry;
  final double distanceMeters;
  final VoidCallback onTap;
  const _JournalCard({
    required this.entry,
    required this.distanceMeters,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final photo = photoStrip(entry.mediaPaths).firstOrNull;
    final preview = previewUnder(entry.title, entry.richContent);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (photo != null)
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: JournalImage(photo, width: 72, height: 72),
                )
              else
                Container(
                  width: 72,
                  height: 72,
                  color: Theme.of(context)
                      .colorScheme
                      .primary
                      .withValues(alpha: 0.15),
                  child: Center(
                    child: PixelSprite(
                      rows: PixelSprites.book,
                      color: Theme.of(context).colorScheme.primary,
                      cell: 4,
                    ),
                  ),
                ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            entry.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 15, fontWeight: FontWeight.w600),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 2),
                          color: MapChrome.brand.withValues(alpha: 0.2),
                          child: Text(fmtDistance(distanceMeters),
                              style: const TextStyle(
                                  fontSize: 12,
                                  color: MapChrome.brand,
                                  fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    if (preview.isNotEmpty)
                      Text(
                        preview,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.7),
                        ),
                      ),
                    const SizedBox(height: 4),
                    Text(
                      fmtRelativeTime(entry.time),
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.5)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Map pin for a journal entry: a small thumbnail (first media image if any,
/// otherwise an icon) on top of a teardrop tail. Tapped via the enclosing
/// GestureDetector to open the read-only viewer.
class _JournalPin extends StatelessWidget {
  final db_t.JournalEntry entry;
  const _JournalPin({required this.entry});

  @override
  Widget build(BuildContext context) {
    final photo = photoStrip(entry.mediaPaths).firstOrNull;
    final book = Container(
      color: MapChrome.journalPin,
      alignment: Alignment.center,
      child: const Icon(Icons.menu_book_rounded,
          color: MapChrome.onChrome, size: 20),
    );
    // 一颗图钉整体读成一个节点：缩略图、兜底图标、下面那只三角尾巴
    // （_PinTailPainter）都只是画面，标题才是内容。
    return Semantics(
      label: '手账：${entry.title}',
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: MapChrome.markerRing, width: 2),
              boxShadow: [
                BoxShadow(
                    color: Colors.black.withValues(alpha: 0.35), blurRadius: 4),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: photo == null
                ? book
                : JournalImage(photo, width: 40, height: 40, fallback: book),
          ),
          // Tail
          CustomPaint(
            size: const Size(12, 8),
            painter: _PinTailPainter(),
          ),
        ],
      ),
    );
  }
}

class _PinTailPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = MapChrome.markerRing;
    final path = ui.Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
