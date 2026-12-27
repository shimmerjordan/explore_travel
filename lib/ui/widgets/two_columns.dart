import 'package:flutter/material.dart';

/// 一页分成两半的设置：窄屏上下接着排，横屏左右并排，不用滚就看得到好几组。
class TwoColumns extends StatelessWidget {
  const TwoColumns(this.first, this.second, {super.key});

  final List<Widget> first, second;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final wide = box.maxWidth >= 900;
          // 不用 ListView：滑出屏幕的会被它拆掉，展开的自己收起来，打了一半的字也没了。
          // 两种排法是同一棵树，也是为了这个：拖一下分屏，填到一半的还在。
          return SingleChildScrollView(
            padding: EdgeInsets.only(
                bottom: 24 + MediaQuery.paddingOf(context).bottom),
            child: Flex(
              direction: wide ? Axis.horizontal : Axis.vertical,
              crossAxisAlignment:
                  wide ? CrossAxisAlignment.start : CrossAxisAlignment.stretch,
              children: [
                for (final column in [first, second])
                  Flexible(
                    flex: wide ? 1 : 0,
                    fit: FlexFit.tight,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: column,
                    ),
                  ),
              ],
            ),
          );
        },
      );
}
