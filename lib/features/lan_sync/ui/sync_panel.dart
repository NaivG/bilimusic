import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/core/network/network_config.dart';
import 'package:bilimusic/domain/bili_image.dart';
import 'package:bilimusic/domain/lan_sync_mode.dart';
import 'package:bilimusic/domain/peer_device.dart';
import 'package:bilimusic/features/lan_sync/lan_sync_providers.dart';
import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/features/lan_sync/services/lan_sync_service.dart';
import 'package:bilimusic/features/lan_sync/ui/device_visuals.dart';
import 'package:bilimusic/features/lan_sync/ui/sync_page.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/overlay/bm_dialog.dart';
import 'package:bilimusic/shared/ui/overlay/bm_sheet.dart';
import 'package:bilimusic/shared/ui/overlay/bm_toast.dart';
import 'package:bilimusic/shared/ui/status/bm_empty.dart';
import 'package:bilimusic/shared/ui/surfaces/bm_card.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/dialog_helpers.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 打开同步面板（底部弹出）。
///
/// 面板与入口解耦：当前从播放详情页「更多」操作单进入（临时接线，
/// 见 [syncPanelSheetAction]），后续挪到常驻入口时本函数直接复用。
Future<void> showSyncPanel(BuildContext context) async {
  await showBmSheet<void>(
    context: context,
    maxHeightFactor: 0.88,
    builder: (_) => const BmSheet(padding: EdgeInsets.zero, child: SyncPanel()),
  );
}

/// 详情页「更多」操作单里的同步面板入口。
///
/// [onlinePeers] 直接把"组内有几台在线"写在标签上，省得用户点进去才知道；
/// 调用点在 build 之外（操作单回调），只能 `ref.read` 取一次快照：
/// 对端流尚未被订阅过时是 0，此时标签退化成「同步面板」。
// TODO(临时接线): 等同步面板有了自己的常驻入口（播放页按钮 / 侧边栏）后删除。
SheetAction syncPanelSheetAction(BuildContext context, {int onlinePeers = 0}) {
  return SheetAction(
    icon: Icons.cast_rounded,
    label: onlinePeers > 0 ? '同步面板 · $onlinePeers 台在线' : '同步面板',
    onTap: () => showSyncPanel(context),
  );
}

/// 同步面板：显示远端（私有组）详情与控制。
///
/// 三段式内容：
/// 1. 组概览：本机设备 + 组内在线成员（可切换查看某台）
/// 2. 远端详情：选中设备推送的播放快照（曲目 / 进度 / 队列位置）
/// 3. 控制：
///    - 本机为主控端 → 遥控对端播放、推送本机曲目（对端会先退出自己的漫游）
///    - 本机为被控端 → 跟随此设备（本机先退出漫游，再跟随对端队列）
///    - 断开连接
///
/// 数据源：[connectedPeersProvider]（在线成员）与 [remoteNowPlayingMapProvider]
/// （各成员最近一次推送的快照）。
class SyncPanel extends ConsumerStatefulWidget {
  const SyncPanel({super.key, this.embedded = false});

  /// 嵌入「局域网同步」页作为「播放同步与控制」区块时隐藏弹层外壳，
  /// 使用紧凑的非滚动内容交给页面 ListView 统一滚动。
  final bool embedded;

  @override
  ConsumerState<SyncPanel> createState() => _SyncPanelState();
}

class _SyncPanelState extends ConsumerState<SyncPanel> {
  /// 当前查看的对端 id；null 表示未选择（回落到组内第一台）。
  String? _selectedPeerId;

  /// 远端只在自己状态变化时广播，进度条要看起来连续就得本地补时：
  /// 播放中每秒重建一次，数值仍是"最后一次快照 + 本地经过时间"。
  Timer? _ticker;

  /// 拖动中的 seek 目标值（松手发送指令后清空）。
  double? _seekDraft;

  /// 最近一次快照对象及其到达时间，用于推算当前进度。
  RemoteNowPlaying? _stampedRemote;
  DateTime _stampAt = DateTime.now();

