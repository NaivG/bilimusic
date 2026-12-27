import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:bilimusic/domain/lan_sync_mode.dart';
import 'package:bilimusic/domain/peer_device.dart';
import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lan_sync/services/device_identity.dart';
import 'package:bilimusic/features/lan_sync/services/lan_session.dart';
import 'package:bilimusic/features/lan_sync/services/mdns_service.dart';
import 'package:bilimusic/features/lan_sync/services/pairing_service.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';

/// 远端对端推过来的"现在播放"快照。
class RemoteNowPlaying {
  final String peerId;
  final String peerName;
  final Music? music;
  final Duration position;
  final bool isPlaying;
  final List<Music> queue;
  final int currentIndex;

  const RemoteNowPlaying({
    required this.peerId,
    required this.peerName,
    required this.music,
    required this.position,
    required this.isPlaying,
    required this.queue,
    required this.currentIndex,
  });
}

/// UI 收到的 PIN 请求（被动方：对方 hello 触发了需要 PIN）。
class PinRequest {
  final String peerId;
  final String peerName;
  const PinRequest({required this.peerId, required this.peerName});
}

/// 主动方（A）发起配对后的最终结果。
///
/// 通过 [LanSyncService.pairingResults] 流推送给等待对话框。
class PairingResult {
  final String peerId;
  final bool ok;
  final String? reason;
  const PairingResult({required this.peerId, required this.ok, this.reason});
}

/// 顶层服务：装配 mDNS、TCP、ServerSocket、配对、播放器桥接。
///
/// 生命周期由 [start] / [stop] 控制；订阅 [SettingsManager] 的模式变更自动启停
/// mDNS；订阅 [PlayerCoordinator] 的播放状态变化做防抖广播。
class LanSyncService {
  LanSyncService({
    required this.identity,
    required this.pairing,
    required this.settings,
    required this.coordinator,
    this.playlistSync,
    this.port = defaultPort,
  });

  final DeviceIdentity identity;
  final PairingService pairing;
  final SettingsManager settings;
  final PlayerCoordinator coordinator;

  /// 私有同步歌单的 CRDT 编排；在线私有会话建立后由本服务注入收发通道。
  final PlaylistSyncService? playlistSync;

  static const int defaultPort = 47890;
  final int port;
  static const Duration _stateBroadcastDebounce = Duration(milliseconds: 1000);

  final MdnsService _mdns = MdnsService();
  final Map<String, PeerDevice> _peers = {};
  final Map<String, LanSession> _sessions = {}; // peerId → session
  // accept 路径收到 hello 之前用 `host:port` 作临时 key
  final Map<String, LanSession> _pendingSessions = {};
  // 每个 peer 最近一次的远端状态快照（让 PlaylistMessage 复用 music/position/isPlaying）
  final Map<String, RemoteNowPlaying> _lastRemoteByPeer = {};

  ServerSocket? _server;
  StreamSubscription? _acceptSub;
  StreamSubscription? _mdnsPeerSub;
  StreamSubscription? _mdnsLostSub;

  final _peersController = StreamController<List<PeerDevice>>.broadcast();
  final _remoteNowPlayingController =
      StreamController<RemoteNowPlaying?>.broadcast();
  final _pinRequestsController = StreamController<PinRequest>.broadcast();
  final _pairingResultController = StreamController<PairingResult>.broadcast();

  bool _started = false;
  LanSyncMode _mode = LanSyncMode.off;

  /// 是否有一轮模式收敛（[_drainApplyMode]）正在跑。
  bool _applying = false;

  /// 是否有尚未收敛的模式变更（含收敛执行期间到达的变更）。
  bool _applyModeDirty = false;

  Timer? _broadcastDebouncer;
  Timer? _playlistBroadcastDebouncer;
  final Map<String, String> _pendingPinCodes = {};

  /// 对端快照流（含连接状态、配对状态、last seen）。
  Stream<List<PeerDevice>> get peerList => _peersController.stream;

  /// 当前对端推送的"现在播放"。多个对端时取最新一次。
  Stream<RemoteNowPlaying?> get remoteNowPlaying =>
      _remoteNowPlayingController.stream;

  /// 服务端收到需要 PIN 的 hello 时触发（被动方）。
  Stream<PinRequest> get pinRequests => _pinRequestsController.stream;

  /// 主动方发起的配对结果（成功 / 失败 / 取消）。
  Stream<PairingResult> get pairingResults => _pairingResultController.stream;

