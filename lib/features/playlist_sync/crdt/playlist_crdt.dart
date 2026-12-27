import 'dart:math' as math;

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/playlist_sync/crdt/fractional_index.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_conflict.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';
import 'package:bilimusic/features/playlist_sync/models/playlist_state.dart';

/// 一次合并的预演结果：尚未写入本地日志，供冲突合并入口展示与选择策略。
class PlaylistMergePreview {
  final String playlistId;
  final PlaylistCrdtState localState;

  /// 对端日志单独重放得到的状态（对端未返回任何 op 时等于 [localState]）。
  final PlaylistCrdtState remoteState;

  /// 本机 ∪ 对端日志自动合并后的状态。
  final PlaylistCrdtState mergedState;

  final List<PlaylistConflict> conflicts;

  /// 对端完整操作日志（按 id 去重）。
  final List<PlaylistOp> remoteOps;

  /// 本次真正新增（本机尚未见过）的对端 op 数量。
  final int incomingOpCount;

  PlaylistMergePreview({
    required this.playlistId,
    required this.localState,
    required this.remoteState,
    required this.mergedState,
    required List<PlaylistConflict> conflicts,
    required List<PlaylistOp> remoteOps,
    required this.incomingOpCount,
  }) : conflicts = List.unmodifiable(conflicts),
       remoteOps = List.unmodifiable(remoteOps);

  bool get hasConflicts => conflicts.isNotEmpty;
  bool get hasIncomingOps => incomingOpCount > 0;
}

/// 合并提交结果：日志已并入本地，并按用户选择追加了补偿 op。
class PlaylistMergeResult {
  final PlaylistCrdtState state;
  final List<PlaylistConflict> conflicts;
  final Map<String, ConflictChoice> choices;
  final List<PlaylistOp> resolutionOps;
  final int addedRemoteOps;

  PlaylistMergeResult({
    required this.state,
    required List<PlaylistConflict> conflicts,
    required Map<String, ConflictChoice> choices,
    required List<PlaylistOp> resolutionOps,
    required this.addedRemoteOps,
  }) : conflicts = List.unmodifiable(conflicts),
       choices = Map.unmodifiable(choices),
       resolutionOps = List.unmodifiable(resolutionOps);

  bool get hadConflicts => conflicts.isNotEmpty;
}

/// 纯函数：把一组 op 重放为物化状态。
///
/// 语义：
/// - 元数据：每个字段一个 LWW Register（Lamport 大者胜，平局按 replicaId/seq）。
/// - 曲目成员：OR-Set，addTrack 产生唯一 tag，removeTrack 只移除它见过的 tag，
///   因此并发 add / remove 时新增优先，且移除后重新添加不会被旧 remove 误删。
/// - 曲目元信息：同一 trackKey 的多个存活 add 中按 LWW 取 payload。
/// - 曲目顺序：存活 add 与所有 moveTrack 中按 LWW 取 orderKey；最终按
///   `(orderKey, trackKey)` 排序，保证所有 replica 顺序一致。
PlaylistCrdtState reducePlaylistOps(
  String playlistId,
  Iterable<PlaylistOp> ops,
) {
  PlaylistOp? nameOp;
  PlaylistOp? descriptionOp;
  final removedAddIds = <String>{};
  final movesByTrack = <String, List<PlaylistOp>>{};
  final addsByTrack = <String, List<PlaylistOp>>{};

  for (final op in ops) {
    if (op.playlistId != playlistId) continue;
    switch (op.type) {
      case PlaylistOpType.setMeta:
        if (op.field == PlaylistMetaFields.name) {
          if (nameOp == null || PlaylistOp.compareLww(op, nameOp) > 0) {
            nameOp = op;
          }
        } else if (op.field == PlaylistMetaFields.description) {
          if (descriptionOp == null ||
              PlaylistOp.compareLww(op, descriptionOp) > 0) {
            descriptionOp = op;
          }
        }
      case PlaylistOpType.removeTrack:
        removedAddIds.addAll(op.removes);
      case PlaylistOpType.addTrack:
        final trackKey = op.trackKey;
        if (trackKey != null) {
          addsByTrack.putIfAbsent(trackKey, () => []).add(op);
        }
      case PlaylistOpType.moveTrack:
        final trackKey = op.trackKey;
        if (trackKey != null) {
          movesByTrack.putIfAbsent(trackKey, () => []).add(op);
        }
    }
  }

  final tracks = <PlaylistTrackEntry>[];
  for (final entry in addsByTrack.entries) {
    final activeAdds = entry.value
        .where((op) => !removedAddIds.contains(op.id))
        .toList();
    if (activeAdds.isEmpty) continue;

    final payloadAdd = activeAdds.reduce(
      (a, b) => PlaylistOp.compareLww(a, b) >= 0 ? a : b,
    );
    final orderCandidates = <PlaylistOp>[
      ...activeAdds,
      ...?movesByTrack[entry.key],
    ];
    final orderOp = orderCandidates.reduce(
      (a, b) => PlaylistOp.compareLww(a, b) >= 0 ? a : b,
    );
    final music = payloadAdd.music;
    final orderKey = orderOp.orderKey;
    if (music == null || orderKey == null) continue;

    tracks.add(
      PlaylistTrackEntry(
        key: entry.key,
        music: music,
        orderKey: orderKey,
        activeAddIds: [for (final add in activeAdds) add.id],
        payloadOpId: payloadAdd.id,
        orderOpId: orderOp.id,
      ),
    );
  }
  tracks.sort((a, b) {
    final byOrder = a.orderKey.compareTo(b.orderKey);
    if (byOrder != 0) return byOrder;
    return a.key.compareTo(b.key);
  });

  return PlaylistCrdtState(
    playlistId: playlistId,
    name: nameOp?.value ?? '',
    description: descriptionOp?.value,
    tracks: tracks,
  );
}

