import 'package:bilimusic/domain/music.dart';

/// 歌单元数据字段名。
abstract final class PlaylistMetaFields {
  static const String name = 'name';
  static const String description = 'description';
}

/// 歌单 CRDT 的操作类型。
enum PlaylistOpType {
  /// 修改歌单元数据（LWW Register）。
  setMeta,

  /// 添加曲目（OR-Set 的 add tag）。
  addTrack,

  /// 移除曲目（Observed-Remove：只移除生成该 op 时已经看到的 add tag）。
  removeTrack,

  /// 调整曲目顺序（LWW Register）。
  moveTrack,
}

/// 歌单操作日志中的一条不可变操作。
///
/// 因果上下文由 [context] 承载：创建该 op 时本端已经观察到的
/// `replicaId -> seq` 版本向量。配合每次操作单调递增的 [lamport]，
/// 任意两个 op 都能判定先后（[happensBefore]）或并发（[areConcurrent]），
/// 从而在合并时给出确定性的冲突列表。
class PlaylistOp {
  /// 全局唯一操作 id：`<replicaId>:<seq>`。
  final String id;
  final String playlistId;
  final String replicaId;

  /// 本 replica 内的单调序号（从 1 开始）。
  final int seq;

  /// Lamport 时钟，用于 LWW 的因果序比较。
  final int lamport;

  /// 生成该 op 之前的版本向量。
  final Map<String, int> context;

  final PlaylistOpType type;

  /// setMeta 的字段名（见 [PlaylistMetaFields]）。
  final String? field;

  /// setMeta 的值；description 允许为 null 表示清空。
  final String? value;

  /// addTrack / removeTrack / moveTrack 的目标曲目（`Music.key`）。
  final String? trackKey;

  /// addTrack 携带的曲目快照。
  final Music? music;

  /// addTrack / moveTrack 设置的顺序键（字典序分数索引）。
  final String? orderKey;

  /// removeTrack 要移除的 add tag（即 addTrack 操作的 op id）。
  final List<String> removes;

  PlaylistOp._({
    required this.id,
    required this.playlistId,
    required this.replicaId,
    required this.seq,
    required this.lamport,
    required Map<String, int> context,
    required this.type,
    this.field,
    this.value,
    this.trackKey,
    this.music,
    this.orderKey,
    List<String> removes = const [],
  }) : context = Map.unmodifiable(context),
       removes = List.unmodifiable(removes);

  factory PlaylistOp.setMeta({
    required String playlistId,
    required String replicaId,
    required int seq,
    required int lamport,
    required Map<String, int> context,
    required String field,
    required String? value,
  }) {
    if (field.isEmpty) {
      throw ArgumentError.value(field, 'field', 'must not be empty');
    }
    return PlaylistOp._(
      id: '$replicaId:$seq',
      playlistId: playlistId,
      replicaId: replicaId,
      seq: seq,
      lamport: lamport,
      context: context,
      type: PlaylistOpType.setMeta,
      field: field,
      value: value,
    );
  }

  factory PlaylistOp.addTrack({
    required String playlistId,
    required String replicaId,
    required int seq,
    required int lamport,
    required Map<String, int> context,
    required String trackKey,
    required Music music,
    required String orderKey,
  }) {
    if (trackKey.isEmpty || orderKey.isEmpty) {
      throw ArgumentError('trackKey and orderKey must not be empty');
    }
    return PlaylistOp._(
      id: '$replicaId:$seq',
      playlistId: playlistId,
      replicaId: replicaId,
      seq: seq,
      lamport: lamport,
      context: context,
      type: PlaylistOpType.addTrack,
      trackKey: trackKey,
      music: music,
      orderKey: orderKey,
    );
  }

  factory PlaylistOp.removeTrack({
    required String playlistId,
    required String replicaId,
    required int seq,
    required int lamport,
    required Map<String, int> context,
    required String trackKey,
    required List<String> removes,
  }) {
    if (trackKey.isEmpty) {
      throw ArgumentError.value(trackKey, 'trackKey', 'must not be empty');
    }
    return PlaylistOp._(
      id: '$replicaId:$seq',
      playlistId: playlistId,
      replicaId: replicaId,
      seq: seq,
      lamport: lamport,
      context: context,
      type: PlaylistOpType.removeTrack,
      trackKey: trackKey,
      removes: removes,
    );
  }

  factory PlaylistOp.moveTrack({
    required String playlistId,
    required String replicaId,
    required int seq,
    required int lamport,
    required Map<String, int> context,
    required String trackKey,
    required String orderKey,
  }) {
    if (trackKey.isEmpty || orderKey.isEmpty) {
      throw ArgumentError('trackKey and orderKey must not be empty');
    }
    return PlaylistOp._(
      id: '$replicaId:$seq',
      playlistId: playlistId,
      replicaId: replicaId,
      seq: seq,
      lamport: lamport,
      context: context,
      type: PlaylistOpType.moveTrack,
      trackKey: trackKey,
      orderKey: orderKey,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'playlistId': playlistId,
      'replicaId': replicaId,
      'seq': seq,
      'lamport': lamport,
      'context': context,
      'type': type.name,
      if (type == PlaylistOpType.setMeta) 'field': field,
      if (type == PlaylistOpType.setMeta) 'value': value,
      if (trackKey != null) 'trackKey': trackKey,
      if (music != null) 'music': music!.toJson(),
      if (orderKey != null) 'orderKey': orderKey,
      if (type == PlaylistOpType.removeTrack) 'removes': removes,
    };
  }

