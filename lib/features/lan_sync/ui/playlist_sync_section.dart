import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/lan_sync_mode.dart';
import 'package:bilimusic/features/lan_sync/ui/playlist_merge_dialog.dart';
import 'package:bilimusic/features/playlist_sync/playlist_sync_providers.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/ui/controls/bm_controls.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';

/// 「局域网同步」页里的歌单同步区块：
/// 已追踪歌单开关列表 + 全局发起同步（含追踪不对称冲突合并）。
class PlaylistSyncSection extends ConsumerStatefulWidget {
  const PlaylistSyncSection({super.key});

  @override
  ConsumerState<PlaylistSyncSection> createState() =>
      _PlaylistSyncSectionState();
}

class _PlaylistSyncSectionState extends ConsumerState<PlaylistSyncSection> {
  bool _busy = false;
  String _busyLabel = '';
  String? _statusMessage;
  bool _statusIsError = false;

  PlaylistSyncService get _service => ref.read(playlistSyncServiceProvider);

  Future<void> _togglePlaylist(String playlistId, bool enabled) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = enabled ? '正在加入同步…' : '正在退出同步…';
      _statusMessage = null;
      _statusIsError = false;
    });
    try {
      if (enabled) {
        await _service.enablePlaylist(playlistId);
      } else {
        await _service.disablePlaylist(playlistId);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = '操作失败：$e';
        _statusIsError = true;
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
    }
  }

  Future<void> _startSync() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = '正在交换歌单同步信息…';
      _statusMessage = null;
      _statusIsError = false;
    });

    final PlaylistSyncPreparation preparation;
    try {
      preparation = await _service.prepareSync();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _busyLabel = '';
        _statusMessage = '$e';
        _statusIsError = true;
      });
      return;
    }
    if (!mounted) {
      _service.cancelSync(preparation.sessionId);
      return;
    }
    setState(() {
      _busy = false;
      _busyLabel = '';
    });

    if (preparation.plans.isEmpty) {
      _service.cancelSync(preparation.sessionId);
      setState(() {
        _statusMessage = '两端都没有已加入同步的歌单。';
        _statusIsError = false;
      });
      return;
    }

    final choices = await showPlaylistMergeDialog(
      context: context,
      preparation: preparation,
    );
    if (!mounted) {
      _service.cancelSync(preparation.sessionId);
      return;
    }
    if (choices == null) {
      _service.cancelSync(preparation.sessionId);
      setState(() {
        _statusMessage = '已取消合并，未改动任何歌单。';
        _statusIsError = false;
      });
      return;
    }

    setState(() {
      _busy = true;
      _busyLabel = '正在合并并强制推送到其他端…';
      _statusMessage = null;
      _statusIsError = false;
    });
    try {
      final result = await _service.completeSync(
        preparation.sessionId,
        choices: choices,
      );
      if (!mounted) return;
      setState(() {
        _statusMessage = _describeResult(result);
        _statusIsError = !result.succeeded;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = '同步失败：$e';
        _statusIsError = true;
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
    }
  }

  static String _describeResult(PlaylistSyncResult result) {
    final parts = <String>[];
    if (result.conflicts.isNotEmpty) {
      parts.add('已处理 ${result.conflicts.length} 项冲突');
    }
    if (result.resolutionOps.isNotEmpty) {
      parts.add('追加 ${result.resolutionOps.length} 条补偿 op');
    }
    final pulled = result.items.where((i) => i.pulledFromRemote).length;
    if (pulled > 0) parts.add('从对端拉取 $pulled 个歌单并加入同步');
    final discarded = result.items.where((i) => i.localDiscarded).length;
    if (discarded > 0) parts.add('丢弃本机 $discarded 个歌单');
    final skippedPull = result.items.where((i) => i.skippedRemotePull).length;
    if (skippedPull > 0) {
      parts.add('$skippedPull 个对端歌单按保留本机未拉取');
    }
    if (result.pushedPeerIds.isNotEmpty) {
      parts.add('已推送到 ${result.pushedPeerIds.length} 台设备');
    }
    if (result.failedPeers.isNotEmpty) {
      final detail = result.failedPeers.entries
          .map((e) => '${e.key}（${e.value}）')
          .join('、');
      parts.add('${result.failedPeers.length} 台设备同步失败：$detail');
    }
    if (parts.isEmpty) return '已完成同步，没有需要同步的变更。';
    return '${parts.join('；')}。';
  }

  @override
  Widget build(BuildContext context) {
    // 订阅 revision：其他端 force push 落盘或本区块操作后刷新开关与 op 数。
    ref.watch(playlistSyncRevisionProvider);
    final colors = context.bmColors;
    final type = context.bmType;
    final service = _service;
    final ready = service.isInitialized;
    final mode = LanSyncMode.fromString(
      ref.watch(settingsProvider).lanSyncMode,
    );
    final privateMode = mode == LanSyncMode.private;
    final peers = ref.watch(syncablePrivatePeersProvider);
    final playlists = ref.watch(syncablePlaylistsProvider);
    final canSync = ready && privateMode && peers.isNotEmpty && !_busy;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
          child: Row(
            children: [
              Icon(Icons.playlist_add_check, size: 20, color: colors.accent),
              const SizedBox(width: BmTokens.s2),
              Expanded(
                child: Text(
                  '歌单同步',
                  style: type.label.copyWith(
                    color: colors.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                '已追踪 ${service.enabledPlaylistIds.length}',
                style: type.caption.copyWith(color: colors.textSecondary),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            '各端独立选择要同步的歌单（每个歌单页的「歌单同步」弹窗或下方开关）；'
            '同步时交换追踪集合，两边追踪不一致的歌单会作为冲突让用户选择。',
            style: type.caption.copyWith(color: colors.textTertiary),
          ),
        ),
        const SizedBox(height: BmTokens.s3),
        Card(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            children: [
              for (var i = 0; i < playlists.length; i++) ...[
                if (i > 0) const Divider(height: 1),
                Builder(
                  builder: (context) {
                    final entry = playlists[i];
                    final enabled = service.isEnabled(entry.id);
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        entry.isSystem
                            ? Icons.auto_awesome_outlined
                            : Icons.queue_music,
                        color: colors.textSecondary,
                      ),
                      title: Text(
                        entry.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        enabled
                            ? '已加入同步 · ${service.opCountFor(entry.id)} 条 op'
                            : '未加入同步',
                      ),
                      trailing: BmSwitch(
                        value: enabled,
                        semanticLabel: '同步 ${entry.name}',
                        onChanged: ready && !_busy
                            ? (value) => _togglePlaylist(entry.id, value)
                            : null,
                      ),
                    );
                  },
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FilledButton.icon(
                onPressed: canSync ? _startSync : null,
                icon: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync_rounded, size: 18),
                label: Text(_busy ? _busyLabel : '同步歌单'),
              ),
              const SizedBox(height: BmTokens.s2),
              Text(
                !privateMode
                    ? '当前不在私有模式：请在「设置 → 局域网同步」切换为私有，并与对端完成配对。'
                    : peers.isEmpty
                    ? '暂无可用的已配对在线设备：请确认对端也处于私有模式、已配对且在线。'
                    : '交换追踪集合 → 拉取对端 op 并预演合并（追踪不对称与内容冲突逐项选择 合并 / 保留本机 / 丢弃本机）→ 发送 op 强制推送到对端（对端会合并并自动加入同步）。',
                style: type.caption.copyWith(color: colors.textTertiary),
              ),
            ],
          ),
        ),
        if (_statusMessage != null) ...[
          const SizedBox(height: BmTokens.s3),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _StatusBox(text: _statusMessage!, isError: _statusIsError),
          ),
        ],
      ],
    );
  }
}

class _StatusBox extends StatelessWidget {
  const _StatusBox({required this.text, required this.isError});

  final String text;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final color = isError ? colors.danger : colors.accentDeep;
    return Container(
      padding: const EdgeInsets.all(BmTokens.s3),
      decoration: BoxDecoration(
        color: (isError ? colors.danger : colors.accent).withValues(alpha: 0.1),
        borderRadius: BmTokens.r12All,
        border: Border.all(
          color: color.withValues(alpha: 0.35),
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isError ? Icons.error_outline : Icons.check_circle_outline,
            size: BmTokens.iconMenu,
            color: color,
          ),
          const SizedBox(width: BmTokens.s2),
          Expanded(
            child: Text(
              text,
              style: type.caption.copyWith(color: colors.textPrimary),
            ),
          ),
        ],
      ),
    );
  }
}
