import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/ui/controls/bm_field.dart';
import 'package:bilimusic/shared/ui/overlay/bm_sheet.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 标记弹层：时间点 + 一行字 + 三个快捷词。
///
/// 返回值：`null` = 取消；否则是要保存的备注（可为空串）。
Future<String?> showLongAudioBookmarkSheet(
  BuildContext context, {
  required Duration at,
  required String title,
  required Duration remaining,
  String initialNote = '',
}) {
  return showBmSheet<String>(
    context: context,
    // 弹层里要放 TextField，必须让 BmSheet 提供 Material 祖先。
    builder: (sheetContext) => BmSheet(
      child: _BookmarkSheet(
        at: at,
        title: title,
        remaining: remaining,
        initialNote: initialNote,
      ),
    ),
  );
}

class _BookmarkSheet extends StatefulWidget {
  const _BookmarkSheet({
    required this.at,
    required this.title,
    required this.remaining,
    required this.initialNote,
  });

  final Duration at;
  final String title;
  final Duration remaining;
  final String initialNote;

  @override
  State<_BookmarkSheet> createState() => _BookmarkSheetState();
}

class _BookmarkSheetState extends State<_BookmarkSheet> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialNote,
  );
  String? _activeQuickNote;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 快捷词是「填进去」而不是「选中态」，点第二次清空。
  void _pickQuickNote(String note) {
    setState(() {
      if (_activeQuickNote == note) {
        _activeQuickNote = null;
        _controller.text = '';
      } else {
        _activeQuickNote = note;
        _controller.text = note;
      }
    });
  }

  void _save() => Navigator.of(context).pop(_controller.text.trim());

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                '标记这个位置',
                style: type.title.copyWith(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: colors.textPrimary,
                ),
              ),
              const Spacer(),
              Text(
                formatDuration(widget.at),
                style: BmTypography.numeric(
                  type.body.copyWith(color: colors.textSecondary),
                ),
              ),
            ],
          ),
          const SizedBox(height: BmTokens.s1 + 2),
          Text(
            '${widget.title} · ${formatRemainingLabel(widget.remaining)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: BmTypography.numeric(
              type.caption.copyWith(color: colors.textTertiary),
            ),
          ),
          const SizedBox(height: BmTokens.s3 + 2),
          BmField(
            controller: _controller,
            hintText: '比如：这里雨声最好睡（可空）',
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _save(),
          ),
          const SizedBox(height: BmTokens.s3),
          Wrap(
            spacing: BmTokens.s2,
            runSpacing: BmTokens.s2,
            children: [
              for (final note in kBookmarkQuickNotes)
                _QuickChip(
                  label: note,
                  active: _activeQuickNote == note,
                  onTap: () => _pickQuickNote(note),
                ),
            ],
          ),
          const SizedBox(height: BmTokens.s4 + 2),
          Row(
            children: [
              Expanded(
                child: _SheetButton(
                  label: '取消',
                  onTap: () => Navigator.of(context).pop(null),
                ),
              ),
              const SizedBox(width: BmTokens.s2 + 2),
              Expanded(
                child: _SheetButton(label: '保存', solid: true, onTap: _save),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _QuickChip extends StatelessWidget {
  const _QuickChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return BmPressable(
      onTap: onTap,
      borderRadius: BmTokens.rPillAll,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      semanticLabel: label,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: BmTokens.s3),
        decoration: BoxDecoration(
          color: active
              ? colors.marker.withValues(alpha: 0.14)
              : Colors.white.withValues(alpha: 0.07),
          borderRadius: BmTokens.rPillAll,
          border: Border.all(
            color: active
                ? colors.marker.withValues(alpha: 0.40)
                : Colors.white.withValues(alpha: 0.10),
          ),
        ),
        // 用 Row + mainAxisSize.min 让胶囊按文字宽度收缩。
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: type.caption.copyWith(
                fontSize: 12,
                color: active
                    ? colors.marker
                    : Colors.white.withValues(alpha: 0.82),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SheetButton extends StatelessWidget {
  const _SheetButton({
    required this.label,
    required this.onTap,
    this.solid = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool solid;

  @override
  Widget build(BuildContext context) {
    final type = context.bmType;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 44,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: solid ? Colors.white : Colors.white.withValues(alpha: 0.07),
          borderRadius: BmTokens.r10All,
        ),
        child: Text(
          label,
          style: type.label.copyWith(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: solid
                ? Colors.black87
                : Colors.white.withValues(alpha: 0.82),
          ),
        ),
      ),
    );
  }
}

/// 单击标记键：在当前位置直接落点，不打断播放。
///
/// 返回落点时间（用于 toast），失败返回 null。
Future<Duration?> addBookmarkAtCurrentPosition(
  WidgetRef ref, {
  required Duration position,
}) async {
  final bookmark = await ref
      .read(longAudioProvider.notifier)
      .addBookmark(position);
  return bookmark?.at;
}