  factory PlaylistOp.fromJson(Map<String, dynamic> json) {
    final typeName = json['type'];
    final type = PlaylistOpType.values
        .where((e) => e.name == typeName)
        .firstOrNull;
    if (type == null) {
      throw FormatException('unknown playlist op type: $typeName');
    }
    final id = json['id'];
    final playlistId = json['playlistId'];
    final replicaId = json['replicaId'];
    final seq = (json['seq'] as num?)?.toInt();
    final lamport = (json['lamport'] as num?)?.toInt();
    if (id is! String ||
        id.isEmpty ||
        playlistId is! String ||
        playlistId.isEmpty ||
        replicaId is! String ||
        replicaId.isEmpty ||
        seq == null ||
        lamport == null) {
      throw const FormatException('invalid playlist op envelope');
    }
    final context = <String, int>{};
    final rawContext = json['context'];
    if (rawContext is Map) {
      for (final entry in rawContext.entries) {
        final value = entry.value;
        if (value is num) context[entry.key.toString()] = value.toInt();
      }
    }

    final trackKey = json['trackKey'];
    final orderKey = json['orderKey'];
    switch (type) {
      case PlaylistOpType.setMeta:
        final field = json['field'];
        if (field is! String || field.isEmpty) {
          throw const FormatException('setMeta missing field');
        }
        return PlaylistOp.setMeta(
          playlistId: playlistId,
          replicaId: replicaId,
          seq: seq,
          lamport: lamport,
          context: context,
          field: field,
          value: json['value'] as String?,
        );
      case PlaylistOpType.addTrack:
        final rawMusic = json['music'];
        if (trackKey is! String ||
            trackKey.isEmpty ||
            orderKey is! String ||
            orderKey.isEmpty ||
            rawMusic is! Map) {
          throw const FormatException('addTrack missing payload');
        }
        return PlaylistOp.addTrack(
          playlistId: playlistId,
          replicaId: replicaId,
          seq: seq,
          lamport: lamport,
          context: context,
          trackKey: trackKey,
          music: Music.fromJson(Map<String, dynamic>.from(rawMusic)),
          orderKey: orderKey,
        );
      case PlaylistOpType.removeTrack:
        if (trackKey is! String || trackKey.isEmpty) {
          throw const FormatException('removeTrack missing trackKey');
        }
        final rawRemoves = json['removes'];
        final removes = rawRemoves is List
            ? rawRemoves.whereType<String>().toList()
            : const <String>[];
        return PlaylistOp.removeTrack(
          playlistId: playlistId,
          replicaId: replicaId,
          seq: seq,
          lamport: lamport,
          context: context,
          trackKey: trackKey,
          removes: removes,
        );
      case PlaylistOpType.moveTrack:
        if (trackKey is! String ||
            trackKey.isEmpty ||
            orderKey is! String ||
            orderKey.isEmpty) {
          throw const FormatException('moveTrack missing payload');
        }
        return PlaylistOp.moveTrack(
          playlistId: playlistId,
          replicaId: replicaId,
          seq: seq,
          lamport: lamport,
          context: context,
          trackKey: trackKey,
          orderKey: orderKey,
        );
    }
  }

  /// 若 [op] 生成时已经观察到 `a`（或就是 `a`），返回 true。
  static bool happensBefore(PlaylistOp a, PlaylistOp b) {
    if (a.id == b.id) return false;
    return a.seq <= (b.context[a.replicaId] ?? 0);
  }

  /// 两个操作互不可见（并发）。
  static bool areConcurrent(PlaylistOp a, PlaylistOp b) {
    if (a.id == b.id) return false;
    // 同 replica 的操作天然全序，版本向量已经能给出先后；这里显式兜底。
    if (a.replicaId == b.replicaId) return false;
    return !happensBefore(a, b) && !happensBefore(b, a);
  }

  /// LWW 比较：Lamport 大者胜；并发同钟时按 replicaId、seq 做确定性 tie-break。
  /// 返回值 > 0 表示 [a] 胜出。
  static int compareLww(PlaylistOp a, PlaylistOp b) {
    if (a.lamport != b.lamport) return a.lamport.compareTo(b.lamport);
    final byReplica = a.replicaId.compareTo(b.replicaId);
    if (byReplica != 0) return byReplica;
    return a.seq.compareTo(b.seq);
  }

  /// 日志重放用的稳定排序（不参与 CRDT 语义，只用于输出确定性）。
  static int compareForLog(PlaylistOp a, PlaylistOp b) {
    final byLamport = a.lamport.compareTo(b.lamport);
    if (byLamport != 0) return byLamport;
    final byReplica = a.replicaId.compareTo(b.replicaId);
    if (byReplica != 0) return byReplica;
    return a.seq.compareTo(b.seq);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PlaylistOp && other.id == id && other.playlistId == playlistId;

  @override
  int get hashCode => Object.hash(id, playlistId);

  @override
  String toString() =>
      'PlaylistOp($id, ${type.name}${trackKey == null ? '' : ', $trackKey'})';
}
