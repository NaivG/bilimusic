import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/domain/lan_sync_mode.dart';
import 'package:bilimusic/domain/peer_device.dart';
import 'package:bilimusic/features/lan_sync/lan_sync_providers.dart';
import 'package:bilimusic/features/lan_sync/services/device_identity.dart';
import 'package:bilimusic/features/lan_sync/services/lan_sync_service.dart';
import 'package:bilimusic/features/lan_sync/services/pairing_service.dart';
import 'package:bilimusic/features/lan_sync/ui/device_tile.dart';
import 'package:bilimusic/features/lan_sync/ui/device_visuals.dart';
import 'package:bilimusic/features/lan_sync/ui/pair_qr_dialog.dart';
import 'package:bilimusic/features/lan_sync/ui/pair_request_dialog.dart';
import 'package:bilimusic/features/lan_sync/ui/playlist_sync_section.dart';
import 'package:bilimusic/features/lan_sync/ui/sync_panel.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/ui/controls/bm_field.dart';
import 'package:bilimusic/shared/ui/controls/bm_icon_button.dart';
import 'package:bilimusic/shared/ui/overlay/bm_dialog.dart';
import 'package:bilimusic/shared/ui/overlay/bm_toast.dart';
import 'package:bilimusic/shared/ui/status/bm_empty.dart';
import 'package:bilimusic/shared/ui/surfaces/bm_card.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/clipboard_helpers.dart';
import 'package:bilimusic/shared/utils/responsive.dart';
import 'package:bilimusic/shared/widgets/auto_appbar.dart';

/// 局域网同步页（所有 LAN Sync 操作的统一入口）。
///
/// 从上到下：
/// 1. 本机信息卡：设备名、平台、ID、当前 PIN、二维码
/// 2. 配对与设备：已配对 / 可发现设备列表与配对、连接、断开、取消配对
/// 3. 播放同步与控制：嵌入 `SyncPanel` 的远端播放、遥控、推送/跟随、队列
/// 4. 歌单同步：可同步歌单开关、全局发起同步与冲突合并结果
class LanSyncPage extends ConsumerStatefulWidget {
  const LanSyncPage({super.key});

  @override
  ConsumerState<LanSyncPage> createState() => _LanSyncPageState();
}

class _LanSyncPageState extends ConsumerState<LanSyncPage> {
  StreamSubscription<PinRequest>? _pinSub;

  @override
  void initState() {
    super.initState();
    // 监听 PIN 请求：弹"对方请求配对"对话框
    _pinSub = ref
        .read(lanSyncServiceProvider)
        .pinRequests
        .listen(_onPinRequest);
  }

  @override
  void dispose() {
    _pinSub?.cancel();
    super.dispose();
  }