  Future<void> start() async {
    if (_started) return;
    _started = true;

    await identity.load();
    await pairing.load();
    await pairing.configureLocalId(identity.id);

    settings.addListener(_onSettingsChanged);

    // 歌单 ops / force push 只在已授权私有会话上收发。
    playlistSync?.attachTransport(
      send: _sendPlaylistSyncMessage,
      peerIds: _connectedPrivatePeerIds,
    );

    _mdnsPeerSub = _mdns.peerStream.listen(_onPeerDiscovered);
    _mdnsLostSub = _mdns.lostStream.listen(_onPeerLost);

    coordinator.currentIndexNotifier.addListener(_onCoordinatorChanged);
    coordinator.playerState.addListener(_onCoordinatorChanged);
    coordinator.playlist.addListener(_onPlaylistChanged);

    // 以落盘模式做首次收敛：`off` 时不监听端口、不广播。
    _mode = LanSyncMode.off;
    _onSettingsChanged();
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;

    settings.removeListener(_onSettingsChanged);

    await _stopListening();

    await _mdnsPeerSub?.cancel();
    await _mdnsLostSub?.cancel();
    await _mdns.stop();

    coordinator.currentIndexNotifier.removeListener(_onCoordinatorChanged);
    coordinator.playerState.removeListener(_onCoordinatorChanged);
    coordinator.playlist.removeListener(_onPlaylistChanged);

    _broadcastDebouncer?.cancel();
    _broadcastDebouncer = null;
    _playlistBroadcastDebouncer?.cancel();
    _playlistBroadcastDebouncer = null;

    final sessions = <LanSession>{
      ..._sessions.values,
      ..._pendingSessions.values,
    };
    for (final peerId in {
      for (final s in sessions)
        if (s.peerId.isNotEmpty) s.peerId,
    }) {
      playlistSync?.handlePeerDisconnected(peerId);
    }
    for (final s in sessions) {
      await s.dispose();
    }
    _sessions.clear();
    _pendingSessions.clear();
    _peers.clear();
    _lastRemoteByPeer.clear();
    playlistSync?.detachTransport();
    if (!_peersController.isClosed) _peersController.add(const []);
  }

  void _onSettingsChanged() {
    final newMode = LanSyncMode.fromString(settings.lanSyncMode);
    if (newMode == _mode) return;
    _mode = newMode;
    _applyModeDirty = true;
    _scheduleApplyMode();
  }

  /// 单飞调度 [_applyMode]：收敛未结束时不再另起一轮，只更新 dirty 标记。
  ///
  /// 一轮收敛结束后会检查 [_applyModeDirty]，有变更就接着收敛，避免丢掉
  /// 最后一次设置变更。
  void _scheduleApplyMode() {
    if (_applying) return;
    unawaited(_drainApplyMode());
  }

  Future<void> _drainApplyMode() async {
    if (_applying) return;
    _applying = true;
    var target = _mode;
    try {
      do {
        if (!_started) return;
        _applyModeDirty = false;
        target = _mode;
        try {
          await _applyMode(target);
        } catch (e) {
          // 收敛失败只记日志：设置变更不应把未处理异常丢进事件循环。
          if (kDebugMode) {
            debugPrint('LanSyncService: apply mode failed: $e');
          }
        }
        // 循环条件同时看 dirty 和 _mode：执行期间到达的变更一定被追上，
        // 不依赖 Future 完成后的任何回调时序。
      } while (_started && (_applyModeDirty || _mode != target));
    } finally {
      // 同步复位，和循环判断之间没有 await，不存在"变更被单飞标记吞掉"的窗口。
      _applying = false;
    }
  }

  /// 按 [mode] 收敛监听端口、会话与 mDNS 广播。
  ///
  /// 监听套接字只在模式非 `off` 时存在：关闭同步后不再接任何连接，
  /// 已建立的会话一并断开。
  Future<void> _applyMode(LanSyncMode mode) async {
    if (!_started) return;
    if (mode.acceptsConnections) {
      await _startListening();
      if (!_started || mode != _mode) return;
      await _mdns.start(identity: identity, mode: mode, port: port);
      return;
    }

    _broadcastDebouncer?.cancel();
    _broadcastDebouncer = null;
    _playlistBroadcastDebouncer?.cancel();
    _playlistBroadcastDebouncer = null;

    await _stopListening();
    await _closeSessions();
    await _mdns.stop();
  }