  @override
  void initState() {
    super.initState();
    // 面板打开时向组内所有在线设备索取一次快照：对端平时只在变化时广播，
    // 刚打开面板可能一条都没有（公共只读会话会被服务层拒绝，无副作用）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final svc = ref.read(lanSyncServiceProvider);
      for (final peer in ref.read(connectedPeersProvider)) {
        svc.requestRemoteState(peer.id);
      }
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mode = LanSyncMode.fromString(
      ref.watch(settingsProvider).lanSyncMode,
    );
    final identity = ref.watch(deviceIdentityProvider);
    final peers = ref.watch(connectedPeersProvider);
    final remotes = ref.watch(remoteNowPlayingMapProvider);

    final selected = _resolveSelected(peers);
    final remote = selected == null ? null : remotes[selected.id];
    _stamp(remote);
    _syncTicker(remote?.isPlaying ?? false);

    if (widget.embedded) {
      return BmCard(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (selected != null) ...[
              _MemberChips(
                peers: peers,
                remotes: remotes,
                selectedId: selected.id,
                horizontalPadding: BmTokens.s4,
                onSelect: _selectPeer,
              ),
              const _Hairline(),
            ],
            _buildBody(mode, selected, remote),
          ],
        ),
      );
    }

    final body = _buildBody(mode, selected, remote);
    final isHint = mode == LanSyncMode.off || selected == null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PanelHeader(
          mode: mode,
          localName: identity.name,
          onlineCount: peers.length,
          onManageDevices: _openDeviceManager,
        ),
        if (selected != null)
          _MemberChips(
            peers: peers,
            remotes: remotes,
            selectedId: selected.id,
            horizontalPadding: BmTokens.s5,
            onSelect: _selectPeer,
          ),
        const _Hairline(),
        // 提示态自然高度，不占满整张底部单；设备详情接 Flexible 滚动。
        if (isHint) body else Flexible(child: body),
      ],
    );
  }

  Widget _buildBody(
    LanSyncMode mode,
    PeerDevice? peer,
    RemoteNowPlaying? remote,
  ) {
    if (mode == LanSyncMode.off) {
      return _PanelHint(
        icon: Icons.wifi_off_rounded,
        title: '局域网同步已关闭',
        description: '在「设置 → 局域网同步」里选私有模式后，才能与其它设备互相同步与控制。',
        compact: widget.embedded,
        actionLabel: widget.embedded ? null : '设备管理',
        onAction: widget.embedded ? null : _openDeviceManager,
      );
    }
    if (peer == null) {
      return _PanelHint(
        icon: Icons.devices_other_rounded,
        title: '组内暂无在线设备',
        description: widget.embedded
            ? '已配对的设备会自动连接；未配对的设备请先在上方「配对与设备」完成配对。'
            : '同一 WiFi 下已配对的设备会自动连接；未配对的设备请先在设备管理页完成配对。',
        compact: widget.embedded,
        actionLabel: widget.embedded ? null : '设备管理',
        onAction: widget.embedded ? null : _openDeviceManager,
      );
    }

    final canControl = _canControl(peer);
    final music = remote?.music;
    final horizontal = widget.embedded ? BmTokens.s4 : BmTokens.s5;

    return ListView(
      shrinkWrap: true,
      physics: widget.embedded ? const NeverScrollableScrollPhysics() : null,
      padding: EdgeInsets.fromLTRB(
        horizontal,
        widget.embedded ? BmTokens.s4 : BmTokens.s3,
        horizontal,
        widget.embedded ? BmTokens.s4 : BmTokens.s6,
      ),
      children: [
        _DeviceSummary(peer: peer),
        const SizedBox(height: BmTokens.s3),
        if (remote == null || music == null)
          _NoSnapshotHint(onRefresh: () => _requestState(peer.id))
        else ...[
          _RemoteNowPlayingCard(
            remote: remote,
            position: _displayPosition(remote),
            canControl: canControl,
            seekDraft: _seekDraft,
            onSeekPreview: (value) => setState(() => _seekDraft = value),
            onSeekCommit: (value) {
              setState(() => _seekDraft = null);
              _send(
                peer.id,
                CmdActions.seek,
                payload: {'positionMs': value.round()},
              );
            },
          ),
          const SizedBox(height: BmTokens.s3),
          _RemoteTransport(
            enabled: canControl,
            playing: remote.isPlaying,
            onPrevious: () => _send(peer.id, CmdActions.prev),
            onPlayPause: () => _send(
              peer.id,
              remote.isPlaying ? CmdActions.pause : CmdActions.resume,
            ),
            onNext: () => _send(peer.id, CmdActions.next),
          ),
        ],
        const SizedBox(height: BmTokens.s4),
        _PanelActions(
          peerName: peer.name,
          hasRemoteQueue: (remote?.queue.isNotEmpty ?? false),
          canControl: canControl,
          onFollow: remote == null ? null : () => _followRemote(peer, remote),
          onPush: () => _pushCurrentMusic(peer),
          onDisconnect: () => _confirmDisconnect(peer),
        ),
        if (remote != null && remote.queue.isNotEmpty) ...[
          const SizedBox(height: BmTokens.s4),
          _RemoteQueue(
            remote: remote,
            enabled: canControl,
            onPick: (index) =>
                _send(peer.id, CmdActions.playAt, payload: {'index': index}),
          ),
        ],
      ],
    );
  }

  // ==================== 状态与动作 ====================

  PeerDevice? _resolveSelected(List<PeerDevice> peers) {
    if (peers.isEmpty) return null;
    for (final peer in peers) {
      if (peer.id == _selectedPeerId) return peer;
    }
    return peers.first;
  }

  /// 遥控需要"私有 + 已完成 token 握手"的会话。UI 只能近似判断
  /// （已配对 + 在线 + 对端私有模式），真正判定在
  /// [LanSyncService.sendRemoteCommand]：返回 false 时按"未就绪"提示。
  bool _canControl(PeerDevice peer) =>
      peer.isConnected && peer.isPaired && peer.mode.acceptsPrivate;

  void _stamp(RemoteNowPlaying? remote) {
    if (remote == null || identical(remote, _stampedRemote)) return;
    _stampedRemote = remote;
    _stampAt = DateTime.now();
  }

  /// 快照里的位置是"对端发送那一刻"的值，播放中时按本地经过时间外推。
  Duration _displayPosition(RemoteNowPlaying remote) {
    if (!remote.isPlaying) return remote.position;
    final estimated = remote.position + DateTime.now().difference(_stampAt);
    final total = remote.music?.duration;
    if (total != null && estimated > total) return total;
    return estimated;
  }

  void _syncTicker(bool needed) {
    if (!needed) {
      _ticker?.cancel();
      _ticker = null;
      return;
    }
    _ticker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  void _selectPeer(PeerDevice peer) {
    setState(() {
      _selectedPeerId = peer.id;
      _seekDraft = null;
    });
    _requestState(peer.id);
  }

  void _requestState(String peerId) {
    ref.read(lanSyncServiceProvider).requestRemoteState(peerId);
  }

  /// 发送一条遥控指令；发不出去时明确提示，避免用户以为"按了没反应"。
  void _send(String peerId, String action, {Map<String, dynamic>? payload}) {
    final ok = ref
        .read(lanSyncServiceProvider)
        .sendRemoteCommand(peerId, action, payload: payload);
    if (ok || !mounted) return;
    _toast('指令未发送：该设备未处于私有连接状态', status: BmToastStatus.error);
  }

  /// 让本机跟随选中设备的队列播放。
  ///
  /// 方向：本机是**被控端**，对端是主控端。因此只对齐队列与曲目序号、不对齐
  /// 播放位置（快照里的 position 可能已经过期，硬 seek 反而更不同步），
  /// 并由 `adoptRemotePlaylist` 负责退出本机正在进行的漫游。
  Future<void> _followRemote(PeerDevice peer, RemoteNowPlaying remote) async {
    if (remote.queue.isEmpty) {
      _toast('该设备没有共享队列（公共只读连接），无法跟随', status: BmToastStatus.error);
      return;
    }
    final coordinator = ref.read(playerCoordinatorProvider);
    final wasRoaming = coordinator.isRoaming;
    await coordinator.adoptRemotePlaylist(
      songs: remote.queue,
      index: remote.currentIndex,
    );
    if (!mounted) return;
    _toast(
      '已跟随「${peer.name}」的队列（${remote.queue.length} 首）'
      '${wasRoaming ? '，已退出漫游' : ''}',
      status: BmToastStatus.success,
    );
  }

  /// 把本机当前曲目推送到对端播放。
  ///
  /// 方向：本机是**主控端**，对端是被控端；被控端会在收到该指令时先退出
  /// 自己的漫游（见 [LanSyncService] 的 cmd 处理），无需本机额外通知。
  Future<void> _pushCurrentMusic(PeerDevice peer) async {
    final music = ref.read(playerCoordinatorProvider).currentMusic;
    if (music == null) {
      _toast('本机当前没有播放中的曲目', status: BmToastStatus.error);
      return;
    }
    try {
      // 推送前补齐 cid，保证对端拿到即可播放。
      final detailed = await ref.read(apiServiceProvider).ensureCid(music);
      if (!mounted) return;
      final ok = ref
          .read(lanSyncServiceProvider)
          .pushMusicToPeer(peer.id, detailed);
      if (ok) {
        _toast(
          '已推送到「${peer.name}」：${detailed.title}',
          status: BmToastStatus.success,
        );
      } else {
        _toast('推送失败：该设备未处于私有连接状态', status: BmToastStatus.error);
      }
    } catch (e) {
      if (mounted) _toast('推送失败：$e', status: BmToastStatus.error);
    }
  }

  Future<void> _confirmDisconnect(PeerDevice peer) async {
    final confirmed = await showBmDialog<bool>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '断开连接？',
        message: '确定断开与「${peer.name}」的连接？\n配对信息会保留，可在设备管理页再次连接。',
        destructive: true,
        actions: [
          BmDialogAction(
            label: '返回',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          BmDialogAction(
            label: '断开',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(lanSyncServiceProvider).disconnect(peer.id);
    if (!mounted) return;
    setState(() => _selectedPeerId = null);
    _toast('已断开与「${peer.name}」的连接', status: BmToastStatus.success);
  }

  /// 关闭面板并跳到设备管理页（配对、改设备名、看 PIN 都在那里）。
  void _openDeviceManager() {
    Navigator.pop(context);
    openLanSyncPage();
  }

  void _toast(String message, {BmToastStatus status = BmToastStatus.neutral}) {
    if (!mounted) return;
    showBmToast(context, message, status: status);
  }
}

// ==================== 结构件 ====================

/// 0.5px 分割线。
class _Hairline extends StatelessWidget {
  const _Hairline();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: BmTokens.hairlineWidth,
      child: ColoredBox(color: context.bmColors.hairline),
    );
  }
}

class _PanelHeader extends StatelessWidget {
  final LanSyncMode mode;
  final String localName;
  final int onlineCount;
  final VoidCallback onManageDevices;

  const _PanelHeader({
    required this.mode,
    required this.localName,
    required this.onlineCount,
    required this.onManageDevices,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final summary = mode == LanSyncMode.off
        ? '本机「$localName」· 同步已关闭'
        : '${_modeLabel(mode)} · 本机「$localName」· $onlineCount 台在线';

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        BmTokens.s5,
        BmTokens.s2,
        BmTokens.s4,
        BmTokens.s3,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '同步面板',
                  style: type.section.copyWith(color: colors.textPrimary),
                ),
                const SizedBox(height: 2),
                Text(
                  summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: type.caption.copyWith(color: colors.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: BmTokens.s3),
          _PillButton(
            label: '设备管理',
            icon: Icons.tune_rounded,
            dense: true,
            onTap: onManageDevices,
          ),
        ],
      ),
    );
  }

  static String _modeLabel(LanSyncMode m) {
    return switch (m) {
      LanSyncMode.off => '已关闭',
      LanSyncMode.private => '私有组',
      LanSyncMode.public => '公共只读',
    };
  }
}

