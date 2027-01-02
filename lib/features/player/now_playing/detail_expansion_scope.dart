import 'package:flutter/widgets.dart';

/// 展开详情页时，外壳向详情页共享的过渡状态。
///
/// 展开期间外壳用一张独立封面层做 cover→cover 形变：
/// - [active] 为 true 时详情页跳过自己的入场动画（封面 / 信息行延迟淡入），
///   由外壳统一用展开进度驱动整页透明度；
/// - [coverHidden] 为 true 时形变封面已经就位，详情页隐藏自己的封面，
///   避免同一位置出现两张封面。
class DetailExpansionScope extends InheritedWidget {
  const DetailExpansionScope({
    super.key,
    required this.active,
    required this.coverHidden,
    required super.child,
  });

  /// 外壳正在驱动详情页展开 / 收起过渡。
  final bool active;

  /// 外壳的形变封面正在接管封面绘制，详情页自己的封面应隐藏。
  final bool coverHidden;

  static DetailExpansionScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<DetailExpansionScope>();
  }

  @override
  bool updateShouldNotify(DetailExpansionScope oldWidget) {
    return active != oldWidget.active || coverHidden != oldWidget.coverHidden;
  }
}

/// 详情页「当前封面」的测量锚点。
class DetailCoverAnchor {
  GlobalKey? currentKey;
}