  void _onPinRequest(PinRequest req) {
    if (!mounted) return;
    showBmDialog<void>(
      context: context,
      builder: (_) =>
          PairRequestDialog(peerId: req.peerId, peerName: req.peerName),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final identity = ref.watch(deviceIdentityProvider);
    final pairing = ref.watch(pairingServiceProvider);
    final peersAsync = ref.watch(peersProvider);

    final mode = LanSyncMode.fromString(settings.lanSyncMode);
    final isLandscape = LandscapeBreakpoints.shouldUseLandscapeLayout(context);
    // 与设置页一致：竖屏由各组自己的 16 边距负责，横屏再补到 30。
    final groupInset = isLandscape ? BmTokens.contentInset - BmTokens.s4 : 0.0;

    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AutoAppBar.generateAppBar(context: context, title: '局域网同步'),
      body: ListView(
        padding: EdgeInsets.only(
          bottom: BmTokens.s6 + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          Padding(
            padding: EdgeInsets.symmetric(horizontal: groupInset),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (mode == LanSyncMode.off)
                  const _OffModeHint()
                else ...[
                  _SelfCard(
                    name: identity.name,
                    platform: identity.platform,
                    id: identity.id,
                    pin: pairing.currentPin,
                    mode: mode,
                    onChangeName: () => _editDeviceName(identity.name),
                    onShowQr: () => _showQr(identity, pairing),
                    onRotatePin: () => _rotatePin(pairing),
                  ),
                  peersAsync.when(
                    data: (peers) => _PeerSection(
                      peers: peers,
                      localMode: mode,
                      onPair: (peer, pin) => _startPairWithDialog(peer, pin),
                      onConnectPublic: (peer) =>
                          ref.read(lanSyncServiceProvider).connectPublic(peer),
                      onConnectPaired: (peer) =>
                          ref.read(lanSyncServiceProvider).connectPaired(peer),
                      onDisconnect: (id) =>
                          ref.read(lanSyncServiceProvider).disconnect(id),
                      onUnpair: (id) =>
                          ref.read(lanSyncServiceProvider).unpair(id),
                    ),
                    loading: () => _GroupBlock(
                      title: '配对与设备',
                      child: BmCard(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: BmTokens.s8,
                          ),
                          child: Center(
                            child: SizedBox(
                              width: BmTokens.iconLarge,
                              height: BmTokens.iconLarge,
                              child: const CircularProgressIndicator(
                                strokeWidth: 2,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    error: (e, _) => _GroupBlock(
                      title: '配对与设备',
                      child: BmCard(
                        child: BmEmptyState(
                          compact: true,
                          icon: Icons.error_outline_rounded,
                          title: '加载设备列表失败',
                          message: '$e',
                        ),
                      ),
                    ),
                  ),
                  const _GroupBlock(
                    title: '播放同步与控制',
                    child: SyncPanel(embedded: true),
                  ),
                  const SizedBox(height: BmTokens.s4),
                  const PlaylistSyncSection(),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _editDeviceName(String current) async {
    final newName = await showBmDialog<String>(
      context: context,
      builder: (_) => _EditDeviceNameDialog(initialName: current),
    );
    if (newName == null || newName.trim().isEmpty) return;
    await ref.read(deviceIdentityProvider).setName(newName.trim());
    // 同步到 SettingsManager（让持久化覆盖 LAN 自身）
    await ref
        .read(settingsProvider.notifier)
        .setLanSyncDeviceName(newName.trim());
    if (mounted) setState(() {});
  }

  Future<void> _showQr(DeviceIdentity identity, PairingService pairing) async {
    await showBmDialog<void>(
      context: context,
      builder: (_) => PairQrDialog(
        deviceId: identity.id,
        deviceName: identity.name,
        pin: pairing.currentPin,
      ),
    );
  }

  Future<void> _rotatePin(PairingService pairing) async {
    final confirm = await showBmDialog<bool>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '重置 PIN？',
        message: '重置后其他设备需要重新输入新 PIN 才能连接。',
        destructive: true,
        actions: [
          BmDialogAction(
            label: '取消',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          BmDialogAction(
            label: '重置',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (confirm == true) {
      await pairing.rotatePin();
      if (mounted) setState(() {});
    }
  }

  /// 主动发起配对：发起后台连接 → 弹"等待对方响应"模态框 → 监听结果关闭。
  Future<void> _startPairWithDialog(PeerDevice peer, String pin) async {
    final svc = ref.read(lanSyncServiceProvider);
    unawaited(svc.pairWith(peer, pin));
    if (!mounted) return;
    final result = await showBmDialog<PairingResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _WaitingForPeerDialog(peer: peer),
    );
    if (!mounted) return;
    if (result?.ok == true) {
      showBmToast(
        context,
        '与 ${peer.name} 配对成功',
        status: BmToastStatus.success,
      );
    } else {
      showBmToast(
        context,
        '与 ${peer.name} 配对失败：${result?.reason ?? "对方无响应"}',
        status: BmToastStatus.error,
      );
    }
  }
}

/// 修改设备名面板：输入控制器随对话框路由释放。
class _EditDeviceNameDialog extends StatefulWidget {
  const _EditDeviceNameDialog({required this.initialName});

  final String initialName;

  @override
  State<_EditDeviceNameDialog> createState() => _EditDeviceNameDialogState();
}

class _EditDeviceNameDialogState extends State<_EditDeviceNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_controller.text);

  @override
  Widget build(BuildContext context) {
    return BmDialog(
      title: '修改设备名',
      hasFields: true,
      content: BmField(
        controller: _controller,
        hintText: '对方看到的名称',
        autofocus: true,
        maxLength: 24,
        textInputAction: TextInputAction.done,
        onSubmitted: (value) => Navigator.of(context).pop(value),
      ),
      actions: [
        BmDialogAction(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        BmDialogAction(label: '保存', onPressed: _submit),
      ],
    );
  }
}

class _OffModeHint extends StatelessWidget {
  const _OffModeHint();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        BmTokens.s4,
        BmTokens.s5,
        BmTokens.s4,
        0,
      ),
      child: const BmCard(
        child: BmEmptyState(
          icon: Icons.wifi_off_rounded,
          title: '局域网同步已关闭',
          message: '请先在「设置 → 局域网同步」中选择「私有」或「公共」模式，才能发现设备并同步。',
        ),
      ),
    );
  }
}

/// 设置页风格的分组标题 + 卡片。
class _GroupBlock extends StatelessWidget {
  const _GroupBlock({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        BmTokens.s4,
        BmTokens.s5,
        BmTokens.s4,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [_GroupLabel(title), child],
      ),
    );
  }
}

class _GroupLabel extends StatelessWidget {
  const _GroupLabel(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Padding(
      padding: const EdgeInsets.only(
        left: BmTokens.s1,
        right: BmTokens.s1,
        bottom: BmTokens.s2 / 2,
      ),
      child: Text(
        title,
        style: type.label.copyWith(
          color: colors.textSecondary,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}

class _CardDivider extends StatelessWidget {
  const _CardDivider();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: BmTokens.s4),
      child: SizedBox(
        height: BmTokens.hairlineWidth,
        child: ColoredBox(color: context.bmColors.hairline),
      ),
    );
  }
}

class _SelfCard extends StatelessWidget {
  const _SelfCard({
    required this.name,
    required this.platform,
    required this.id,
    required this.pin,
    required this.mode,
    required this.onChangeName,
    required this.onShowQr,
    required this.onRotatePin,
  });

  final String name;
  final String platform;
  final String id;
  final String pin;
  final LanSyncMode mode;
  final VoidCallback onChangeName;
  final VoidCallback onShowQr;
  final VoidCallback onRotatePin;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final platformAccent = platformColor(platform);
    final pinReady = pin.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        BmTokens.s4,
        BmTokens.s5,
        BmTokens.s4,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _GroupLabel('本机设备'),
          BmCard(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(BmTokens.s4),
                  child: Row(
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: platformAccent.withValues(
                            alpha: BmAlpha.selected,
                          ),
                          borderRadius: BmTokens.r14All,
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          platformIcon(platform),
                          size: BmTokens.iconLarge,
                          color: platformAccent,
                        ),
                      ),
                      const SizedBox(width: BmTokens.s3),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: type.bodyStrong.copyWith(
                                      color: colors.textPrimary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: BmTokens.s2),
                                DeviceModeChip(mode),
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              platformLabel(platform),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: type.caption.copyWith(
                                color: colors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: BmTokens.s2),
                      BmIconButton(
                        icon: Icons.qr_code_2_rounded,
                        tooltip: '显示配对二维码',
                        soft: true,
                        onPressed: onShowQr,
                      ),
                    ],
                  ),
                ),
                const _CardDivider(),
                _InfoRow(
                  label: '设备名',
                  value: name,
                  trailing: BmIconButton(
                    icon: Icons.edit_outlined,
                    tooltip: '修改设备名',
                    size: BmIconButtonSize.sm,
                    onPressed: onChangeName,
                  ),
                ),
                const _CardDivider(),
                _InfoRow(label: '平台', value: platformLabel(platform)),
                const _CardDivider(),
                _InfoRow(
                  label: '设备 ID',
                  value: id,
                  monospace: true,
                  trailing: BmIconButton(
                    icon: Icons.copy_rounded,
                    tooltip: '复制设备 ID',
                    size: BmIconButtonSize.sm,
                    onPressed: () => copyToClipboard(context, id),
                  ),
                ),
                const _CardDivider(),
                _InfoRow(
                  label: '配对 PIN',
                  value: pinReady ? pin : '未加载',
                  monospace: pinReady,
                  emphasize: pinReady,
                  valueColor: pinReady
                      ? colors.textPrimary
                      : colors.textTertiary,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      BmIconButton(
                        icon: Icons.copy_rounded,
                        tooltip: '复制 PIN',
                        size: BmIconButtonSize.sm,
                        onPressed: pinReady
                            ? () => copyToClipboard(context, pin)
                            : null,
                      ),
                      BmIconButton(
                        icon: Icons.refresh_rounded,
                        tooltip: '重置 PIN',
                        size: BmIconButtonSize.sm,
                        onPressed: onRotatePin,
                      ),
                    ],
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

/// 左标签 / 右值的单行信息。长值单行省略，由 trailing 提供编辑、复制等动作。
class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.label,
    required this.value,
    this.monospace = false,
    this.emphasize = false,
    this.valueColor,
    this.trailing,
  });

  final String label;
  final String value;
  final bool monospace;
  final bool emphasize;
  final Color? valueColor;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final style = monospace
        ? BmTypography.numeric(
            type.label.copyWith(
              fontFamily: 'monospace',
              fontSize: emphasize ? 15 : 13,
              fontWeight: emphasize ? FontWeight.w700 : FontWeight.w500,
              letterSpacing: emphasize ? 1.2 : 0.2,
              color: valueColor ?? colors.textPrimary,
            ),
          )
        : type.body.copyWith(color: valueColor ?? colors.textPrimary);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          BmTokens.s4,
          BmTokens.s1 / 2,
          BmTokens.s2,
          BmTokens.s1 / 2,
        ),
        child: Row(
          children: [
            SizedBox(
              width: 76,
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: type.caption.copyWith(color: colors.textTertiary),
              ),
            ),
            Expanded(
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: BmTokens.s1),
              trailing!,
            ],
          ],
        ),
      ),
    );
  }
}

