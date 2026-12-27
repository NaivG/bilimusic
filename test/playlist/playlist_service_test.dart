import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:bilimusic/core/storage/database.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';

/// 当前队列的唯一性回归：同一首曲目只允许一条 (bvid, cid) 行。
///
/// 防止 cid 异步回填后，`(bvid,'')` 和 `(bvid,cid)` 两行撞成同一个
/// [Music.key]。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late Directory previousCwd;

  Music music({required String id, String cid = '', String title = 'track'}) =>
      Music(
        id: id,
        cid: cid,
        title: title,
        artist: const Artist(name: 'artist'),
        album: 'album',
        coverUrl: '',
        audioUrl: '',
      );

  Future<Database> openDb() => AppDatabase.instance.database;

  Future<void> insertQueueRow(Database db, Music m) async {
    await db.insert('current_track', {
      'music_id': m.id,
      'cid': m.cid,
      'payload': jsonEncode(m.toJson()),
    });
  }

  Future<int> queueRowCount(Database db, String musicId) async {
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM current_track WHERE music_id = ?',
      [musicId],
    );
    return rows.first['c']! as int;
  }

  setUpAll(() async {
    databaseFactory = databaseFactoryFfi;
    previousCwd = Directory.current;
    root = await Directory.systemTemp.createTemp('bilimusic_playlist_');
    Directory.current = root.path;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppDatabase.instance.close();
    // sqflite_common_ffi 的默认落点跟着 cwd 走；每个用例清掉库文件，
    // 避免上一个用例的 current_track 行串进来。
    final dbDir = Directory(
      p.join(root.path, '.dart_tool', 'sqflite_common_ffi', 'databases'),
    );
    if (dbDir.existsSync()) {
      for (final entity in dbDir.listSync()) {
        if (entity is File) await entity.delete();
      }
    }
  });

  tearDownAll(() async {
    await AppDatabase.instance.close();
    Directory.current = previousCwd.path;
    if (root.existsSync()) await root.delete(recursive: true);
  });

  group('加载时清理历史重复行', () {
    test('完全相同的两行只保留一条，并删除落盘重复行', () async {
      final db = await openDb();
      final duplicate = music(id: 'BV1', cid: '123');
      await insertQueueRow(db, duplicate);
      await insertQueueRow(db, duplicate);
      await insertQueueRow(db, music(id: 'BV2', cid: '456'));

      final service = PlaylistService();
      await service.initialize();

      expect(service.currentPlaylist.value.map((m) => m.key).toList(), [
        'BV1_123',
        'BV2_456',
      ]);
      expect(await queueRowCount(db, 'BV1'), 1);
    });

    test('空 cid 与已回填 cid 的两行合并，位置取最早一行', () async {
      final db = await openDb();
      final pending = music(id: 'BV1', title: 'pending');
      final detailed = music(id: 'BV1', cid: '123', title: 'detailed');
      await insertQueueRow(db, pending);
      await insertQueueRow(db, music(id: 'BV2', cid: '456'));
      await insertQueueRow(db, detailed);

      final service = PlaylistService();
      await service.initialize();

      expect(service.currentPlaylist.value.length, 2);
      expect(service.currentPlaylist.value[0].id, 'BV1');
      expect(service.currentPlaylist.value[0].cid, '123');
      expect(service.currentPlaylist.value[0].title, 'detailed');
      expect(service.currentPlaylist.value[1].id, 'BV2');
      expect(await queueRowCount(db, 'BV1'), 1);

      final rows = await db.query('current_track', orderBy: 'seq ASC');
      expect(rows.map((r) => r['music_id']), ['BV1', 'BV2']);
      expect(rows.first['cid'], '123');
    });

    test('同 bvid 的不同分P保留为两条', () async {
      final db = await openDb();
      await insertQueueRow(db, music(id: 'BV1', cid: '1'));
      await insertQueueRow(db, music(id: 'BV1', cid: '2'));

      final service = PlaylistService();
      await service.initialize();

      expect(service.currentPlaylist.value.length, 2);
      expect(await queueRowCount(db, 'BV1'), 2);
    });
  });

  group('追加时不再制造重复', () {
    test('已回填 cid 的队列项会吸收同 bvid 的空 cid 版本', () async {
      final db = await openDb();
      final service = PlaylistService();
      await service.initialize();

      await service.addToPlaylist(music(id: 'BV1', cid: '123'));
      await service.addToPlaylist(music(id: 'BV1'));

      expect(service.currentPlaylist.value.length, 1);
      expect(service.currentPlaylist.value.single.cid, '123');
      expect(await queueRowCount(db, 'BV1'), 1);
    });

    test('空 cid 队列项被详情版本原地补全，而不是追加第二条', () async {
      final db = await openDb();
      final service = PlaylistService();
      await service.initialize();

      await service.addToPlaylist(music(id: 'BV1'));
      await service.addToPlaylist(music(id: 'BV1', cid: '123'));

      expect(service.currentPlaylist.value.length, 1);
      expect(service.currentPlaylist.value.single.cid, '123');
      expect(await queueRowCount(db, 'BV1'), 1);
    });

    test('并发追加同一首仍然只有一条', () async {
      final db = await openDb();
      final service = PlaylistService();
      await service.initialize();

      await Future.wait([
        service.addToPlaylist(music(id: 'BV1', cid: '123')),
        service.addToPlaylist(music(id: 'BV1', cid: '123')),
      ]);

      expect(service.currentPlaylist.value.length, 1);
      expect(await queueRowCount(db, 'BV1'), 1);
    });

    test('批量追加去重后按顺序拼接到当前队列末尾', () async {
      final service = PlaylistService();
      await service.initialize();

      await service.addToPlaylist(music(id: 'BV1', cid: '1'));
      await service.addAllToPlaylist([
        music(id: 'BV2', cid: '2'),
        music(id: 'BV1', cid: '1'),
        music(id: 'BV3', cid: '3'),
      ]);

      expect(service.currentPlaylist.value.map((m) => m.key).toList(), [
        'BV1_1',
        'BV2_2',
        'BV3_3',
      ]);
    });
  });

  group('删除队列曲目', () {
    Future<PlaylistService> seeded() async {
      final service = PlaylistService();
      await service.initialize();
      await service.addAllToPlaylist([
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
        music(id: 'BV3', cid: '3'),
      ]);
      return service;
    }

    test('删除正在播放的曲目：索引落到后继曲目', () async {
      final service = await seeded();
      service.setCurrentIndex(1);

      await service.removeFromPlaylist(music(id: 'BV2', cid: '2'));

      expect(service.currentPlaylist.value.map((m) => m.key).toList(), [
        'BV1_1',
        'BV3_3',
      ]);
      expect(service.currentIndexSync, 1);
      expect(service.currentMusic?.key, 'BV3_3');
    });

    test('删除队尾的当前曲目：索引环绕到队首', () async {
      final service = await seeded();
      service.setCurrentIndex(2);

      await service.removeFromPlaylist(music(id: 'BV3', cid: '3'));

      expect(service.currentPlaylist.value.map((m) => m.key).toList(), [
        'BV1_1',
        'BV2_2',
      ]);
      expect(service.currentIndexSync, 0);
      expect(service.currentMusic?.key, 'BV1_1');
    });

    test('删除当前曲目之前的行：索引前移，当前曲目不变', () async {
      final service = await seeded();
      service.setCurrentIndex(2);

      await service.removeFromPlaylist(music(id: 'BV1', cid: '1'));

      expect(service.currentPlaylist.value.map((m) => m.key).toList(), [
        'BV2_2',
        'BV3_3',
      ]);
      expect(service.currentIndexSync, 1);
      expect(service.currentMusic?.key, 'BV3_3');
    });

    test('删除当前曲目之后的行：索引不变', () async {
      final service = await seeded();
      service.setCurrentIndex(0);

      await service.removeFromPlaylist(music(id: 'BV3', cid: '3'));

      expect(service.currentIndexSync, 0);
      expect(service.currentMusic?.key, 'BV1_1');
    });

    test('唯一一首当前曲目被删后索引置空', () async {
      final service = PlaylistService();
      await service.initialize();
      await service.addToPlaylist(music(id: 'BV1', cid: '1'));
      service.setCurrentIndex(0);

      await service.removeFromPlaylist(music(id: 'BV1', cid: '1'));

      expect(service.currentPlaylist.value, isEmpty);
      expect(service.currentIndexSync, isNull);
      expect(service.currentMusic, isNull);
    });
  });

  group('新收藏插到第一位', () {
    test('单首收藏落在收藏列表首位', () async {
      final service = PlaylistService();
      await service.initialize();

      await service.addToFavorites(music(id: 'BV1', cid: '1'));
      await service.addToFavorites(music(id: 'BV2', cid: '2'));

      expect(service.favoritesSnapshot.map((m) => m.key).toList(), [
        'BV2_2',
        'BV1_1',
      ]);
    });

    test('重复收藏同一首不会留下两条，也不会丢位', () async {
      final service = PlaylistService();
      await service.initialize();

      await service.addToFavorites(music(id: 'BV1', cid: '1'));
      await service.addToFavorites(music(id: 'BV2', cid: '2'));
      await service.addToFavorites(music(id: 'BV1', cid: '1'));

      expect(service.favoritesSnapshot.map((m) => m.key).toList(), [
        'BV1_1',
        'BV2_2',
      ]);
    });

    test('批量收藏整块插到最前，且保持传入顺序', () async {
      final service = PlaylistService();
      await service.initialize();
      await service.addToFavorites(music(id: 'BV0', cid: '0'));

      await service.addAllToFavorites([
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
        music(id: 'BV3', cid: '3'),
      ]);

      expect(service.favoritesSnapshot.map((m) => m.key).toList(), [
        'BV1_1',
        'BV2_2',
        'BV3_3',
        'BV0_0',
      ]);
    });

    test('重启后仍按收藏时间倒序（新收藏在前）', () async {
      final service = PlaylistService();
      await service.initialize();
      await service.addAllToFavorites([
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
      ]);
      await service.addToFavorites(music(id: 'BV3', cid: '3'));

      final reloaded = PlaylistService();
      await reloaded.initialize();

      expect(reloaded.favoritesSnapshot.map((m) => m.key).toList(), [
        'BV3_3',
        'BV1_1',
        'BV2_2',
      ]);
    });

    test('批量收藏里空 cid 的同一首被详细信息吸收，只剩一条', () async {
      final db = await openDb();
      final service = PlaylistService();
      await service.initialize();

      await service.addAllToFavorites([
        music(id: 'BV1'),
        music(id: 'BV1', cid: '123'),
        music(id: 'BV2', cid: '2'),
      ]);

      expect(service.favoritesSnapshot.map((m) => m.key).toList(), [
        'BV1_123',
        'BV2_2',
      ]);
      expect(await db.query('favorite'), hasLength(2));
    });

    test('收藏里已有的空 cid 条目被详细信息替换，不新增一条', () async {
      final service = PlaylistService();
      await service.initialize();

      await service.addToFavorites(music(id: 'BV1'));
      await service.addToFavorites(music(id: 'BV1', cid: '123'));

      expect(service.favoritesSnapshot.map((m) => m.key).toList(), ['BV1_123']);
    });
  });

  group('新歌插入歌单第一位', () {
    Future<PlaylistService> withPlaylist() async {
      final service = PlaylistService();
      await service.initialize();
      await service.createPlaylist(name: '测试歌单');
      return service;
    }

    String playlistIdOf(PlaylistService service) =>
        service.userPlaylistsSnapshot.single.id;

    test('单曲添加落在首位，已有曲目顺序不变', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
      ]);
      await service.addSongToUserPlaylist(id, music(id: 'BV3', cid: '3'));

      final songs = await service.loadPlaylistSongs(id);
      expect(songs.map((m) => m.key).toList(), ['BV3_3', 'BV1_1', 'BV2_2']);
    });

    test('批量添加整块插到最前，块内保持来源顺序', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [music(id: 'BV0', cid: '0')]);
      await service.addSongsToPlaylist(id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
      ]);

      final songs = await service.loadPlaylistSongs(id);
      expect(songs.map((m) => m.key).toList(), ['BV1_1', 'BV2_2', 'BV0_0']);
    });

    test('已在歌单里的曲目重复添加不再插一份', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [music(id: 'BV1', cid: '1')]);
      await service.addSongsToPlaylist(id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
      ]);

      final songs = await service.loadPlaylistSongs(id);
      expect(songs.map((m) => m.key).toList(), ['BV2_2', 'BV1_1']);
    });

    test('添加后 song_count 与真实行数一致', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
      ]);
      await service.addSongsToPlaylist(id, [music(id: 'BV3', cid: '3')]);

      expect(service.getPlaylistInfo(id)?.songCount, 3);
    });

    test('删除后 song_count 与真实行数一致', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);
      final db = await openDb();

      await service.addSongsToPlaylist(id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
        music(id: 'BV3', cid: '3'),
      ]);
      await service.removeSongsFromPlaylist(id, [music(id: 'BV2', cid: '2')]);

      expect(service.getPlaylistInfo(id)?.songCount, 2);
      var rows = await db.query(
        'playlist',
        columns: ['song_count'],
        where: 'id = ?',
        whereArgs: [id],
      );
      expect(rows.single['song_count'], 2);

      await service.removeSongsFromPlaylist(id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV3', cid: '3'),
      ]);
      expect(service.getPlaylistInfo(id)?.songCount, 0);
      rows = await db.query(
        'playlist',
        columns: ['song_count'],
        where: 'id = ?',
        whereArgs: [id],
      );
      expect(rows.single['song_count'], 0);
    });

    test('空 cid 与已回填 cid 视为同一首，不重复计数', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [music(id: 'BV1')]);
      await service.addSongsToPlaylist(id, [music(id: 'BV1', cid: '123')]);

      final songs = await service.loadPlaylistSongs(id);
      expect(songs.map((m) => m.key).toList(), ['BV1_123']);
      expect(service.getPlaylistInfo(id)?.songCount, 1);
    });

    test('删除空 cid 曲目能命中已回填 cid 的行', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [music(id: 'BV1', cid: '123')]);
      await service.removeSongsFromPlaylist(id, [music(id: 'BV1')]);

      expect(await service.loadPlaylistSongs(id), isEmpty);
      expect(service.getPlaylistInfo(id)?.songCount, 0);
    });

    test('同一 bvid 的不同分P分别计数，删除只移除对应分P', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV1', cid: '2'),
      ]);
      expect((await service.loadPlaylistSongs(id)).map((m) => m.key).toList(), [
        'BV1_1',
        'BV1_2',
      ]);
      expect(service.getPlaylistInfo(id)?.songCount, 2);

      await service.removeSongsFromPlaylist(id, [music(id: 'BV1', cid: '1')]);
      expect((await service.loadPlaylistSongs(id)).map((m) => m.key).toList(), [
        'BV1_2',
      ]);
      expect(service.getPlaylistInfo(id)?.songCount, 1);
    });

    test('删除带 cid 曲目能命中空 cid 的行', () async {
      final service = await withPlaylist();
      final id = playlistIdOf(service);

      await service.addSongsToPlaylist(id, [music(id: 'BV1')]);
      await service.removeSongsFromPlaylist(id, [music(id: 'BV1', cid: '123')]);

      expect(await service.loadPlaylistSongs(id), isEmpty);
      expect(service.getPlaylistInfo(id)?.songCount, 0);
    });
  });

  group('song_count 自愈与导入迁移', () {
    test('启动时修正遗留的 song_count 不一致', () async {
      final service = PlaylistService();
      await service.initialize();
      final playlist = await service.createPlaylist(name: '遗留脏数据');
      await service.addSongsToPlaylist(playlist.id, [
        music(id: 'BV1', cid: '1'),
        music(id: 'BV2', cid: '2'),
      ]);
      final db = await openDb();
      await db.update(
        'playlist',
        {'song_count': 0},
        where: 'id = ?',
        whereArgs: [playlist.id],
      );

      final reloaded = PlaylistService();
      await reloaded.initialize();

      expect(reloaded.getPlaylistInfo(playlist.id)?.songCount, 2);
      final rows = await db.query(
        'playlist',
        columns: ['song_count'],
        where: 'id = ?',
        whereArgs: [playlist.id],
      );
      expect(rows.single['song_count'], 2);
    });

    test('备份导入后 song_count 按曲目行数校正', () async {
      final service = PlaylistService();
      await service.initialize();

      await service.importFromBackup(<String, dynamic>{
        'user_playlists_enhanced': jsonEncode([
          {
            'id': 'pl_imported',
            'name': '导入歌单',
            'songCount': 0,
            'createdAt': 1,
            'updatedAt': 1,
          },
        ]),
        'playlist_songs_pl_imported': jsonEncode([
          music(id: 'BV1', cid: '1').toJson(),
          music(id: 'BV2', cid: '2').toJson(),
        ]),
      });

      expect(service.getPlaylistInfo('pl_imported')?.songCount, 2);
    });

    test('旧 SharedPreferences 迁移后 song_count 与曲目行数一致', () async {
      SharedPreferences.setMockInitialValues({
        'user_playlists_enhanced': jsonEncode([
          {
            'id': 'pl_migrated',
            'name': '迁移歌单',
            'songCount': 0,
            'createdAt': 1,
            'updatedAt': 1,
          },
        ]),
        'playlist_songs_pl_migrated': jsonEncode([
          music(id: 'BV1', cid: '1').toJson(),
          music(id: 'BV2', cid: '2').toJson(),
        ]),
      });
      await AppDatabase.instance.migrateFromPrefsOnce();

      final service = PlaylistService();
      await service.initialize();

      expect(service.getPlaylistInfo('pl_migrated')?.songCount, 2);
      final db = await openDb();
      final rows = await db.query(
        'playlist',
        columns: ['song_count'],
        where: 'id = ?',
        whereArgs: ['pl_migrated'],
      );
      expect(rows.single['song_count'], 2);
    });
  });

  group('删除播放历史', () {
    test('按曲目 key 同时清理内存与落盘行', () async {
      final db = await openDb();
      final service = PlaylistService();
      await service.initialize();
      final track = music(id: 'BV1', cid: '1');

      await service.addToPlayHistory(track);
      expect(service.playHistorySnapshot.map((m) => m.key), ['BV1_1']);

      await service.removeFromPlayHistory(track);

      expect(service.playHistorySnapshot, isEmpty);
      expect(await db.query('play_history'), isEmpty);
    });
  });

  group('备份导入导出', () {
    test('当前队列、自定义标签和 kv 表可往返', () async {
      final service = PlaylistService();
      await service.initialize();

      await service.addToPlaylist(music(id: 'BV1', cid: '1'));
      await service.addToPlaylist(music(id: 'BV2', cid: '2'));
      final tag = await service.createCustomTag(name: 'night', nameCn: '夜晚');
      await AppDatabase.instance.kvSet('taste_profile_v1', '{"v":1}');

      final backup = await service.exportForBackup();
      expect(backup['current_queue'], isNotNull);
      expect(backup['custom_tags'], contains(tag.id));
      expect(backup['kv'], contains('taste_profile_v1'));

      await service.clearAllUserData();
      expect(service.currentPlaylist.value, isEmpty);
      expect(service.getTagById(tag.id), isNull);
      expect(await AppDatabase.instance.kvGet('taste_profile_v1'), isNull);

      await service.importFromBackup(backup.cast<String, dynamic>());

      expect(service.currentPlaylist.value.map((m) => m.key).toList(), [
        'BV1_1',
        'BV2_2',
      ]);
      expect(service.getTagById(tag.id)?.nameCn, '夜晚');
      expect(await AppDatabase.instance.kvGet('taste_profile_v1'), '{"v":1}');
    });

    test('旧备份没有 kv 时保留本机口味画像', () async {
      final service = PlaylistService();
      await service.initialize();
      await AppDatabase.instance.kvSet('taste_profile_v1', '{"local":true}');

      await service.importFromBackup(<String, dynamic>{
        'play_history': '[]',
        'favorites': '[]',
      });

      expect(
        await AppDatabase.instance.kvGet('taste_profile_v1'),
        '{"local":true}',
      );
    });
  });
}
