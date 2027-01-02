import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/storage/database.dart';
import 'package:bilimusic/domain/bili_fav_folder.dart';
import 'package:bilimusic/domain/bili_fav_resource.dart';
import 'package:bilimusic/domain/bili_item.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/features/fav_sync/fav_sync_manager.dart';
import 'package:bilimusic/features/fav_sync/models/fav_import_record.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';

/// 收藏夹 / 合集只按 id 提供全部资源，忽略分页。
class _FakeApi implements ApiService {
  final Map<int, List<FavResource>> resourcesByFolder = {};
  final Map<int, List<FavResource>> resourcesBySeason = {};
  final Map<int, Map<int, FavResourcePage>> strictPagesByFolder = {};
  final Map<int, FavResourcePage> medialistPagesByOid = {};
  final Map<String, BiliItem?> detailsByBvid = {};
  final Set<int> strictThrowsOnPage = {};
  final List<int> folderCalls = [];
  final List<int> seasonCalls = [];
  final List<({int bizId, int type, int? oid, int? otype})> medialistCalls = [];

  @override
  Future<BiliItem?> getBiliItemDetails(String bvid) async =>
      detailsByBvid[bvid];

  @override
  Future<FavResourcePage> fetchFolderResources(
    int mediaId, {
    int page = 1,
    int pageSize = 20,
  }) async {
    folderCalls.add(mediaId);
    final all = resourcesByFolder[mediaId] ?? const <FavResource>[];
    return FavResourcePage(
      resources: all,
      hasMore: false,
      mediaCount: all.length,
    );
  }

  @override
  Future<FavResourcePage> fetchFolderResourcesStrict(
    int mediaId, {
    int page = 1,
    int pageSize = 20,
  }) async {
    if (strictThrowsOnPage.contains(page)) {
      throw StateError('模拟第 $page 页拉取失败');
    }
    final pages = strictPagesByFolder[mediaId];
    if (pages == null) {
      return fetchFolderResources(mediaId, page: page, pageSize: pageSize);
    }
    return pages[page] ?? const FavResourcePage.empty();
  }

  @override
  Future<FavResourcePage> fetchMedialistResourcesStrict(
    int bizId, {
    int type = 3,
    int pageSize = 20,
    int? oid,
    int? otype,
  }) async {
    medialistCalls.add((bizId: bizId, type: type, oid: oid, otype: otype));
    return medialistPagesByOid[oid ?? 0] ?? const FavResourcePage.empty();
  }

  @override
  Future<FavResourcePage> fetchSeasonResources(
    int seasonId, {
    required int mid,
    int page = 1,
    int pageSize = 20,
  }) async {
    seasonCalls.add(seasonId);
    final all = resourcesBySeason[seasonId] ?? const <FavResource>[];
    return FavResourcePage(
      resources: all,
      hasMore: false,
      mediaCount: all.length,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnimplementedError('${invocation.memberName}');
  }
}

/// 每个收藏夹只对应一个本地歌单和一条导入记录。
///
/// 防回归：「重新同步」清空旧歌单后必须复用同一个歌单，不能新建歌单、
/// 也不能追加第二条记录。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late Directory previousCwd;
  late _FakeApi api;
  late PlaylistService playlistService;
  late FavSyncManager manager;

  const folder = BiliFavFolder(mediaId: 100, fid: 1, mid: 1, title: '我的收藏夹');

  FavResource resource(String bvid) => FavResource(
    id: bvid.hashCode,
    type: 2,
    title: bvid,
    bvid: bvid,
    upperMid: 1,
    upperName: 'UP 主',
    duration: 120,
  );

  List<Playlist> importedPlaylists() => playlistService.userPlaylistsSnapshot
      .where((p) => p.source == PlaylistSource.imported)
      .toList();

  setUpAll(() async {
    databaseFactory = databaseFactoryFfi;
    previousCwd = Directory.current;
    root = await Directory.systemTemp.createTemp('bilimusic_fav_sync_');
    Directory.current = root.path;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppDatabase.instance.close();
    // sqflite_common_ffi 的默认落点跟着 cwd 走，每个用例清掉库文件。
    final dbDir = Directory(
      p.join(root.path, '.dart_tool', 'sqflite_common_ffi', 'databases'),
    );
    if (dbDir.existsSync()) {
      for (final entity in dbDir.listSync()) {
        if (entity is File) await entity.delete();
      }
    }

    api = _FakeApi();
    playlistService = PlaylistService();
    await playlistService.initialize();
    manager = FavSyncManager(api: api, playlistService: playlistService);
    await manager.initialize();
  });

  tearDown(() async {
    manager.dispose();
    await playlistService.dispose();
  });

