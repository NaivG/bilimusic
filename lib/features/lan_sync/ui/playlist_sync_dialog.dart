import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/features/playlist_sync/playlist_sync_providers.dart';
import 'package:bilimusic/shared/ui/controls/bm_controls.dart';
import 'package:bilimusic/shared/ui/overlay/bm_dialog.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';

/// 打开某个歌单的「同步」弹窗：只提供「加入同步」开关。
Future<void> showPlaylistSyncDialog(
  BuildContext context, {
  required String playlistId,
  required String playlistName,
}) {
  return showBmDialog<void>(
    context: context,
    builder: (_) =>
        PlaylistSyncDialog(playlistId: playlistId, playlistName: playlistName),
  );
}

class PlaylistSyncDialog extends ConsumerStatefulWidget {
  const PlaylistSyncDialog({
    super.key,
    required this.playlistId,
    required this.playlistName,
  });

  final String playlistId;
  final String playlistName;

  @override
  ConsumerState<PlaylistSyncDialog> createState() => _PlaylistSyncDialogState();
}

class _PlaylistSyncDialogState extends ConsumerState<PlaylistSyncDialog> {
  bool _busy = false;

  Future<void> _toggle(bool value) async {
    if (_busy) return;
    setState(() => _busy = true);
    final service = ref.read(playlistSyncServiceProvider);
    try {
      if (value) {
        await service.enablePlaylist(widget.playlistId);
      } else {
        await service.disablePlaylist(widget.playlistId);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('操作失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(playlistSyncRevisionProvider);
    final service = ref.read(playlistSyncServiceProvider);
    final ready = service.isInitialized;
    final enabled = service.isEnabled(widget.playlistId);
    final colors = context.bmColors;
    final type = context.bmType;

    return BmDialog(
      title: '歌单同步',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '「${widget.playlistName}」',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: type.bodyStrong.copyWith(color: colors.textPrimary),
          ),
          const SizedBox(height: BmTokens.s3),
          Container(
            padding: const EdgeInsets.all(BmTokens.s3),
            decoration: BoxDecoration(
              color: colors.fillMuted,
              borderRadius: BmTokens.r12All,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '加入同步',
                    style: type.bodyStrong.copyWith(color: colors.textPrimary),
                  ),
                ),
                const SizedBox(width: BmTokens.s2),
                if (!ready)
                  const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  BmSwitch(
                    value: enabled,
                    semanticLabel: '加入同步',
                    onChanged: _busy ? null : _toggle,
                  ),
              ],
            ),
          ),
          const SizedBox(height: BmTokens.s2),
          Text(
            enabled
                ? '已加入私有同步；可在「局域网同步」页发起同步。'
                : '通过已配对的局域网私有连接与其他设备同步这个歌单。',
            style: type.caption.copyWith(color: colors.textTertiary),
          ),
        ],
      ),
      actions: [
        BmDialogAction(
          label: '完成',
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}
