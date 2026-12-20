/// 收藏夹导入记录
/// 跟踪每个 Bilibili 收藏夹到本地歌单的导入/同步状态
class FavImportRecord {
  /// Bilibili 收藏夹 media_id
  final int folderMediaId;

  /// 收藏夹标题（便于显示，不用于匹配）
  final String folderTitle;

  /// 对应的本地歌单 ID
  final String playlistId;

  /// 收藏夹 / 合集创建者 mid（合集资源接口需要）
  final int folderMid;

  /// 创建者昵称（合集资源条目不带 UP 主信息时兜底）
  final String upperName;

  /// 是否为追的合集（`type=21`）
  final bool isSeason;

  /// 上次成功导入的时间
  final DateTime lastImportedAt;

  /// 成功导入的歌曲数
  final int importedCount;

  /// 失败的歌曲数（失效/跳过）
  final int failedCount;

  /// 同步状态
  final ImportStatus status;

  const FavImportRecord({
    required this.folderMediaId,
    required this.folderTitle,
    required this.playlistId,
    required this.lastImportedAt,
    this.folderMid = 0,
    this.upperName = '',
    this.isSeason = false,
    this.importedCount = 0,
    this.failedCount = 0,
    this.status = ImportStatus.pending,
  });

  FavImportRecord copyWith({
    int? folderMediaId,
    String? folderTitle,
    String? playlistId,
    int? folderMid,
    String? upperName,
    bool? isSeason,
    DateTime? lastImportedAt,
    int? importedCount,
    int? failedCount,
    ImportStatus? status,
  }) {
    return FavImportRecord(
      folderMediaId: folderMediaId ?? this.folderMediaId,
      folderTitle: folderTitle ?? this.folderTitle,
      playlistId: playlistId ?? this.playlistId,
      folderMid: folderMid ?? this.folderMid,
      upperName: upperName ?? this.upperName,
      isSeason: isSeason ?? this.isSeason,
      lastImportedAt: lastImportedAt ?? this.lastImportedAt,
      importedCount: importedCount ?? this.importedCount,
      failedCount: failedCount ?? this.failedCount,
      status: status ?? this.status,
    );
  }

  Map<String, dynamic> toJson() => {
    'folderMediaId': folderMediaId,
    'folderTitle': folderTitle,
    'playlistId': playlistId,
    'folderMid': folderMid,
    'upperName': upperName,
    'isSeason': isSeason,
    'lastImportedAt': lastImportedAt.millisecondsSinceEpoch,
    'importedCount': importedCount,
    'failedCount': failedCount,
    'status': status.name,
  };

  factory FavImportRecord.fromJson(Map<String, dynamic> json) {
    return FavImportRecord(
      folderMediaId: json['folderMediaId'] ?? 0,
      folderTitle: json['folderTitle'] ?? '',
      playlistId: json['playlistId'] ?? '',
      folderMid: json['folderMid'] is int ? json['folderMid'] as int : 0,
      upperName: json['upperName']?.toString() ?? '',
      isSeason: json['isSeason'] == true,
      lastImportedAt: DateTime.fromMillisecondsSinceEpoch(
        json['lastImportedAt'] ?? DateTime.now().millisecondsSinceEpoch,
      ),
      importedCount: json['importedCount'] ?? 0,
      failedCount: json['failedCount'] ?? 0,
      status: ImportStatus.values.firstWhere(
        (e) => e.name == json['status'],
        orElse: () => ImportStatus.pending,
      ),
    );
  }
}

/// 导入同步状态
enum ImportStatus {
  /// 未导入过
  pending,

  /// 已同步（与 Bilibili 收藏夹一致）
  synced,

  /// 有更新（收藏夹内容可能已变化）
  outdated,
}