  tearDownAll(() async {
    await AppDatabase.instance.close();
    Directory.current = previousCwd.path;
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('链接导入严格翻页并全量去重、按原顺序写入歌单', () async {
    api.strictPagesByFolder[1248143569] = {
      1: FavResourcePage(
        resources: [resource('BV1'), resource('BV2')],
        hasMore: true,
        title: '我的收藏夹',
        mediaCount: 4,
      ),
      2: FavResourcePage(
        resources: [resource('BV3'), resource('BV1')],
        hasMore: false,
        title: '我的收藏夹',
        mediaCount: 4,
      ),
    };

    final result = await manager.importLinkAsNewPlaylist(
      'https://www.bilibili.com/list/ml1248143569',
    );

    expect(result.successCount, 3);
    expect(result.failedCount, 1);
    expect(importedPlaylists(), hasLength(1));
    expect(importedPlaylists().single.name, '我的收藏夹');
    expect(manager.records, hasLength(1));
    expect(manager.records.single.folderMediaId, 1248143569);
    expect(manager.records.single.importedCount, 3);
    expect(api.medialistCalls, isEmpty);

    final songs = await playlistService.loadPlaylistSongs(
      importedPlaylists().single.id,
    );
    expect(songs.map((m) => m.id).toList(), ['BV1', 'BV2', 'BV3']);
  });

  test('视频列表 / UGC 合集走 medialist 游标接口并完整翻页', () async {
    const first = FavResource(
      id: 101,
      type: 2,
      title: '第一集',
      bvid: 'BV1c',
      duration: 60,
      upperMid: 1,
      upperName: 'UP 主',
    );
    const second = FavResource(
      id: 102,
      type: 2,
      title: '第二集',
      bvid: 'BV2c',
      duration: 60,
      upperMid: 1,
      upperName: 'UP 主',
    );
    const third = FavResource(
      id: 103,
      type: 2,
      title: '第三集',
      bvid: 'BV3c',
      duration: 60,
      upperMid: 1,
      upperName: 'UP 主',
    );
    api.medialistPagesByOid[0] = const FavResourcePage(
      resources: [first, second],
      hasMore: true,
      title: 'UGC 合集',
      mediaCount: 3,
    );
    api.medialistPagesByOid[102] = const FavResourcePage(
      resources: [third],
      hasMore: false,
      title: 'UGC 合集',
      mediaCount: 3,
    );

    final result = await manager.importLinkAsNewPlaylist(
      'https://m.bilibili.com/playlist/pl8299360?page_type=8',
    );

    expect(result.successCount, 3);
    expect(result.failedCount, 0);
    expect(api.folderCalls, isEmpty);
    expect(api.medialistCalls, [
      (bizId: 8299360, type: 8, oid: null, otype: null),
      (bizId: 8299360, type: 8, oid: 102, otype: 2),
    ]);
    expect(importedPlaylists().single.name, 'UGC 合集');
    expect(manager.records.single.folderMediaId, 8299360);
    expect(manager.records.single.isSeason, isTrue);
    expect(manager.records.single.importedCount, 3);

    final songs = await playlistService.loadPlaylistSongs(
      importedPlaylists().single.id,
    );
    expect(songs.map((m) => m.id).toList(), ['BV1c', 'BV2c', 'BV3c']);
  });

  test('链接导入中途失败不创建空歌单、不留下半截记录', () async {
    api.strictPagesByFolder[1248143569] = {
      1: FavResourcePage(
        resources: [resource('BV1')],
        hasMore: true,
        title: '我的收藏夹',
        mediaCount: 2,
      ),
    };
    api.strictThrowsOnPage.add(2);

    await expectLater(
      manager.importLinkAsNewPlaylist(
        'https://www.bilibili.com/list/ml1248143569',
      ),
      throwsA(isA<StateError>()),
    );

    expect(importedPlaylists(), isEmpty);
    expect(manager.records, isEmpty);
  });

  test('首次导入创建一个歌单和一条记录', () async {
    api.resourcesByFolder[folder.mediaId] = [resource('BV1'), resource('BV2')];

    final result = await manager.importFolderAsNewPlaylist(folder);

    expect(result.successCount, 2);
    expect(importedPlaylists(), hasLength(1));
    expect(manager.records, hasLength(1));
    expect(manager.records.single.playlistId, importedPlaylists().single.id);
  });

  test('重新同步复用原歌单，不会多出歌单或记录', () async {
    api.resourcesByFolder[folder.mediaId] = [resource('BV1'), resource('BV2')];
    await manager.importFolderAsNewPlaylist(folder);
    final playlistId = manager.records.single.playlistId;

    // 收藏夹里删掉一首、新增一首
    api.resourcesByFolder[folder.mediaId] = [resource('BV2'), resource('BV3')];
    final result = await manager.syncSingleFolder(folder);

    expect(result.successCount, 2);
    expect(importedPlaylists(), hasLength(1));
    expect(importedPlaylists().single.id, playlistId);
    expect(manager.records, hasLength(1));
    expect(manager.records.single.playlistId, playlistId);
    expect(manager.records.single.importedCount, 2);

    final songs = await playlistService.loadPlaylistSongs(playlistId);
    expect(songs.map((m) => m.id).toList(), ['BV2', 'BV3']);
    expect(importedPlaylists().single.songCount, 2);
  });

  test('重复导入同一收藏夹不会追加第二条记录', () async {
    api.resourcesByFolder[folder.mediaId] = [resource('BV1')];
    await manager.importFolderAsNewPlaylist(folder);
    final firstPlaylistId = manager.records.single.playlistId;

    // createPlaylist 的 id 取毫秒时间戳，拉开一点避免撞 id。
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await manager.importFolderAsNewPlaylist(folder);

    expect(manager.records, hasLength(1));
    expect(manager.records.single.playlistId, isNot(firstPlaylistId));
  });

  test('原歌单被本地删除后重新同步会重建歌单，记录不重复', () async {
    api.resourcesByFolder[folder.mediaId] = [resource('BV1')];
    await manager.importFolderAsNewPlaylist(folder);
    final oldPlaylistId = manager.records.single.playlistId;
    await playlistService.deletePlaylist(oldPlaylistId);

    expect(manager.isImported(folder.mediaId), isFalse);

    api.resourcesByFolder[folder.mediaId] = [resource('BV1'), resource('BV2')];
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await manager.syncSingleFolder(folder);

    expect(importedPlaylists(), hasLength(1));
    final rebuilt = importedPlaylists().single;
    expect(rebuilt.id, isNot(oldPlaylistId));
    expect(manager.records, hasLength(1));
    expect(manager.records.single.playlistId, rebuilt.id);
    expect(await playlistService.loadPlaylistSongs(rebuilt.id), hasLength(2));
  });

  test('删除本地歌单后导入记录清理，可以重新导入全部歌曲', () async {
    api.resourcesByFolder[folder.mediaId] = [resource('BV1'), resource('BV2')];
    await manager.importFolderAsNewPlaylist(folder);
    final oldPlaylistId = manager.records.single.playlistId;

    await playlistService.deletePlaylist(oldPlaylistId);

    expect(manager.findRecord(folder.mediaId), isNull);
    expect(manager.isImported(folder.mediaId), isFalse);
    expect(manager.records, isEmpty);

    api.resourcesByFolder[folder.mediaId] = [resource('BV1'), resource('BV2')];
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final result = await manager.importFolderAsNewPlaylist(folder);

    expect(result.successCount, 2);
    expect(result.failedCount, 0);
    expect(importedPlaylists(), hasLength(1));
    final rebuilt = importedPlaylists().single;
    expect(rebuilt.id, isNot(oldPlaylistId));
    expect(manager.records, hasLength(1));
    expect(manager.records.single.playlistId, rebuilt.id);
    expect(manager.isImported(folder.mediaId), isTrue);
    expect(await playlistService.loadPlaylistSongs(rebuilt.id), hasLength(2));
  });

  test('初始化时按收藏夹去重历史记录，保留最近一次导入', () async {
    final livePlaylist = await playlistService.createPlaylist(
      name: '最新导入的歌单',
      source: PlaylistSource.imported,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      FavSyncManager.prefsKey,
      jsonEncode([
        for (final entry in [
          ('playlist_old', 1000),
          ('playlist_mid', 2000),
          (livePlaylist.id, 3000),
        ])
          FavImportRecord(
            folderMediaId: folder.mediaId,
            folderTitle: folder.title,
            playlistId: entry.$1,
            lastImportedAt: DateTime.fromMillisecondsSinceEpoch(entry.$2),
            importedCount: 1,
            status: ImportStatus.synced,
          ).toJson(),
      ]),
    );

    final restored = FavSyncManager(api: api, playlistService: playlistService);
    await restored.initialize();

    expect(restored.records, hasLength(1));
    expect(restored.records.single.playlistId, livePlaylist.id);

    final persisted =
        jsonDecode(prefs.getString(FavSyncManager.prefsKey)!) as List;
    expect(persisted, hasLength(1));
    restored.dispose();
  });

  test('初始化时清理指向已删除歌单的导入记录', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      FavSyncManager.prefsKey,
      jsonEncode([
        FavImportRecord(
          folderMediaId: folder.mediaId,
          folderTitle: folder.title,
          playlistId: 'playlist_deleted',
          lastImportedAt: DateTime.fromMillisecondsSinceEpoch(1000),
          importedCount: 2,
          status: ImportStatus.synced,
        ).toJson(),
      ]),
    );

    final restored = FavSyncManager(api: api, playlistService: playlistService);
    await restored.initialize();

    expect(restored.records, isEmpty);
    expect(restored.findRecord(folder.mediaId), isNull);
    expect(restored.isImported(folder.mediaId), isFalse);
    final persisted =
        jsonDecode(prefs.getString(FavSyncManager.prefsKey)!) as List;
    expect(persisted, isEmpty);

    api.resourcesByFolder[folder.mediaId] = [resource('BV1')];
    final result = await restored.importFolderAsNewPlaylist(folder);
    expect(result.successCount, 1);
    expect(importedPlaylists(), hasLength(1));
    restored.dispose();
  });

