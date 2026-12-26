import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/features/lan_sync/services/device_identity.dart';
import 'package:bilimusic/features/playlist_sync/crdt/playlist_crdt.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_conflict.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_state.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_backend.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_store.dart';

/// 向某个已连接的私有对端发送一条协议消息；未连接 / 非私有 / 非 syncing 时返回 false。
typedef PlaylistSyncSender = bool Function(String peerId, SyncMessage message);

/// 当前可用的私有对端 id 列表（由 LanSyncService 提供）。
typedef PlaylistSyncPeerIds = List<String> Function();

/// 歌单同步流程中的业务错误。
class PlaylistSyncException implements Exception {
  final String message;

  const PlaylistSyncException(this.message);

  @override
  String toString() => message;
}

/// 单次同步预演中一个歌单的计划。
///
/// 两端的「已追踪歌单集合」可能不对称。这里把每个涉及到的歌单（本机追踪的、
/// 对端追踪的）都列出，追踪不对称会合成一条 [PlaylistConflictType.tracking]
/// 冲突。
class PlaylistSyncPlan {
  final String playlistId;
  final String displayName;

  /// 本机发起同步时是否已把该歌单加入私有同步。
  final bool localTracked;

  /// 本机当前是否存在该歌单（含未追踪的本地副本 / 系统歌单）。
  final bool localPlaylistExists;

  /// 响应追踪查询且已追踪该歌单的对端（按目标顺序）。
  final List<String> trackingPeerIds;

  /// 响应追踪查询但未追踪该歌单的对端（按目标顺序）。
  final List<String> nonTrackingPeerIds;

  /// 合并预演（对端未追踪时为本地状态与空的预演）。
  final PlaylistMergePreview preview;

  /// 追踪集合不对称产生的冲突；两端追踪状态一致时为 null。
  final PlaylistConflict? trackingConflict;

  PlaylistSyncPlan({
    required this.playlistId,
    required this.displayName,
    required this.localTracked,
    required this.localPlaylistExists,
    required List<String> trackingPeerIds,
    required List<String> nonTrackingPeerIds,
    required this.preview,
    required this.trackingConflict,
  }) : trackingPeerIds = List.unmodifiable(trackingPeerIds),
       nonTrackingPeerIds = List.unmodifiable(nonTrackingPeerIds);

  /// 本端没有追踪、但对端有追踪（本地没有，对端有）。
  bool get isPeerOnly => !localTracked && trackingPeerIds.isNotEmpty;

  /// 本端有追踪、但有对端未追踪（本地有，对端没有）。
  bool get isLocalOnly => localTracked && nonTrackingPeerIds.isNotEmpty;

  /// 该歌单涉及的全部冲突：追踪冲突在前，随后是内容冲突。
  List<PlaylistConflict> get conflicts => [
    ?trackingConflict,
    ...preview.conflicts,
  ];

  int get incomingOpCount => preview.incomingOpCount;
  PlaylistCrdtState get mergedState => preview.mergedState;
}

/// 一次「追踪集合交换 → 请求对端 ops → 本地预演合并」的结果，
/// 等待用户决定冲突策略后提交。
class PlaylistSyncPreparation {
  final String sessionId;
  final List<PlaylistSyncPlan> plans;

  /// 追踪查询 / ops 请求失败或超时的对端 → 原因。
  final Map<String, String> peerErrors;

  /// 成功返回追踪摘要的对端。
  final Set<String> respondedPeerIds;

  /// 成功响应（追踪查询）的对端，按目标顺序；默认全部可被强推。
  final List<String> pushPeerIds;

  PlaylistSyncPreparation({
    required this.sessionId,
    required List<PlaylistSyncPlan> plans,
    required Map<String, String> peerErrors,
    required Set<String> respondedPeerIds,
    required List<String> pushPeerIds,
  }) : plans = List.unmodifiable(plans),
       peerErrors = Map.unmodifiable(peerErrors),
       respondedPeerIds = Set.unmodifiable(respondedPeerIds),
       pushPeerIds = List.unmodifiable(pushPeerIds);

  List<PlaylistConflict> get conflicts => [
    for (final plan in plans) ...plan.conflicts,
  ];

  bool get hasConflicts => conflicts.isNotEmpty;

  int get incomingOpCount =>
      plans.fold(0, (sum, plan) => sum + plan.incomingOpCount);

  PlaylistSyncPlan? planFor(String playlistId) {
    for (final plan in plans) {
      if (plan.playlistId == playlistId) return plan;
    }
    return null;
  }
}

/// 单个歌单在本次同步中的最终结果。
class PlaylistSyncItemResult {
  final String playlistId;
  final String name;

  /// 同步后的本地状态；「丢弃本机」删除/退出追踪本地歌单时为 null。
  final PlaylistCrdtState? state;
  final List<PlaylistConflict> conflicts;

  /// 每条冲突最终采用的策略（未指定的冲突为 [ConflictChoice.merge]）。
  final Map<String, ConflictChoice> choices;
  final List<PlaylistOp> resolutionOps;
  final int addedRemoteOps;

  /// 已确认应用结果且状态指纹一致的对端。
  final List<String> pushedPeerIds;

  /// 是否从对端拉取了该歌单（本机原本未追踪它）。
  final bool pulledFromRemote;

  /// 是否按「丢弃本机」删除了本地歌单 / 退出了本地同步。
  final bool localDiscarded;

  /// 是否按「保留本机」跳过了拉取对端独有的歌单。
  final bool skippedRemotePull;

  /// 该歌单是否已达到两端一致（或按选择完成不对称处置）。
  final bool synced;

  PlaylistSyncItemResult({
    required this.playlistId,
    required this.name,
    required this.state,
    required List<PlaylistConflict> conflicts,
    required Map<String, ConflictChoice> choices,
    required List<PlaylistOp> resolutionOps,
    required this.addedRemoteOps,
    required List<String> pushedPeerIds,
    required this.pulledFromRemote,
    required this.localDiscarded,
    required this.skippedRemotePull,
    required this.synced,
  }) : conflicts = List.unmodifiable(conflicts),
       choices = Map.unmodifiable(choices),
       resolutionOps = List.unmodifiable(resolutionOps),
       pushedPeerIds = List.unmodifiable(pushedPeerIds);
}

/// 合并 + 强制推送的最终结果（一次同步可包含多个歌单）。
class PlaylistSyncResult {
  final String sessionId;
  final List<PlaylistSyncItemResult> items;
  final Map<String, String> failedPeers;
  final int pushedOpCount;

  PlaylistSyncResult({
    required this.sessionId,
    required List<PlaylistSyncItemResult> items,
    required Map<String, String> failedPeers,
    required this.pushedOpCount,
  }) : items = List.unmodifiable(items),
       failedPeers = Map.unmodifiable(failedPeers);

  /// 本次同步涉及的全部冲突（跨歌单聚合）。
  List<PlaylistConflict> get conflicts => [
    for (final item in items) ...item.conflicts,
  ];

  Map<String, ConflictChoice> get choices => {
    for (final item in items) ...item.choices,
  };

  List<PlaylistOp> get resolutionOps => [
    for (final item in items) ...item.resolutionOps,
  ];

  int get addedRemoteOps =>
      items.fold(0, (sum, item) => sum + item.addedRemoteOps);

  /// 已确认应用结果的设备去重列表（保持首次出现顺序）。
  List<String> get pushedPeerIds {
    final seen = <String>{};
    return [
      for (final item in items)
        for (final peerId in item.pushedPeerIds)
          if (seen.add(peerId)) peerId,
    ];
  }

  bool get hadConflicts => conflicts.isNotEmpty;

  /// 本地合并成功且所有目标设备都已回执。
  bool get succeeded => failedPeers.isEmpty;

  /// 所有涉及到的歌单与对端都已按用户选择收敛。
  bool get fullySynced =>
      items.isNotEmpty && failedPeers.isEmpty && items.every((i) => i.synced);