/// 单个歌单的 op-based CRDT replica。
///
/// 所有会改变内容的入口都返回新生成的 [PlaylistOp] 并立即纳入本地日志；
/// 合并对端日志通过 [previewMerge] + [commitMerge] 完成；[forceReplace]
/// 用于接收发起端的强制推送（直接以推送日志为准，不保留本地未包含的 op）。
class PlaylistCrdtReplica {
  PlaylistCrdtReplica({
    required this.playlistId,
    required this.replicaId,
    Iterable<PlaylistOp> initialOps = const [],
  }) {
    for (final op in initialOps) {
      _validateOp(op);
      _ops[op.id] = op;
    }
    _rebuildClock();
  }

  final String playlistId;
  final String replicaId;

  final Map<String, PlaylistOp> _ops = {};
  final Map<String, int> _version = {};
  int _lamport = 0;
  PlaylistCrdtState? _cachedState;

  /// 按 (lamport, replicaId, seq) 稳定排序的全部已知操作。
  List<PlaylistOp> get ops {
    final list = _ops.values.toList()..sort(PlaylistOp.compareForLog);
    return List.unmodifiable(list);
  }

  int get opCount => _ops.length;
  int get lamport => _lamport;

  /// 当前版本向量（`replicaId -> 已观察到的最大 seq`）。
  Map<String, int> get versionVector => Map.unmodifiable(_version);

  PlaylistCrdtState get state =>
      _cachedState ??= reducePlaylistOps(playlistId, _ops.values);

  bool hasOp(String id) => _ops.containsKey(id);

  void _validateOp(PlaylistOp op) {
    if (op.playlistId != playlistId) {
      throw ArgumentError.value(
        op.playlistId,
        'playlistId',
        'op ${op.id} belongs to playlist ${op.playlistId}, expected $playlistId',
      );
    }
    if (op.id != '${op.replicaId}:${op.seq}') {
      throw ArgumentError.value(op.id, 'op.id', 'must equal replicaId:seq');
    }
  }

  void _rebuildClock() {
    _version.clear();
    _lamport = 0;
    for (final op in _ops.values) {
      final known = _version[op.replicaId] ?? 0;
      if (op.seq > known) _version[op.replicaId] = op.seq;
      if (op.lamport > _lamport) _lamport = op.lamport;
    }
    _cachedState = null;
  }

  PlaylistOp _emit(
    PlaylistOp Function(int seq, int lamport, Map<String, int> context) build,
  ) {
    final seq = (_version[replicaId] ?? 0) + 1;
    final lamport = _lamport + 1;
    final op = build(seq, lamport, Map<String, int>.from(_version));
    _ops[op.id] = op;
    _version[replicaId] = seq;
    _lamport = lamport;
    _cachedState = null;
    return op;
  }

  // ==================== 本地编辑 ====================

  PlaylistOp setMeta(String field, String? value) {
    return _emit(
      (seq, lamport, context) => PlaylistOp.setMeta(
        playlistId: playlistId,
        replicaId: replicaId,
        seq: seq,
        lamport: lamport,
        context: context,
        field: field,
        value: value,
      ),
    );
  }

