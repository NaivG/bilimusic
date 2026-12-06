import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart'
    show currentIndexProvider;
import 'package:bilimusic/features/player/widgets/long_audio_bookmark_sheet.dart';
import 'package:bilimusic/features/player/widgets/long_audio_timeline.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 横屏右栏：长音频把「歌词区」换成「位置区」。
///
/// 内容顺序：时间轴 → 我的标记 → 简介 → 接下来。
/// 队列是最后一块且可滚，窗口矮的时候先牺牲它。
class LongAudioLandscapeColumn extends ConsumerWidget {
  const LongAudioLandscapeColumn({
    super.key,
    required this.music,
    required this.duration,
    required this.onSeek,
    required this.onOpenQueue,
    required this.nextUp,
    required this.queueLength,
    this.qualityBadge,
    this.trailingTools,
  });

  final Music music;
  final Duration duration;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onOpenQueue;
  final List<Music> nextUp;
  final int queueLength;

  /// 音质徽标（由宿主提供，与竖屏同一个）。
  final Widget? qualityBadge;

  /// 工具条（同步 / 定时 / 标记），放在左栏底部；这里只保留滚动区。
  final Widget? trailingTools;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(longAudioProvider);
    final colors = context.bmColors;

    return Padding(
      padding: const EdgeInsets.only(top: BmTokens.s1 + 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LongAudioTimeline(
            duration: duration,
            onSeek: onSeek,
            centerLabel: qualityBadge,
            readoutFontSize: 44,
            legend: _Legend(
              heardRatio: state.heardRatio,
              bookmarkCount: state.bookmarks.length,
            ),
          ),
          const SizedBox(height: BmTokens.s4 + 2),
          Divider(height: 1, color: colors.hairline),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(top: BmTokens.s4 + 2),
              children: [
                _BookmarkSection(
                  bookmarks: state.bookmarks,
                  onJump: onSeek,
                  onDelete: (id) =>
                      ref.read(longAudioProvider.notifier).deleteBookmark(id),
                  onAdd: () => _addAtCurrent(context, ref),
                ),
                if (music.description.trim().isNotEmpty) ...[
                  const SizedBox(height: BmTokens.s5),
                  _IntroSection(text: music.description.trim()),
                ],
                if (nextUp.isNotEmpty) ...[
                  const SizedBox(height: BmTokens.s4 + 2),
                  _NextUpSection(
                    tracks: nextUp,
                    queueLength: queueLength,
                    onOpenQueue: onOpenQueue,
                    onPlay: (index) {
                      ref
                          .read(playbackCommandsProvider.notifier)
                          .playAtIndex(index);
                    },
                    currentIndex: ref.read(currentIndexProvider),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _addAtCurrent(BuildContext context, WidgetRef ref) async {
    final position = ref.read(positionProvider);
    final note = await showLongAudioBookmarkSheet(
      context,
      at: position,
      title: music.title,
      remaining: duration - position,
    );
    if (note == null) return;
    await ref
        .read(longAudioProvider.notifier)
        .addBookmark(position, note: note);
  }
}

/// 图例：已听 / 我的标记 / 长按提示（设计稿横屏右下）。
class _Legend extends StatelessWidget {
  const _Legend({required this.heardRatio, required this.bookmarkCount});

  final double heardRatio;
  final int bookmarkCount;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final style = type.micro.copyWith(
      fontSize: 11,
      color: Colors.white.withValues(alpha: 0.44),
    );
    return Row(
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.44),
            borderRadius: BorderRadius.circular(3),
          ),
        ),
        const SizedBox(width: BmTokens.s1 + 2),
        Text(
          '已听 ${(heardRatio * 100).round()}%',
          style: BmTypography.numeric(style),
        ),
        const SizedBox(width: BmTokens.s4),
        Container(
          width: 3,
          height: 11,
          decoration: BoxDecoration(
            color: colors.marker,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: BmTokens.s1 + 2),
        Text('我的标记 $bookmarkCount', style: style),
        const Spacer(),
        Text('长按进度条进入精调', style: style),
      ],
    );
  }
}

class _BookmarkSection extends StatelessWidget {
  const _BookmarkSection({
    required this.bookmarks,
    required this.onJump,
    required this.onDelete,
    required this.onAdd,
  });