  /// 单歌单快捷访问（多歌单时取第一个可物化的结果）。
  PlaylistCrdtState? get stateOrNull {
    for (final item in items) {
      if (item.state != null) return item.state;
    }
    return null;
  }

  PlaylistCrdtState get state => stateOrNull!;
}

class _TrackingExchange {
  final Map<String, List<TrackedPlaylistSummary>> byPeer;
  final Map<String, String> failures;

  const _TrackingExchange({required this.byPeer, required this.failures});

  Iterable<String> get respondedPeers => byPeer.keys;
}

class _CollectedOps {
  final List<PlaylistOp> ops;
  final Map<String, String> failures;
  final Set<String> respondedPeers;

  const _CollectedOps({
    required this.ops,
    required this.failures,
    required this.respondedPeers,
  });
}

class _PendingTrackingRequest {
  _PendingTrackingRequest({
    required this.requestId,
    required this.waitingFor,
    required this.completer,
  });

  final String requestId;
  final Set<String> waitingFor;
  final Map<String, List<TrackedPlaylistSummary>> responses = {};
  final Map<String, String> failures = {};
  final Completer<_TrackingExchange> completer;
  Timer? timer;
}

class _PendingOpsRequest {
  _PendingOpsRequest({
    required this.requestId,
    required this.playlistId,
    required this.waitingFor,
    required this.completer,
  });

  final String requestId;
  final String playlistId;
  final Set<String> waitingFor;
  final List<PlaylistOp> collectedOps = [];
  final Set<String> respondedPeers = {};
  final Map<String, String> failures = {};
  final Completer<_CollectedOps> completer;
  Timer? timer;
}

class _PendingForcePush {
  _PendingForcePush({
    required this.mergeId,
    required this.playlistId,
    required this.stateFingerprint,
    required this.waitingFor,
    required this.completer,
  });

  final String mergeId;
  final String playlistId;
  final String stateFingerprint;
  final Set<String> waitingFor;
  final List<String> pushedPeerIds = [];
  final Map<String, String> failures = {};
  final Completer<_PendingForcePush> completer;
  Timer? timer;
}

/// 预演阶段每个歌单的内部计划（含临时 replica 与 ops 响应情况）。
class _PendingPlaylistPlan {
  _PendingPlaylistPlan({
    required this.plan,
    required this.replica,
    required this.replicaIsTemporary,
    required this.opsRespondedPeerIds,
  });

  final PlaylistSyncPlan plan;

  /// 已追踪歌单为本机真实 replica；对端独有的歌单为临时 replica
  /// （若本机有未追踪副本则已 seed 本地内容）。
  final PlaylistCrdtReplica replica;
  final bool replicaIsTemporary;

  /// 成功返回该歌单 ops 的追踪对端（按目标顺序）。
  final List<String> opsRespondedPeerIds;

  String get playlistId => plan.playlistId;
}

class _PendingPreparation {
  _PendingPreparation({
    required this.sessionId,
    required this.plans,
    required this.peerErrors,
    required this.respondedPeerIds,
    required this.targetPeerIds,
  });

  final String sessionId;
  final List<_PendingPlaylistPlan> plans;
  final Map<String, String> peerErrors;
  final Set<String> respondedPeerIds;
  final List<String> targetPeerIds;

  List<String> get respondedPeersOrdered => [
    for (final peerId in targetPeerIds)
      if (respondedPeerIds.contains(peerId)) peerId,
  ];
}

class _CommittedPlan {
  _CommittedPlan({
    required this.pending,
    required this.state,
    required this.choices,
    required this.resolutionOps,
    required this.addedRemoteOps,
    required this.pushPeers,
    required this.opsToPush,
    required this.stateFingerprint,
    required this.pulledFromRemote,
    required this.localDiscarded,
    required this.skippedRemotePull,
  });

  final _PendingPlaylistPlan pending;
  final PlaylistCrdtState? state;
  final Map<String, ConflictChoice> choices;
  final List<PlaylistOp> resolutionOps;
  final int addedRemoteOps;
  final List<String> pushPeers;
  final List<PlaylistOp> opsToPush;
  final String? stateFingerprint;
  final bool pulledFromRemote;
  final bool localDiscarded;
  final bool skippedRemotePull;
  String? mergeId;
}

/// 私有同步歌单的 CRDT 编排服务。
///
/// 同步以一次「全部已追踪歌单」为单位：
/// 1. [prepareSync] 先把本地改动 diff 成 op，与所有在线私有对端交换
///    「已追踪歌单摘要」发现两边追踪集合的不对称，再对具有对端追踪的
///    歌单请求 ops 并预演合并；不对称歌单与内容冲突一起列给用户选择。
/// 2. [completeSync] 按用户选择提交合并 / 拉取 / 推送 / 丢弃，写回本地
///    歌单后把需要下发的歌单以 [PlaylistForcePushMessage] 强制推送。
/// 3. force push 一旦到达，对端无论是否追踪、歌单是否存在都会合并日志、
///    自动加入追踪并物化（不再有 no-op 静默忽略）。
///
/// 删除歌单不进入 CRDT（op 中没有创建/删除歌单的记录）：本机删除只会
/// 退出本地同步并清理 replica；对端再次同步时该歌单表现为追踪不对称冲突。
class PlaylistSyncService extends ChangeNotifier {
  PlaylistSyncService({
    required this.playlists,
    required this.identity,
    PlaylistSyncStore? store,
    this.requestTimeout = const Duration(seconds: 6),
    this.pushTimeout = const Duration(seconds: 6),
  }) : _store = store ?? const SharedPreferencesPlaylistSyncStore();

  final PlaylistSyncBackend playlists;
  final DeviceIdentity identity;
  final PlaylistSyncStore _store;
  final Duration requestTimeout;
  final Duration pushTimeout;

  final Set<String> _enabled = {};
  final Map<String, PlaylistCrdtReplica> _replicas = {};
  final Map<String, _PendingTrackingRequest> _pendingTrackingRequests = {};
  final Map<String, _PendingOpsRequest> _pendingOpsRequests = {};
  final Map<String, _PendingForcePush> _pendingForcePushes = {};
  final Map<String, _PendingPreparation> _pendingPreparations = {};

  /// 每个歌单一条串行链：对端 ops 请求 / force push 处理必须原子，避免并发
  /// 强推在 await 处交错导致 replica 与数据库对应不同推送。
  final Map<String, Future<void>> _playlistActionTails = {};

  PlaylistSyncSender? _sender;
  PlaylistSyncPeerIds? _peerIdsProvider;

  Future<void>? _initFuture;
  bool _initialized = false;
  bool _disposed = false;
  int _idCounter = 0;
  int _revision = 0;

  // ==================== 生命周期 ====================

  Future<void> initialize() => _initFuture ??= _doInitialize();

  Future<void> _doInitialize() async {
    if (identity.id.isEmpty) await identity.load();
    await playlists.initialize();
    playlists.userPlaylists.addListener(_onUserPlaylistsChanged);

    final stored = await _store.load();
    _enabled
      ..clear()
      ..addAll(stored.enabledPlaylistIds);
    _replicas.clear();
    for (final entry in stored.opsByPlaylist.entries) {
      _replicas[entry.key] = PlaylistCrdtReplica(
        playlistId: entry.key,
        replicaId: identity.id,
        initialOps: entry.value,
      );
    }
    // 上次运行期间被删除的本地用户歌单：只清理本机同步注册，不产生删歌单 op。
    final pruned = _pruneDeletedPlaylists();
    if (pruned) await _persist();
    _initialized = true;
    _touch();
  }

