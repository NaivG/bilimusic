import 'dart:ui' show ImageFilter, lerpDouble;

import 'package:flutter/material.dart';

import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';

/// 展开过渡中，迷你卡片矩形 → 详情页全屏矩形的当前圆角矩形。
///
/// 圆角从入口卡片的圆角一路收到 0，边框与阴影同步淡出。
RRect detailExpansionRRect(
  Rect from,
  Rect to,
  double progress, {
  double? fromRadius,
}) {
  final t = progress.clamp(0.0, 1.0);
  final rect = Rect.lerp(from, to, t)!;
  final startRadius = fromRadius ?? BmTokens.miniPlayerRadius.topLeft.x;
  final radius = lerpDouble(startRadius, 0, t) ?? 0;
  return RRect.fromRectAndRadius(rect, Radius.circular(radius));
}

/// 把全屏布局的详情页裁剪到正在展开的卡片矩形内。
class DetailExpansionFrameClipper extends CustomClipper<RRect> {
  const DetailExpansionFrameClipper(this.rrect);

  final RRect rrect;

  @override
  RRect getClip(Size size) => rrect;

  @override
  bool shouldReclip(covariant DetailExpansionFrameClipper oldClipper) {
    return oldClipper.rrect != rrect;
  }
}

/// Apple Music 式的迷你播放器卡片展开边框。
///
/// 随进度拉伸到整个详情页，圆角收平、描边和阴影淡出。
/// 详情页内容与封面由外壳叠在它上方并同步裁剪。
class DetailExpansionFrame extends StatelessWidget {
  const DetailExpansionFrame({
    super.key,
    required this.progress,
    required this.from,
    required this.to,
    required this.blur,
    this.fromRadius,
  });

  final Animation<double> progress;
  final Rect from;
  final Rect to;

  /// 是否跟随设置的模糊开关（与 [MiniPlayerBar] 的底板一致）。
  final bool blur;

  /// 入口卡片的初始圆角；为空时取迷你播放器胶囊半径。
  final double? fromRadius;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    return AnimatedBuilder(
      animation: progress,
      builder: (context, _) {
        final t = progress.value.clamp(0.0, 1.0);
        final rrect = detailExpansionRRect(from, to, t, fromRadius: fromRadius);
        final borderRadius = BorderRadius.circular(rrect.tlRadiusX);
        final edgeAlpha = (1 - t).clamp(0.0, 1.0);
        // 起点是底板的材质，展开过程中向详情页的深色背景过渡。
        final surface = blur ? colors.chromeRaised : colors.chromeRaisedOpaque;
        final fill = Color.lerp(surface, Colors.black, t)!;

        Widget content = blur
            ? BackdropFilter(
                filter: ImageFilter.blur(
                  sigmaX: BmTokens.chromeBlurSigma,
                  sigmaY: BmTokens.chromeBlurSigma,
                ),
                child: ColoredBox(color: fill),
              )
            : ColoredBox(color: fill);
        content = ClipRRect(borderRadius: borderRadius, child: content);

        return Positioned.fromRect(
          rect: rrect.outerRect,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: borderRadius,
                boxShadow: edgeAlpha <= 0
                    ? null
                    : [
                        BoxShadow(
                          color: colors.shadow.withValues(
                            alpha: colors.shadow.a * edgeAlpha,
                          ),
                          blurRadius: BmTokens.s6,
                          offset: const Offset(0, BmTokens.s2),
                        ),
                      ],
              ),
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: borderRadius,
                  border: edgeAlpha <= 0
                      ? null
                      : Border.all(
                          color: colors.hairline.withValues(
                            alpha: colors.hairline.a * edgeAlpha,
                          ),
                          width: BmTokens.hairlineWidth,
                        ),
                ),
                child: content,
              ),
            ),
          ),
        );
      },
    );
  }
}
