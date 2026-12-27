/// 冲突类别。
enum PlaylistConflictType {
  /// 歌单元数据（名称 / 简介）被并发修改。
  meta,

  /// 曲目增删冲突（本机移除 vs 对端保留/新增，或反之）。
  membership,

  /// 同一曲目被两端并发移动。
  order,

  /// 歌单追踪集合不对称（本机未追踪但对端已追踪，或反之）。
  ///
  /// CRDT 的 op 日志只描述歌单内容，没有创建/删除歌单的记录；两边
  /// 各自独立打开追踪的歌单无法用 op 合并，只能在同步时作为冲突让用户选择。
  tracking,
}

/// 用户在冲突入口里可选的处置方式。
///
/// 三类冲突共用同一组选择：
/// - [merge]：合并操作（CRDT 自动合并；追踪不对称时拉取/推送并追踪）；
/// - [keepLocal]：保留本机的 op 表（追踪不对称时按方向决定是否推送给对端）；
/// - [discardLocal]：使用对端的 op 表（内容冲突采用对端版本；追踪不对称时
///   按方向决定拉取到本机或丢弃本机）。
enum ConflictChoice {
  /// 合并：接受 CRDT 的确定性自动合并结果（元数据 LWW、新增优先、顺序 LWW）。
  merge,

  /// 保留本机：生成补偿 op，把该项固定为本机当前版本；或保留本机 op 表。
  keepLocal,

  /// 丢弃本机：生成补偿 op，采用对端版本；或改用对端 op 表。
  discardLocal,
}

/// 展示给冲突合并入口的一条冲突。
class PlaylistConflict {
  /// 稳定 id，例如 `meta:name`、`track:BV1_123`、`order:BV1_123`。
  final String id;
  final PlaylistConflictType type;

  /// 仅 [PlaylistConflictType.meta] 有值。
  final String? field;

  /// 仅曲目类冲突有值。
  final String? trackKey;

  final String title;
  final String localLabel;
  final String remoteLabel;
  final String mergedLabel;

  const PlaylistConflict({
    required this.id,
    required this.type,
    this.field,
    this.trackKey,
    required this.title,
    required this.localLabel,
    required this.remoteLabel,
    required this.mergedLabel,
  });

  @override
  String toString() =>
      'PlaylistConflict($id, local=$localLabel, remote=$remoteLabel)';
}