  @override
  void dispose() {
    _disposed = true;
    playlists.userPlaylists.removeListener(_onUserPlaylistsChanged);
    for (final request in _pendingTrackingRequests.values) {
      request.timer?.cancel();
      if (!request.completer.isCompleted) {
        request.completer.completeError(const PlaylistSyncException('同步服务已关闭'));
      }
    }
    _pendingTrackingRequests.clear();
    for (final request in _pendingOpsRequests.values) {
      request.timer?.cancel();
      if (!request.completer.isCompleted) {
        request.completer.completeError(const PlaylistSyncException('同步服务已关闭'));
      }
    }
    _pendingOpsRequests.clear();
    for (final push in _pendingForcePushes.values) {
      push.timer?.cancel();
      if (!push.completer.isCompleted) {
        push.completer.completeError(const PlaylistSyncException('同步服务已关闭'));
      }
    }
    _pendingForcePushes.clear();
    _pendingPreparations.clear();
    _playlistActionTails.clear();
    super.dispose();
  }

  /// 按歌单串行执行异步动作（前一个动作完成后才启动下一个）。
  Future<T> _serializePlaylistAction<T>(
    String playlistId,
    Future<T> Function() action,
  ) {
    final previous = _playlistActionTails[playlistId] ?? Future<void>.value();
    final completer = Completer<T>();
    late final Future<void> tail;
    tail = previous
        .then((_) async {
          try {
            completer.complete(await action());
          } catch (e, st) {
            completer.completeError(e, st);
          }
        })
        .whenComplete(() {
          if (identical(_playlistActionTails[playlistId], tail)) {
            _playlistActionTails.remove(playlistId);
          }
        });
    _playlistActionTails[playlistId] = tail;
    return completer.future;
  }

  /// 由 LanSyncService 在启动时注入发送通道与在线私有对端列表。
  void attachTransport({
    required PlaylistSyncSender send,
    required PlaylistSyncPeerIds peerIds,
  }) {
    _sender = send;
    _peerIdsProvider = peerIds;
  }

  void detachTransport() {
    _sender = null;
    _peerIdsProvider = null;
  }

  bool get isInitialized => _initialized;

  /// 内容 / 同步开关每变化一次自增，供 Provider 桥接 UI 刷新。
  int get revision => _revision;

  Set<String> get enabledPlaylistIds => Set.unmodifiable(_enabled);

  bool isEnabled(String playlistId) => _enabled.contains(playlistId);

  int opCountFor(String playlistId) => _replicas[playlistId]?.opCount ?? 0;

  PlaylistCrdtState? stateFor(String playlistId) =>
      _replicas[playlistId]?.state;

  List<String> get connectedPrivatePeerIds =>
      List.unmodifiable(_peerIdsProvider?.call() ?? const <String>[]);

  void _touch() {
    _revision++;
    if (!_disposed) notifyListeners();
  }

  bool _sendTo(String peerId, SyncMessage message) {
    final sender = _sender;
    if (sender == null) return false;
    try {
      return sender(peerId, message);
    } catch (_) {
      return false;
    }
  }

  String _newId(String prefix) =>
      '$prefix-${identity.id}-${DateTime.now().microsecondsSinceEpoch}-${_idCounter++}';

  // ==================== 同步开关 ====================

  /// 把歌单加入私有同步，并把当前真实内容 seed 成初始 op。
  ///
  /// 支持用户歌单与系统歌单（favorites / history / recommended）；播放队列
  /// 与临时列表不支持。
  Future<void> enablePlaylist(String playlistId) async {
    await initialize();
    if (playlistId == 'queue') {
      throw const PlaylistSyncException('播放队列不支持私有同步');
    }
    final detail = await playlists.getPlaylistDetail(playlistId);
    if (detail == null) {
      throw PlaylistSyncException('歌单不存在：$playlistId');
    }
    final replica = _replicas.putIfAbsent(
      playlistId,
      () => PlaylistCrdtReplica(playlistId: playlistId, replicaId: identity.id),
    );
    _reconcileReplica(replica, detail);
    _enabled.add(playlistId);
    await _persist();
    _touch();
  }

  /// 退出私有同步。保留本地歌单与已收集日志（重新启用时继续复用因果历史），
  /// 仅不再响应其他端的 ops/tracking 查询，也不会被主动同步。
  Future<void> disablePlaylist(String playlistId) async {
    await initialize();
    _enabled.remove(playlistId);
    _dropPendingPreparationsFor(playlistId);
    await _persist();
    _touch();
  }

  void _reconcileReplica(PlaylistCrdtReplica replica, Playlist detail) {
    reconcileReplicaWithPlaylist(
      replica,
      name: detail.name,
      description: detail.description,
      songs: detail.songs,
      // 系统歌单的名称/简介固定，不参与元数据同步与冲突。
      syncMetadata: !playlists.isSystemPlaylist(replica.playlistId),
    );
  }

  /// 清理本机已删除的用户歌单的同步状态；删除歌单不产生/传播任何 op。
  ///
  /// 同时覆盖「已启用」与「仅保留日志（已退出同步）」两种情况：歌单一旦在
  /// 本机删除，其 replica 与待提交会话一并丢弃，避免旧日志在重建同名 id 时
  /// 复活或产生大量冲突。
  bool _pruneDeletedPlaylists() {
    var changed = false;
    final candidates = <String>{..._enabled, ..._replicas.keys};
    for (final playlistId in candidates) {
      if (playlists.isSystemPlaylist(playlistId)) continue;
      if (playlists.getPlaylistInfo(playlistId) == null) {
        _enabled.remove(playlistId);
        _replicas.remove(playlistId);
        _dropPendingPreparationsFor(playlistId);
        changed = true;
      }
    }
    return changed;
  }

  void _onUserPlaylistsChanged() {
    if (!_initialized || _disposed) return;
    final changed = _pruneDeletedPlaylists();
    if (!changed) return;
    unawaited(_persist());
    _touch();
  }

  void _dropPendingPreparationsFor(String playlistId) {
    _pendingPreparations.removeWhere(
      (_, p) => p.plans.any((plan) => plan.playlistId == playlistId),
    );
  }

  Future<void> _persist() {
    return _store.save(
      PlaylistSyncStoredState(
        enabledPlaylistIds: _enabled.toList(),
        opsByPlaylist: {
          for (final entry in _replicas.entries) entry.key: entry.value.ops,
        },
      ),
    );
  }

  // ==================== 发起端流程 ====================

  Future<_CollectedOps> _requestOpsFromPeers(
    String playlistId,
    List<String> targets, {
    Duration? timeout,
  }) async {
    final requestId = _newId('ops-req');
    final pending = _PendingOpsRequest(
      requestId: requestId,
      playlistId: playlistId,
      waitingFor: targets.toSet(),
      completer: Completer<_CollectedOps>(),
    );
    // 先登记全部目标再发送：同步传输实现里响应可能在 _sendTo 返回前就到达，
    // 此时 waitingFor 必须已经是完整集合。
    _pendingOpsRequests[requestId] = pending;
    for (final peerId in targets) {
      final sent = _sendTo(
        peerId,
        PlaylistOpsRequestMessage(requestId: requestId, playlistId: playlistId),
      );
      if (!sent) {
        _failOpsRequestPeer(requestId, peerId, '发送操作请求失败');
      }
    }
    if (_pendingOpsRequests[requestId] == pending) {
      if (pending.waitingFor.isEmpty) {
        _finishOpsRequest(requestId);
      } else {
        pending.timer = Timer(timeout ?? requestTimeout, () {
          _onOpsRequestTimeout(requestId);
        });
      }
    }
    return pending.completer.future;
  }