  final List<LongAudioBookmark> bookmarks;
  final ValueChanged<Duration> onJump;
  final ValueChanged<int> onDelete;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '我的标记',
              style: type.bodyStrong.copyWith(
                fontSize: 15,
                color: colors.stageText,
              ),
            ),
            const SizedBox(width: BmTokens.s2),
            Text(
              '${bookmarks.length} 个',
              style: type.micro.copyWith(
                fontSize: 11,
                color: Colors.white.withValues(alpha: 0.40),
              ),
            ),
            const Spacer(),
            BmPressable(
              onTap: onAdd,
              borderRadius: BmTokens.rPillAll,
              overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
              child: Container(
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: BmTokens.s3),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.07),
                  borderRadius: BmTokens.rPillAll,
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.10),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.add_rounded, size: 14, color: colors.marker),
                    const SizedBox(width: BmTokens.s1 + 2),
                    Text(
                      '标记当前位置',
                      style: type.caption.copyWith(
                        fontSize: 12,
                        color: Colors.white.withValues(alpha: 0.86),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        if (bookmarks.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: BmTokens.s3),
            child: Text(
              '还没有标记。',
              style: type.caption.copyWith(
                fontSize: 13,
                color: Colors.white.withValues(alpha: 0.40),
              ),
            ),
          )
        else
          for (final bookmark in bookmarks)
            _BookmarkRow(
              bookmark: bookmark,
              onTap: () => onJump(bookmark.at),
              onDelete: () => onDelete(bookmark.id),
            ),
      ],
    );
  }
}

/// 一行标记：金时间点 + 备注，点行即跳转，右键 / 长按删除。
class _BookmarkRow extends StatelessWidget {
  const _BookmarkRow({
    required this.bookmark,
    required this.onTap,
    required this.onDelete,
  });

