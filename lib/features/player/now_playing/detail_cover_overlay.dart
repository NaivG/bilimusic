import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/features/player/now_playing/color_extractor.dart';
import 'package:bilimusic/features/player/now_playing/cover_artwork.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/shared/theme/app_tokens.dart';

/// 迷你封面 → 详情页大封面的实时形变层。
///
/// 进度直接取手势 / 收尾动画的 [progress]：矩形、圆角、阴影随拖动同步变化，
/// 图片复用详情页的 [NowPlayingCoverArtwork]。
class DetailCoverOverlay extends ConsumerWidget {
  const DetailCoverOverlay({
    super.key,
    required this.progress,
    required this.from,
    required this.to,
    this.fromRadius,
  });

  final Animation<double> progress;
  final Rect from;
  final Rect to;

  /// 入口封面的初始圆角；为空时取入口封面最短边的一半。
  final double? fromRadius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final music = ref.watch(currentMusicProvider);
    final coverUrl = music?.coverUrl ?? '';
    final dominantColor = ColorExtractor.cachedColorOf(coverUrl);
    final targetRadius = to.width > 300
        ? AppTokens.radiusLg
        : AppTokens.radiusMd;

    return AnimatedBuilder(
      animation: progress,
      builder: (context, _) {
        final t = progress.value.clamp(0.0, 1.0);
        final rect = Rect.lerp(from, to, t)!;
        final startRadius = fromRadius ?? from.shortestSide / 2;
        final radius = lerpDouble(startRadius, targetRadius, t) ?? targetRadius;
        return Positioned.fromRect(
          rect: rect,
          child: IgnorePointer(
            child: NowPlayingCoverArtwork(
              coverUrl: coverUrl,
              dominantColor: dominantColor,
              size: rect.width,
              borderRadius: radius,
              shadowStrength: t,
            ),
          ),
        );
      },
    );
  }
}