  Future<_TrackingExchange> _exchangeTracking(
    List<String> targets,
    List<String> localEnabledIds, {
    Duration? timeout,
  }) async {
    final requestId = _newId('tracking');
    final pending = _PendingTrackingRequest(
      requestId: requestId,
      waitingFor: targets.toSet(),
      completer: Completer<_TrackingExchange>(),
    );
    _pendingTrackingRequests[requestId] = pending;
    for (final peerId in targets) {
      final sent = _sendTo(
        peerId,
        PlaylistTrackingRequestMessage(
          requestId: requestId,
          playlistIds: localEnabledIds,
        ),
      );
      if (!sent) {
        _failTrackingPeer(requestId, peerId, '发送歌单追踪查询失败');
      }
    }
    if (_pendingTrackingRequests[requestId] == pending) {
      if (pending.waitingFor.isEmpty) {
        _finishTrackingRequest(requestId);
      } else {
        pending.timer = Timer(timeout ?? requestTimeout, () {
          _onTrackingTimeout(requestId);
        });
      }
    }
    return pending.completer.future;
  }

  /// 第一步：与在线私有对端交换追踪集合、按需拉取 ops 并在本端预演合并。
  ///
  /// 同步范围是「本机已追踪歌单 ∪ 对端已追踪歌单」：
  /// - 两端都追踪：正常预演内容冲突；
  /// - 本机没有、对端有：列为追踪冲突（合并/丢弃本机 = 拉取并追踪，保留本机 = 不动）；
  /// - 本机有、对端没有：列为追踪冲突（合并/保留本机 = 推送对端，丢弃本机 = 不动）。
  ///
  /// 返回后由调用方展示冲突并调用 [completeSync]；取消时调用 [cancelSync]。
  Future<PlaylistSyncPreparation> prepareSync({
    Iterable<String>? peerIds,
    Duration? timeout,
  }) async {
    await initialize();
    if (_pruneDeletedPlaylists()) {
      await _persist();
      _touch();
    }

    final localTrackedIds = _enabled.where((id) => id != 'queue').toList()
      ..sort();
    final localDetails = <String, Playlist>{};
    var reconciled = false;
    for (final playlistId in localTrackedIds) {
      final detail = await playlists.getPlaylistDetail(playlistId);
      if (detail == null) continue;
      localDetails[playlistId] = detail;
      final replica = _replicas.putIfAbsent(
        playlistId,
        () =>
            PlaylistCrdtReplica(playlistId: playlistId, replicaId: identity.id),
      );
      final before = replica.opCount;
      _reconcileReplica(replica, detail);
      if (replica.opCount != before) reconciled = true;
    }
    if (_pruneDeletedPlaylists()) reconciled = true;
    if (reconciled || localTrackedIds.isNotEmpty) await _persist();
    if (reconciled) _touch();

    final effectiveLocalIds = _enabled.where((id) => id != 'queue').toList()
      ..sort();

    final targets = <String>[];
    for (final id in peerIds ?? connectedPrivatePeerIds) {
      if (id.isEmpty || id == identity.id || targets.contains(id)) continue;
      targets.add(id);
    }
    if (targets.isEmpty) {
      throw const PlaylistSyncException('没有已连接的私有设备，无法发起歌单同步');
    }

    final exchange = await _exchangeTracking(
      targets,
      effectiveLocalIds,
      timeout: timeout,
    );
    if (exchange.respondedPeers.isEmpty) {
      throw PlaylistSyncException(
        '未收到任何对端返回的歌单同步信息'
        '${exchange.failures.isEmpty ? '' : '（${_describeFailures(exchange.failures)}）'}',
      );
    }

    final peerErrors = <String, String>{...exchange.failures};
    final respondedOrdered = [
      for (final peerId in targets)
        if (exchange.byPeer.containsKey(peerId)) peerId,
    ];
    final trackedByPeer = <String, Map<String, TrackedPlaylistSummary>>{
      for (final peerId in respondedOrdered)
        peerId: {
          for (final summary in exchange.byPeer[peerId]!)
            if (summary.playlistId.isNotEmpty && summary.playlistId != 'queue')
              summary.playlistId: summary,
        },
    };

    final allPlaylistIds = <String>{
      ...effectiveLocalIds,
      for (final map in trackedByPeer.values) ...map.keys,
    }.toList()..sort();

    // 向追踪了某个歌单的对端并行请求其完整 op 日志。
    final opsFutures = <String, Future<_CollectedOps>>{};
    final trackersByPlaylist = <String, List<String>>{};
    for (final playlistId in allPlaylistIds) {
      final trackers = [
        for (final peerId in respondedOrdered)
          if (trackedByPeer[peerId]!.containsKey(playlistId)) peerId,
      ];
      trackersByPlaylist[playlistId] = trackers;
      if (trackers.isNotEmpty) {
        opsFutures[playlistId] = _requestOpsFromPeers(
          playlistId,
          trackers,
          timeout: timeout,
        );
      }
    }

    final collectedByPlaylist = <String, _CollectedOps>{};
    for (final entry in opsFutures.entries) {
      final collected = await entry.value;
      collectedByPlaylist[entry.key] = collected;
      for (final failure in collected.failures.entries) {
        peerErrors.putIfAbsent(failure.key, () => failure.value);
      }
    }

    final pendingPlans = <_PendingPlaylistPlan>[];
    for (final playlistId in allPlaylistIds) {
      final localTracked = _enabled.contains(playlistId);
      final trackers = trackersByPlaylist[playlistId] ?? const <String>[];
      final nonTrackers = [
        for (final peerId in respondedOrdered)
          if (!trackers.contains(peerId)) peerId,
      ];
      final collected = collectedByPlaylist[playlistId];
      final remoteOps = <String, PlaylistOp>{};
      if (collected != null) {
        for (final op in collected.ops) {
          if (op.playlistId != playlistId) {
            throw const PlaylistSyncException('对端返回了不匹配的歌单操作');
          }
          remoteOps[op.id] = op;
        }
      }

      final latestSummary = trackers.isEmpty
          ? null
          : trackedByPeer[trackers.first]![playlistId];
      final summaryName = latestSummary?.name ?? '';

      if (localTracked) {
        final detail = localDetails[playlistId];
        final replica = _replicas.putIfAbsent(
          playlistId,
          () => PlaylistCrdtReplica(
            playlistId: playlistId,
            replicaId: identity.id,
          ),
        );
        final preview = replica.previewMerge(remoteOps.values);
        final displayName = detail?.name.isNotEmpty == true
            ? detail!.name
            : (summaryName.isNotEmpty ? summaryName : playlistId);

        PlaylistConflict? trackingConflict;
        if (nonTrackers.isNotEmpty) {
          final localCount = preview.localState.tracks.length;
          final remoteLabel = nonTrackers.length == 1
              ? '对端未加入同步'
              : '${nonTrackers.length} 台设备未加入同步';
          trackingConflict = PlaylistConflict(
            id: 'tracking:$playlistId',
            type: PlaylistConflictType.tracking,
            title: '本机多出同步歌单「$displayName」',
            localLabel: '本机已加入同步 · $localCount 首',
            remoteLabel: remoteLabel,
            mergedLabel: '推送到对端并加入同步',
          );
        }
        final plan = PlaylistSyncPlan(
          playlistId: playlistId,
          displayName: displayName,
          localTracked: true,
          localPlaylistExists: detail != null,
          trackingPeerIds: trackers,
          nonTrackingPeerIds: nonTrackers,
          preview: preview,
          trackingConflict: trackingConflict,
        );
        pendingPlans.add(
          _PendingPlaylistPlan(
            plan: plan,
            replica: replica,
            replicaIsTemporary: false,
            opsRespondedPeerIds: [
              for (final peerId in trackers)
                if (collected?.respondedPeers.contains(peerId) ?? false) peerId,
            ],
          ),
        );
      } else {
        // 本机未追踪、对端有追踪：若本机存在同 id 的未追踪副本则纳入预演合并。
        final localDetail = await playlists.getPlaylistDetail(playlistId);
        final tempReplica = PlaylistCrdtReplica(
          playlistId: playlistId,
          replicaId: identity.id,
        );
        if (localDetail != null) {
          reconcileReplicaWithPlaylist(
            tempReplica,
            name: localDetail.name,
            description: localDetail.description,
            songs: localDetail.songs,
            syncMetadata: !playlists.isSystemPlaylist(playlistId),
          );
        }
        final preview = tempReplica.previewMerge(remoteOps.values);
        final displayName = localDetail?.name.isNotEmpty == true
            ? localDetail!.name
            : (summaryName.isNotEmpty ? summaryName : playlistId);
        final remoteTrackCount = preview.remoteState.tracks.length;
        final trackingConflict = PlaylistConflict(
          id: 'tracking:$playlistId',
          type: PlaylistConflictType.tracking,
          title: '对端多出同步歌单「$displayName」',
          localLabel: localDetail != null ? '本机有歌单但未加入同步' : '本机没有该歌单',
          remoteLabel: '对端已加入同步 · $remoteTrackCount 首',
          mergedLabel: '拉取到本机并加入同步',
        );
        final plan = PlaylistSyncPlan(
          playlistId: playlistId,
          displayName: displayName,
          localTracked: false,
          localPlaylistExists: localDetail != null,
          trackingPeerIds: trackers,
          nonTrackingPeerIds: nonTrackers,
          preview: preview,
          trackingConflict: trackingConflict,
        );
        pendingPlans.add(
          _PendingPlaylistPlan(
            plan: plan,
            replica: tempReplica,
            replicaIsTemporary: true,
            opsRespondedPeerIds: [
              for (final peerId in trackers)
                if (collected?.respondedPeers.contains(peerId) ?? false) peerId,
            ],
          ),
        );
      }
    }

    // 本地已追踪歌单排在前面，随后按预演顺序展示对端独有歌单。
    pendingPlans.sort((a, b) {
      if (a.plan.localTracked != b.plan.localTracked) {
        return a.plan.localTracked ? -1 : 1;
      }
      return a.plan.playlistId.compareTo(b.plan.playlistId);
    });

    final sessionId = _newId('sync');
    _pendingPreparations[sessionId] = _PendingPreparation(
      sessionId: sessionId,
      plans: pendingPlans,
      peerErrors: peerErrors,
      respondedPeerIds: respondedOrdered.toSet(),
      targetPeerIds: targets,
    );

    return PlaylistSyncPreparation(
      sessionId: sessionId,
      plans: [for (final pending in pendingPlans) pending.plan],
      peerErrors: peerErrors,
      respondedPeerIds: respondedOrdered.toSet(),
      pushPeerIds: respondedOrdered,
    );
  }

