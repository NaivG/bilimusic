import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/domain/bili_fav_folder.dart';
import 'package:bilimusic/domain/bili_fav_resource.dart';
import 'package:bilimusic/features/fav_sync/collection_link_parser.dart';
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
  Future<void>? _initFuture;
  Future<void> _persistChain = Future<void>.value();
  bool _listeningToPlaylists = false;
  bool _disposed = false;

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
  ///
  /// 指向的本地歌单已被删除时视为未导入，避免界面继续显示「已导入」并拦截重新导入。
  FavImportRecord? findRecord(int folderMediaId) {
    for (final r in _records) {
      if (r.folderMediaId == folderMediaId &&
          _playlistService.getPlaylistInfo(r.playlistId) != null) {
        return r;
      }
    }
    return null;
  }

  /// 判断收藏夹是否已导入
  bool isImported(int folderMediaId) {
    return findRecord(folderMediaId) != null;
  }

  /// 结合收藏夹内容类型查找导入记录。
  FavImportRecord? findRecordForFolder(BiliFavFolder folder) {
    final record = findRecord(folder.mediaId);
    if (record == null) return null;
    if (folder.isSeason &&
        !record.isSeason &&
        record.importedCount == 0 &&
        record.failedCount == 0) {
      return null;
    }
    return record;
  }

  /// 判断收藏夹（含合集）是否已导入
  bool isFolderImported(BiliFavFolder folder) {
    return findRecordForFolder(folder) != null;
  }

  // ==================== 初始化 ====================

  /// 初始化：从持久化存储恢复导入记录
  Future<void> initialize() => _initFuture ??= _doInitialize();

  Future<void> _doInitialize() async {
    // 先等歌单库加载完，否则所有记录都会被误判为指向已删除歌单。
    await _playlistService.initialize();
    if (_disposed) return;

    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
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
    final deduped = _dedupeRecords();
    final pruned = _pruneMissingPlaylistRecords();
    if (deduped || pruned) {
      await _persistRecords();
    }
    if (_disposed) return;

    _playlistService.userPlaylists.addListener(_onUserPlaylistsChanged);
    _listeningToPlaylists = true;
    notifyListeners();
  }

  /// 按 folderMediaId 去重，同一收藏夹只保留最近一次导入的记录
  bool _dedupeRecords() {
    if (_records.length < 2) return false;
    final byFolder = <int, FavImportRecord>{};
    for (final record in _records) {
      final kept = byFolder[record.folderMediaId];
      if (kept == null || record.lastImportedAt.isAfter(kept.lastImportedAt)) {
        byFolder[record.folderMediaId] = record;
      }
    }
    if (byFolder.length == _records.length) return false;
    _records = byFolder.values.toList();
    return true;
  }

  /// 清理指向已不存在本地歌单的导入记录，返回是否有变化
  bool _pruneMissingPlaylistRecords() {
    if (_records.isEmpty) return false;
    final existingIds = _playlistService.userPlaylistsSnapshot
        .map((p) => p.id)
        .toSet();
    final before = _records.length;
    _records.removeWhere((r) => !existingIds.contains(r.playlistId));
    return _records.length != before;
  }

  /// 本地歌单被删除（或列表被整体替换）时同步清理孤儿导入记录
  void _onUserPlaylistsChanged() {
    if (_disposed || !_listeningToPlaylists) return;
    if (!_pruneMissingPlaylistRecords()) return;
    notifyListeners();
    unawaited(_persistRecords());
  }

  /// 持久化导入记录
  Future<void> _persistRecords() {
    // 按调用顺序串行落盘，避免异步写回乱序把新记录覆盖成旧快照。
    final raw = jsonEncode(_records.map((r) => r.toJson()).toList());
    final next = _persistChain.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, raw);
    });
    _persistChain = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return next;
  }

  @override
  void dispose() {
    _disposed = true;
    if (_listeningToPlaylists) {
      _playlistService.userPlaylists.removeListener(_onUserPlaylistsChanged);
      _listeningToPlaylists = false;
    }
    super.dispose();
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

  // ==================== 链接导入 ====================

  /// 解析收藏夹 / 视频列表链接，支持分享文案与 b23 短链。
  Future<CollectionLink> resolveLink(String input) {
    return parseCollectionLink(input, resolveShortLink: _api.resolveShortLink);
  }

  /// 从收藏夹 / 视频列表链接全量导入为新的本地歌单。
  ///
  /// 先严格拉完所有分页并过滤，再创建歌单并一次性写入；中途失败不会留下空歌单。
  Future<ImportResult> importLinkAsNewPlaylist(
    String input, {
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    final link = await resolveLink(input);
    final collected = await _collectLinkResources(link, onProgress: onProgress);

    final title = collected.title.isNotEmpty
        ? collected.title
        : link.kind == CollectionLinkKind.playlist
        ? '视频列表 ${link.id}'
        : '收藏夹 ${link.id}';
    final playlist = await _playlistService.createPlaylist(
      name: title,
      source: PlaylistSource.imported,
      description: link.kind == CollectionLinkKind.playlist
          ? '从 Bilibili 视频列表导入 · ${link.uri}'
          : '从 Bilibili 收藏夹导入 · ${link.uri}',
    );

    if (collected.songs.isNotEmpty) {
      await _playlistService.addSongsToPlaylist(playlist.id, collected.songs);
    }

    final firstUpperName = collected.upperName;
    final record = FavImportRecord(
      folderMediaId: link.id,
      folderTitle: title,
      playlistId: playlist.id,
      folderMid: collected.mid,
      upperName: firstUpperName,
      isSeason: link.kind == CollectionLinkKind.playlist,
      lastImportedAt: DateTime.now(),
      importedCount: collected.songs.length,
      failedCount: collected.failedCount,
      status: ImportStatus.synced,
    );
    _putRecord(record);
    await _persistRecords();
    notifyListeners();

    return ImportResult(
      successCount: collected.songs.length,
      failedCount: collected.failedCount,
    );
  }

  Future<_CollectedCollection> _collectLinkResources(
    CollectionLink link, {
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    int page = 1;
    int? cursorOid;
    int? cursorOtype;
    int fetched = 0;
    int failed = 0;
    int declaredTotal = 0;
    int mediaId = 0;
    String title = '';
    String upperName = '';
    final songs = <Music>[];
    final seen = <String>{};
    final seenPageSignatures = <String>{};

    while (true) {
      final pageResult = link.kind == CollectionLinkKind.favorite
          ? await _api.fetchFolderResourcesStrict(
              link.id,
              page: page,
              pageSize: 20,
            )
          : await _api.fetchMedialistResourcesStrict(
              link.id,
              type: link.pageType,
              pageSize: 20,
              oid: cursorOid,
              otype: cursorOtype,
            );
      if (page == 1) {
        title = pageResult.title;
        declaredTotal = pageResult.mediaCount;
      }

      for (final resource in pageResult.resources) {
        fetched++;
        if (resource.upperMid != 0) mediaId = resource.upperMid;
        if (upperName.isEmpty && resource.upperName.isNotEmpty) {
          upperName = resource.upperName;
        }
        if (!resource.isPlayable || !seen.add(resource.bvid)) {
          failed++;
          continue;
        }
        final folder = BiliFavFolder(
          mediaId: link.id,
          fid: 0,
          mid: resource.upperMid,
          title: title.isNotEmpty ? title : 'B 站导入',
          upperName: resource.upperName,
          folderType: BiliFavFolderType.collected,
          type: BiliFavFolder.typeFolder,
        );
        songs.addAll(
          await _resourceToMusics(
            resource,
            title.isNotEmpty ? title : 'B 站导入',
            folder,
          ),
        );
      }

      onProgress?.call(
        fetched,
        declaredTotal > 0 ? declaredTotal : fetched,
        failed,
      );

      if (pageResult.resources.isEmpty || !pageResult.hasMore) break;

      // 防御异常接口重复返回同一页造成死循环。
      final signature = pageResult.resources
          .map((r) => '${r.id}:${r.bvid}')
          .join('|');
      if (!seenPageSignatures.add(signature)) {
        debugPrint('[FavSync] 链接 $link.id 第 ${page + 1} 页与历史页重复，停止翻页');
        break;
      }
      if (page >= 500) {
        debugPrint('[FavSync] 链接 $link.id 页数超过 500，停止翻页');
        break;
      }
      if (link.kind == CollectionLinkKind.playlist) {
        final last = pageResult.resources.last;
        cursorOid = last.id;
        cursorOtype = last.type;
      }
      page++;
    }

    return _CollectedCollection(
      title: title,
      mid: mediaId,
      upperName: upperName,
      songs: songs,
      failedCount: failed,
    );
  }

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
    final sourceLabel = folder.isSeason
        ? '追的合集'
        : folder.folderType == BiliFavFolderType.created
        ? '创建的'
        : '收藏的';
    final playlist = await _playlistService.createPlaylist(
      name: playlistName,
      source: PlaylistSource.imported,
      description: '从 Bilibili 收藏夹导入 · $sourceLabel',
    );

    // 2. 拉取收藏夹所有资源并导入
    final result = await _collectAndImportSongs(
      folder,
      playlist.id,
      playlistName: playlistName,
      onProgress: onProgress,
    );

    // 3. 更新导入记录
    final record = FavImportRecord(
      folderMediaId: folder.mediaId,
      folderTitle: folder.title,
      playlistId: playlist.id,
      folderMid: folder.mid,
      upperName: folder.upperName,
      isSeason: folder.isSeason,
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
      folder,
      playlistId,
      playlistName: folder.title,
      onProgress: onProgress,
    );

    // 更新记录
    _updateRecordAfterImport(folder, playlistId, result);

    return result;
  }

  /// 重新同步单个收藏夹：清空原歌单后把收藏夹最新内容写回同一个歌单
  Future<ImportResult> syncSingleFolder(
    BiliFavFolder folder, {
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    final record = findRecord(folder.mediaId);
    if (record == null) {
      // 未导入过，或原歌单已被本地删除（记录已失效），按新导入处理
      return importFolderAsNewPlaylist(folder, onProgress: onProgress);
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

    if (_pruneMissingPlaylistRecords()) {
      await _persistRecords();
      notifyListeners();
    }

    for (final record in List<FavImportRecord>.of(_records)) {
      if (record.status != ImportStatus.synced) continue;
      if (_playlistService.getPlaylistInfo(record.playlistId) == null) continue;

      // 清空并重新导入
      await _playlistService.removeSongsFromPlaylist(
        record.playlistId,
        await _playlistService.loadPlaylistSongs(record.playlistId),
      );

      final folder = BiliFavFolder(
        mediaId: record.folderMediaId,
        fid: 0,
        mid: record.folderMid,
        title: record.folderTitle,
        upperName: record.upperName,
        folderType: BiliFavFolderType.collected,
        type: record.isSeason
            ? BiliFavFolder.typeSeason
            : BiliFavFolder.typeFolder,
      );
      final result = await _collectAndImportSongs(
        folder,
        record.playlistId,
        playlistName: record.folderTitle,
        onProgress: (processed, total, failed) {
          onFolderProgress?.call(record.folderTitle, processed, total);
        },
      );

      _updateRecordAfterImport(folder, record.playlistId, result);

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
    BiliFavFolder folder,
    String playlistId, {
    String playlistName = '',
    void Function(int processed, int total, int failed)? onProgress,
  }) async {
    int page = 1;
    int successCount = 0;
    int failedCount = 0;
    int processedResources = 0;
    int totalEstimated = 0;
    final collected = <Music>[];

    while (true) {
      final resourcePage = folder.isSeason
          ? await _api.fetchSeasonResources(
              folder.mediaId,
              mid: folder.mid,
              page: page,
              pageSize: 20,
            )
          : await _api.fetchFolderResources(
              folder.mediaId,
              page: page,
              pageSize: 20,
            );

      if (totalEstimated == 0) {
        totalEstimated = resourcePage.mediaCount > 0
            ? resourcePage.mediaCount
            : folder.mediaCount;
      }

      // 转换资源为 Music 对象；多P视频按分P展开为多条曲目
      for (final resource in resourcePage.resources) {
        processedResources++;
        if (resource.isPlayable) {
          final musics = await _resourceToMusics(
            resource,
            playlistName,
            folder,
          );
          collected.addAll(musics);
          successCount += musics.length;
        } else {
          failedCount++;
        }
      }

      onProgress?.call(processedResources, totalEstimated, failedCount);

      // 空页却声称还有下一页时立即停下，避免接口异常导致死循环。
      if (resourcePage.resources.isEmpty || !resourcePage.hasMore) break;
      page++;
    }

    // 批量添加到歌单
    if (collected.isNotEmpty) {
      await _playlistService.addSongsToPlaylist(playlistId, collected);
    }

    return ImportResult(successCount: successCount, failedCount: failedCount);
  }

  /// 将 FavResource 转换为 Music 列表。
  ///
  /// 多P视频（收藏夹条目的 `page > 1`）会拉取 view 详情，按分P拆成多条
  /// 带独立 `cid` / 标题 / 时长的曲目，保证歌单按顺序播放全部分P；详情获取
  /// 失败时降级为原单条记录，避免整次同步失败。
  Future<List<Music>> _resourceToMusics(
    FavResource resource,
    String albumName,
    BiliFavFolder folder,
  ) async {
    final base = _resourceToMusic(resource, albumName, folder);
    if (!resource.isMultiPart) return [base];

    try {
      final item = await _api.getBiliItemDetails(resource.bvid);
      if (item == null || item.pages.isEmpty) return [base];
      if (item.pages.length == 1) {
        final page = item.pages.first;
        return [
          Music(
            id: base.id,
            cid: page.cid.isNotEmpty ? page.cid : base.cid,
            title: base.title,
            artist: base.artist,
            album: base.album,
            coverUrl: base.coverUrl,
            duration: page.duration ?? base.duration,
            audioUrl: base.audioUrl,
            description: page.description.isNotEmpty
                ? page.description
                : base.description,
            currentPageIndex: page.currentPageIndex,
          ),
        ];
      }
      return [
        for (final page in item.pages)
          Music(
            id: base.id,
            cid: page.cid,
            title: page.title.isNotEmpty
                ? page.title
                : '${base.title} - P${page.currentPageIndex + 1}',
            artist: base.artist,
            album: base.album,
            coverUrl: base.coverUrl,
            duration: page.duration,
            audioUrl: base.audioUrl,
            description: page.description.isNotEmpty
                ? page.description
                : base.description,
            currentPageIndex: page.currentPageIndex,
          ),
      ];
    } catch (e) {
      debugPrint('[FavSync] 多P详情获取失败 ${resource.bvid}: $e');
      return [base];
    }
  }

  /// 将 FavResource 转换为单条 Music
  Music _resourceToMusic(
    FavResource resource,
    String albumName,
    BiliFavFolder folder,
  ) {
    final artistMid = resource.upperMid != 0 ? resource.upperMid : folder.mid;
    final artistName = resource.upperName.isNotEmpty
        ? resource.upperName
        : folder.upperName;
    return Music(
      id: resource.bvid,
      title: resource.title,
      artist: Artist(
        mid: artistMid,
        name: artistName,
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
    BiliFavFolder folder,
    String playlistId,
    ImportResult result,
  ) {
    final index = _records.indexWhere((r) => r.folderMediaId == folder.mediaId);
    if (index != -1) {
      _records[index] = _records[index].copyWith(
        folderTitle: folder.title,
        folderMid: folder.mid,
        upperName: folder.upperName,
        isSeason: folder.isSeason,
        lastImportedAt: DateTime.now(),
        importedCount: result.successCount,
        failedCount: result.failedCount,
        status: ImportStatus.synced,
      );
    } else {
      _records.add(
        FavImportRecord(
          folderMediaId: folder.mediaId,
          folderTitle: folder.title,
          playlistId: playlistId,
          folderMid: folder.mid,
          upperName: folder.upperName,
          isSeason: folder.isSeason,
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

class _CollectedCollection {
  final String title;
  final int mid;
  final String upperName;
  final List<Music> songs;
  final int failedCount;

  const _CollectedCollection({
    required this.title,
    required this.mid,
    required this.upperName,
    required this.songs,
    required this.failedCount,
  });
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