/// 主动方（A）发起配对后的"等待 B 端响应"模态框。
///
/// 监听 [LanSyncService.pairingResults] 流；当收到对端 peerId 匹配的结果
/// （成功 / 失败 / 取消）时自动关闭并把 [PairingResult] 返回给调用方。
class _WaitingForPeerDialog extends ConsumerStatefulWidget {
  final PeerDevice peer;
  const _WaitingForPeerDialog({required this.peer});

  @override
  ConsumerState<_WaitingForPeerDialog> createState() =>
      _WaitingForPeerDialogState();
}

class _WaitingForPeerDialogState extends ConsumerState<_WaitingForPeerDialog> {
  StreamSubscription<PairingResult>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = ref.read(lanSyncServiceProvider).pairingResults.listen(_onResult);
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _onResult(PairingResult r) {
    if (r.peerId != widget.peer.id) return;
    if (!mounted) return;
    Navigator.pop(context, r);
  }

  void _onCancel() {
    ref.read(lanSyncServiceProvider).cancelInitiatedPairing(widget.peer.id);
    // cancelInitiatedPairing 自身会推一条 PairingResult 触发关闭，无需手动 pop
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final pin = ref.watch(pairingServiceProvider).currentPin;
    final pinReady = pin.isNotEmpty;
    return BmDialog(
      title: '等待对方响应',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: BmTokens.iconLarge + BmTokens.s1,
            height: BmTokens.iconLarge + BmTokens.s1,
            child: CircularProgressIndicator(strokeWidth: 3),
          ),
          const SizedBox(height: BmTokens.s4),
          Text(
            '正在等待 ${widget.peer.name} 在其设备上确认配对…',
            textAlign: TextAlign.center,
            style: type.body.copyWith(color: colors.textPrimary),
          ),
          const SizedBox(height: BmTokens.s2),
          Text(
            '请在对方设备的「配对请求」弹窗中输入以下本机的 6 位 PIN：',
            textAlign: TextAlign.center,
            style: type.caption.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: BmTokens.s3),
          Container(
            padding: const EdgeInsets.fromLTRB(
              BmTokens.s4,
              BmTokens.s3,
              BmTokens.s2,
              BmTokens.s3,
            ),
            decoration: BoxDecoration(
              color: colors.fillMuted,
              borderRadius: BmTokens.r14All,
              border: Border.all(
                color: colors.hairline,
                width: BmTokens.hairlineWidth,
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '本机配对 PIN',
                        style: type.caption.copyWith(
                          color: colors.textTertiary,
                        ),
                      ),
                      const SizedBox(height: BmTokens.s1 / 2),
                      Text(
                        pinReady ? pin : '未加载',
                        style: BmTypography.numeric(
                          type.section.copyWith(
                            color: pinReady
                                ? colors.textPrimary
                                : colors.textTertiary,
                            fontFamily: pinReady ? 'monospace' : null,
                            fontWeight: FontWeight.w700,
                            letterSpacing: pinReady ? 4 : null,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                BmIconButton(
                  icon: Icons.copy_rounded,
                  tooltip: '复制 PIN',
                  soft: true,
                  onPressed: pinReady
                      ? () => copyToClipboard(context, pin)
                      : null,
                ),
              ],
            ),
          ),
        ],
      ),
      actions: [BmDialogAction(label: '取消配对', onPressed: _onCancel)],
    );
  }
}