  test('追的合集走合集接口导入，不拿 season_id 查收藏夹资源', () async {
    const seasonFolder = BiliFavFolder(
      mediaId: 8299360,
      fid: 0,
      mid: 630015974,
      title: '跨圈大周报',
      upperName: '合集 UP',
      mediaCount: 2,
      folderType: BiliFavFolderType.collected,
      type: BiliFavFolder.typeSeason,
    );
    FavResource seasonResource(String bvid) => FavResource(
      id: bvid.hashCode,
      type: 2,
      title: bvid,
      bvid: bvid,
      duration: 60,
    );
    api.resourcesBySeason[seasonFolder.mediaId] = [
      seasonResource('BV1season1'),
      seasonResource('BV1season2'),
    ];

    final result = await manager.importFolderAsNewPlaylist(seasonFolder);

    expect(result.successCount, 2);
    expect(result.failedCount, 0);
    expect(api.seasonCalls, [seasonFolder.mediaId]);
    expect(api.folderCalls, isEmpty);
    expect(manager.records.single.isSeason, isTrue);
    expect(manager.records.single.folderMid, seasonFolder.mid);
    expect(manager.records.single.upperName, seasonFolder.upperName);

    final playlistId = manager.records.single.playlistId;
    final songs = await playlistService.loadPlaylistSongs(playlistId);
    expect(songs.map((m) => m.id).toList(), ['BV1season1', 'BV1season2']);
    expect(songs.first.artist.mid, seasonFolder.mid);
    expect(songs.first.artist.name, seasonFolder.upperName);
  });