  final LongAudioBookmark bookmark;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final muted = bookmark.note.isEmpty;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onSecondaryTap: onDelete,
      onLongPress: onDelete,
      child: Container(
        height: 60,
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: colors.hairline)),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 78,
              child: Text(
                formatDuration(bookmark.at),
                style: BmTypography.numeric(
                  type.label.copyWith(fontSize: 14, color: colors.marker),
                ),
              ),
            ),
            const SizedBox(width: BmTokens.s3),
            Expanded(
              child: Text(
                muted ? '（未写备注）' : bookmark.note,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: type.body.copyWith(
                  fontSize: 14,
                  color: Colors.white.withValues(alpha: muted ? 0.40 : 0.82),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _IntroSection extends StatefulWidget {
  const _IntroSection({required this.text});

  final String text;

  @override
  State<_IntroSection> createState() => _IntroSectionState();
}

class _IntroSectionState extends State<_IntroSection> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '简介',
          style: type.micro.copyWith(
            fontSize: 12,
            color: Colors.white.withValues(alpha: 0.40),
          ),
        ),
        const SizedBox(height: BmTokens.s2),
        Text(
          widget.text,
          maxLines: _expanded ? null : 3,
          overflow: _expanded ? null : TextOverflow.ellipsis,
          style: type.body.copyWith(
            fontSize: 14,
            height: 23 / 14,
            color: Colors.white.withValues(alpha: 0.70),
          ),
        ),
        if (widget.text.length > 90)
          Padding(
            padding: const EdgeInsets.only(top: BmTokens.s1 + 2),
            child: BmPressable(
              onTap: () => setState(() => _expanded = !_expanded),
              borderRadius: BmTokens.r4All,
              overlayColor: colors.stageControlFill,
              child: Text(
                _expanded ? '收起' : '展开全部 ›',
                style: type.caption.copyWith(
                  fontSize: 12,
                  color: Colors.white.withValues(alpha: 0.52),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _NextUpSection extends StatelessWidget {
  const _NextUpSection({
    required this.tracks,
    required this.queueLength,
    required this.onOpenQueue,
    required this.onPlay,
    required this.currentIndex,
  });

  final List<Music> tracks;
  final int queueLength;
  final VoidCallback onOpenQueue;
  final ValueChanged<int> onPlay;

  /// 队列里的绝对下标基数：`nextUp[0]` 在队列中的位置。
  final int? currentIndex;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '接下来',
              style: type.bodyStrong.copyWith(
                fontSize: 15,
                color: colors.stageText,
              ),
            ),
            const SizedBox(width: BmTokens.s2),
            Text(
              '队列 $queueLength 首',
              style: type.micro.copyWith(
                fontSize: 11,
                color: Colors.white.withValues(alpha: 0.40),
              ),
            ),
            const Spacer(),
            BmPressable(
              onTap: onOpenQueue,
              borderRadius: BmTokens.r4All,
              overlayColor: colors.stageControlFill,
              child: Text(
                '打开队列 ›',
                style: type.caption.copyWith(
                  fontSize: 12,
                  color: Colors.white.withValues(alpha: 0.46),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: BmTokens.s1),
        for (var i = 0; i < tracks.length; i++)
          _QueueRow(
            track: tracks[i],
            onTap: () => onPlay((currentIndex ?? 0) + 1 + i),
          ),
      ],
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({required this.track, required this.onTap});

  final Music track;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 54,
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: colors.hairline)),
        ),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: colors.stageControlFill,
                borderRadius: BorderRadius.circular(7),
              ),
              clipBehavior: Clip.antiAlias,
              child: const Icon(
                Icons.music_note_rounded,
                size: 16,
                color: Colors.white54,
              ),
            ),
            const SizedBox(width: BmTokens.s3),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: type.label.copyWith(
                      fontSize: 13,
                      color: Colors.white.withValues(alpha: 0.82),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    track.artist.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: type.micro.copyWith(
                      fontSize: 11,
                      color: Colors.white.withValues(alpha: 0.38),
                    ),
                  ),
                ],
              ),
            ),
            if (track.duration != null)
              Text(
                formatDuration(track.duration!),
                style: BmTypography.numeric(
                  type.caption.copyWith(
                    fontSize: 12,
                    color: Colors.white.withValues(alpha: 0.42),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 横屏左栏底部的工具条：同步 / 定时 / 标记。
///
/// 与竖屏底部三键同构，只是换成带文字的胶囊 —— 宽屏下图标单摆太空。
class LongAudioLandscapeTools extends StatelessWidget {
  const LongAudioLandscapeTools({
    super.key,
    required this.onSync,
    required this.onTimer,
    required this.onBookmarkTap,
    required this.onBookmarkLongPress,
    this.bookmarkCount = 0,
    this.timerCountdown,
  });

  final VoidCallback onSync;
  final VoidCallback onTimer;
  final VoidCallback onBookmarkTap;
  final VoidCallback onBookmarkLongPress;
  final int bookmarkCount;

  /// 定时剩余（如 `42:11`）；非空时显示在「定时」后面。
  final String? timerCountdown;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _ToolChip(
            icon: Icons.cast_rounded,
            label: '同步',
            onTap: onSync,
          ),
        ),
        const SizedBox(width: BmTokens.s2 + 2),
        Expanded(
          child: _ToolChip(
            icon: Icons.timer_outlined,
            label: timerCountdown == null ? '定时' : '定时 $timerCountdown',
            onTap: onTimer,
          ),
        ),
        const SizedBox(width: BmTokens.s2 + 2),
        Expanded(
          child: _ToolChip(
            icon: Icons.bookmark_rounded,
            label: bookmarkCount > 0 ? '标记 $bookmarkCount' : '标记',
            active: bookmarkCount > 0,
            onTap: onBookmarkTap,
            onLongPress: onBookmarkLongPress,
          ),
        ),
      ],
    );
  }
}

class _ToolChip extends StatelessWidget {
  const _ToolChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return BmPressable(
      onTap: onTap,
      onLongPress: onLongPress,
      borderRadius: BmTokens.r12All,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      semanticLabel: label,
      child: Container(
        height: 38,
        decoration: BoxDecoration(
          color: active
              ? colors.marker.withValues(alpha: 0.13)
              : Colors.white.withValues(alpha: 0.06),
          borderRadius: BmTokens.r12All,
          border: Border.all(
            color: active
                ? colors.marker.withValues(alpha: 0.38)
                : Colors.white.withValues(alpha: 0.08),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 17,
              color: active
                  ? colors.marker
                  : Colors.white.withValues(alpha: 0.82),
            ),
            const SizedBox(width: BmTokens.s1 + 3),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: type.caption.copyWith(
                  fontSize: 12,
                  color: active
                      ? colors.marker
                      : Colors.white.withValues(alpha: 0.82),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 左栏底部的「标记」按钮正在使用的反色计数器（供外部读取，避免重复订阅）。
int bookmarkCountOf(WidgetRef ref) =>
    ref.watch(longAudioProvider.select((s) => s.bookmarks.length));

/// 队列里当前曲目之后的若干项（横屏「接下来」）。
List<Music> nextUpTracks(List<Music> playlist, int? index, {int limit = 2}) {
  final start = (index ?? -1) + 1;
  if (start <= 0 || start >= playlist.length) return const [];
  return playlist.skip(start).take(limit).toList(growable: false);
}