  /// 第二步：按用户选择提交所有歌单的合并 / 拉取 / 推送 / 丢弃，写回本地，
  /// 再把需要下发的歌单强制推送给对端并等待指纹 ACK。
  Future<PlaylistSyncResult> completeSync(
    String sessionId, {
    Map<String, ConflictChoice> choices = const {},
  }) async {
    await initialize();
    final preparation = _pendingPreparations[sessionId];
    if (preparation == null) {
      throw const PlaylistSyncException('合并会话不存在或已结束');
    }
    final validConflictIds = {
      for (final pending in preparation.plans)
        for (final conflict in pending.plan.conflicts) conflict.id,
    };
    for (final key in choices.keys) {
      if (!validConflictIds.contains(key)) {
        throw ArgumentError.value(key, 'choices', 'unknown conflict id');
      }
    }
    for (final pending in preparation.plans) {
      if (!pending.plan.localTracked) continue;
      if (_replicas[pending.playlistId] != pending.replica) {
        _pendingPreparations.remove(sessionId);
        throw const PlaylistSyncException('歌单同步状态已变化，请重新发起同步');
      }
    }
    _pendingPreparations.remove(sessionId);

    // 回滚快照：本地启用集合、replica 引用与 op 日志、以及各歌单旧内容。
    final savedEnabled = Set<String>.of(_enabled);
    final savedReplicas = Map<String, PlaylistCrdtReplica>.of(_replicas);
    final savedOps = <String, List<PlaylistOp>>{
      for (final entry in savedReplicas.entries)
        entry.key: List<PlaylistOp>.of(entry.value.ops),
    };
    final savedDetails = <String, Playlist?>{};
    for (final pending in preparation.plans) {
      final playlistId = pending.playlistId;
      if (savedDetails.containsKey(playlistId)) continue;
      savedDetails[playlistId] = await playlists.getPlaylistDetail(playlistId);
    }

    final committed = <_CommittedPlan>[];
    final touchedPlaylists = <String>[];
    try {
      for (final pending in preparation.plans) {
        final plan = pending.plan;
        final playlistId = plan.playlistId;
        final contentChoices = <String, ConflictChoice>{
          for (final conflict in plan.preview.conflicts)
            conflict.id: choices[conflict.id] ?? ConflictChoice.merge,
        };
        final trackingConf = plan.trackingConflict;
        final trackingChoice = trackingConf == null
            ? null
            : (choices[trackingConf.id] ?? ConflictChoice.merge);
        final appliedChoices = <String, ConflictChoice>{
          ...contentChoices,
          if (trackingConf != null) trackingConf.id: trackingChoice!,
        };

        if (!plan.localTracked) {
          // 本地没有，对端有。
          if (trackingChoice == ConflictChoice.keepLocal) {
            // 保留本机：不动，不拉取也不向对端发送 op。
            committed.add(
              _CommittedPlan(
                pending: pending,
                state: null,
                choices: appliedChoices,
                resolutionOps: const [],
                addedRemoteOps: 0,
                pushPeers: const [],
                opsToPush: const [],
                stateFingerprint: null,
                pulledFromRemote: false,
                localDiscarded: false,
                skippedRemotePull: true,
              ),
            );
            continue;
          }
          if (trackingChoice == ConflictChoice.discardLocal) {
            // 丢弃本机：使用对端的 op 表（拉取并追踪对端），不合并本地副本。
            final remoteReplica = PlaylistCrdtReplica(
              playlistId: playlistId,
              replicaId: identity.id,
              initialOps: plan.preview.remoteOps,
            );
            final state = remoteReplica.state;
            _replicas[playlistId] = remoteReplica;
            _enabled.add(playlistId);
            touchedPlaylists.add(playlistId);
            await _persist();
            final applied = await _materializeState(
              state,
              createIfMissing: true,
            );
            if (!applied) {
              throw PlaylistSyncException('写入本地歌单失败：$playlistId');
            }
            committed.add(
              _CommittedPlan(
                pending: pending,
                state: state,
                choices: appliedChoices,
                resolutionOps: const [],
                addedRemoteOps: plan.preview.incomingOpCount,
                pushPeers: const [],
                opsToPush: const [],
                stateFingerprint: state.fingerprint,
                pulledFromRemote: true,
                localDiscarded: false,
                skippedRemotePull: false,
              ),
            );
            continue;
          }
          // 合并：合并双方 op（含本地未追踪副本）→ 拉取并追踪。
          // 只有合并结果包含对端没有的本地 op 时才需要回推；纯拉取不发 op。
          final replica = pending.replica;
          final merge = replica.commitMerge(
            plan.preview,
            choices: contentChoices,
          );
          final state = merge.state;
          _replicas[playlistId] = replica;
          _enabled.add(playlistId);
          touchedPlaylists.add(playlistId);
          await _persist();
          final applied = await _materializeState(state, createIfMissing: true);
          if (!applied) {
            throw PlaylistSyncException('写入本地歌单失败：$playlistId');
          }
          final remoteOpIds = {for (final op in plan.preview.remoteOps) op.id};
          final hasLocalOnlyOps = replica.ops.any(
            (op) => !remoteOpIds.contains(op.id),
          );
          committed.add(
            _CommittedPlan(
              pending: pending,
              state: state,
              choices: appliedChoices,
              resolutionOps: merge.resolutionOps,
              addedRemoteOps: merge.addedRemoteOps,
              pushPeers: hasLocalOnlyOps
                  ? List<String>.of(pending.opsRespondedPeerIds)
                  : const [],
              opsToPush: hasLocalOnlyOps ? replica.ops : const [],
              stateFingerprint: state.fingerprint,
              pulledFromRemote: true,
              localDiscarded: false,
              skippedRemotePull: false,
            ),
          );
          continue;
        }

        // 本机有追踪。
        if (trackingChoice == ConflictChoice.discardLocal &&
            plan.trackingPeerIds.isEmpty) {
          // 本机有，对端没有 → 丢弃本机（不动）：不向对端发 op，丢弃本机歌单与 op 表。
          if (!playlists.isSystemPlaylist(playlistId)) {
            await playlists.deletePlaylist(playlistId);
          }
          _enabled.remove(playlistId);
          _replicas.remove(playlistId);
          _dropPendingPreparationsFor(playlistId);
          await _persist();
          _touch();
          committed.add(
            _CommittedPlan(
              pending: pending,
              state: null,
              choices: appliedChoices,
              resolutionOps: const [],
              addedRemoteOps: 0,
              pushPeers: const [],
              opsToPush: const [],
              stateFingerprint: null,
              pulledFromRemote: false,
              localDiscarded: true,
              skippedRemotePull: false,
            ),
          );
          continue;
        }

        if (trackingChoice == ConflictChoice.discardLocal &&
            plan.trackingPeerIds.isNotEmpty) {
          // 部分对端追踪、部分未追踪时选择丢弃本机：改用对端 op 表，不推送。
          final remoteReplica = PlaylistCrdtReplica(
            playlistId: playlistId,
            replicaId: identity.id,
            initialOps: plan.preview.remoteOps,
          );
          final state = remoteReplica.state;
          _replicas[playlistId] = remoteReplica;
          _enabled.add(playlistId);
          touchedPlaylists.add(playlistId);
          await _persist();
          final applied = await _materializeState(state, createIfMissing: true);
          if (!applied) {
            throw PlaylistSyncException('写入本地歌单失败：$playlistId');
          }
          committed.add(
            _CommittedPlan(
              pending: pending,
              state: state,
              choices: appliedChoices,
              resolutionOps: const [],
              addedRemoteOps: plan.preview.incomingOpCount,
              pushPeers: const [],
              opsToPush: const [],
              stateFingerprint: state.fingerprint,
              pulledFromRemote: false,
              localDiscarded: false,
              skippedRemotePull: false,
            ),
          );
          continue;
        }

        // 合并 / 保留本机：保留本机 op 表（有对端 ops 时并入并可选补偿）。
        final replica = pending.replica;
        final merge = replica.commitMerge(
          plan.preview,
          choices: contentChoices,
        );
        final state = merge.state;
        await _persist();
        final applied = await _materializeState(state, createIfMissing: false);
        if (!applied) {
          throw PlaylistSyncException('写入本地歌单失败：歌单已不存在');
        }
        touchedPlaylists.add(playlistId);
        final pushPeers = <String>[];
        for (final peerId in pending.opsRespondedPeerIds) {
          if (!pushPeers.contains(peerId)) pushPeers.add(peerId);
        }
        // 本地有、对端没有：合并 / 保留本机都把本机 op 表 force push 给
        // 未追踪的对端（对端会自动合并并加入追踪）；丢弃本机在更早的分支
        // 处理，不发 op。
        if (trackingConf != null &&
            trackingChoice != ConflictChoice.discardLocal) {
          for (final peerId in plan.nonTrackingPeerIds) {
            if (!pushPeers.contains(peerId)) pushPeers.add(peerId);
          }
        }
        committed.add(
          _CommittedPlan(
            pending: pending,
            state: state,
            choices: appliedChoices,
            resolutionOps: merge.resolutionOps,
            addedRemoteOps: merge.addedRemoteOps,
            pushPeers: pushPeers,
            opsToPush: replica.ops,
            stateFingerprint: state.fingerprint,
            pulledFromRemote: false,
            localDiscarded: false,
            skippedRemotePull: false,
          ),
        );
      }
      _touch();
    } catch (e) {
      await _restoreLocalState(
        savedEnabled: savedEnabled,
        savedReplicas: savedReplicas,
        savedOps: savedOps,
        savedDetails: savedDetails,
        touchedPlaylists: touchedPlaylists.toSet(),
      );
      throw PlaylistSyncException('$e');
    }

    // 统一发送 force push：ops 一旦发出，对端无论如何都会合并并自动追踪。
    final pendingPushByMerge = <String, _PendingForcePush>{};
    final pushesToAwait = <_PendingForcePush>[];
    for (final entry in committed) {
      if (entry.pushPeers.isEmpty) continue;
      final fingerprint = entry.stateFingerprint;
      final ops = entry.opsToPush;
      if (fingerprint == null) continue;
      final mergeId = _newId('merge');
      entry.mergeId = mergeId;
      final pending = _PendingForcePush(
        mergeId: mergeId,
        playlistId: entry.pending.playlistId,
        stateFingerprint: fingerprint,
        waitingFor: entry.pushPeers.toSet(),
        completer: Completer<_PendingForcePush>(),
      );
      _pendingForcePushes[mergeId] = pending;
      pendingPushByMerge[mergeId] = pending;
      pushesToAwait.add(pending);
      final message = PlaylistForcePushMessage(
        mergeId: mergeId,
        playlistId: entry.pending.playlistId,
        ops: ops,
        stateFingerprint: fingerprint,
      );
      for (final peerId in entry.pushPeers) {
        final sent = _sendTo(peerId, message);
        if (!sent) _failForcePushPeer(mergeId, peerId, '发送强制推送失败');
      }
      if (_pendingForcePushes[mergeId] == pending) {
        if (pending.waitingFor.isEmpty) {
          _finishForcePush(mergeId);
        } else {
          pending.timer = Timer(pushTimeout, () {
            _onForcePushTimeout(mergeId);
          });
        }
      }
    }
    if (pushesToAwait.isNotEmpty) {
      await Future.wait([
        for (final pending in pushesToAwait) pending.completer.future,
      ]);
    }

    final failedPeers = <String, String>{...preparation.peerErrors};
    final itemResults = <PlaylistSyncItemResult>[];
    var pushedOpCount = 0;
    for (final entry in committed) {
      final pending = entry.mergeId == null
          ? null
          : pendingPushByMerge[entry.mergeId];
      final pushedPeers = pending?.pushedPeerIds ?? const <String>[];
      final pushFailures = pending?.failures ?? const <String, String>{};
      for (final failure in pushFailures.entries) {
        failedPeers[failure.key] = failure.value;
      }
      if (entry.pushPeers.isNotEmpty) {
        pushedOpCount += entry.opsToPush.length;
      }
      final failedHere = pushFailures.isNotEmpty;
      var synced = !failedHere;
      if (entry.skippedRemotePull) synced = false;
      itemResults.add(
        PlaylistSyncItemResult(
          playlistId: entry.pending.playlistId,
          name: entry.pending.plan.displayName,
          state: entry.state,
          conflicts: entry.pending.plan.conflicts,
          choices: entry.choices,
          resolutionOps: entry.resolutionOps,
          addedRemoteOps: entry.addedRemoteOps,
          pushedPeerIds: pushedPeers,
          pulledFromRemote: entry.pulledFromRemote,
          localDiscarded: entry.localDiscarded,
          skippedRemotePull: entry.skippedRemotePull,
          synced: synced,
        ),
      );
    }

    return PlaylistSyncResult(
      sessionId: sessionId,
      items: itemResults,
      failedPeers: failedPeers,
      pushedOpCount: pushedOpCount,
    );
  }