  /// 添加曲目；不传 [orderKey] 时追加到末尾（若曲目已存在则沿用其当前顺序键）。
  PlaylistOp addTrack(Music music, {String? orderKey}) {
    final existing = state.track(music.key);
    final resolvedOrderKey =
        orderKey ??
        existing?.orderKey ??
        FractionalIndex.between(
          state.tracks.isEmpty ? null : state.tracks.last.orderKey,
          null,
        );
    return _emit(
      (seq, lamport, context) => PlaylistOp.addTrack(
        playlistId: playlistId,
        replicaId: replicaId,
        seq: seq,
        lamport: lamport,
        context: context,
        trackKey: music.key,
        music: music,
        orderKey: resolvedOrderKey,
      ),
    );
  }

  /// 移除本端当前可见的曲目；曲目不存在时返回 null。
  PlaylistOp? removeTrack(String trackKey) {
    final entry = state.track(trackKey);
    if (entry == null) return null;
    return _emit(
      (seq, lamport, context) => PlaylistOp.removeTrack(
        playlistId: playlistId,
        replicaId: replicaId,
        seq: seq,
        lamport: lamport,
        context: context,
        trackKey: trackKey,
        removes: entry.activeAddIds,
      ),
    );
  }

  /// 把曲目移动到 [newIndex]（按移除该曲目后的列表计）；曲目不存在时返回 null。
  ///
  /// 并发 `addTrack` 可能生成相同 orderKey；当目标位置两侧邻居的 orderKey 相等
  /// 时，直接 `between(before, after)` 会非法。这里先把相等键分组中从插入点
  /// 开始的曲目依次改键到 `(beforeKey, upperBound)` 之间，再为曲目生成
  /// `(beforeKey, firstRekeyedKey)` 之间的新键；改键 op 也会进入本地日志。
  PlaylistOp? moveTrack(String trackKey, int newIndex) {
    if (!state.containsTrack(trackKey)) return null;
    final others = state.tracks.where((t) => t.key != trackKey).toList();
    final index = newIndex.clamp(0, others.length);
    if (index > 0 && index < others.length) {
      final beforeKey = others[index - 1].orderKey;
      final afterKey = others[index].orderKey;
      if (beforeKey.compareTo(afterKey) >= 0) {
        var groupEnd = index;
        while (groupEnd < others.length &&
            others[groupEnd].orderKey == beforeKey) {
          groupEnd++;
        }
        final upperBound = groupEnd < others.length
            ? others[groupEnd].orderKey
            : null;
        var prev = beforeKey;
        for (var i = index; i < groupEnd; i++) {
          final newKey = FractionalIndex.between(prev, upperBound);
          moveTrackToOrderKey(others[i].key, newKey);
          prev = newKey;
        }
        final updatedOthers = state.tracks
            .where((t) => t.key != trackKey)
            .toList();
        final updatedBefore = updatedOthers[index - 1].orderKey;
        final updatedAfter = updatedOthers[index].orderKey;
        return moveTrackToOrderKey(
          trackKey,
          FractionalIndex.between(updatedBefore, updatedAfter),
        );
      }
    }
    final before = index > 0 ? others[index - 1].orderKey : null;
    final after = index < others.length ? others[index].orderKey : null;
    final key = FractionalIndex.between(before, after);
    return moveTrackToOrderKey(trackKey, key);
  }

  /// 直接把曲目顺序键设为 [orderKey]（冲突补偿用）；曲目不存在时返回 null。
  PlaylistOp? moveTrackToOrderKey(String trackKey, String orderKey) {
    if (!state.containsTrack(trackKey)) return null;
    return _emit(
      (seq, lamport, context) => PlaylistOp.moveTrack(
        playlistId: playlistId,
        replicaId: replicaId,
        seq: seq,
        lamport: lamport,
        context: context,
        trackKey: trackKey,
        orderKey: orderKey,
      ),
    );
  }

  // ==================== 合并 ====================

  /// 并入对端 op（按 id 去重），返回真正新增的数量。
  int addRemoteOps(Iterable<PlaylistOp> remoteOps) {
    var added = 0;
    for (final op in remoteOps) {
      _validateOp(op);
      if (_ops.containsKey(op.id)) continue;
      _ops[op.id] = op;
      added++;
      final known = _version[op.replicaId] ?? 0;
      if (op.seq > known) _version[op.replicaId] = op.seq;
      if (op.lamport > _lamport) _lamport = op.lamport;
    }
    if (added > 0) _cachedState = null;
    return added;
  }