  test('全量同步追的合集时沿用合集接口并更新歌单', () async {
    const seasonFolder = BiliFavFolder(
      mediaId: 8299360,
      fid: 0,
      mid: 630015974,
      title: '跨圈大周报',
      upperName: '合集 UP',
      mediaCount: 1,
      folderType: BiliFavFolderType.collected,
      type: BiliFavFolder.typeSeason,
    );
    api.resourcesBySeason[seasonFolder.mediaId] = [resource('BV1old')];
    await manager.importFolderAsNewPlaylist(seasonFolder);
    final playlistId = manager.records.single.playlistId;

    api.resourcesBySeason[seasonFolder.mediaId] = [
      resource('BV1new1'),
      resource('BV1new2'),
    ];
    final summary = await manager.syncAllFolders();

    expect(summary.syncedFolderCount, 1);
    expect(summary.totalSuccess, 2);
    expect(api.seasonCalls, [seasonFolder.mediaId, seasonFolder.mediaId]);
    expect(api.folderCalls, isEmpty);
    final songs = await playlistService.loadPlaylistSongs(playlistId);
    expect(songs.map((m) => m.id).toList(), ['BV1new1', 'BV1new2']);
  });

  test('收藏夹多P视频同步时展开为分P曲目并按顺序入歌单', () async {
    api.resourcesByFolder[folder.mediaId] = [
      resource('BV1'),
      const FavResource(
        id: 2,
        type: 2,
        title: '多P合集',
        bvid: 'BV2',
        page: 2,
        duration: 300,
        upperMid: 1,
        upperName: 'UP 主',
      ),
      resource('BV3'),
    ];
    api.detailsByBvid['BV2'] = BiliItem.fromViewApi({
      'bvid': 'BV2',
      'title': '多P合集',
      'pic': 'https://i0.hdslb.com/a.jpg',
      'owner': {'mid': 1, 'name': 'UP 主', 'face': ''},
      'stat': const {},
      'videos': 2,
      'tname': '',
      'duration': 300,
      'pages': [
        {'cid': 'c1', 'page': 1, 'part': '第一段', 'duration': 120},
        {'cid': 'c2', 'page': 2, 'part': '第二段', 'duration': 180},
      ],
    });

    final result = await manager.importFolderAsNewPlaylist(folder);

    expect(result.successCount, 4);
    expect(result.failedCount, 0);
    final songs = await playlistService.loadPlaylistSongs(
      importedPlaylists().single.id,
    );
    expect(songs.map((m) => m.id).toList(), ['BV1', 'BV2', 'BV2', 'BV3']);
    expect(songs.map((m) => m.cid).toList(), ['', 'c1', 'c2', '']);
    expect(songs[1].title, '第一段');
    expect(songs[1].duration, const Duration(seconds: 120));
    expect(songs[2].title, '第二段');
    expect(songs[2].duration, const Duration(seconds: 180));
    expect(songs[2].currentPageIndex, 1);
  });