  /// 绑定接收端口；模式已切走时放弃这次绑定。
  Future<void> _startListening() async {
    if (_server != null) return;
    try {
      final server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
      if (!_started || !_mode.acceptsConnections) {
        await server.close();
        return;
      }
      _server = server;
      _acceptSub = server.listen(_onAccept);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('LanSyncService: bind failed: $e');
      }
    }
  }

  Future<void> _stopListening() async {
    await _acceptSub?.cancel();
    _acceptSub = null;
    await _server?.close();
    _server = null;
  }

  /// 断开所有会话并清空对端列表（关闭同步时调用）。
  Future<void> _closeSessions() async {
    final sessions = <LanSession>{
      ..._sessions.values,
      ..._pendingSessions.values,
    };
    final disconnectedPeerIds = {
      for (final session in sessions)
        if (session.peerId.isNotEmpty) session.peerId,
    };
    _sessions.clear();
    _pendingSessions.clear();
    _peers.clear();
    _lastRemoteByPeer.clear();
    for (final peerId in disconnectedPeerIds) {
      playlistSync?.handlePeerDisconnected(peerId);
    }
    for (final session in sessions) {
      await session.close(reason: ByeReason.disconnect);
    }
    if (!_peersController.isClosed) _peersController.add(const []);
  }

  void _onAccept(Socket socket) {
    // 关闭瞬间可能还有已排队的连接：直接丢弃，不发 hello，也不出示 token。
    if (!_mode.acceptsConnections) {
      unawaited(socket.close());
      return;
    }
    final session = LanSession.fromAcceptedSocket(socket);
    final key = '${socket.remoteAddress.address}:${socket.remotePort}';
    _pendingSessions[key] = session;
    session.messages.listen((msg) => _handleMessage(session, key, msg));
    session.stateChanges.listen((state) {
      _handleSessionState(session, key, state);
    });
    // 被动方不回发 hello：token 是持久配对凭据，必须等对端先出示并校验
    // 通过后，才在 hello-ack 里回带。
  }

  void _onPeerDiscovered(PeerDevice peer) {
    if (peer.id == identity.id) return;
    final isPaired = pairing.expectedTokenFor(peer.id) != null;
    final updated = peer.copyWith(
      isPaired: isPaired,
      isConnected: _sessions.containsKey(peer.id),
      lastSeen: DateTime.now(),
    );
    _peers[peer.id] = updated;
    _emitPeers();
    if (_mode == LanSyncMode.private &&
        peer.mode == LanSyncMode.private &&
        isPaired &&
        !_sessions.containsKey(peer.id)) {
      unawaited(connectPaired(updated));
    }
  }

  void _onPeerLost(String peerId) {
    if (_peers.remove(peerId) != null) _emitPeers();
  }

  /// hello 可携带的本机 token。
  ///
  /// 只有私有模式且对端早已配对（本机持有其 token）时才出示；首次配对
  /// 与公共连接都不得携带持久凭据。
  static String? helloTokenFor(
    LanSyncMode mode, {
    required bool peerPaired,
    required String selfToken,
  }) {
    if (!mode.exposesPairingToken || !peerPaired || selfToken.isEmpty) {
      return null;
    }
    return selfToken;
  }

  void _sendHello(LanSession session) {
    session.send(
      HelloMessage(
        id: identity.id,
        name: identity.name,
        platform: identity.platform,
        mode: _mode.mdnsValue,
        token: helloTokenFor(
          _mode,
          peerPaired: pairing.expectedTokenFor(session.peerId) != null,
          selfToken: pairing.selfToken,
        ),
      ),
    );
  }

  void _handleMessage(LanSession session, String keyOrPeerId, SyncMessage msg) {
    switch (msg) {
      case HelloMessage m:
        _handleHello(session, keyOrPeerId, m);
      case HelloAckMessage m:
        _handleHelloAck(session, keyOrPeerId, m);
      case PinMessage m:
        _handlePin(session, keyOrPeerId, m);
      case PinAckMessage m:
        _handlePinAck(session, m);
      case StateMessage m:
        _handleState(session, m);
      case PlaylistMessage m:
        _handlePlaylist(session, m);
      case CmdMessage m:
        _handleCmd(session, m);
      case RosterMessage m:
        _handleRoster(session, m);
      case RevokeMessage m:
        _handleRevoke(session, m);
      case PlaylistOpsRequestMessage m:
        _handlePlaylistSyncMessage(session, m);
      case PlaylistOpsResponseMessage m:
        _handlePlaylistSyncMessage(session, m);
      case PlaylistForcePushMessage m:
        _handlePlaylistSyncMessage(session, m);
      case PlaylistForcePushAckMessage m:
        _handlePlaylistSyncMessage(session, m);
      case PlaylistTrackingRequestMessage m:
        _handlePlaylistSyncMessage(session, m);
      case PlaylistTrackingResponseMessage m:
        _handlePlaylistSyncMessage(session, m);
      case ByeMessage m:
        unawaited(_handleBye(session, m));
      case PingMessage _:
      case PongMessage _:
        // LanSession 已处理
        break;
    }
  }

  Future<void> _handleBye(LanSession session, ByeMessage m) async {
    // 只信任已完成私有认证的会话发来的 unpair；未配对的连接不得借 bye
    // 强制清除本机与第三方的配对信息。
    if (m.reason == ByeReason.unpair &&
        session.isPrivate &&
        session.peerId.isNotEmpty &&
        session.peerId != identity.id) {
      final peerId = session.peerId;
      await pairing.forgetPeer(peerId);
      playlistSync?.handlePeerDisconnected(peerId);
      // 若同一对端还有另一条会话，也一并断开，避免残留连接继续使用旧凭据。
      final other = _sessions[peerId];
      if (other != null && other != session) {
        _sessions.remove(peerId);
        unawaited(other.close());
      }
      final peer = _peers[peerId];
      if (peer != null) {
        _peers[peerId] = peer.copyWith(isPaired: false, isConnected: false);
        _emitPeers();
      }
    }
    await session.close();
  }

  void _handleSessionState(
    LanSession session,
    String keyOrPeerId,
    LanSessionState state,
  ) {
    if (state == LanSessionState.closed) {
      _pendingSessions.remove(keyOrPeerId);
      if (session.peerId.isNotEmpty && _sessions[session.peerId] == session) {
        _sessions.remove(session.peerId);
        final peer = _peers[session.peerId];
        if (peer != null) {
          // isPaired intentionally NOT touched: token persists in PairingService
          // across disconnects; only the user-initiated `unpair` clears it.
          _peers[session.peerId] = peer.copyWith(isConnected: false);
          _emitPeers();
        }
        playlistSync?.handlePeerDisconnected(session.peerId);
      }
    } else if (state == LanSessionState.syncing) {
      if (session.peerId.isNotEmpty) {
        final peer = _peers[session.peerId];
        if (peer != null) {
          // Recompute isPaired: pairing.rememberPeerToken(...) at _handleHelloAck
          // / _handlePinAck may have just persisted a new token in-memory before
          // the session transitioned to syncing. Without this refresh, the
          // picker's `isPaired && isConnected` filter hides the device until
          // the next mDNS re-broadcast (up to minutes).
          final isPaired = pairing.expectedTokenFor(session.peerId) != null;
          _peers[session.peerId] = peer.copyWith(
            isConnected: true,
            isPaired: isPaired,
          );
          _emitPeers();
        }
      }
    }
  }

  void _handleHello(LanSession session, String key, HelloMessage msg) {
    if (!_mode.acceptsConnections) {
      // 已关闭同步：不回 ack、不做配对，直接断开。
      unawaited(session.close());
      return;
    }
    if (session.peerId.isEmpty) {
      // accept 路径：补全身份
      session.setPeerIdentity(id: msg.id, name: msg.name);
      _pendingSessions.remove(key);
      final existing = _sessions[msg.id];
      if (existing != null && existing != session) {
        // 同时拨号时由较小 id 的设备保留主动连接，避免双方反复替换会话。
        final keepIncoming = identity.id.compareTo(msg.id) > 0;
        if (!keepIncoming) {
          unawaited(session.close());
          return;
        }
        unawaited(existing.close());
      }
      _sessions[msg.id] = session;
      // accept 路径里 B 可能尚未通过 mDNS 发现 A；按 hello 直接入 _peers，
      // 让 B 端 UI 立刻可见。后续 _onPeerDiscovered 到达会用 copyWith 覆盖，
      // _handleSessionState(syncing) 会再把 isConnected 翻成 true。
      if (!_peers.containsKey(msg.id)) {
        _peers[msg.id] = PeerDevice(
          id: msg.id,
          name: msg.name,
          platform: msg.platform,
          mode: LanSyncMode.fromString(msg.mode),
          host: session.host,
          port: session.port,
          lastSeen: DateTime.now(),
          isPaired: pairing.expectedTokenFor(msg.id) != null,
          isConnected: false,
        );
      }
    } else if (session.peerId != msg.id) {
      if (kDebugMode) {
        debugPrint('LanSyncService: hello id mismatch');
      }
      unawaited(session.close());
      return;
    }

    session.peerProtocolVersion = msg.version;
    final peerMode = LanSyncMode.fromString(msg.mode);
    final privateCandidate =
        _mode == LanSyncMode.private && peerMode == LanSyncMode.private;
    final knownToken = pairing.expectedTokenFor(msg.id);
    final tokenMatches =
        knownToken != null && msg.token != null && msg.token == knownToken;

    if (privateCandidate && tokenMatches) {
      session.isPrivate = true;
      session.send(
        HelloAckMessage(
          ok: true,
          peerId: identity.id,
          peerName: identity.name,
          token: pairing.selfToken.isNotEmpty ? pairing.selfToken : null,
          version: 2,
        ),
      );
      session.transitionTo(LanSessionState.syncing);
      _sendCurrentState(session);
      _sendRoster(session);
    } else if (privateCandidate) {
      session.send(
        const HelloAckMessage(ok: false, reason: 'need_pin', version: 2),
      );
      // 等待对端提交本机 PIN（PinMessage）。收到并校验通过后才由
      // _handlePin 通知本机 UI 弹一次输入对端 PIN 的配对请求框。
      // state 留在 helloSent
    } else {
      // 公共模式：直接接受只读；不传播私有拓扑，也不回带本机 token。
      session.send(
        HelloAckMessage(
          ok: true,
          peerId: identity.id,
          peerName: identity.name,
          version: 2,
        ),
      );
      session.transitionTo(LanSessionState.syncing);
      _sendCurrentState(session);
    }
  }

  void _handleHelloAck(LanSession session, String peerId, HelloAckMessage msg) {
    session.peerProtocolVersion = msg.version;
    if (msg.peerId != null && msg.peerId != peerId) {
      // 应答方身份与拨号目标不一致（mDNS 记录过期或被冒充），拒绝。
      unawaited(session.close());
      return;
    }
    if (msg.ok) {
      final knownToken = pairing.expectedTokenFor(peerId);
      final tokenMatches =
          knownToken != null && msg.token != null && msg.token == knownToken;
      if (session.expectsPrivate && !tokenMatches) {
        unawaited(session.close());
        return;
      }
      if (!session.isPrivate) {
        session.isPrivate = session.expectsPrivate && tokenMatches;
      }
      session.transitionTo(LanSessionState.syncing);
      _sendCurrentState(session);
      if (session.isPrivate) _sendRoster(session);
    } else if (msg.reason == 'need_pin') {
      if (!session.expectsPrivate) {
        // 公共只读连接不需要 PIN；对端要求配对说明握手异常，直接断开。
        unawaited(session.close());
        return;
      }
      session.transitionTo(LanSessionState.awaitingPin);
      // 用户先前在 pairWith 里预填过 PIN：直接发
      final pending = _pendingPinCodes.remove(peerId);
      if (pending != null) {
        session.send(PinMessage(code: pending));
      } else if (session.isInitiator) {
        // 兜底：发起方走到这里意味着 pairWith 未预填 PIN（当前 UI 不会
        // 触发，留作将来"无 PIN 主动连接"入口的兼容路径）。
        _pinRequestsController.add(
          PinRequest(peerId: peerId, peerName: session.peerName),
        );
      }
    } else {
      unawaited(session.close());
    }
  }

  void _handlePin(LanSession session, String key, PinMessage msg) {
    // PIN 配对只属于私有模式。
    if (!_mode.acceptsPrivate) {
      session.send(const PinAckMessage(ok: false));
      unawaited(session.close());
      return;
    }
    if (!pairing.verifyPin(msg.code)) {
      session.send(const PinAckMessage(ok: false));
      unawaited(session.close());
      return;
    }
    // 主动方在本端只会走 pairWith 的预填 PIN 路径 _handleHelloAck，
    // 不会到达这里。落到这里的都是被动方（B 端）：
    // B 自己的 PIN 校验通过后还不能立即握手，还要等用户在
    // PairRequestDialog 里输入"A 的 PIN"由 [acceptPeerPairing] 回传。
    final alreadyAwaitingPin = session.state == LanSessionState.awaitingPin;
    if (!alreadyAwaitingPin) {
      session.transitionTo(LanSessionState.awaitingPin);
    }
    if (!session.isInitiator && !alreadyAwaitingPin) {
      _pinRequestsController.add(
        PinRequest(peerId: session.peerId, peerName: session.peerName),
      );
    }
  }

  void _handlePinAck(LanSession session, PinAckMessage msg) {
    // pin-ack 只在 PIN 流程中途有效：发起方发出 PinMessage 后（awaitingPin），
    // 被动方校验过对端 PIN 后（也是 awaitingPin）。其他时机收到的一律视为
    // 伪造的凭据升级，直接断开。
    if (!_mode.acceptsPrivate ||
        session.state != LanSessionState.awaitingPin ||
        session.peerId.isEmpty) {
      unawaited(session.close());
      return;
    }
    if (!msg.ok) {
      _pairingResultController.add(
        PairingResult(
          peerId: session.peerId,
          ok: false,
          reason: '对端拒绝或 PIN 错误',
        ),
      );
      unawaited(session.close());
      return;
    }
    if (session.isInitiator) {
      // A 端：B 用户在 PairRequestDialog 输入的"A 的 PIN"在 msg.code 里。
      // A 用本端 verifyPin 校验它是否等于 A 自己的 PIN。
      if (msg.code == null || !pairing.verifyPin(msg.code!)) {
        session.send(const PinAckMessage(ok: false));
        _pairingResultController.add(
          PairingResult(peerId: session.peerId, ok: false, reason: '对端 PIN 错误'),
        );
        unawaited(session.close());
        return;
      }
      // 双方 PIN 都验证通过
      if (msg.token != null && msg.token!.isNotEmpty) {
        unawaited(pairing.rememberDirectPeer(session.peerId, msg.token!));
      }
      session.send(
        PinAckMessage(
          ok: true,
          token: pairing.selfToken.isNotEmpty ? pairing.selfToken : null,
        ),
      );
      session.isPrivate = true;
      session.transitionTo(LanSessionState.syncing);
      _sendCurrentState(session);
      _sendRoster(session);
      _pairingResultController.add(
        PairingResult(peerId: session.peerId, ok: true),
      );
    } else {
      // B 端：A 发回的最终回执——双方 PIN 都已通过验证，进入 syncing。
      // 回执必须带 A 的 token，否则不能据此建立私有会话。
      if (msg.token == null || msg.token!.isEmpty) {
        unawaited(session.close());
        return;
      }
      unawaited(pairing.rememberDirectPeer(session.peerId, msg.token!));
      session.isPrivate = true;
      session.transitionTo(LanSessionState.syncing);
      _sendCurrentState(session);
      _sendRoster(session);
    }
  }

  /// 接收远端推送的「正在播放」快照。
  ///
  /// 消费方：同步面板（`remoteNowPlayingMapProvider`，位于 lan_sync_providers.dart，
  /// 按 peerId 归并成组内各设备的详情）。
  void _handleState(LanSession session, StateMessage msg) {
    final remote = RemoteNowPlaying(
      peerId: session.peerId,
      peerName: session.peerName,
      music: msg.music,
      position: Duration(milliseconds: msg.positionMs),
      isPlaying: msg.isPlaying,
      queue: msg.queue,
      currentIndex: msg.currentIndex,
    );
    _lastRemoteByPeer[session.peerId] = remote;
    if (!_remoteNowPlayingController.isClosed) {
      _remoteNowPlayingController.add(remote);
    }
  }

  void _handlePlaylist(LanSession session, PlaylistMessage msg) {
    if (!session.isPrivate) return;
    final last = _lastRemoteByPeer[session.peerId];
    final remote = RemoteNowPlaying(
      peerId: session.peerId,
      peerName: session.peerName,
      music: last?.music,
      position: last?.position ?? Duration.zero,
      isPlaying: last?.isPlaying ?? false,
      queue: msg.queue,
      currentIndex: msg.currentIndex,
    );
    _lastRemoteByPeer[session.peerId] = remote;
    if (!_remoteNowPlayingController.isClosed) {
      _remoteNowPlayingController.add(remote);
    }
  }

  void _handleRoster(LanSession session, RosterMessage message) {
    if (!session.isPrivate) return;
    unawaited(_mergeRosterAndConnect(message.edges));
  }

  Future<void> _mergeRosterAndConnect(List<Map<String, String>> edges) async {
    final changed = await pairing.mergeRoster(edges);
    if (!changed) return;
    _refreshPeerPairingStates();
    for (final session in _sessions.values) {
      if (session.state == LanSessionState.syncing && session.isPrivate) {
        _sendRoster(session);
      }
    }
    _connectKnownPrivatePeers();
  }

  Future<void> _handleRevoke(LanSession session, RevokeMessage message) async {
    if (!session.isPrivate) return;
    await pairing.removeEdge(message.a, message.b);
    _refreshPeerPairingStates();
    await _closeUntrustedSessions();
    _emitPeers();
  }

  /// 关闭已不再持有有效配对 token 的私有会话（撤销配对后失去信任的成员）。
  Future<void> _closeUntrustedSessions() async {
    final revoked = <String>[];
    for (final entry in _sessions.entries.toList()) {
      if (entry.key == identity.id) continue;
      if (!entry.value.isPrivate && !entry.value.expectsPrivate) continue;
      if (pairing.expectedTokenFor(entry.key) == null) {
        revoked.add(entry.key);
        await entry.value.close(reason: ByeReason.unpair);
      }
    }
    for (final peerId in revoked) {
      _sessions.remove(peerId);
      playlistSync?.handlePeerDisconnected(peerId);
    }
  }

  void _sendRoster(LanSession session) {
    if (!session.isPrivate ||
        session.peerProtocolVersion < 2 ||
        session.state != LanSessionState.syncing) {
      return;
    }
    session.send(RosterMessage(edges: pairing.rosterEdges));
  }

  void _refreshPeerPairingStates() {
    for (final entry in _peers.entries.toList()) {
      final isPaired = pairing.expectedTokenFor(entry.key) != null;
      _peers[entry.key] = entry.value.copyWith(isPaired: isPaired);
    }
    _emitPeers();
  }

  void _connectKnownPrivatePeers() {
    if (_mode != LanSyncMode.private) return;
    for (final peer in _peers.values) {
      if (peer.mode != LanSyncMode.private ||
          pairing.expectedTokenFor(peer.id) == null ||
          _sessions.containsKey(peer.id)) {
        continue;
      }
      unawaited(connectPaired(peer));
    }
  }

  void _handleCmd(LanSession session, CmdMessage msg) {
    if (!session.isPrivate) return; // 公共模式不接受 cmd
    // 被控端先交出漫游会话：收到遥控即代表主控端接管播放，本机若还在漫游，
    // 续杯会往队列里追加推荐曲，就跟不住主控端了（只读的 requestState 除外）。
    if (CmdActions.exitsRoaming(msg.action)) {
      coordinator.stopRoam();
    }
    switch (msg.action) {
      case CmdActions.pause:
        unawaited(coordinator.pause());
      case CmdActions.play:
      case CmdActions.resume:
        unawaited(coordinator.resume());
      case CmdActions.seek:
        final ms = msg.payload?['positionMs'];
        if (ms is int) unawaited(coordinator.seek(Duration(milliseconds: ms)));
      case CmdActions.next:
        unawaited(coordinator.playNext());
      case CmdActions.prev:
        unawaited(coordinator.playPrevious());
      case CmdActions.playAt:
        final idx = msg.payload?['index'];
        if (idx is int) unawaited(coordinator.playAtIndex(idx));
      case CmdActions.requestState:
        // 同步面板打开时主动索取首帧快照（含私有队列）。
        _sendCurrentState(session);
      case CmdActions.playMusic:
        final m = msg.payload?['music'];
        if (m is Map<String, dynamic>) {
          try {
            final music = Music.fromJson(m);
            unawaited(coordinator.playMusic(music));
          } catch (e) {
            if (kDebugMode) {
              debugPrint('LanSyncService: playMusic failed: $e');
            }
          }
        }
    }
  }

  void _onCoordinatorChanged() {
    if (_mode == LanSyncMode.off) return;
    _broadcastDebouncer?.cancel();
    _broadcastDebouncer = Timer(
      _stateBroadcastDebounce,
      _broadcastStateToSyncingSessions,
    );
  }

  void _onPlaylistChanged() {
    if (!_mode.acceptsPrivate) return;
    _playlistBroadcastDebouncer?.cancel();
    _playlistBroadcastDebouncer = Timer(
      _stateBroadcastDebounce,
      _broadcastPlaylistToSyncingSessions,
    );
  }

  void _broadcastStateToSyncingSessions() {
    final music = coordinator.currentMusic;
    final msg = StateMessage(
      music: music,
      positionMs: coordinator.position.value.inMilliseconds,
      isPlaying: coordinator.isPlaying,
    );
    for (final session in _sessions.values) {
      if (session.state == LanSessionState.syncing) {
        session.send(msg);
      }
    }
  }

  void _broadcastPlaylistToSyncingSessions() {
    final msg = PlaylistMessage(
      queue: coordinator.playlist.value,
      currentIndex: coordinator.currentIndex ?? 0,
    );
    for (final session in _sessions.values) {
      if (session.state == LanSessionState.syncing && session.isPrivate) {
        session.send(msg);
      }
    }
  }

  void _sendCurrentState(LanSession session) {
    if (session.state != LanSessionState.syncing) return;
    final music = coordinator.currentMusic;
    final msg = StateMessage(
      music: music,
      positionMs: coordinator.position.value.inMilliseconds,
      isPlaying: coordinator.isPlaying,
    );
    session.send(msg);
    if (session.isPrivate) {
      session.send(
        PlaylistMessage(
          queue: coordinator.playlist.value,
          currentIndex: coordinator.currentIndex ?? 0,
        ),
      );
    }
  }

  void _emitPeers() {
    final list = _peers.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    if (!_peersController.isClosed) _peersController.add(list);
  }

  // ==================== 私有歌单同步通道 ====================

  /// 仅当 [peerId] 的会话已进入私有 syncing 时发送歌单同步消息。
  bool _sendPlaylistSyncMessage(String peerId, SyncMessage message) {
    final session = _sessions[peerId];
    if (session == null) return false;
    if (session.state != LanSessionState.syncing) return false;
    if (!session.isPrivate) return false;
    session.send(message);
    return true;
  }

  /// 当前可参与私有歌单同步的在线对端。
  List<String> _connectedPrivatePeerIds() {
    return [
      for (final entry in _sessions.entries)
        if (entry.key.isNotEmpty &&
            entry.value.state == LanSessionState.syncing &&
            entry.value.isPrivate)
          entry.key,
    ];
  }

  void _handlePlaylistSyncMessage(LanSession session, SyncMessage message) {
    // 公共只读会话不得参与用户歌单同步，未完成握手直接丢弃。
    if (!session.isPrivate) return;
    if (session.state != LanSessionState.syncing) return;
    if (session.peerId.isEmpty) return;
    playlistSync?.handleMessage(session.peerId, message);
  }

  // ==================== UI 入口 ====================

  /// 把 [music] 推送到 [peerId] 对应的私有会话对端播放。
  ///
  /// 仅当该 peer 已完成私有 + token 握手且 session 处于 `syncing` 时才发，
  /// 返回 `true`；否则静默丢弃并返回 `false`（调用方据此提示用户）。
  bool pushMusicToPeer(String peerId, Music music) {
    final session = _sessions[peerId];
    if (session == null) return false;
    if (session.state != LanSessionState.syncing) return false;
    if (!session.isPrivate) return false;
    session.send(
      CmdMessage(
        action: CmdActions.playMusic,
        payload: {'music': music.toJson()},
      ),
    );
    return true;
  }

  /// 向 [peerId] 发送一条远程控制指令（[CmdActions] 中的动作）。
  ///
  /// 与 [pushMusicToPeer] 同一套前置校验：会话存在、处于 `syncing` 且为私有。
  /// 公共只读会话、未握手、对端已断开的场景一律返回 `false`，
  /// 由调用方决定提示文案（同步面板据此显示「该设备不可遥控」）。
  bool sendRemoteCommand(
    String peerId,
    String action, {
    Map<String, dynamic>? payload,
  }) {
    final session = _sessions[peerId];
    if (session == null) return false;
    if (session.state != LanSessionState.syncing) return false;
    if (!session.isPrivate) return false;
    session.send(CmdMessage(action: action, payload: payload));
    return true;
  }

  /// 请求对端立即回推一次「正在播放」快照（同步面板打开 / 切换设备时用）。
  ///
  /// 返回 false 表示指令未能发出，对端快照只能等它下一次主动广播。
  bool requestRemoteState(String peerId) =>
      sendRemoteCommand(peerId, CmdActions.requestState);

  /// 主动发起配对：用户已在 UI 输入对端 PIN。
  ///
  /// 流程：TCP connect → 发送 hello → 收到 hello-ack { need_pin } → 发送 pin。
  Future<void> pairWith(PeerDevice peer, String pinCode) =>
      _startPair(peer, pinCode: pinCode);

  /// 主动发起公共只读连接：不预填 PIN，由对端 _handleHello 判定公共模式后
  /// 直接发 hello-ack{ok=true} 完成握手。
  Future<void> connectPublic(PeerDevice peer) => _startPair(peer);

  /// 用已存 token 主动连接已配对对端（免 PIN）。
  ///
  /// 流程与 [pairWith] 类似，但 hello 自带 token —— 对端 [_handleHello]
  /// 在 token 匹配时直接 hello-ack{ok=true}，跳过 PIN 等待。
  /// token 缺失时降级走 [pairWith]（UI 会弹 PIN）；token 失效时由对端
  /// _handleHelloAck 返回 need_pin，再走 PIN 流。
  Future<void> connectPaired(PeerDevice peer) async {
    if (!_mode.acceptsConnections) return;
    if (!_mode.acceptsPrivate || peer.mode != LanSyncMode.private) {
      // 任一端的公共模式都没有私有会话，退化为只读连接。
      await connectPublic(peer);
      return;
    }
    final token = pairing.expectedTokenFor(peer.id);
    if (token == null) {
      // token 缺失视为"需要走 PIN"，调用方 UI 应弹 PIN 框
      return pairWith(peer, '');
    }
    if (_sessions.containsKey(peer.id)) return;

    final session = LanSession.fromPeer(peer, expectsPrivate: true);
    _sessions[peer.id] = session;
    session.messages.listen((msg) => _handleMessage(session, peer.id, msg));
    session.stateChanges.listen((state) {
      _handleSessionState(session, peer.id, state);
    });
    await session.connect();
    if (session.state == LanSessionState.closed) {
      if (_sessions[peer.id] == session) _sessions.remove(peer.id);
      return;
    }
    session.transitionTo(LanSessionState.helloSent);
    // 关键：hello 携带本机 selfToken，让对端 _handleHello 直接放行
    _sendHello(session);
  }

  Future<void> _startPair(PeerDevice peer, {String? pinCode}) async {
    if (!_mode.acceptsConnections) return;
    // PIN 配对只属于私有模式。
    if (pinCode != null && !_mode.acceptsPrivate) return;
    // 已有 awaitingPin 的 session：直接发 pin
    final existing = _sessions[peer.id];
    if (existing != null) {
      if (existing.state == LanSessionState.awaitingPin && pinCode != null) {
        existing.send(PinMessage(code: pinCode));
      }
      return;
    }

    final session = LanSession.fromPeer(peer, expectsPrivate: pinCode != null);
    _sessions[peer.id] = session;
    session.messages.listen((msg) => _handleMessage(session, peer.id, msg));
    session.stateChanges.listen((state) {
      _handleSessionState(session, peer.id, state);
    });
    await session.connect();
    if (session.state == LanSessionState.closed) {
      if (_sessions[peer.id] == session) _sessions.remove(peer.id);
      return;
    }
    session.transitionTo(LanSessionState.helloSent);
    _sendHello(session);
    // 等待 hello-ack 决定后续动作；如果 ack 需要 PIN，UI 通过 pinRequests 流收到通知
    // 这里预先把 PIN 存起来，等 ack 到达时由 hello-ack 处理器使用
    if (pinCode != null) _pendingPinCodes[peer.id] = pinCode;
  }

  /// 被动方（B）接受配对：用户在 PairRequestDialog 输入了对端（A）的 PIN。
  ///
  /// 把 PIN 通过 PinAck.code 回传给 A，由 A 端做最终 verifyPin 校验。
  Future<void> acceptPeerPairing(String peerId, String peerPin) async {
    // 配对只属于私有模式；公共/关闭状态下不得回传本机 token。
    if (!_mode.acceptsPrivate) return;
    final session = _sessions[peerId];
    if (session == null) return;
    if (session.state != LanSessionState.awaitingPin) return;
    session.send(
      PinAckMessage(
        ok: true,
        code: peerPin,
        token: pairing.selfToken.isNotEmpty ? pairing.selfToken : null,
      ),
    );
  }

  /// 被动方（B）拒绝配对：通知 A 端并关闭会话。
  Future<void> rejectPeerPairing(String peerId) async {
    final session = _sessions[peerId];
    if (session == null) return;
    session.send(const PinAckMessage(ok: false));
    unawaited(session.close());
  }

  /// 主动方（A）取消正在进行的配对：关闭会话并清理 pending 状态。
  Future<void> cancelInitiatedPairing(String peerId) async {
    final session = _sessions.remove(peerId);
    _pendingPinCodes.remove(peerId);
    if (session != null) {
      session.send(const ByeMessage());
      unawaited(session.close());
    }
    _pairingResultController.add(
      PairingResult(peerId: peerId, ok: false, reason: '已取消'),
    );
  }

  /// 关闭与对端的 TCP 会话但保留 token，允许后续免 PIN 重连。
  ///
  /// 与 [unpair] 的区别：不调用 [PairingService.forgetPeer]，
  /// 因此对端 [PeerDevice.isPaired] 仍为 true，可在卡片上点"连接"重连。
  /// 发送 [ByeReason.disconnect] 让对端同步关闭 session。
  Future<void> disconnect(String peerId) async {
    final session = _sessions.remove(peerId);
    _pendingPinCodes.remove(peerId);
    playlistSync?.handlePeerDisconnected(peerId);
    await session?.close(reason: ByeReason.disconnect);
    final peer = _peers[peerId];
    if (peer != null) {
      _peers[peerId] = peer.copyWith(isConnected: false);
      _emitPeers();
    }
  }

  /// 取消对某个对端的配对（关闭 session + 删除直接配对边）。
  Future<void> unpair(String peerId) async {
    final session = _sessions.remove(peerId);
    _pendingPinCodes.remove(peerId);
    playlistSync?.handlePeerDisconnected(peerId);
    final revoke = RevokeMessage(a: identity.id, b: peerId);
    for (final peerSession in _sessions.values) {
      if (peerSession.state == LanSessionState.syncing &&
          peerSession.isPrivate &&
          peerSession.peerProtocolVersion >= 2) {
        peerSession.send(revoke);
      }
    }
    await pairing.forgetPeer(peerId);
    await session?.close(reason: ByeReason.unpair);
    await _closeUntrustedSessions();
    final peer = _peers[peerId];
    if (peer != null) {
      _peers[peerId] = peer.copyWith(isPaired: false, isConnected: false);
      _emitPeers();
    }
    _refreshPeerPairingStates();
  }

  /// 关闭后释放所有资源（关闭 controllers）。
  Future<void> dispose() async {
    await stop();
    if (!_peersController.isClosed) await _peersController.close();
    if (!_remoteNowPlayingController.isClosed) {
      await _remoteNowPlayingController.close();
    }
    if (!_pinRequestsController.isClosed) await _pinRequestsController.close();
    if (!_pairingResultController.isClosed) {
      await _pairingResultController.close();
    }
  }
}
