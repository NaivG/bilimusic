import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/domain/bili_fav_folder.dart';
import 'package:bilimusic/domain/bili_fav_resource.dart';
import 'package:bilimusic/features/fav_sync/models/fav_import_record.dart';
import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';

/// Bilibili 收藏夹同步管理器
/// 职责：
///   - 拉取用户的收藏夹列表（创建 + 收藏）
///   - 遍历收藏夹资源，转换为 Music 对象
///   - 创建/更新本地歌单
///   - 跟踪导入状态
class FavSyncManager extends ChangeNotifier {
  /// 收藏夹导入记录在 SharedPreferences 里的键（数据迁移按此备份）。
  static const String prefsKey = 'fav_import_records';

  final ApiService _api;
  final PlaylistService _playlistService;

  List<FavImportRecord> _records = [];
  bool _isLoading = false;

  FavSyncManager({
    required ApiService api,
    required PlaylistService playlistService,
  }) : _api = api,
       _playlistService = playlistService;

  /// 当前导入记录
  List<FavImportRecord> get records => List.unmodifiable(_records);

  /// 是否正在加载/同步中
  bool get isLoading => _isLoading;

  /// 根据 folderMediaId 查找导入记录
  FavImportRecord? findRecord(int folderMediaId) {
    try {
      return _records.firstWhere((r) => r.folderMediaId == folderMediaId);
    } catch (_) {
      return null;
    }
  }

  /// 判断收藏夹是否已导入
  bool isImported(int folderMediaId) {
    return _records.any((r) => r.folderMediaId == folderMediaId);
  }

  // ==================== 初始化 ====================