  Future<void> _restoreLocalState({
    required Set<String> savedEnabled,
    required Map<String, PlaylistCrdtReplica> savedReplicas,
    required Map<String, List<PlaylistOp>> savedOps,
    required Map<String, Playlist?> savedDetails,
    required Set<String> touchedPlaylists,
  }) async {
    for (final playlistId in touchedPlaylists) {
      final old = savedDetails[playlistId];
      try {
        if (old != null) {
          await playlists.applySyncedPlaylistSnapshot(
            playlistId: playlistId,
            name: old.name,
            description: old.description,
            songs: List<Music>.of(old.songs),
            createIfMissing: true,
          );
        } else if (!playlists.isSystemPlaylist(playlistId)) {
          await playlists.deletePlaylist(playlistId);
        }
      } catch (_) {
        // 回滚物化尽力而为，内存与日志仍必须恢复。
      }
    }
    // 被删除的本地歌单也需恢复（丢弃本机路径会先删歌单再抛错）。
    for (final entry in savedDetails.entries) {
      final old = entry.value;
      if (old == null || touchedPlaylists.contains(entry.key)) continue;
      if (await playlists.getPlaylistDetail(entry.key) == null &&
          !playlists.isSystemPlaylist(entry.key)) {
        try {
          await playlists.applySyncedPlaylistSnapshot(
            playlistId: entry.key,
            name: old.name,
            description: old.description,
            songs: List<Music>.of(old.songs),
            createIfMissing: true,
          );
        } catch (_) {}
      }
    }
    _replicas
      ..clear()
      ..addAll(savedReplicas);
    for (final entry in savedOps.entries) {
      _replicas[entry.key]?.forceReplace(entry.value);
    }
    _enabled
      ..clear()
      ..addAll(savedEnabled);
    try {
      await _persist();
    } catch (_) {}
    _touch();
  }