class _PeerSection extends StatelessWidget {
  final List<PeerDevice> peers;
  final LanSyncMode localMode;
  final void Function(PeerDevice peer, String pin) onPair;
  final void Function(PeerDevice peer) onConnectPublic;
  final void Function(PeerDevice peer) onConnectPaired;
  final void Function(String peerId) onDisconnect;
  final void Function(String peerId) onUnpair;

  const _PeerSection({
    required this.peers,
    required this.localMode,
    required this.onPair,
    required this.onConnectPublic,
    required this.onConnectPaired,
    required this.onDisconnect,
    required this.onUnpair,
  });

  @override
  Widget build(BuildContext context) {
    final paired = peers.where((p) => p.isPaired).toList();
    final unpaired = peers.where((p) => !p.isPaired).toList();

    if (peers.isEmpty) {
      return const _GroupBlock(
        title: '配对与设备',
        child: BmCard(
          child: BmEmptyState(
            compact: true,
            icon: Icons.search_off_rounded,
            title: '暂未发现局域网内的其他设备',
            message: '请确认所有设备连接到同一 WiFi / 路由器',
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (paired.isNotEmpty)
          _GroupBlock(
            title: '已配对设备',
            child: _buildDeviceCard(
              paired.map((p) {
                // 已配对但当前离线(mDNS lost 但 isPaired 仍为 true)时 p.host
                // 仍指向最后一次见到时的地址,点「连接」由服务层负责 connect 失败处理
                return DeviceTile(
                  peer: p,
                  onConnectPairedTap: p.isConnected
                      ? null
                      : () => onConnectPaired(p),
                  onDisconnectTap: p.isConnected
                      ? () => _confirmDisconnect(context, p, onDisconnect)
                      : null,
                  onUnpairTap: p.isConnected
                      ? () => _confirmUnpair(context, p, onUnpair)
                      : null,
                );
              }).toList(),
            ),
          ),
        if (unpaired.isNotEmpty)
          _GroupBlock(
            title: '可发现设备',
            child: _buildDeviceCard(
              unpaired.map((p) {
                final requiresPrivate =
                    localMode.acceptsPrivate && p.mode.acceptsPrivate;
                // 公共模式已连接的对端会落到这里(无配对概念),
                // 同样需要能断开 → 总是注入 onDisconnectTap,DeviceTile 内部按状态分发
                return DeviceTile(
                  peer: p,
                  requiresPrivate: requiresPrivate,
                  onPairTap: () => _onUnpairedTap(
                    context: context,
                    peer: p,
                    requiresPrivate: requiresPrivate,
                    onPair: onPair,
                    onConnectPublic: onConnectPublic,
                  ),
                  onDisconnectTap: p.isConnected
                      ? () => _confirmDisconnect(context, p, onDisconnect)
                      : null,
                );
              }).toList(),
            ),
          ),
      ],
    );
  }

  Widget _buildDeviceCard(List<Widget> tiles) {
    return BmCard(
      child: Column(
        children: [
          for (var i = 0; i < tiles.length; i++) ...[
            if (i > 0) const _CardDivider(),
            tiles[i],
          ],
        ],
      ),
    );
  }

  Future<void> _onUnpairedTap({
    required BuildContext context,
    required PeerDevice peer,
    required bool requiresPrivate,
    required void Function(PeerDevice, String) onPair,
    required void Function(PeerDevice) onConnectPublic,
  }) async {
    if (requiresPrivate) {
      await _promptPin(context, peer, onPair);
    } else {
      onConnectPublic(peer);
    }
  }

  Future<void> _confirmDisconnect(
    BuildContext context,
    PeerDevice peer,
    void Function(String) onDisconnect,
  ) async {
    final ok = await showBmDialog<bool>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '断开连接？',
        message: '确定断开与 "${peer.name}" 的连接？\n配对信息会保留,可在列表中再次连接。',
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
    if (ok == true) onDisconnect(peer.id);
  }

  Future<void> _confirmUnpair(
    BuildContext context,
    PeerDevice peer,
    void Function(String) onUnpair,
  ) async {
    final ok = await showBmDialog<bool>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '取消配对？',
        message: '确定取消与 "${peer.name}" 的配对？\n需要重新输入 PIN 才能再次连接。',
        destructive: true,
        actions: [
          BmDialogAction(
            label: '返回',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          BmDialogAction(
            label: '取消配对',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (ok == true) onUnpair(peer.id);
  }

  Future<void> _promptPin(
    BuildContext context,
    PeerDevice peer,
    void Function(PeerDevice, String) onPair,
  ) async {
    final pin = await showBmDialog<String>(
      context: context,
      builder: (_) => _EnterPinDialog(peerName: peer.name),
    );
    if (pin == null || pin.length != 6) return;
    onPair(peer, pin);
  }
}

/// 主动配对时输入对方设备 PIN 的面板。
class _EnterPinDialog extends StatefulWidget {
  const _EnterPinDialog({required this.peerName});

  final String peerName;

  @override
  State<_EnterPinDialog> createState() => _EnterPinDialogState();
}

class _EnterPinDialogState extends State<_EnterPinDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String get _pin => _controller.text.trim();

  void _submit() {
    final pin = _pin;
    if (pin.length != 6) return;
    Navigator.of(context).pop(pin);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return BmDialog(
      title: '与 ${widget.peerName} 配对',
      hasFields: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '请输入对方设备上的 6 位 PIN：',
            style: type.body.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: BmTokens.s3),
          BmField(
            controller: _controller,
            hintText: '6 位数字',
            autofocus: true,
            keyboardType: TextInputType.number,
            maxLength: 6,
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        BmDialogAction(
          label: '取消',
          onPressed: () => Navigator.of(context).pop(),
        ),
        BmDialogAction(
          label: '配对',
          enabled: _pin.length == 6,
          onPressed: _submit,
        ),
      ],
    );
  }
}

/// 通过 ShellPageManager 弹出 LanSyncPage 的工具方法（供 settings/profile 入口调用）。
void openLanSyncPage() {
  ShellPageManager.instance.push(ShellPage.lanSync);
}
