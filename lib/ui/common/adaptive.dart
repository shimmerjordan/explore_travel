import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 屏幕形状判断与弹层的统一入口。
///
/// 手机竖屏、手机横屏、平板、车机横屏共用同一套页面。差别只看「现在这块区域有多宽多高」，
/// 不看设备型号：车机分屏后会变窄，手机横过来会变矮，认型号必错。
extension AdaptiveContext on BuildContext {
  /// 宽到能并排放两栏（左列表右详情、左地图右文字）。
  bool get isWide => MediaQuery.sizeOf(this).width >= 840;

  /// 矮到竖着排的控件放不下，要改横排或可滚动。手机横屏和车机横屏（约 540dp 高）都算。
  bool get isShort => MediaQuery.sizeOf(this).height < 600;
}

/// 宽屏上底部的提示条只占中间一截：铺满一米宽的话，字在最左、按钮在最右，还压住
/// 两边的控件。套在所有页面外面。
class CompactSnackBars extends StatelessWidget {
  const CompactSnackBars({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
          snackBarTheme:
              theme.snackBarTheme.copyWith(width: context.isWide ? 560 : null)),
      child: child,
    );
  }
}

/// 全应用统一的弹层。
///
/// - 竖屏：从底部升起，最高占九成屏。
/// - 又矮又宽（车机横屏）：从右侧滑出、占满高度。底部弹层在 540dp 高的屏上只剩三百来 dp，
///   一弹键盘就什么都看不见；侧边面板还能让左边的地图继续露着。
///
/// 内容默认套一层滚动，永远不会因为屏幕矮而溢出。内容自己带 [ListView] 时传
/// `scrollable: false`，由它自己滚。
Future<T?> showAppSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  String? title,
  bool scrollable = true,
}) {
  if (context.isShort && context.isWide) {
    return showGeneralDialog<T>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.black38,
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (context, _, __) => Align(
        alignment: Alignment.centerRight,
        child: SizedBox(
          width: math.min(480, MediaQuery.sizeOf(context).width * 0.5),
          height: double.infinity,
          child: Material(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            borderRadius:
                const BorderRadius.horizontal(left: Radius.circular(16)),
            clipBehavior: Clip.antiAlias,
            child: SafeArea(
              left: false,
              child: _SheetBody(
                title: title,
                scrollable: scrollable,
                // 侧边面板没有「往下拖就关」的手势，必须给一个看得见的关闭键。
                closable: true,
                fill: true,
                builder: builder,
              ),
            ),
          ),
        ),
      ),
      transitionBuilder: (context, animation, _, child) => SlideTransition(
        position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(
            CurvedAnimation(parent: animation, curve: Curves.easeOutCubic)),
        child: child,
      ),
    );
  }
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: BoxConstraints(
      maxWidth: 640,
      maxHeight: MediaQuery.sizeOf(context).height * 0.9,
    ),
    builder: (context) => SafeArea(
      top: false,
      child: _SheetBody(
        title: title,
        scrollable: scrollable,
        closable: false,
        fill: false,
        builder: builder,
      ),
    ),
  );
}

class _SheetBody extends StatelessWidget {
  const _SheetBody({
    required this.title,
    required this.scrollable,
    required this.closable,
    required this.fill,
    required this.builder,
  });

  final String? title;
  final bool scrollable;
  final bool closable;
  final bool fill;
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) {
    final content = Builder(builder: builder);
    return Padding(
      // 软键盘弹起时整块让上去，正在输入的那一行才看得见。
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: fill ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null || closable)
            Padding(
              padding: EdgeInsets.fromLTRB(16, closable ? 8 : 0, 8, 8),
              child: Row(children: [
                Expanded(
                  child: Text(title ?? '',
                      style: Theme.of(context).textTheme.titleMedium),
                ),
                if (closable)
                  IconButton(
                    tooltip: '关闭',
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
              ]),
            ),
          Flexible(
            fit: fill ? FlexFit.tight : FlexFit.loose,
            child: scrollable ? SingleChildScrollView(child: content) : content,
          ),
        ],
      ),
    );
  }
}