  /// 预演与 [remoteOps]（对端完整日志）的合并，不修改本地日志。
  PlaylistMergePreview previewMerge(Iterable<PlaylistOp> remoteOps) {
    final remoteAll = <String, PlaylistOp>{};
    for (final op in remoteOps) {
      _validateOp(op);
      remoteAll[op.id] = op;
    }
    final incoming = remoteAll.values
        .where((op) => !_ops.containsKey(op.id))
        .toList();
    final localOps = _ops.values.toList();
    final localState = state;
    final remoteState = remoteAll.isEmpty
        ? localState
        : reducePlaylistOps(playlistId, remoteAll.values);
    final mergedAll = <String, PlaylistOp>{..._ops, ...remoteAll};
    final mergedState = incoming.isEmpty
        ? localState
        : reducePlaylistOps(playlistId, mergedAll.values);

    final conflicts = incoming.isEmpty
        ? const <PlaylistConflict>[]
        : _detectConflicts(
            localOps: localOps,
            remoteOps: remoteAll.values.toList(),
            allOps: mergedAll,
            localState: localState,
            remoteState: remoteState,
            mergedState: mergedState,
          );

    return PlaylistMergePreview(
      playlistId: playlistId,
      localState: localState,
      remoteState: remoteState,
      mergedState: mergedState,
      conflicts: conflicts,
      remoteOps: remoteAll.values.toList(),
      incomingOpCount: incoming.length,
    );
  }

  /// 提交合并。未在 [choices] 中指定的冲突按 [ConflictChoice.merge] 处理；
  /// 其他选择会转成新的补偿 op 追加在合并日志末尾，因此所有端重放后收敛。
  PlaylistMergeResult commitMerge(
    PlaylistMergePreview preview, {
    Map<String, ConflictChoice> choices = const {},
  }) {
    if (preview.playlistId != playlistId) {
      throw ArgumentError.value(
        preview.playlistId,
        'preview.playlistId',
        'preview belongs to another playlist',
      );
    }
    final validIds = {for (final conflict in preview.conflicts) conflict.id};
    for (final key in choices.keys) {
      if (!validIds.contains(key)) {
        throw ArgumentError.value(key, 'choices', 'unknown conflict id');
      }
    }

    final addedRemoteOps = addRemoteOps(preview.remoteOps);
    final appliedChoices = <String, ConflictChoice>{};
    final resolutionOps = <PlaylistOp>[];

    for (final conflict in preview.conflicts) {
      final choice = choices[conflict.id] ?? ConflictChoice.merge;
      appliedChoices[conflict.id] = choice;
      if (choice == ConflictChoice.merge) continue;

      final useLocal = choice == ConflictChoice.keepLocal;
      switch (conflict.type) {
        case PlaylistConflictType.meta:
          final field = conflict.field;
          if (field == null) break;
          final desired = _metaValue(
            useLocal ? preview.localState : preview.remoteState,
            field,
          );
          if (desired != _metaValue(state, field)) {
            resolutionOps.add(setMeta(field, desired));
          }
        case PlaylistConflictType.membership:
          final trackKey = conflict.trackKey;
          if (trackKey == null) break;
          final sourceState = useLocal
              ? preview.localState
              : preview.remoteState;
          final desiredPresent = sourceState.track(trackKey) != null;
          final currentPresent = state.track(trackKey) != null;
          if (desiredPresent && !currentPresent) {
            final source = sourceState.track(trackKey)!;
            resolutionOps.add(
              addTrack(source.music, orderKey: source.orderKey),
            );
          } else if (!desiredPresent && currentPresent) {
            final op = removeTrack(trackKey);
            if (op != null) resolutionOps.add(op);
          }
        case PlaylistConflictType.order:
          final trackKey = conflict.trackKey;
          if (trackKey == null) break;
          final source = (useLocal ? preview.localState : preview.remoteState)
              .track(trackKey);
          final current = state.track(trackKey);
          if (source != null &&
              current != null &&
              source.orderKey != current.orderKey) {
            final op = moveTrackToOrderKey(trackKey, source.orderKey);
            if (op != null) resolutionOps.add(op);
          }
        case PlaylistConflictType.tracking:
          // 追踪不对称是会话级冲突，由 PlaylistSyncService 处理，不进入单歌单 CRDT。
          break;
      }
    }

    return PlaylistMergeResult(
      state: state,
      conflicts: preview.conflicts,
      choices: appliedChoices,
      resolutionOps: resolutionOps,
      addedRemoteOps: addedRemoteOps,
    );
  }