  test('链接导入多P收藏夹同样展开全部内容', () async {
    api.strictPagesByFolder[1248143569] = {
      1: const FavResourcePage(
        resources: [
          FavResource(
            id: 2,
            type: 2,
            title: '多P合集',
            bvid: 'BV2',
            page: 2,
            duration: 300,
            upperMid: 1,
            upperName: 'UP 主',
          ),
        ],
        hasMore: false,
        title: '林俊杰',
        mediaCount: 1,
      ),
    };
    api.detailsByBvid['BV2'] = BiliItem.fromViewApi({
      'bvid': 'BV2',
      'title': '多P合集',
      'pic': 'https://i0.hdslb.com/a.jpg',
      'owner': {'mid': 1, 'name': 'UP 主', 'face': ''},
      'stat': const {},
      'videos': 2,
      'tname': '',
      'duration': 300,
      'pages': [
        {'cid': 'c1', 'page': 1, 'part': '第一段', 'duration': 120},
        {'cid': 'c2', 'page': 2, 'part': '第二段', 'duration': 180},
      ],
    });

    final result = await manager.importLinkAsNewPlaylist(
      'https://www.bilibili.com/list/ml1248143569',
    );

    expect(result.successCount, 2);
    final songs = await playlistService.loadPlaylistSongs(
      importedPlaylists().single.id,
    );
    expect(songs.map((m) => m.cid).toList(), ['c1', 'c2']);
    expect(songs.map((m) => m.title).toList(), ['第一段', '第二段']);
  });

  test('多P详情拉取失败时降级为单条记录而非丢失曲目', () async {
    api.resourcesByFolder[folder.mediaId] = [
      const FavResource(
        id: 2,
        type: 2,
        title: '多P合集',
        bvid: 'BV2',
        page: 2,
        duration: 300,
        upperMid: 1,
        upperName: 'UP 主',
      ),
    ];

    final result = await manager.importFolderAsNewPlaylist(folder);

    expect(result.successCount, 1);
    final songs = await playlistService.loadPlaylistSongs(
      importedPlaylists().single.id,
    );
    expect(songs.single.title, '多P合集');
    expect(songs.single.duration, const Duration(seconds: 300));
  });

  test('旧版本残留的 0/0 合集导入记录不再拦截重新导入', () async {
    final playlist = await playlistService.createPlaylist(
      name: '跨圈大周报',
      source: PlaylistSource.imported,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      FavSyncManager.prefsKey,
      jsonEncode([
        FavImportRecord(
          folderMediaId: 8299360,
          folderTitle: '跨圈大周报',
          playlistId: playlist.id,
          lastImportedAt: DateTime.fromMillisecondsSinceEpoch(1000),
          importedCount: 0,
          failedCount: 0,
          status: ImportStatus.synced,
        ).toJson(),
      ]),
    );
    final restored = FavSyncManager(api: api, playlistService: playlistService);
    await restored.initialize();

    const season = BiliFavFolder(
      mediaId: 8299360,
      fid: 0,
      mid: 630015974,
      title: '跨圈大周报',
      mediaCount: 14,
      folderType: BiliFavFolderType.collected,
      type: BiliFavFolder.typeSeason,
    );
    const regularFolder = BiliFavFolder(
      mediaId: 8299360,
      fid: 82993,
      mid: 1,
      title: '普通收藏夹',
      folderType: BiliFavFolderType.collected,
      type: BiliFavFolder.typeFolder,
    );

    expect(restored.findRecord(8299360), isNotNull);
    expect(restored.findRecordForFolder(season), isNull);
    expect(restored.isFolderImported(season), isFalse);
    expect(restored.isFolderImported(regularFolder), isTrue);
    restored.dispose();
  });
}
