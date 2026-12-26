import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:bilimusic/core/storage/database.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';

import '../playlist_sync/test_helpers.dart' show testMusic;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late Directory previousCwd;

  Music music(String id, {String cid = '', String title = ''}) =>
      testMusic(id, cid: cid, title: title);

  setUpAll(() async {
    databaseFactory = databaseFactoryFfi;
    previousCwd = Directory.current;
    root = await Directory.systemTemp.createTemp('bilimusic_sync_snapshot_');
    Directory.current = root.path;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppDatabase.instance.close();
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

  group('applySyncedPlaylistSnapshot 用户歌单', () {
    test('覆盖元数据与曲目顺序、刷新 userPlaylists；不存在的歌单不重建', () async {
      final service = PlaylistService();
      await service.initialize();
      final m1 = music('BV1');
      final m2 = music('BV2');
      final m3 = music('BV3');
      final created = await service.createPlaylist(name: '原歌单');
      await service.addSongsToPlaylist(created.id, [m1, m2]);

      await service.applySyncedPlaylistSnapshot(
        playlistId: created.id,
        name: '同步后的名字',
        description: '同步后的简介',
        songs: [m2, m3, m1],
      );

      final detail = await service.getPlaylistDetail(created.id);
      expect(detail, isNotNull);
      expect(detail!.name, '同步后的名字');
      expect(detail.description, '同步后的简介');
      expect(detail.songs.map((m) => m.key), [m2.key, m3.key, m1.key]);
      expect(detail.songCount, 3);
      final summary = service.getPlaylistInfo(created.id)!;
      expect(summary.name, '同步后的名字');
      expect(summary.songCount, 3);

      // 对端推送一个本机不存在的用户歌单 id：物化必须 no-op 返回 false，
      // 不插入新歌单（删除/不存在的歌单不允许被强推重建）。
      final applied = await service.applySyncedPlaylistSnapshot(
        playlistId: 'playlist_remote',
        name: '远端歌单',
        description: null,
        songs: [m1],
      );
      expect(applied, isFalse);
      expect(await service.getPlaylistDetail('playlist_remote'), isNull);
      expect(
        service.userPlaylistsSnapshot.map((p) => p.id),
        isNot(contains('playlist_remote')),
      );
    });

    test('createIfMissing=true 按对端同一 id 创建歌单并写入曲目（首次拉取/自动追踪）', () async {
      final service = PlaylistService();
      await service.initialize();
      final m1 = music('BV1');
      final m2 = music('BV2');

      final applied = await service.applySyncedPlaylistSnapshot(
        playlistId: 'playlist_from_peer',
        name: '对端歌单',
        description: '对端简介',
        songs: [m2, m1],
        createIfMissing: true,
      );
      expect(applied, isTrue);
      final detail = await service.getPlaylistDetail('playlist_from_peer');
      expect(detail, isNotNull);
      expect(detail!.name, '对端歌单');
      expect(detail.description, '对端简介');
      expect(detail.songs.map((m) => m.key), [m2.key, m1.key]);
      expect(
        service.userPlaylistsSnapshot.map((p) => p.id),
        contains('playlist_from_peer'),
      );

      // 再次覆盖同一 id 不会产生重复歌单行。
      await service.applySyncedPlaylistSnapshot(
        playlistId: 'playlist_from_peer',
        name: '改成新名字',
        description: null,
        songs: [m1],
        createIfMissing: true,
      );
      expect(
        service.userPlaylistsSnapshot
            .where((p) => p.id == 'playlist_from_peer')
            .length,
        1,
      );
      final updated = await service.getPlaylistDetail('playlist_from_peer');
      expect(updated!.name, '改成新名字');
      expect(updated.songs.map((m) => m.key), [m1.key]);
    });
  });

  group('applySyncedPlaylistSnapshot 系统歌单', () {
    test('favorites：按快照顺序写 favorite，后续新收藏仍排最前', () async {
      final service = PlaylistService();
      await service.initialize();
      final m1 = music('BV1');
      final m2 = music('BV2');
      final m3 = music('BV3');
      final m4 = music('BV4');
      await service.addAllToFavorites([m1, m2]);

      await service.applySyncedPlaylistSnapshot(
        playlistId: 'favorites',
        name: '我喜欢的音乐',
        description: null,
        songs: [m3, m2],
      );
      expect(service.favoritesSnapshot.map((m) => m.key), [m3.key, m2.key]);
      expect(
        (await service.getSystemPlaylistSongs('favorites')).map((m) => m.key),
        [m3.key, m2.key],
      );

      await service.addToFavorites(m4);
      expect(service.favoritesSnapshot.map((m) => m.key), [
        m4.key,
        m3.key,
        m2.key,
      ]);
    });

    test('history：按快照顺序写 play_history，后续新播放仍排最前', () async {
      final service = PlaylistService();
      await service.initialize();
      final m1 = music('BV1');
      final m2 = music('BV2');
      final m3 = music('BV3');
      final m4 = music('BV4');
      await service.addToPlayHistory(m1);
      await service.addToPlayHistory(m2);

      await service.applySyncedPlaylistSnapshot(
        playlistId: 'history',
        name: '最近播放',
        description: null,
        songs: [m3, m1],
      );
      expect(service.playHistorySnapshot.map((m) => m.key), [m3.key, m1.key]);

      await service.addToPlayHistory(m4);
      expect(service.playHistorySnapshot.map((m) => m.key), [
        m4.key,
        m3.key,
        m1.key,
      ]);
    });

    test('recommended：通过 playlist_song 表物化并保持 position 顺序', () async {
      final service = PlaylistService();
      await service.initialize();
      final m1 = music('BV1');
      final m2 = music('BV2');
      final m3 = music('BV3');
      await service.addSongsToPlaylist('recommended', [m1, m2]);

      await service.applySyncedPlaylistSnapshot(
        playlistId: 'recommended',
        name: '每日推荐',
        description: null,
        songs: [m3, m2],
      );
      expect(
        (await service.loadPlaylistSongs('recommended'))
            .map((m) => m.key)
            .toList(),
        [m3.key, m2.key],
      );
      expect(
        (await service.getSystemPlaylistDetail('recommended'))!.songs
            .map((m) => m.key),
        [m3.key, m2.key],
      );
    });

    test('queue 不支持物化', () async {
      final service = PlaylistService();
      await service.initialize();
      await expectLater(
        service.applySyncedPlaylistSnapshot(
          playlistId: 'queue',
          name: '播放队列',
          description: null,
          songs: [music('BV1')],
        ),
        throwsArgumentError,
      );
    });
  });
}