  /// 取消尚未提交的合并会话（不改变本地/远端歌单）。
  bool cancelSync(String sessionId) =>
      _pendingPreparations.remove(sessionId) != null;

  /// 一步完成「交换追踪 → 请求 ops → 自动合并（默认策略或指定策略）→ 强推」。
  Future<PlaylistSyncResult> syncNow({
    Iterable<String>? peerIds,
    Map<String, ConflictChoice> choices = const {},
    Duration? timeout,
  }) async {
    final preparation = await prepareSync(peerIds: peerIds, timeout: timeout);
    return completeSync(preparation.sessionId, choices: choices);
  }

  // ==================== 对端消息处理 ====================

  /// LanSyncService 在已授权的私有 syncing 会话上调用。
  void handleMessage(String peerId, SyncMessage message) {
    switch (message) {
      case PlaylistTrackingRequestMessage m:
        unawaited(_handleTrackingRequest(peerId, m));
      case PlaylistTrackingResponseMessage m:
        _handleTrackingResponse(peerId, m);
      case PlaylistOpsRequestMessage m:
        unawaited(
          _serializePlaylistAction(
            m.playlistId,
            () => _handleOpsRequest(peerId, m),
          ),
        );
      case PlaylistOpsResponseMessage m:
        _handleOpsResponse(peerId, m);
      case PlaylistForcePushMessage m:
        unawaited(
          _serializePlaylistAction(
            m.playlistId,
            () => _handleForcePush(peerId, m),
          ),
        );
      case PlaylistForcePushAckMessage m:
        _handleForcePushAck(peerId, m);
      default:
        throw ArgumentError.value(
          message,
          'message',
          'not a playlist sync message',
        );
    }
  }

  /// 对端断开时立刻让等待中的请求失败/收敛，不必等到超时。
  void handlePeerDisconnected(String peerId) {
    for (final requestId in _pendingTrackingRequests.keys.toList()) {
      _failTrackingPeer(requestId, peerId, '设备已断开');
    }
    for (final requestId in _pendingOpsRequests.keys.toList()) {
      final pending = _pendingOpsRequests[requestId];
      if (pending == null || !pending.waitingFor.contains(peerId)) continue;
      _failOpsRequestPeer(requestId, peerId, '设备已断开');
    }
    for (final mergeId in _pendingForcePushes.keys.toList()) {
      final pending = _pendingForcePushes[mergeId];
      if (pending == null || !pending.waitingFor.contains(peerId)) continue;
      _failForcePushPeer(mergeId, peerId, '设备已断开');
    }
  }

  Future<void> _handleTrackingRequest(
    String peerId,
    PlaylistTrackingRequestMessage message,
  ) async {
    await initialize();
    var ok = true;
    String? error;
    final summaries = <TrackedPlaylistSummary>[];
    try {
      if (_pruneDeletedPlaylists()) {
        await _persist();
        _touch();
      }
      final ids = _enabled.where((id) => id != 'queue').toList()..sort();
      var changed = false;
      for (final playlistId in ids) {
        await _serializePlaylistAction(playlistId, () async {
          final detail = await playlists.getPlaylistDetail(playlistId);
          if (detail == null) return;
          final replica = _replicas.putIfAbsent(
            playlistId,
            () => PlaylistCrdtReplica(
              playlistId: playlistId,
              replicaId: identity.id,
            ),
          );
          final before = replica.opCount;
          _reconcileReplica(replica, detail);
          if (replica.opCount != before) changed = true;
          final state = replica.state;
          summaries.add(
            TrackedPlaylistSummary(
              playlistId: playlistId,
              name: detail.name.isNotEmpty ? detail.name : playlistId,
              trackCount: state.tracks.length,
              opCount: replica.opCount,
              fingerprint: state.fingerprint,
            ),
          );
        });
      }
      if (changed) {
        await _persist();
        _touch();
      }
    } catch (e) {
      ok = false;
      error = '$e';
    }
    _sendTo(
      peerId,
      PlaylistTrackingResponseMessage(
        requestId: message.requestId,
        playlists: summaries,
        ok: ok,
        error: error,
      ),
    );
  }

  void _handleTrackingResponse(
    String peerId,
    PlaylistTrackingResponseMessage message,
  ) {
    final pending = _pendingTrackingRequests[message.requestId];
    if (pending == null) return;
    if (!pending.waitingFor.contains(peerId)) return;
    pending.waitingFor.remove(peerId);
    if (message.ok) {
      pending.responses[peerId] = message.playlists;
    } else {
      pending.failures[peerId] = message.error ?? '对端返回歌单同步信息失败';
    }
    if (pending.waitingFor.isEmpty) {
      _finishTrackingRequest(message.requestId);
    }
  }

  void _failTrackingPeer(String requestId, String peerId, String reason) {
    final pending = _pendingTrackingRequests[requestId];
    if (pending == null || !pending.waitingFor.remove(peerId)) return;
    pending.failures[peerId] = reason;
    if (pending.waitingFor.isEmpty) _finishTrackingRequest(requestId);
  }

  void _onTrackingTimeout(String requestId) {
    final pending = _pendingTrackingRequests[requestId];
    if (pending == null) return;
    for (final peerId in pending.waitingFor.toList()) {
      pending.failures[peerId] = '等待对端返回歌单同步信息超时';
    }
    pending.waitingFor.clear();
    _finishTrackingRequest(requestId);
  }

  void _finishTrackingRequest(String requestId) {
    final pending = _pendingTrackingRequests.remove(requestId);
    if (pending == null) return;
    pending.timer?.cancel();
    pending.timer = null;
    if (!pending.completer.isCompleted) {
      pending.completer.complete(
        _TrackingExchange(
          byPeer: Map.unmodifiable(pending.responses),
          failures: Map.unmodifiable(pending.failures),
        ),
      );
    }
  }