  /// 初始化：从持久化存储恢复导入记录
  Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefsKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw) as List;
        _records = decoded.map((e) => FavImportRecord.fromJson(e)).toList();
      } catch (e) {
        debugPrint('[FavSync] 导入记录解析失败: $e');
        _records = [];
      }
    }
    await _dedupeRecords();
  }

  /// 按 folderMediaId 去重，同一收藏夹只保留最近一次导入的记录
  Future<void> _dedupeRecords() async {
    if (_records.length < 2) return;
    final byFolder = <int, FavImportRecord>{};
    for (final record in _records) {
      final kept = byFolder[record.folderMediaId];
      if (kept == null || record.lastImportedAt.isAfter(kept.lastImportedAt)) {
        byFolder[record.folderMediaId] = record;
      }
    }
    if (byFolder.length == _records.length) return;
    _records = byFolder.values.toList();
    await _persistRecords();
    notifyListeners();
  }

  /// 持久化导入记录
  Future<void> _persistRecords() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = jsonEncode(_records.map((r) => r.toJson()).toList());
    await prefs.setString(prefsKey, raw);
  }

  // ==================== 获取收藏夹 ====================

  /// 获取用户所有收藏夹（创建的 + 收藏的，已合并）
  Future<Map<String, List<BiliFavFolder>>> fetchAllFolders(int upMid) async {
    _isLoading = true;
    notifyListeners();

    try {
      final results = await Future.wait([
        _api.fetchUserCreatedFolders(upMid),
        _api.fetchCollectedFolders(upMid),
      ]);

      return {'created': results[0], 'collected': results[1]};
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  // ==================== 导入逻辑 ====================

  /// 将收藏夹导入为新的本地歌单
  ///
  /// [folder] - Bilibili 收藏夹
  /// [onProgress] - 进度回调（已处理数，总估算数，失败数）
  /// 返回 [ImportResult]
  Future<ImportResult> importFolderAsNewPlaylist(
    BiliFavFolder folder, {
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    // 1. 创建本地歌单
    final playlistName = folder.title;
    final playlist = await _playlistService.createPlaylist(
      name: playlistName,
      source: PlaylistSource.imported,
      description:
          '从 Bilibili 收藏夹导入 · ${folder.folderType == BiliFavFolderType.created ? "创建的" : "收藏的"}',
    );

    // 2. 拉取收藏夹所有资源并导入
    final result = await _collectAndImportSongs(
      folder.mediaId,
      playlist.id,
      playlistName: playlistName,
      onProgress: onProgress,
    );

    // 3. 更新导入记录
    final record = FavImportRecord(
      folderMediaId: folder.mediaId,
      folderTitle: folder.title,
      playlistId: playlist.id,
      lastImportedAt: DateTime.now(),
      importedCount: result.successCount,
      failedCount: result.failedCount,
      status: ImportStatus.synced,
    );
    _putRecord(record);
    await _persistRecords();
    notifyListeners();

    return result;
  }

  /// 向已有歌单追加收藏夹内容
  Future<ImportResult> appendFolderToPlaylist(
    BiliFavFolder folder,
    String playlistId, {
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    final result = await _collectAndImportSongs(
      folder.mediaId,
      playlistId,
      playlistName: folder.title,
      onProgress: onProgress,
    );

    // 更新记录
    _updateRecordAfterImport(folder.mediaId, folder.title, playlistId, result);

    return result;
  }

  /// 重新同步单个收藏夹：清空原歌单后把收藏夹最新内容写回同一个歌单
  Future<ImportResult> syncSingleFolder(
    BiliFavFolder folder, {
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    final record = findRecord(folder.mediaId);
    if (record == null) {
      return const ImportResult(successCount: 0, failedCount: 0);
    }

    // 原歌单已被本地删除，按新导入处理
    if (_playlistService.getPlaylistInfo(record.playlistId) == null) {
      return importFolderAsNewPlaylist(folder, onProgress: onProgress);
    }

    // 清空旧歌曲，复用原歌单重新导入
    await _playlistService.removeSongsFromPlaylist(
      record.playlistId,
      await _playlistService.loadPlaylistSongs(record.playlistId),
    );

    return appendFolderToPlaylist(
      folder,
      record.playlistId,
      onProgress: onProgress,
    );
  }

  /// 同步所有已导入的收藏夹
  Future<SyncSummary> syncAllFolders({
    void Function(String folderTitle, int processed, int total)?
    onFolderProgress,
  }) async {
    int totalSuccess = 0;
    int totalFailed = 0;
    int syncedCount = 0;

    for (final record in _records) {
      if (record.status != ImportStatus.synced) continue;

      // 清空并重新导入
      await _playlistService.removeSongsFromPlaylist(
        record.playlistId,
        await _playlistService.loadPlaylistSongs(record.playlistId),
      );

      final result = await _collectAndImportSongs(
        record.folderMediaId,
        record.playlistId,
        playlistName: record.folderTitle,
        onProgress: (processed, total, failed) {
          onFolderProgress?.call(record.folderTitle, processed, total);
        },
      );

      _updateRecordAfterImport(
        record.folderMediaId,
        record.folderTitle,
        record.playlistId,
        result,
      );

      totalSuccess += result.successCount;
      totalFailed += result.failedCount;
      syncedCount++;
    }

    return SyncSummary(
      syncedFolderCount: syncedCount,
      totalSuccess: totalSuccess,
      totalFailed: totalFailed,
    );
  }

  /// 删除导入记录（同时不删除本地歌单，仅解除关联）
  Future<void> removeImportRecord(int folderMediaId) async {
    _records.removeWhere((r) => r.folderMediaId == folderMediaId);
    await _persistRecords();
    notifyListeners();
  }

  // ==================== 内部方法 ====================

  /// 写入导入记录：同一收藏夹只保留一条，重复导入不会追加第二条
  void _putRecord(FavImportRecord record) {
    _records.removeWhere((r) => r.folderMediaId == record.folderMediaId);
    _records.add(record);
  }

  /// 遍历收藏夹所有分页资源，转换为 Music 并导入到歌单
  ///
  /// 新曲目会插到歌单最前（见 [PlaylistService.addSongsToPlaylist]），所以
  /// 这里先跨页收齐再一次性写入：分页逐页写会让第 2 页排到第 1 页前面。
  Future<ImportResult> _collectAndImportSongs(
    int mediaId,
    String playlistId, {
    String playlistName = '',
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    int page = 1;
    int successCount = 0;
    int failedCount = 0;
    int totalEstimated = 0;
    final collected = <Music>[];

    while (true) {
      final resourcePage = await _api.fetchFolderResources(
        mediaId,
        page: page,
        pageSize: 20,
      );

      if (totalEstimated == 0) {
        totalEstimated = resourcePage.mediaCount;
      }

      // 转换资源为 Music 对象
      for (final resource in resourcePage.resources) {
        if (resource.isPlayable) {
          collected.add(_resourceToMusic(resource, playlistName));
          successCount++;
        } else {
          failedCount++;
        }
      }

      onProgress?.call(successCount + failedCount, totalEstimated, failedCount);

      if (!resourcePage.hasMore) break;
      page++;
    }

    // 批量添加到歌单
    if (collected.isNotEmpty) {
      await _playlistService.addSongsToPlaylist(playlistId, collected);
    }

    return ImportResult(successCount: successCount, failedCount: failedCount);
  }

  /// 将 FavResource 转换为 Music
  Music _resourceToMusic(FavResource resource, String albumName) {
    return Music(
      id: resource.bvid,
      title: resource.title,
      artist: Artist(
        mid: resource.upperMid,
        name: resource.upperName,
        face: resource.upperFace,
      ),
      album: albumName,
      coverUrl: resource.cover,
      duration: Duration(seconds: resource.duration),
      audioUrl: '',
    );
  }

  /// 更新导入记录
  void _updateRecordAfterImport(
    int folderMediaId,
    String folderTitle,
    String playlistId,
    ImportResult result,
  ) {
    final index = _records.indexWhere((r) => r.folderMediaId == folderMediaId);
    if (index != -1) {
      _records[index] = _records[index].copyWith(
        lastImportedAt: DateTime.now(),
        importedCount: result.successCount,
        failedCount: result.failedCount,
        status: ImportStatus.synced,
      );
    } else {
      _records.add(
        FavImportRecord(
          folderMediaId: folderMediaId,
          folderTitle: folderTitle,
          playlistId: playlistId,
          lastImportedAt: DateTime.now(),
          importedCount: result.successCount,
          failedCount: result.failedCount,
          status: ImportStatus.synced,
        ),
      );
    }
    _persistRecords();
    notifyListeners();
  }
}

/// 导入结果
class ImportResult {
  final int successCount;
  final int failedCount;

  const ImportResult({required this.successCount, required this.failedCount});
}

/// 全量同步汇总
class SyncSummary {
  final int syncedFolderCount;
  final int totalSuccess;
  final int totalFailed;

  const SyncSummary({
    required this.syncedFolderCount,
    required this.totalSuccess,
    required this.totalFailed,
  });
}
