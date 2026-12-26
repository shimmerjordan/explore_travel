import 'dart:typed_data';

import 'package:explore_journal/services/fog/fog_cells.dart';
import 'package:explore_journal/services/fog/fog_engine.dart';

/// 按世界迷雾的坐标（瓦片 + 瓦片里的第几块）直接摆迷雾。
extension ImportBlocks on FogEngine {
  /// 返回真正新增了格子的块数。
  Future<int> importBlocks({
    required int layerId,
    required List<
            ({
              int tileX,
              int tileY,
              int blockX,
              int blockY,
              Uint8List bitmap
            })>
        blocks,
  }) async {
    final cells = FogCells();
    for (final b in blocks) {
      cells.addBlock(b.tileX * FogCells.tileBlocks + b.blockX,
          b.tileY * FogCells.tileBlocks + b.blockY, b.bitmap);
    }
    return (await mergeCells(cells, layerId)).length;
  }
}