  /// 强制以 [authoritativeOps] 替换本地日志（git force push 语义）。
  ///
  /// 日志中不存在的本地 op 会被丢弃；本地时钟重置为日志中的最大值。
  void forceReplace(Iterable<PlaylistOp> authoritativeOps) {
    final incoming = <String, PlaylistOp>{};
    for (final op in authoritativeOps) {
      _validateOp(op);
      incoming[op.id] = op;
    }
    _ops
      ..clear()
      ..addAll(incoming);
    _rebuildClock();
  }

  List<PlaylistConflict> _detectConflicts({
    required List<PlaylistOp> localOps,
    required List<PlaylistOp> remoteOps,
    required Map<String, PlaylistOp> allOps,
    required PlaylistCrdtState localState,
    required PlaylistCrdtState remoteState,
    required PlaylistCrdtState mergedState,
  }) {
    final conflicts = <PlaylistConflict>[];

    // 1) 元数据：本机最新 setMeta 与对端最新 setMeta 并发且值不同。
    for (final field in const [
      PlaylistMetaFields.name,
      PlaylistMetaFields.description,
    ]) {
      final localMax = _maxSetMeta(localOps, field);
      final remoteMax = _maxSetMeta(remoteOps, field);
      if (localMax == null || remoteMax == null) continue;
      if (!PlaylistOp.areConcurrent(localMax, remoteMax)) continue;
      final localValue = _metaValue(localState, field);
      final remoteValue = _metaValue(remoteState, field);
      if (localValue == remoteValue) continue;
      final mergedValue = _metaValue(mergedState, field);
      conflicts.add(
        PlaylistConflict(
          id: 'meta:$field',
          type: PlaylistConflictType.meta,
          field: field,
          title: field == PlaylistMetaFields.name ? '歌单名称' : '歌单简介',
          localLabel: _metaLabel(localValue),
          remoteLabel: _metaLabel(remoteValue),
          mergedLabel: _metaLabel(mergedValue),
        ),
      );
    }

    final allRemoveOps = <String, List<PlaylistOp>>{};
    for (final op in allOps.values) {
      if (op.type == PlaylistOpType.removeTrack && op.trackKey != null) {
        allRemoveOps.putIfAbsent(op.trackKey!, () => []).add(op);
      }
    }

    final trackKeys = <String>{
      ...localState.trackKeys,
      ...remoteState.trackKeys,
      ...mergedState.trackKeys,
    }.toList()..sort();

    // 2) 曲目增删：两端对「是否存在」结论不同，且合并态里存在并发 add/remove。
    for (final key in trackKeys) {
      final localTrack = localState.track(key);
      final remoteTrack = remoteState.track(key);
      final mergedTrack = mergedState.track(key);
      final localPresent = localTrack != null;
      final remotePresent = remoteTrack != null;
      final mergedPresent = mergedTrack != null;
      if (localPresent == remotePresent) continue;

      final removes = allRemoveOps[key] ?? const <PlaylistOp>[];
      if (removes.isEmpty) continue;
      final hasConcurrentAddRemove = (mergedTrack?.activeAddIds ?? const [])
          .map((id) => allOps[id])
          .whereType<PlaylistOp>()
          .any((add) => removes.any((rm) => PlaylistOp.areConcurrent(add, rm)));
      if (!hasConcurrentAddRemove) continue;

      final title =
          localTrack?.music.title ??
          remoteTrack?.music.title ??
          mergedTrack?.music.title ??
          key;
      conflicts.add(
        PlaylistConflict(
          id: 'track:$key',
          type: PlaylistConflictType.membership,
          trackKey: key,
          title: '曲目「$title」',
          localLabel: localPresent ? '保留' : '移除',
          remoteLabel: remotePresent ? '保留' : '移除',
          mergedLabel: mergedPresent ? '保留（新增优先）' : '移除',
        ),
      );
    }

    // 3) 曲目顺序：同一曲目两端各自并发 move，且最终顺序键不同。
    for (final mergedTrack in mergedState.tracks) {
      final localTrack = localState.track(mergedTrack.key);
      final remoteTrack = remoteState.track(mergedTrack.key);
      if (localTrack == null || remoteTrack == null) continue;
      final localOrderOp = allOps[localTrack.orderOpId];
      final remoteOrderOp = allOps[remoteTrack.orderOpId];
      if (localOrderOp == null || remoteOrderOp == null) continue;
      if (localOrderOp.type != PlaylistOpType.moveTrack ||
          remoteOrderOp.type != PlaylistOpType.moveTrack) {
        continue;
      }
      if (!PlaylistOp.areConcurrent(localOrderOp, remoteOrderOp)) continue;
      if (localTrack.orderKey == remoteTrack.orderKey) continue;

      final localIndex = _indexOf(localState, mergedTrack.key);
      final remoteIndex = _indexOf(remoteState, mergedTrack.key);
      final mergedIndex = _indexOf(mergedState, mergedTrack.key);
      conflicts.add(
        PlaylistConflict(
          id: 'order:${mergedTrack.key}',
          type: PlaylistConflictType.order,
          trackKey: mergedTrack.key,
          title: '曲目顺序「${mergedTrack.music.title}」',
          localLabel: '第 $localIndex 位',
          remoteLabel: '第 $remoteIndex 位',
          mergedLabel: '第 $mergedIndex 位',
        ),
      );
    }

    return conflicts;
  }

