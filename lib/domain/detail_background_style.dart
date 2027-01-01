/// 播放详情页的背景样式。
///
/// 持久化到 SharedPreferences 时用枚举名（`solid` / `blur` / `fluid`），
/// 未知值回退到默认的 [fluid]。
enum DetailBackgroundStyle {
  /// 封面主色压暗后的纯色底。
  solid,

  /// 封面预烘焙的渐进高斯模糊纹理。
  blur,

  /// 实时渲染的动态流体封面。
  fluid;

  static DetailBackgroundStyle fromString(String? value) {
    for (final style in values) {
      if (style.name == value) return style;
    }
    return DetailBackgroundStyle.fluid;
  }
}
