import 'package:flutter/material.dart';

import '../common/pixel.dart';

/// 一个数字，底下写着它是什么。几个并排，把一行平分。
class Figure extends StatelessWidget {
  const Figure(this.value, this.label, {super.key, this.color, this.soft});

  final Object value;
  final String label;

  /// 数字和说明的颜色，不给就用主题里的。
  final Color? color, soft;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$value',
              style: PixelText.headline.copyWith(color: color ?? cs.onSurface)),
          Text(label,
              style:
                  TextStyle(fontSize: 12, color: soft ?? cs.onSurfaceVariant)),
        ],
      ),
    );
  }
}
