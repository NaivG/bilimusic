import 'package:flutter/material.dart';

import 'package:bilimusic/features/player/widgets/playback_buttons.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';

/// 播放详情页底部的三<s>兄贵</s>按钮操作条：同步 / 定时 / 歌词（或标记）。
///
/// [bookmarkMode] 为 true 时长音频接管：[onToggleLyrics] 换成 [onBookmarkTap] /
/// [onBookmarkLongPress]，第三格右上角挂一个数量角标。
class NowPlayingActionBar extends StatelessWidget {
  static const double _buttonSize = 48;
  static const double _iconSize = 26;

  final bool lyricsActive;
  final VoidCallback onSync;
  final VoidCallback onTimer;
  final VoidCallback onToggleLyrics;

  /// 长音频：第三格换成「标记」。
  final bool bookmarkMode;

  /// 单击立刻落点；长按打开备注弹层。
  final VoidCallback? onBookmarkTap;
  final VoidCallback? onBookmarkLongPress;

  /// 角标数量；0 不显示。
  final int bookmarkCount;

  const NowPlayingActionBar({
    super.key,
    required this.lyricsActive,
    required this.onSync,
    required this.onTimer,
    required this.onToggleLyrics,
    this.bookmarkMode = false,
    this.onBookmarkTap,
    this.onBookmarkLongPress,
    this.bookmarkCount = 0,
  });

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 380),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          PlaybackControlButton(
            icon: Icons.cast_rounded,
            size: _buttonSize,
            iconSize: _iconSize,
            iconColor: Colors.white.withValues(alpha: 0.7),
            semanticLabel: '同步',
            onTap: onSync,
          ),
          PlaybackControlButton(
            icon: Icons.timer_outlined,
            size: _buttonSize,
            iconSize: _iconSize,
            iconColor: Colors.white.withValues(alpha: 0.7),
            semanticLabel: '定时',
            onTap: onTimer,
          ),
          if (bookmarkMode)
            _BookmarkButton(
              count: bookmarkCount,
              active: bookmarkCount > 0,
              onTap: onBookmarkTap,
              onLongPress: onBookmarkLongPress,
            )
          else
            PlaybackControlButton(
              icon: lyricsActive ? Icons.lyrics : Icons.lyrics_outlined,
              size: _buttonSize,
              iconSize: _iconSize,
              iconColor: lyricsActive
                  ? Colors.white
                  : Colors.white.withValues(alpha: 0.7),
              semanticLabel: '歌词',
              onTap: onToggleLyrics,
            ),
        ],
      ),
    );
  }
}

/// 标记键：书签图标 + 右上角数量角标（>9 显示 9+）。
class _BookmarkButton extends StatelessWidget {
  const _BookmarkButton({
    required this.count,
    required this.active,
    this.onTap,
    this.onLongPress,
  });

  final int count;
  final bool active;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final color = active ? Colors.white : Colors.white.withValues(alpha: 0.7);
    return SizedBox(
      width: NowPlayingActionBar._buttonSize,
      height: NowPlayingActionBar._buttonSize,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: PlaybackControlButton(
              icon: active
                  ? Icons.bookmark_rounded
                  : Icons.bookmark_border_rounded,
              size: NowPlayingActionBar._buttonSize,
              iconSize: NowPlayingActionBar._iconSize,
              iconColor: color,
              semanticLabel: count > 0 ? '标记，已有 $count 个' : '标记',
              onTap: onTap,
            ),
          ),
          // 长按只能挂在按钮外层：PlaybackControlButton 内部只接了 onTap。
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onLongPress: onLongPress,
            ),
          ),
          if (count > 0)
            Positioned(
              top: 4,
              right: 2,
              child: IgnorePointer(
                child: Container(
                  constraints: const BoxConstraints(minWidth: 15),
                  height: 15,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  decoration: BoxDecoration(
                    color: BmColors.markerGold,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    count > 9 ? '9+' : '$count',
                    style: const TextStyle(
                      fontSize: 9.5,
                      height: 1,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF1A1206),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
