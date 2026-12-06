import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/ui/overlay/bm_sheet.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 长音频「标记管理」底部单 —— 详情页「更多」菜单的统一入口。
///
/// 点行跳到该标记所在位置并关闭面板；行尾垃圾桶立即删除（面板保持打开）。
Future<void> showLongAudioBookmarkManager(
  BuildContext context, {
  required ValueChanged<Duration> onSeek,
}) async {
  final at = await showBmSheet<Duration>(
    context: context,
    builder: (_) => const BmSheet(child: _BookmarkManagerSheet()),
  );
  if (at != null) onSeek(at);
}

class _BookmarkManagerSheet extends ConsumerWidget {
  const _BookmarkManagerSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bookmarks = ref.watch(
      longAudioProvider.select((state) => state.bookmarks),
    );
    final colors = context.bmColors;
    final type = context.bmType;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              '标记管理',
              style: type.title.copyWith(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: colors.textPrimary,
              ),
            ),
            const Spacer(),
            Text(
              '${bookmarks.length} 个',
              style: type.caption.copyWith(color: colors.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: BmTokens.s1 + 2),
        Text(
          bookmarks.isEmpty ? '把喜欢的段落存成标记，下次直接跳回来。' : '点一行跳转，右侧垃圾桶删除。',
          style: type.caption.copyWith(color: colors.textTertiary),
        ),
        const SizedBox(height: BmTokens.s3),
        if (bookmarks.isEmpty)
          const _EmptyState()
        else
          // 面板高度受 BmSheetRoute 限制，列表吃掉剩余空间并自己滚动。
          Flexible(
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: bookmarks.length,
              separatorBuilder: (_, _) =>
                  Divider(height: 1, color: colors.hairline),
              itemBuilder: (context, index) {
                final bookmark = bookmarks[index];
                return _BookmarkManagerRow(
                  bookmark: bookmark,
                  onJump: () => Navigator.of(context).pop(bookmark.at),
                  onDelete: () => ref
                      .read(longAudioProvider.notifier)
                      .deleteBookmark(bookmark.id),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _BookmarkManagerRow extends StatelessWidget {
  const _BookmarkManagerRow({
    required this.bookmark,
    required this.onJump,
    required this.onDelete,
  });

  final LongAudioBookmark bookmark;
  final VoidCallback onJump;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final muted = bookmark.note.isEmpty;

    return BmPressable(
      onTap: onJump,
      borderRadius: BmTokens.r10All,
      semanticLabel: '${formatDuration(bookmark.at)}，跳到这个标记',
      child: SizedBox(
        height: BmTokens.rowTall,
        child: Row(
          children: [
            Container(
              width: 3,
              height: 18,
              decoration: BoxDecoration(
                color: colors.marker,
                borderRadius: BmTokens.rPillAll,
              ),
            ),
            const SizedBox(width: BmTokens.s2 + 2),
            SizedBox(
              width: 72,
              child: Text(
                formatDuration(bookmark.at),
                style: BmTypography.numeric(
                  type.label.copyWith(fontSize: 14, color: colors.marker),
                ),
              ),
            ),
            const SizedBox(width: BmTokens.s2),
            Expanded(
              child: Text(
                muted ? '（未写备注）' : bookmark.note,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: type.body.copyWith(
                  fontSize: 14,
                  color: muted ? colors.textTertiary : colors.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: BmTokens.s1),
            IconButton(
              tooltip: '删除标记',
              onPressed: onDelete,
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              color: colors.textTertiary,
              visualDensity: VisualDensity.compact,
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: BmTokens.s6),
      child: Column(
        children: [
          Icon(
            Icons.bookmark_border_rounded,
            size: 28,
            color: colors.textTertiary,
          ),
          const SizedBox(height: BmTokens.s2),
          Text('还没有标记', style: type.body.copyWith(color: colors.textSecondary)),
        ],
      ),
    );
  }
}