  static int _indexOf(PlaylistCrdtState state, String trackKey) {
    for (var i = 0; i < state.tracks.length; i++) {
      if (state.tracks[i].key == trackKey) return i + 1;
    }
    return -1;
  }

  static PlaylistOp? _maxSetMeta(Iterable<PlaylistOp> ops, String field) {
    PlaylistOp? best;
    for (final op in ops) {
      if (op.type != PlaylistOpType.setMeta || op.field != field) continue;
      if (best == null || PlaylistOp.compareLww(op, best) > 0) best = op;
    }
    return best;
  }

  static String? _metaValue(PlaylistCrdtState state, String field) =>
      field == PlaylistMetaFields.name ? state.name : state.description;

  static String _metaLabel(String? value) =>
      value == null || value.isEmpty ? '（空）' : '「$value」';
}

/// 把歌单本地实际内容与 replica 状态对齐。
///
/// 返回本次生成的 op 列表。若本地内容与 replica 状态已一致，返回空列表。
List<PlaylistOp> reconcileReplicaWithPlaylist(
  PlaylistCrdtReplica replica, {
  required String name,
  required String? description,
  required List<Music> songs,
  bool syncMetadata = true,
}) {
  final beforeIds = {for (final op in replica.ops) op.id};

  // 系统歌单的名称与简介由客户端固定，不参与同步与冲突，只对齐曲目。
  if (syncMetadata) {
    if (replica.state.name != name) {
      replica.setMeta(PlaylistMetaFields.name, name);
    }
    if (replica.state.description != description) {
      replica.setMeta(PlaylistMetaFields.description, description);
    }
  }

  // 与 PlaylistService 判等规则保持一致：以 key = id_cid 去重。
  final desired = <String, Music>{};
  for (final music in songs) {
    desired.putIfAbsent(music.key, () => music);
  }

  final existingKeys = replica.state.trackKeys.toSet();
  for (final entry in List.of(replica.state.tracks)) {
    if (!desired.containsKey(entry.key)) {
      replica.removeTrack(entry.key);
    }
  }
  for (final entry in desired.entries) {
    if (!existingKeys.contains(entry.key)) {
      replica.addTrack(entry.value);
    }
  }

  // 将已有曲目按目标顺序就位：每次把目标位置上的曲目移到当前位置，直到一致。
  // moveTrack 处理重复 orderKey 时可能额外生成改键 op，因此统一从日志差集
  // 收集本次新增的全部 op。
  final desiredKeys = desired.keys.toList();
  final maxIterations = math.max(
    1,
    desiredKeys.length * desiredKeys.length + 1,
  );
  for (var step = 0; step < maxIterations; step++) {
    final current = replica.state.tracks;
    if (current.length != desiredKeys.length) break;
    var mismatch = -1;
    for (var i = 0; i < desiredKeys.length; i++) {
      if (current[i].key != desiredKeys[i]) {
        mismatch = i;
        break;
      }
    }
    if (mismatch == -1) break;
    final op = replica.moveTrack(desiredKeys[mismatch], mismatch);
    if (op == null) break;
  }

  return [
    for (final op in replica.ops)
      if (!beforeIds.contains(op.id)) op,
  ];
}
