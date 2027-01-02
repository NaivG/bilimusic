import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import 'package:bilimusic/domain/bili_image.dart';

/// 详情页使用的封面。尺寸 / 圆角 / 阴影强度都是参数，供 hero 动画插值。
class NowPlayingCoverArtwork extends StatelessWidget {
  final String coverUrl;
  final Color? dominantColor;
  final double size;
  final double borderRadius;
  final double shadowStrength;

  const NowPlayingCoverArtwork({
    super.key,
    required this.coverUrl,
    required this.size,
    required this.borderRadius,
    required this.shadowStrength,
    this.dominantColor,
  });

  @override
  Widget build(BuildContext context) {
    final strength = shadowStrength.clamp(0.0, 1.0);
    final shadowColor = dominantColor ?? Colors.pink;

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(borderRadius),
        boxShadow: strength <= 0
            ? null
            : [
                BoxShadow(
                  color: shadowColor.withValues(alpha: 0.32 * strength),
                  blurRadius: 12 * strength,
                  offset: Offset(0, 4 * strength),
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.28 * strength),
                  blurRadius: 10 * strength,
                  offset: Offset(0, 3 * strength),
                ),
              ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: _buildCoverImage(),
      ),
    );
  }

  Widget _buildCoverImage() {
    if (coverUrl.isEmpty) {
      return _buildPlaceholder();
    }

    return CachedNetworkImage(
      imageUrl: biliSquareUrl(coverUrl, 640),
      memCacheWidth: 640,
      fit: BoxFit.cover,
      placeholder: (context, url) => _buildPlaceholder(),
      errorWidget: (context, url, error) => _buildPlaceholder(),
    );
  }

  Widget _buildPlaceholder() {
    return Container(
      color: Colors.grey[800],
      alignment: Alignment.center,
      child: Icon(
        Icons.music_note,
        color: Colors.white.withValues(alpha: 0.5),
        size: size * 0.4,
      ),
    );
  }
}