/// 组员横向选择条：各在线对端（带播放状态指示），点击切换查看对象。
class _MemberChips extends StatelessWidget {
  final List<PeerDevice> peers;
  final Map<String, RemoteNowPlaying> remotes;
  final String selectedId;
  final double horizontalPadding;
  final void Function(PeerDevice peer) onSelect;

  const _MemberChips({
    required this.peers,
    required this.remotes,
    required this.selectedId,
    required this.horizontalPadding,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: BmTokens.controlMd + BmTokens.s2,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(
          horizontal: horizontalPadding,
          vertical: BmTokens.s1,
        ),
        itemCount: peers.length,
        separatorBuilder: (_, _) => const SizedBox(width: BmTokens.s2),
        itemBuilder: (context, index) {
          final peer = peers[index];
          return _MemberChip(
            name: peer.name,
            icon: platformIcon(peer.platform),
            selected: peer.id == selectedId,
            remote: remotes[peer.id],
            onTap: () => onSelect(peer),
          );
        },
      ),
    );
  }
}

class _MemberChip extends StatelessWidget {
  final String name;
  final IconData icon;
  final bool selected;
  final RemoteNowPlaying? remote;
  final VoidCallback onTap;

  const _MemberChip({
    required this.name,
    required this.icon,
    required this.selected,
    required this.remote,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final statusColor = remote == null
        ? colors.textTertiary
        : remote!.isPlaying
        ? colors.success
        : colors.warning;
    final duration = motionDuration(context, BmMotion.medium);

    return AnimatedContainer(
      duration: duration,
      curve: motionCurve(context, BmMotion.emphasized),
      decoration: BoxDecoration(
        color: selected ? colors.accentSoft : colors.fillMuted,
        borderRadius: BmTokens.rPillAll,
        border: Border.all(
          color: selected ? colors.accentBorder : colors.hairline,
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: BmPressable(
        onTap: onTap,
        borderRadius: BmTokens.rPillAll,
        pressScale: BmMotion.pressScale,
        semanticLabel: '$name，${selected ? '当前查看' : '点击查看'}',
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: BmTokens.s3),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: BmTokens.iconMenu,
                color: selected ? colors.accent : colors.textSecondary,
              ),
              const SizedBox(width: BmTokens.s1 + 2),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 120),
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: type.label.copyWith(
                    color: selected ? colors.textPrimary : colors.textSecondary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: BmTokens.s1 + 2),
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 选中设备的身份行：平台图标 + 名称 + 平台 + 模式徽标 + 连接状态。
class _DeviceSummary extends StatelessWidget {
  final PeerDevice peer;
  const _DeviceSummary({required this.peer});

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final color = platformColor(peer.platform);
    return Row(
      children: [
        Container(
          width: BmTokens.controlLg,
          height: BmTokens.controlLg,
          decoration: BoxDecoration(
            color: color.withValues(alpha: BmAlpha.selected),
            shape: BoxShape.circle,
          ),
          alignment: Alignment.center,
          child: Icon(
            platformIcon(peer.platform),
            size: BmTokens.icon,
            color: color,
          ),
        ),
        const SizedBox(width: BmTokens.s3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                peer.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: type.bodyStrong.copyWith(color: colors.textPrimary),
              ),
              const SizedBox(height: 2),
              Text(
                '${platformLabel(peer.platform)} · 已连接 · 最近 ${_formatClock(peer.lastSeen)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: type.caption.copyWith(color: colors.textSecondary),
              ),
            ],
          ),
        ),
        const SizedBox(width: BmTokens.s2),
        DeviceModeChip(peer.mode),
      ],
    );
  }

