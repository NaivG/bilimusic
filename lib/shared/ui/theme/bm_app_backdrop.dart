import 'package:flutter/material.dart';

import 'package:bilimusic/features/settings/logic/app_background_store.dart';

/// 应用级背景层：主题底色打底，有自定义图片时按 cover 铺满并叠自适应遮罩。
///
/// 放在壳层内容之下，标题栏、侧边栏与页面共用同一张图片；没有图片时只画
/// 主题底色，画面与未设置背景时一致。遮罩由图片亮度推导保证文字清晰。
class BmAppBackdrop extends StatelessWidget {
  const BmAppBackdrop({super.key, this.image});

  /// 已保存的自定义背景；为 `null` 时只铺主题底色。
  final AppBackgroundImage? image;

  /// 图片图层；组件测试借此断言是否出现。
  static const Key imageKey = ValueKey<String>('app-background-image');

  /// 自适应遮罩层。
  static const Key scrimKey = ValueKey<String>('app-background-scrim');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final picture = image;
    final background = theme.colorScheme.surface;
    final scrimAlpha = picture == null
        ? 1.0
        : bmAppBackdropScrimAlpha(
            brightness: theme.brightness,
            // 深色主题怕亮尾巴（白字），浅色主题怕暗尾巴（黑字）。
            luminance: theme.brightness == Brightness.dark
                ? picture.highLuminance
                : picture.lowLuminance,
          );
    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 透明图片会透出主题底色，而不是平台视图未定义的透明色。
          ColoredBox(color: background),
          if (picture != null) ...[
            Image(
              key: imageKey,
              image: MemoryImage(picture.bytes),
              fit: BoxFit.cover,
              alignment: Alignment.center,
              filterQuality: FilterQuality.medium,
              gaplessPlayback: true,
              excludeFromSemantics: true,
              errorBuilder: (context, error, stackTrace) =>
                  const SizedBox.shrink(),
            ),
            ColoredBox(
              key: scrimKey,
              color: background.withValues(alpha: scrimAlpha),
            ),
          ],
        ],
      ),
    );
  }
}

/// 遮罩透明度：基础 50%，图片越威胁前景文字就压得越重，最高 90%。
///
/// 深色主题下图片越亮越加重（白字对比不足），浅色主题下图片越暗越加重
/// （黑字对比不足）；上限 90% 保证图片不会完全消失。
double bmAppBackdropScrimAlpha({
  required Brightness brightness,
  required double luminance,
}) {
  final value = luminance.clamp(0.0, 1.0).toDouble();
  final bias = brightness == Brightness.dark ? value : 1 - value;
  return (0.5 + 0.4 * bias).clamp(0.5, 0.9).toDouble();
}
