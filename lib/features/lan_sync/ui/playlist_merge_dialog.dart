import 'package:flutter/material.dart';

import 'package:bilimusic/features/playlist_sync/models/playlist_conflict.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';
import 'package:bilimusic/shared/ui/controls/bm_controls.dart';
import 'package:bilimusic/shared/ui/overlay/bm_dialog.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';

/// 打开冲突合并入口：展示对端 op 与冲突，选择策略后返回每条冲突的选择。
///
/// 返回 null 表示用户取消；返回 map 时所有冲突都有值（默认 [ConflictChoice.merge]）。
Future<Map<String, ConflictChoice>?> showPlaylistMergeDialog({
  required BuildContext context,
  required PlaylistSyncPreparation preparation,
  String? playlistName,
}) {
  return showBmDialog<Map<String, ConflictChoice>>(
    context: context,
    builder: (_) => PlaylistMergeDialog(
      preparation: preparation,
      playlistName: playlistName,
    ),
  );
}

class PlaylistMergeDialog extends StatefulWidget {
  const PlaylistMergeDialog({
    super.key,
    required this.preparation,
    this.playlistName,
  });

  final PlaylistSyncPreparation preparation;

  /// 单歌单同步时可展示名称；多歌单全局同步时为 null。
  final String? playlistName;

  @override
  State<PlaylistMergeDialog> createState() => _PlaylistMergeDialogState();
}

class _PlaylistMergeDialogState extends State<PlaylistMergeDialog> {
  late final Map<String, ConflictChoice> _choices = {
    for (final conflict in widget.preparation.conflicts)
      conflict.id: ConflictChoice.merge,
  };

  void _setAll(ConflictChoice choice) {
    setState(() {
      for (final conflict in widget.preparation.conflicts) {
        _choices[conflict.id] = choice;
      }
    });
  }

  bool _isUniform(ConflictChoice choice) =>
      widget.preparation.conflicts.isNotEmpty &&
      widget.preparation.conflicts.every((c) => _choices[c.id] == choice);

  void _confirm() {
    Navigator.of(context).pop(Map<String, ConflictChoice>.of(_choices));
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final prep = widget.preparation;
    final conflicts = prep.conflicts;
    final plansWithConflicts = [
      for (final plan in prep.plans)
        if (plan.conflicts.isNotEmpty) plan,
    ];
    final showPlanHeaders = plansWithConflicts.length > 1;

    return BmDialog(
      title: '合并歌单',
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.playlistName != null)
            Text(
              '「${widget.playlistName}」',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: type.bodyStrong.copyWith(color: colors.textPrimary),
            ),
          const SizedBox(height: BmTokens.s1),
          Text(
            '收到 ${prep.incomingOpCount} 条对端新操作，'
            '${conflicts.isEmpty ? '未发现冲突，可自动合并。' : '发现 ${conflicts.length} 项冲突，请选择处置方式。'}',
            style: type.body.copyWith(color: colors.textSecondary),
          ),
          if (prep.peerErrors.isNotEmpty) ...[
            const SizedBox(height: BmTokens.s2),
            Text(
              '部分设备未返回同步信息：${prep.peerErrors.entries.map((e) => '${e.key}（${e.value}）').join('、')}。仍会继续处理其余设备。',
              style: type.caption.copyWith(color: colors.warning),
            ),
          ],
          const SizedBox(height: BmTokens.s3),
          if (conflicts.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(BmTokens.s3),
              decoration: BoxDecoration(
                color: colors.accentSoft,
                borderRadius: BmTokens.r12All,
              ),
              child: Text(
                _mergedSummary(prep),
                style: type.caption.copyWith(color: colors.accentDeep),
              ),
            )
          else ...[
            Wrap(
              spacing: BmTokens.s2,
              runSpacing: BmTokens.s2,
              children: [
                BmChip(
                  label: '全部合并',
                  dense: true,
                  selected: _isUniform(ConflictChoice.merge),
                  onTap: () => _setAll(ConflictChoice.merge),
                ),
                BmChip(
                  label: '全部保留本机',
                  dense: true,
                  selected: _isUniform(ConflictChoice.keepLocal),
                  onTap: () => _setAll(ConflictChoice.keepLocal),
                ),
                BmChip(
                  label: '全部丢弃本机',
                  dense: true,
                  selected: _isUniform(ConflictChoice.discardLocal),
                  onTap: () => _setAll(ConflictChoice.discardLocal),
                ),
              ],
            ),
            const SizedBox(height: BmTokens.s3),
            for (final plan in plansWithConflicts) ...[
              if (showPlanHeaders) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: BmTokens.s1),
                  child: Text(
                    '「${plan.displayName}」',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: type.label.copyWith(
                      color: colors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              for (final conflict in plan.conflicts) ...[
                _ConflictCard(
                  conflict: conflict,
                  choice: _choices[conflict.id] ?? ConflictChoice.merge,
                  onChoose: (choice) {
                    setState(() => _choices[conflict.id] = choice);
                  },
                ),
                const SizedBox(height: BmTokens.s2),
              ],
            ],
          ],
        ],
      ),
      actions: [
        BmDialogAction(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        // 沟槽的 force push 还在追我
        BmDialogAction(label: '合并并强制推送', onPressed: _confirm),
      ],
    );
  }

  static String _mergedSummary(PlaylistSyncPreparation prep) {
    if (prep.plans.isEmpty) return '两端都没有已加入同步的歌单，无需同步。';
    final parts = [
      for (final plan in prep.plans)
        '「${plan.displayName}」· ${plan.mergedState.tracks.length} 首曲目',
    ];
    return '合并后：${parts.join('、')}。'
        '无冲突时会按 CRDT 规则自动合并，并把结果强制推送到其他端。';
  }
}