  static String _formatClock(DateTime time) {
    final h = time.hour.toString().padLeft(2, '0');
    final m = time.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}

/// 远端「正在播放」卡片：封面 + 元信息 + 可拖动进度条。
class _RemoteNowPlayingCard extends StatelessWidget {
  final RemoteNowPlaying remote;
  final Duration position;
  final bool canControl;
  final double? seekDraft;
  final ValueChanged<double> onSeekPreview;
  final ValueChanged<double> onSeekCommit;

  const _RemoteNowPlayingCard({
    required this.remote,
    required this.position,
    required this.canControl,
    required this.seekDraft,
    required this.onSeekPreview,
    required this.onSeekCommit,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final music = remote.music!;
    final total = music.duration;
    final totalMs = total?.inMilliseconds ?? 0;
    final currentMs = position.inMilliseconds.clamp(0, totalMs).toDouble();
    final draft = seekDraft;
    final shownMs = draft ?? currentMs;

    return Container(
      padding: const EdgeInsets.all(BmTokens.s3),
      decoration: BoxDecoration(
        color: colors.fillMuted,
        borderRadius: BmTokens.r14All,
        border: Border.all(
          color: colors.hairline,
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _CoverArt(url: music.coverUrl),
              const SizedBox(width: BmTokens.s3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      music.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: type.bodyStrong.copyWith(
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      music.artist.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: type.caption.copyWith(color: colors.textSecondary),
                    ),
                    const SizedBox(height: BmTokens.s1 + 2),
                    Row(
                      children: [
                        Icon(
                          remote.isPlaying
                              ? Icons.graphic_eq_rounded
                              : Icons.pause_circle_outline_rounded,
                          size: BmTokens.iconInline,
                          color: remote.isPlaying
                              ? colors.success
                              : colors.warning,
                        ),
                        const SizedBox(width: BmTokens.s1),
                        Text(
                          remote.isPlaying ? '正在播放' : '已暂停',
                          style: type.micro.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                        if (remote.queue.isNotEmpty) ...[
                          const SizedBox(width: BmTokens.s2),
                          Text(
                            '队列 ${remote.currentIndex + 1}/${remote.queue.length}',
                            style: BmTypography.numeric(
                              type.micro.copyWith(color: colors.textTertiary),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: BmTokens.s1),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: colors.accent,
              inactiveTrackColor: colors.lineStrong,
              thumbColor: colors.accent,
              overlayColor: colors.accentSoft,
            ),
            child: Slider(
              value: totalMs == 0 ? 0 : shownMs.toDouble(),
              max: totalMs == 0 ? 1 : totalMs.toDouble(),
              // 没有总时长 / 不可遥控时进度条只做展示。
              onChanged: (canControl && totalMs > 0) ? onSeekPreview : null,
              onChangeEnd: (canControl && totalMs > 0) ? onSeekCommit : null,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: BmTokens.s2),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  formatDuration(Duration(milliseconds: shownMs.round())),
                  style: BmTypography.numeric(
                    type.micro.copyWith(color: colors.textSecondary),
                  ),
                ),
                Text(
                  total == null ? '--:--' : formatDuration(total),
                  style: BmTypography.numeric(
                    type.micro.copyWith(color: colors.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CoverArt extends StatelessWidget {
  final String url;
  const _CoverArt({required this.url});

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BmTokens.albumArtRadius,
      child: SizedBox(
        width: 64,
        height: 64,
        child: url.isEmpty
            ? const _CoverFallback()
            : Image.network(
                biliSquareUrl(url, 128),
                fit: BoxFit.cover,
                cacheWidth: 128,
                headers: NetworkConfig.biliHeaders,
                errorBuilder: (_, _, _) => const _CoverFallback(),
              ),
      ),
    );
  }
}

class _CoverFallback extends StatelessWidget {
  const _CoverFallback();

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    return ColoredBox(
      color: colors.bgDeep,
      child: Icon(
        Icons.music_note_rounded,
        color: colors.textTertiary,
        size: BmTokens.iconLarge,
      ),
    );
  }
}

/// 远端传输控制：上一首 / 播放暂停 / 下一首。
class _RemoteTransport extends StatelessWidget {
  final bool enabled;
  final bool playing;
  final VoidCallback onPrevious;
  final VoidCallback onPlayPause;
  final VoidCallback onNext;

  const _RemoteTransport({
    required this.enabled,
    required this.playing,
    required this.onPrevious,
    required this.onPlayPause,
    required this.onNext,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _CircleButton(
          icon: Icons.skip_previous_rounded,
          diameter: BmTokens.touchScreen,
          iconSize: BmTokens.iconLarge,
          background: colors.fillMuted,
          foreground: colors.textPrimary,
          semanticLabel: '远端上一首',
          onTap: enabled ? onPrevious : null,
        ),
        const SizedBox(width: BmTokens.s4),
        _CircleButton(
          icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          diameter: 56,
          iconSize: 30,
          background: colors.accent,
          foreground: colors.onAccent,
          semanticLabel: playing ? '远端暂停' : '远端播放',
          onTap: enabled ? onPlayPause : null,
        ),
        const SizedBox(width: BmTokens.s4),
        _CircleButton(
          icon: Icons.skip_next_rounded,
          diameter: BmTokens.touchScreen,
          iconSize: BmTokens.iconLarge,
          background: colors.fillMuted,
          foreground: colors.textPrimary,
          semanticLabel: '远端下一首',
          onTap: enabled ? onNext : null,
        ),
      ],
    );
  }
}

/// 圆形播放控制按钮。
class _CircleButton extends StatelessWidget {
  const _CircleButton({
    required this.icon,
    required this.diameter,
    required this.iconSize,
    required this.background,
    required this.foreground,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  final double diameter;
  final double iconSize;
  final Color background;
  final Color foreground;
  final String semanticLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final button = Container(
      width: diameter,
      height: diameter,
      decoration: BoxDecoration(color: background, shape: BoxShape.circle),
      child: BmPressable(
        onTap: onTap,
        enabled: onTap != null,
        borderRadius: BmTokens.rPillAll,
        pressScale: BmMotion.pressScale,
        semanticLabel: semanticLabel,
        overlayColor: background == colors.accent
            ? colors.onAccent.withValues(alpha: BmAlpha.pressed)
            : null,
        child: Center(
          child: Icon(icon, size: iconSize, color: foreground),
        ),
      ),
    );
    return Tooltip(message: semanticLabel, child: button);
  }
}

/// 面板动作区：推送本机曲目（本机为主控端）/ 跟随此设备（本机为被控端）/
/// 断开连接。
///
/// 按钮顺序按"控制方向"排：先"我把音乐送过去"，再"我跟着它听"——
/// 反过来容易被读成同义动作。
class _PanelActions extends StatelessWidget {
  final String peerName;
  final bool hasRemoteQueue;
  final bool canControl;
  final VoidCallback? onFollow;
  final VoidCallback onPush;
  final VoidCallback onDisconnect;

  const _PanelActions({
    required this.peerName,
    required this.hasRemoteQueue,
    required this.canControl,
    required this.onFollow,
    required this.onPush,
    required this.onDisconnect,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _PillButton(
                  label: '推送本机曲目',
                  icon: Icons.cast_connected_rounded,
                  variant: _ButtonVariant.primary,
                  onTap: canControl ? onPush : null,
                ),
              ),
              const SizedBox(width: BmTokens.s2),
              Expanded(
                child: _PillButton(
                  label: '跟随此设备',
                  icon: Icons.swap_horiz_rounded,
                  variant: _ButtonVariant.soft,
                  onTap: hasRemoteQueue ? onFollow : null,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: BmTokens.s2),
        _PillButton(
          label: '断开与「$peerName」的连接',
          icon: Icons.link_off_rounded,
          variant: _ButtonVariant.danger,
          onTap: onDisconnect,
        ),
      ],
    );
  }
}

/// 远端共享队列（私有会话才有），点击切到对应对端曲目。
class _RemoteQueue extends StatelessWidget {
  final RemoteNowPlaying remote;
  final bool enabled;
  final void Function(int index) onPick;

  const _RemoteQueue({
    required this.remote,
    required this.enabled,
    required this.onPick,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              Icons.queue_music_rounded,
              size: BmTokens.iconMenu,
              color: colors.textSecondary,
            ),
            const SizedBox(width: BmTokens.s1 + 2),
            Expanded(
              child: Text(
                '远端队列（${remote.queue.length} 首）',
                style: type.label.copyWith(
                  color: colors.textSecondary,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.2,
                ),
              ),
            ),
            if (enabled)
              Text(
                '点按切歌',
                style: type.micro.copyWith(color: colors.textTertiary),
              ),
          ],
        ),
        const SizedBox(height: BmTokens.s2),
        Container(
          decoration: BoxDecoration(
            color: colors.fillMuted,
            borderRadius: BmTokens.r14All,
            border: Border.all(
              color: colors.hairline,
              width: BmTokens.hairlineWidth,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200),
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: remote.queue.length,
              separatorBuilder: (_, _) => Padding(
                padding: const EdgeInsets.only(left: 40),
                child: _Hairline(),
              ),
              itemBuilder: (context, index) {
                final music = remote.queue[index];
                final isCurrent = index == remote.currentIndex;
                return BmPressable(
                  onTap: enabled ? () => onPick(index) : null,
                  enabled: enabled,
                  selected: isCurrent,
                  selectedColor: colors.accentSoft,
                  borderRadius: BorderRadius.zero,
                  semanticLabel: music.title,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: BmTokens.s3,
                      vertical: BmTokens.s2 + 1,
                    ),
                    child: Row(
                      children: [
                        SizedBox(
                          width: BmTokens.iconMenu,
                          child: Icon(
                            isCurrent
                                ? Icons.graphic_eq_rounded
                                : Icons.music_note_rounded,
                            size: BmTokens.iconMenu,
                            color: isCurrent
                                ? colors.accent
                                : colors.textTertiary,
                          ),
                        ),
                        const SizedBox(width: BmTokens.s2),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                music.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: type.label.copyWith(
                                  color: isCurrent
                                      ? colors.textPrimary
                                      : colors.textSecondary,
                                  fontWeight: isCurrent
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                music.artist.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: type.caption.copyWith(
                                  color: colors.textTertiary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (music.duration != null) ...[
                          const SizedBox(width: BmTokens.s2),
                          Text(
                            formatDuration(music.duration!),
                            style: BmTypography.numeric(
                              type.micro.copyWith(color: colors.textTertiary),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// 还没收到对端快照时的占位（可手动索取一次）。
class _NoSnapshotHint extends StatelessWidget {
  final VoidCallback onRefresh;
  const _NoSnapshotHint({required this.onRefresh});

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    return Container(
      decoration: BoxDecoration(
        color: colors.fillMuted,
        borderRadius: BmTokens.r14All,
        border: Border.all(
          color: colors.hairline,
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: BmEmptyState(
        compact: true,
        icon: Icons.cloud_sync_outlined,
        title: '尚未收到该设备的播放快照',
        message: '对端只在播放状态变化时广播，可手动索取一次。',
        action: _PillButton(
          label: '索取快照',
          icon: Icons.refresh_rounded,
          variant: _ButtonVariant.soft,
          dense: true,
          onTap: onRefresh,
        ),
      ),
    );
  }
}

/// 空的组 / 未开启同步时的整页提示。
class _PanelHint extends StatelessWidget {
  final IconData icon;
  final String title;
  final String description;

  /// 可选的动作按钮（如"设备管理"）；为空时不渲染。
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool compact;

  const _PanelHint({
    required this.icon,
    required this.title,
    required this.description,
    this.actionLabel,
    this.onAction,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final label = actionLabel;
    final action = label != null && onAction != null
        ? _PillButton(
            label: label,
            icon: Icons.tune_rounded,
            variant: _ButtonVariant.soft,
            dense: true,
            onTap: onAction,
          )
        : null;
    return BmEmptyState(
      icon: icon,
      title: title,
      message: description,
      compact: compact,
      action: action,
    );
  }
}

enum _ButtonVariant { neutral, primary, soft, danger }

/// 胶囊按钮：主操作 accent 实底，软操作 accentSoft 底，危险操作 danger 浅底，
/// 其余 `fillMuted` 中性底。
class _PillButton extends StatelessWidget {
  const _PillButton({
    required this.label,
    this.icon,
    this.onTap,
    this.variant = _ButtonVariant.neutral,
    this.dense = false,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final _ButtonVariant variant;

  /// 紧凑档（34 高）；默认 40 高。
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final enabled = onTap != null;
    final (background, foreground) = switch (variant) {
      _ButtonVariant.primary => (colors.accent, colors.onAccent),
      _ButtonVariant.soft => (colors.accentSoft, colors.accentDeep),
      _ButtonVariant.danger => (
        colors.danger.withValues(alpha: BmAlpha.selected),
        colors.danger,
      ),
      _ButtonVariant.neutral => (colors.fillMuted, colors.textPrimary),
    };
    final iconData = icon;

    return Container(
      constraints: BoxConstraints(
        minHeight: dense ? BmTokens.controlMd : BmTokens.controlLg,
      ),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BmTokens.rPillAll,
      ),
      child: BmPressable(
        onTap: onTap,
        enabled: enabled,
        borderRadius: BmTokens.rPillAll,
        pressScale: BmMotion.pressScale,
        semanticLabel: label,
        overlayColor: variant == _ButtonVariant.primary
            ? colors.onAccent.withValues(alpha: BmAlpha.pressed)
            : null,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: BmTokens.s3,
              vertical: BmTokens.s1,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (iconData != null) ...[
                  Icon(iconData, size: BmTokens.iconMenu, color: foreground),
                  const SizedBox(width: BmTokens.s1 + 2),
                ],
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: type.label.copyWith(
                      color: foreground,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