  Future<void> _handleOpsRequest(
    String peerId,
    PlaylistOpsRequestMessage message,
  ) async {
    await initialize();
    List<PlaylistOp> ops = const [];
    var ok = true;
    String? error;
    try {
      if (message.playlistId == 'queue') {
        throw const PlaylistSyncException('播放队列不支持私有同步');
      }
      if (_enabled.contains(message.playlistId)) {
        final list = await playlists.getPlaylistDetail(message.playlistId);
        if (list == null) {
          _pruneDeletedPlaylists();
          await _persist();
          _touch();
        } else {
          final replica = _replicas.putIfAbsent(
            message.playlistId,
            () => PlaylistCrdtReplica(
              playlistId: message.playlistId,
              replicaId: identity.id,
            ),
          );
          final emitted = reconcileReplicaWithPlaylist(
            replica,
            name: list.name,
            description: list.description,
            songs: list.songs,
            syncMetadata: !playlists.isSystemPlaylist(message.playlistId),
          );
          if (emitted.isNotEmpty) await _persist();
          ops = replica.ops;
        }
      }
    } catch (e) {
      ok = false;
      error = '$e';
    }
    _sendTo(
      peerId,
      PlaylistOpsResponseMessage(
        requestId: message.requestId,
        playlistId: message.playlistId,
        ops: ops,
        ok: ok,
        error: error,
      ),
    );
  }

  void _handleOpsResponse(String peerId, PlaylistOpsResponseMessage message) {
    final pending = _pendingOpsRequests[message.requestId];
    if (pending == null) return;
    if (pending.playlistId != message.playlistId) return;
    if (!pending.waitingFor.contains(peerId)) return;
    pending.waitingFor.remove(peerId);
    if (message.ok) {
      pending.respondedPeers.add(peerId);
      pending.collectedOps.addAll(message.ops);
    } else {
      pending.failures[peerId] = message.error ?? '对端返回歌单操作失败';
    }
    if (pending.waitingFor.isEmpty) {
      _finishOpsRequest(message.requestId);
    }
  }

  void _failOpsRequestPeer(String requestId, String peerId, String reason) {
    final pending = _pendingOpsRequests[requestId];
    if (pending == null || !pending.waitingFor.remove(peerId)) return;
    pending.failures[peerId] = reason;
    if (pending.waitingFor.isEmpty) _finishOpsRequest(requestId);
  }

  void _onOpsRequestTimeout(String requestId) {
    final pending = _pendingOpsRequests[requestId];
    if (pending == null) return;
    for (final peerId in pending.waitingFor.toList()) {
      pending.failures[peerId] = '等待对端返回歌单操作超时';
    }
    pending.waitingFor.clear();
    _finishOpsRequest(requestId);
  }

  void _finishOpsRequest(String requestId) {
    final pending = _pendingOpsRequests.remove(requestId);
    if (pending == null) return;
    pending.timer?.cancel();
    pending.timer = null;
    if (!pending.completer.isCompleted) {
      pending.completer.complete(
        _CollectedOps(
          ops: List.unmodifiable(pending.collectedOps),
          failures: Map.unmodifiable(pending.failures),
          respondedPeers: Set.unmodifiable(pending.respondedPeers),
        ),
      );
    }
  }

  Future<void> _handleForcePush(
    String peerId,
    PlaylistForcePushMessage message,
  ) async {
    await initialize();
    final playlistId = message.playlistId;
    if (playlistId.isEmpty || playlistId == 'queue') {
      _sendTo(
        peerId,
        PlaylistForcePushAckMessage(
          mergeId: message.mergeId,
          playlistId: playlistId,
          ok: false,
          error: '不支持同步该歌单',
        ),
      );
      return;
    }

    // force push 一旦发出即视为对端必须合并并自动加入追踪（不再有
    // 未加入同步 / 歌单不存在 / 已删除时的 no-op 静默忽略）。
    final oldReplica = _replicas[playlistId];
    final wasEnabled = _enabled.contains(playlistId);
    var mutated = false;
    try {
      for (final op in message.ops) {
        if (op.playlistId != playlistId) {
          throw const PlaylistSyncException('推送中包含其他歌单的操作');
        }
      }
      final replica = PlaylistCrdtReplica(
        playlistId: playlistId,
        replicaId: identity.id,
        initialOps: message.ops,
      );
      final state = replica.state;
      final actualFingerprint = state.fingerprint;
      if (message.stateFingerprint.isNotEmpty &&
          actualFingerprint != message.stateFingerprint) {
        throw const PlaylistSyncException('重放后的歌单状态与发起端不一致');
      }

      _replicas[playlistId] = replica;
      _enabled.add(playlistId);
      mutated = true;
      await _persist();
      final applied = await _materializeState(state, createIfMissing: true);
      if (!applied) {
        throw const PlaylistSyncException('写入本地歌单失败');
      }
      // 物化期间用户可能刚好删除歌单触发了本地 prune 监听：force push
      // 重建歌单后重新确保自动追踪注册生效。
      _replicas[playlistId] = replica;
      _enabled.add(playlistId);
      await _persist();
      _touch();
      _sendTo(
        peerId,
        PlaylistForcePushAckMessage(
          mergeId: message.mergeId,
          playlistId: playlistId,
          ok: true,
          stateFingerprint: actualFingerprint,
        ),
      );
    } catch (e) {
      // 回滚内存与本地持久化状态，避免坏推送污染本地同步注册。
      if (mutated) {
        if (oldReplica != null) {
          _replicas[playlistId] = oldReplica;
        } else {
          _replicas.remove(playlistId);
        }
        if (!wasEnabled) _enabled.remove(playlistId);
        try {
          await _persist();
        } catch (_) {}
      }
      // 保留原状态后回失败 ACK，由发起端标记 failedPeers。
      _sendTo(
        peerId,
        PlaylistForcePushAckMessage(
          mergeId: message.mergeId,
          playlistId: playlistId,
          ok: false,
          error: '$e',
        ),
      );
    }
  }

  void _handleForcePushAck(String peerId, PlaylistForcePushAckMessage message) {
    final pending = _pendingForcePushes[message.mergeId];
    if (pending == null) return;
    if (pending.playlistId != message.playlistId) return;
    if (!pending.waitingFor.contains(peerId)) return;
    pending.waitingFor.remove(peerId);
    if (message.ok) {
      if (message.stateFingerprint == pending.stateFingerprint) {
        pending.pushedPeerIds.add(peerId);
      } else {
        pending.failures[peerId] = '对端合并结果校验不一致';
      }
    } else {
      pending.failures[peerId] = message.error ?? '对端拒绝强制推送';
    }
    if (pending.waitingFor.isEmpty) _finishForcePush(message.mergeId);
  }

  void _failForcePushPeer(String mergeId, String peerId, String reason) {
    final pending = _pendingForcePushes[mergeId];
    if (pending == null || !pending.waitingFor.remove(peerId)) return;
    pending.failures[peerId] = reason;
    if (pending.waitingFor.isEmpty) _finishForcePush(mergeId);
  }

  void _onForcePushTimeout(String mergeId) {
    final pending = _pendingForcePushes[mergeId];
    if (pending == null) return;
    for (final peerId in pending.waitingFor.toList()) {
      pending.failures[peerId] = '等待对端确认超时';
    }
    pending.waitingFor.clear();
    _finishForcePush(mergeId);
  }

  void _finishForcePush(String mergeId) {
    final pending = _pendingForcePushes.remove(mergeId);
    if (pending == null) return;
    pending.timer?.cancel();
    pending.timer = null;
    if (!pending.completer.isCompleted) {
      pending.completer.complete(pending);
    }
  }

  // ==================== 本地物化 ====================

  Future<bool> _materializeState(
    PlaylistCrdtState state, {
    bool createIfMissing = false,
  }) async {
    final isSystem = playlists.isSystemPlaylist(state.playlistId);
    final fallbackName =
        DefaultPlaylists.getById(state.playlistId)?.name ?? '未命名歌单';
    return playlists.applySyncedPlaylistSnapshot(
      playlistId: state.playlistId,
      name: state.name.isEmpty ? fallbackName : state.name,
      description: isSystem ? null : state.description,
      songs: state.songs,
      createIfMissing: createIfMissing,
    );
  }

  static String _describeFailures(Map<String, String> failures) =>
      failures.entries.map((e) => '${e.key}: ${e.value}').join('；');
}