class _ConflictCard extends StatelessWidget {
  const _ConflictCard({
    required this.conflict,
    required this.choice,
    required this.onChoose,
  });

  final PlaylistConflict conflict;
  final ConflictChoice choice;
  final ValueChanged<ConflictChoice> onChoose;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final icon = switch (conflict.type) {
      PlaylistConflictType.meta => Icons.edit_outlined,
      PlaylistConflictType.membership => Icons.playlist_add_check_outlined,
      PlaylistConflictType.order => Icons.swap_vert_rounded,
      PlaylistConflictType.tracking => Icons.playlist_add_check_outlined,
    };

    return Container(
      padding: const EdgeInsets.all(BmTokens.s3),
      decoration: BoxDecoration(
        color: colors.fillMuted,
        borderRadius: BmTokens.r12All,
        border: Border.all(
          color: colors.hairline,
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: BmTokens.iconMenu, color: colors.accentDeep),
              const SizedBox(width: BmTokens.s1 + 2),
              Expanded(
                child: Text(
                  conflict.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: type.label.copyWith(
                    color: colors.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: BmTokens.s2),
          _ConflictValueRow(label: '本机', value: conflict.localLabel),
          const SizedBox(height: 2),
          _ConflictValueRow(label: '对端', value: conflict.remoteLabel),
          const SizedBox(height: 2),
          _ConflictValueRow(label: '自动合并', value: conflict.mergedLabel),
          const SizedBox(height: BmTokens.s2),
          Wrap(
            spacing: BmTokens.s1 + 2,
            runSpacing: BmTokens.s1,
            children: [
              BmChip(
                label: '合并',
                dense: true,
                selected: choice == ConflictChoice.merge,
                onTap: () => onChoose(ConflictChoice.merge),
              ),
              BmChip(
                label: '保留本机',
                dense: true,
                selected: choice == ConflictChoice.keepLocal,
                onTap: () => onChoose(ConflictChoice.keepLocal),
              ),
              BmChip(
                label: '丢弃本机',
                dense: true,
                selected: choice == ConflictChoice.discardLocal,
                onTap: () => onChoose(ConflictChoice.discardLocal),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ConflictValueRow extends StatelessWidget {
  const _ConflictValueRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 52,
          child: Text(
            label,
            style: type.caption.copyWith(color: colors.textTertiary),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: type.caption.copyWith(color: colors.textSecondary),
          ),
        ),
      ],
    );
  }
}
