/// 迷你播放器上滑展开详情页的手势逻辑：位移→进度映射与松手判定。
class DetailExpandGesture {
  const DetailExpandGesture({required this.extent});

  /// 由屏幕高度计算拖满进度所需的上移距离。
  factory DetailExpandGesture.forHeight(double height) {
    final raw = height.isFinite ? height * 0.34 : 280.0;
    return DetailExpandGesture(extent: raw.clamp(220.0, 420.0).toDouble());
  }

  /// 上移多少像素对应进度 1。
  final double extent;

  /// 松手时超过这个进度就展开。
  static const double openProgressThreshold = 0.32;

  /// 甩手速度阈值（px/s），与 Sheet 关闭手势保持同一量级。
  static const double flingVelocityThreshold = 700;

  /// 累计纵向位移 [dragY]（向下为正）对应的进度，范围 0..1。
  double progressFor(double dragY) {
    if (extent <= 0) return dragY < 0 ? 1.0 : 0.0;
    return (-dragY / extent).clamp(0.0, 1.0);
  }

  /// 松手时是否展开。
  ///
  /// 向上甩手直接展开、向下甩手直接收起；慢速松手看当前进度是否过半程阈值。
  bool shouldOpen({required double progress, required double velocity}) {
    if (velocity <= -flingVelocityThreshold) return true;
    if (velocity >= flingVelocityThreshold) return false;
    return progress >= openProgressThreshold;
  }
}
