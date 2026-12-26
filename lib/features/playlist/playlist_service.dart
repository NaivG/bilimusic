import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import 'package:bilimusic/core/storage/database.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/domain/playlist_tag.dart';

/// 唯一一份播放列表数据层。
///
/// 这里同时承担：
///
/// - 当前播放队列（被 PlayerCoordinator 写入）
/// - 收藏列表 + 播放历史（被 UI + 协调器写入）
/// - 用户歌单元数据 + 歌曲列表（被 FavSyncManager / UI 写入）
/// - 自定义标签
///
/// 底层是 `AppDatabase`（`playlist.db`）。每次写操作落盘后立刻重新加载该集合的内存镜像
/// 并触发 `ValueNotifier`，所以监听者（PlayerCoordinator 的 listeners / UI 重建）拿到
/// 的永远是数据库的当前状态，没有第二个持有者会漂移。
class PlaylistService {
  static const int _maxHistorySize = 150; // 改为150条方便音乐画像构建

  final ValueNotifier<List<Music>> _currentPlaylist = ValueNotifier([]);
  final ValueNotifier<int?> _currentIndex = ValueNotifier(null);
  final ValueNotifier<List<Music>> _playHistory = ValueNotifier([]);
  final ValueNotifier<List<Music>> _favorites = ValueNotifier([]);
  final ValueNotifier<List<Playlist>> _userPlaylists = ValueNotifier([]);
  final ValueNotifier<List<PlaylistTag>> _allTags = ValueNotifier([]);
  final ValueNotifier<Playlist?> _currentPlaylistDetail = ValueNotifier(null);

  Database? _db;
  List<PlaylistTag> _defaultTagsCache = const [];
  Future<void>? _initFuture;

  /// 当前队列追加操作的串行链。
  ///
  /// 防止异步流程并发调用时竞态。
  /// PS: 写异步写的属于是。
  Future<void> _addQueue = Future<void>.value();

  PlaylistService();

  Database get _dbChecked {
    final db = _db;
    if (db == null) {
      throw StateError('PlaylistService not initialized');
    }
    return db;
  }

  Future<void> initialize() {
    return _initFuture ??= _doInitialize();
  }

  Future<void> _doInitialize() async {
    _db = await AppDatabase.instance.database;
    _defaultTagsCache = DefaultPlaylistTags.allTags;
    await _repairPlaylistSongCounts();
    await _loadAll();
  }

  /// 按 `playlist_song` 真实行数修正 `playlist.song_count`。
  ///
  /// 旧版本迁移、备份导入或异常中断可能在 `playlist` 表里留下与曲目行数不一致的
  /// `song_count`，启动时统一自愈一次，保证后续 UI 读到的都是准确计数。
  Future<void> _repairPlaylistSongCounts() async {
    try {
      await _dbChecked.rawUpdate(
        'UPDATE playlist SET song_count = ('
        '  SELECT COUNT(*) FROM playlist_song '
        '  WHERE playlist_song.playlist_id = playlist.id'
        ') '
        'WHERE COALESCE(is_default, 0) = 0 AND song_count != ('
        '  SELECT COUNT(*) FROM playlist_song '
        '  WHERE playlist_song.playlist_id = playlist.id'
        ')',
      );
    } catch (e) {
      debugPrint('[PlaylistService] 修复歌单 song_count 失败: $e');
    }
  }

  Future<int> _countPlaylistSongs(
    DatabaseExecutor txn,
    String playlistId,
  ) async {
    final countRow = await txn.rawQuery(
      'SELECT COUNT(*) AS c FROM playlist_song WHERE playlist_id = ?',
      [playlistId],
    );
    return (countRow.first['c'] as int?) ?? 0;
  }

  Future<void> _loadAll() async {
    await _loadCurrentPlaylist();
    await _loadPlayHistory();
    await _loadFavorites();
    await _loadUserPlaylists();
    await _loadCustomTags();
  }

  // ==================== cid backfill ====================

  /// 加载阶段回填：扫描当前播放列表/历史/收藏，对 cid 缺失的 item
  /// 调用 [ensureCid] 拉详情补齐，并把补齐结果落盘 + 刷新内存镜像。
  ///
  /// 失败静默（debugPrint 留痕），调用方应 fire-and-forget。
  ///
  /// 关键约束：保留各表的"行身份/排序"列
  /// - current_track.seq（AUTOINCREMENT）→ 用 seq 原地 UPDATE
  /// - play_history.played_at → 删旧插新时透传
  /// - favorite.added_at → 同上
  /// 不走 [addToPlayHistory]/[addToFavorites] 等带副作用的公共方法，避免
  /// "刚听过的歌置顶"语义把旧项打乱顺序。
  Future<void> backfillMissingCids({
    required Future<Music> Function(Music) ensureCid,
  }) async {
    await _backfillCurrentPlaylist(ensureCid);
    await _backfillPlayHistory(ensureCid);
    await _backfillFavorites(ensureCid);
  }

  Future<void> _backfillCurrentPlaylist(
    Future<Music> Function(Music) ensureCid,
  ) async {
    final snapshot = List<Music>.from(_currentPlaylist.value);
    var didUpdate = false;
    await _dbChecked.transaction((txn) async {
      for (var i = 0; i < snapshot.length; i++) {
        final m = snapshot[i];
        if (m.cid.isNotEmpty) continue;
        try {
          final updated = await ensureCid(m);
          if (updated.cid.isEmpty || updated.cid == m.cid) continue;
          final rows = await txn.query(
            'current_track',
            columns: ['seq'],
            where: 'music_id = ? AND (cid = ? OR cid IS NULL)',
            whereArgs: [updated.id, ''],
            limit: 1,
          );
          if (rows.isEmpty) continue;
          await txn.update(
            'current_track',
            {'cid': updated.cid, 'payload': jsonEncode(updated.toJson())},
            where: 'seq = ?',
            whereArgs: [rows.first['seq'] as int],
          );
          didUpdate = true;
        } catch (e) {
          debugPrint(
            '[PlaylistService] backfill current_track cid failed for ${m.id}: $e',
          );
        }
      }
    });
    if (!didUpdate) return;
    // 重新读库而不是按索引改内存：ensureCid 可能把某条空 cid 行补成
    // 队列里已有的分P，这里顺带做一次同一首曲目的收敛。
    await _loadCurrentPlaylist();
  }

  Future<void> _backfillPlayHistory(
    Future<Music> Function(Music) ensureCid,
  ) async {
    final snapshot = List<Music>.from(_playHistory.value);
    final updates = <(int, Music)>[];
    await _dbChecked.transaction((txn) async {
      for (var i = 0; i < snapshot.length; i++) {
        final m = snapshot[i];
        if (m.cid.isNotEmpty) continue;
        try {
          final updated = await ensureCid(m);
          if (updated.cid.isEmpty || updated.cid == m.cid) continue;
          final rows = await txn.query(
            'play_history',
            columns: ['played_at'],
            where: 'music_id = ? AND (cid = ? OR cid IS NULL)',
            whereArgs: [updated.id, ''],
            limit: 1,
          );
          if (rows.isEmpty) continue;
          final playedAt = rows.first['played_at'] as int? ?? 0;
          await txn.delete(
            'play_history',
            where: 'music_id = ? AND (cid = ? OR cid IS NULL)',
            whereArgs: [updated.id, ''],
          );
          await txn.insert('play_history', {
            'music_id': updated.id,
            'cid': updated.cid,
            'payload': jsonEncode(updated.toJson()),
            'played_at': playedAt,
          });
          updates.add((i, updated));
        } catch (e) {
          debugPrint(
            '[PlaylistService] backfill play_history cid failed for ${m.id}: $e',
          );
        }
      }
    });
    if (updates.isEmpty) return;
    final newList = List<Music>.from(_playHistory.value);
    for (final (idx, updated) in updates) {
      if (idx < newList.length) {
        newList[idx] = updated;
      }
    }
    _playHistory.value = newList;
  }

  Future<void> _backfillFavorites(
    Future<Music> Function(Music) ensureCid,
  ) async {
    final snapshot = List<Music>.from(_favorites.value);
    final updates = <(int, Music)>[];
    await _dbChecked.transaction((txn) async {
      for (var i = 0; i < snapshot.length; i++) {
        final m = snapshot[i];
        if (m.cid.isNotEmpty) continue;
        try {
          final updated = await ensureCid(m);
          if (updated.cid.isEmpty || updated.cid == m.cid) continue;
          final rows = await txn.query(
            'favorite',
            columns: ['added_at'],
            where: 'music_id = ? AND (cid = ? OR cid IS NULL)',
            whereArgs: [updated.id, ''],
            limit: 1,
          );
          if (rows.isEmpty) continue;
          final addedAt = rows.first['added_at'] as int? ?? 0;
          await txn.delete(
            'favorite',
            where: 'music_id = ? AND (cid = ? OR cid IS NULL)',
            whereArgs: [updated.id, ''],
          );
          await txn.insert('favorite', {
            'music_id': updated.id,
            'cid': updated.cid,
            'payload': jsonEncode(updated.toJson()),
            'added_at': addedAt,
          });
          updates.add((i, updated));
        } catch (e) {
          debugPrint(
            '[PlaylistService] backfill favorite cid failed for ${m.id}: $e',
          );
        }
      }
    });
    if (updates.isEmpty) return;
    final newList = List<Music>.from(_favorites.value);
    for (final (idx, updated) in updates) {
      if (idx < newList.length) {
        newList[idx] = updated;
      }
    }
    _favorites.value = newList;
  }

  // ==================== helpers ====================

  Music? _decodeMusic(String payload) {
    try {
      return Music.fromJson(jsonDecode(payload) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  String _encodeMusicList(List<Music> musics) =>
      jsonEncode(musics.map((m) => m.toJson()).toList());

  int _findMusicIndex(List<Music> list, Music music) =>
      list.indexWhere((m) => m.key == music.key);

  /// 当前队列里的同一首曲目。
  ///
  /// 与 [_findMusicIndex] 的 (id, cid) 精确判等不同：空 cid 视为通配符，
  /// 让「先入列、后回填 cid」的队列项仍能被识别为同一首。
  int _findQueueIndex(List<Music> list, Music music) =>
      list.indexWhere((m) => m.sameTrackAs(music));

  Future<void> _serializeAdd(Future<void> Function() action) {
    final next = _addQueue.then((_) => action());
    // 链本身吞掉异常，调用方仍从 [next] 拿到失败。
    _addQueue = next.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return next;
  }

  Map<String, Object?> _playlistRow(Playlist p) => {
    'id': p.id,
    'name': p.name,
    'description': p.description,
    'cover_url': p.coverUrl,
    'song_count': p.songCount,
    'total_duration_sec': p.totalDuration.inSeconds,
    'tag_ids': jsonEncode(p.tagIds),
    'source': p.source.name,
    'play_count': p.playCount,
    'created_at': p.createdAt.millisecondsSinceEpoch,
    'updated_at': p.updatedAt.millisecondsSinceEpoch,
    'last_played_at': p.lastPlayedAt?.millisecondsSinceEpoch,
    'is_default': p.isDefault ? 1 : 0,
    'created_by': p.createdBy,
  };

  Playlist? _rowToPlaylist(Map<String, Object?> row) {
    try {
      final tagIdsRaw = row['tag_ids'] as String?;
      final tagIds = tagIdsRaw == null
          ? <String>[]
          : (jsonDecode(tagIdsRaw) as List).cast<String>();
      return Playlist(
        id: row['id'] as String,
        name: row['name'] as String,
        description: row['description'] as String?,
        coverUrl: row['cover_url'] as String?,
        songCount: (row['song_count'] as int?) ?? 0,
        totalDuration: Duration(
          seconds: (row['total_duration_sec'] as int?) ?? 0,
        ),
        tagIds: tagIds,
        source: PlaylistSource.values.firstWhere(
          (e) => e.name == (row['source'] as String?),
          orElse: () => PlaylistSource.user,
        ),
        playCount: (row['play_count'] as int?) ?? 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          (row['created_at'] as int?) ?? DateTime.now().millisecondsSinceEpoch,
        ),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          (row['updated_at'] as int?) ?? DateTime.now().millisecondsSinceEpoch,
        ),
        lastPlayedAt: row['last_played_at'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(row['last_played_at'] as int),
        isDefault: ((row['is_default'] as int?) ?? 0) != 0,
        createdBy: row['created_by'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _replacePayload(
    String table,
    Music m, {
    String? wherePlaylistId,
  }) async {
    await _dbChecked.update(
      table,
      {'payload': jsonEncode(m.toJson())},
      where: wherePlaylistId == null
          ? 'music_id = ? AND cid = ?'
          : 'playlist_id = ? AND music_id = ? AND cid = ?',
      whereArgs: wherePlaylistId == null
          ? [m.id, m.cid]
          : [wherePlaylistId, m.id, m.cid],
    );
  }

  // ==================== loaders ====================

  Future<void> _loadCurrentPlaylist() async {
    final rows = await _dbChecked.query('current_track', orderBy: 'seq ASC');

    // 队列行去重：旧版本曾把同一首以 (bvid,'') 和 (bvid,cid) 各插一份，
    // cid 回填后两行的 key 完全相同，播放列表的 ReorderableListView 就会
    // 撞 GlobalKey。这里在加载时收敛成一份，并顺手清掉落盘重复行。
    final kept = <({int seq, Music music})>[];
    final rewritten = <({int seq, Music music})>[];
    final removals = <int>[];
    final sourceToKept = <int>[];

    for (final row in rows) {
      final seq = row['seq'] as int;
      final music = _decodeMusic(row['payload'] as String);
      if (music == null) {
        sourceToKept.add(-1);
        continue;
      }

      final keptIndex = kept.indexWhere(
        (entry) => entry.music.sameTrackAs(music),
      );
      if (keptIndex == -1) {
        sourceToKept.add(kept.length);
        kept.add((seq: seq, music: music));
        continue;
      }

      sourceToKept.add(keptIndex);
      removals.add(seq);

      // 位置以最早一行为准，但元信息优先用 cid 已补齐的那份。
      final current = kept[keptIndex];
      if (current.music.cid.isEmpty && music.cid.isNotEmpty) {
        final merged = (seq: current.seq, music: music);
        kept[keptIndex] = merged;
        rewritten.add(merged);
      }
    }

    final list = kept.map((entry) => entry.music).toList();
    final previousIndex = _currentIndex.value;
    int? nextIndex;
    if (previousIndex != null &&
        previousIndex >= 0 &&
        previousIndex < sourceToKept.length) {
      final mapped = sourceToKept[previousIndex];
      nextIndex = mapped >= 0 && mapped < list.length ? mapped : null;
    }

    _currentPlaylist.value = list;
    _currentIndex.value = nextIndex;

    if (removals.isEmpty && rewritten.isEmpty) return;
    try {
      await _dbChecked.transaction((txn) async {
        for (final entry in rewritten) {
          await txn.update(
            'current_track',
            {
              'cid': entry.music.cid,
              'payload': jsonEncode(entry.music.toJson()),
            },
            where: 'seq = ?',
            whereArgs: [entry.seq],
          );
        }
        // SQLite 的变量上限通常是 999，按 400 一批删。
        for (var i = 0; i < removals.length; i += 400) {
          final chunk = removals.sublist(i, min(i + 400, removals.length));
          await txn.delete(
            'current_track',
            where: 'seq IN (${List.filled(chunk.length, '?').join(',')})',
            whereArgs: chunk,
          );
        }
      });
    } catch (e) {
      // 落盘失败不影响本次内存态（已经去重），下次加载再清。
      debugPrint('[PlaylistService] 清理 current_track 重复行失败: $e');
    }
  }

  Future<void> _loadPlayHistory() async {
    final rows = await _dbChecked.query(
      'play_history',
      orderBy: 'played_at DESC',
    );
    _playHistory.value = rows
        .map((r) => _decodeMusic(r['payload'] as String))
        .whereType<Music>()
        .toList();
  }

  Future<void> _loadFavorites() async {
    // 新收藏插在最前，顺序与内存镜像一致：added_at 越大越靠前。
    // 同一时间戳（旧版本迁移的整批数据）用 rowid 还原写入顺序。
    final rows = await _dbChecked.query(
      'favorite',
      orderBy: 'added_at DESC, rowid ASC',
    );
    _favorites.value = rows
        .map((r) => _decodeMusic(r['payload'] as String))
        .whereType<Music>()
        .toList();
  }

  Future<void> _loadUserPlaylists() async {
    final rows = await _dbChecked.query(
      'playlist',
      where: 'is_default = ?',
      whereArgs: [0],
      orderBy: 'updated_at DESC',
    );
    _userPlaylists.value = rows
        .map(_rowToPlaylist)
        .whereType<Playlist>()
        .toList();
  }

  Future<void> _loadCustomTags() async {
    final rows = await _dbChecked.query('custom_tag');
    final customs = rows
        .map((r) {
          try {
            return PlaylistTag.fromJson(
              jsonDecode(r['payload'] as String) as Map<String, dynamic>,
            );
          } catch (_) {
            return null;
          }
        })
        .whereType<PlaylistTag>()
        .toList();
    _allTags.value = [..._defaultTagsCache, ...customs];
  }

  // ==================== getters ====================

  ValueListenable<List<Music>> get currentPlaylist => _currentPlaylist;
  ValueListenable<int?> get currentIndex => _currentIndex;
  ValueListenable<List<Music>> get playHistory => _playHistory;
  ValueListenable<List<Music>> get favorites => _favorites;
  ValueListenable<List<Playlist>> get userPlaylists => _userPlaylists;
  ValueListenable<List<PlaylistTag>> get allTags => _allTags;
  ValueListenable<Playlist?> get currentPlaylistDetail =>
      _currentPlaylistDetail;

  List<Music> get playHistorySnapshot => _playHistory.value;
  List<Music> get favoritesSnapshot => _favorites.value;
  List<Playlist> get userPlaylistsSnapshot => _userPlaylists.value;

  Music? get currentMusic {
    final idx = _currentIndex.value;
    if (idx == null || idx < 0 || idx >= _currentPlaylist.value.length) {
      return null;
    }
    return _currentPlaylist.value[idx];
  }

  int get playlistLength => _currentPlaylist.value.length;
  int? get currentIndexSync => _currentIndex.value;
  int get historyCount => _playHistory.value.length;
  int get favoritesCount => _favorites.value.length;
  int get userPlaylistsCount => _userPlaylists.value.length;

  bool isSystemPlaylist(String playlistId) =>
      DefaultPlaylists.getById(playlistId) != null;

  List<Playlist> get systemPlaylists => DefaultPlaylists.all;

  // ==================== current playlist ====================

  void setCurrentIndex(int index) {
    if (index >= 0 && index < _currentPlaylist.value.length) {
      _currentIndex.value = index;
    } else {
      _currentIndex.value = null;
    }
  }

  Future<void> addToPlaylist(Music music) =>
      _serializeAdd(() => _addUniqueToCurrentPlaylist([music]));

  Future<void> addAllToPlaylist(List<Music> musics) {
    if (musics.isEmpty) return Future<void>.value();
    return _serializeAdd(() => _addUniqueToCurrentPlaylist(musics));
  }

  Future<void> _addUniqueToCurrentPlaylist(List<Music> musics) async {
    final unique = List<Music>.of(_currentPlaylist.value);
    final fresh = <Music>[];
    final enriched = <Music>[];
    for (final m in musics) {
      final idx = _findQueueIndex(unique, m);
      if (idx == -1) {
        unique.add(m);
        fresh.add(m);
      } else if (unique[idx].cid.isEmpty && m.cid.isNotEmpty) {
        // 同一首歌的详情版本：只更新队列里那条，不再追加第二份。
        unique[idx] = m;
        enriched.add(m);
      }
    }
    if (fresh.isEmpty && enriched.isEmpty) return;

    final db = _dbChecked;
    await db.transaction((txn) async {
      for (final m in fresh) {
        await txn.insert('current_track', {
          'music_id': m.id,
          'cid': m.cid,
          'payload': jsonEncode(m.toJson()),
        });
      }
      for (final m in enriched) {
        await txn.rawUpdate(
          'UPDATE current_track SET cid = ?, payload = ? '
          'WHERE seq = ('
          '  SELECT MIN(seq) FROM current_track '
          "  WHERE music_id = ? AND (cid = '' OR cid IS NULL)"
          ')',
          [m.cid, jsonEncode(m.toJson()), m.id],
        );
      }
    });
    await _loadCurrentPlaylist();
  }

  Future<void> updateToPlaylist(Music music) async {
    final idx = _findMusicIndex(_currentPlaylist.value, music);
    if (idx != -1) {
      await _dbChecked.update(
        'current_track',
        {'payload': jsonEncode(music.toJson())},
        where: 'music_id = ? AND cid = ?',
        whereArgs: [music.id, music.cid],
      );
      final newList = List<Music>.from(_currentPlaylist.value);
      newList[idx] = music;
      _currentPlaylist.value = newList;
      return;
    }

    // cid 变化回退路径：调用方拿到的 music.cid 是新值，但 DB 中旧行 cid 还为空
    // （首次 ensureCid 之后）。按 (id, cid="") 找到旧行，原地更新 cid + payload，
    // seq 不动 → 列表顺序不变。
    final rows = await _dbChecked.query(
      'current_track',
      columns: ['seq'],
      where: 'music_id = ? AND (cid = ? OR cid IS NULL)',
      whereArgs: [music.id, ''],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await _dbChecked.update(
      'current_track',
      {'cid': music.cid, 'payload': jsonEncode(music.toJson())},
      where: 'seq = ?',
      whereArgs: [rows.first['seq'] as int],
    );
    final playlist = _currentPlaylist.value;
    for (var i = 0; i < playlist.length; i++) {
      if (playlist[i].id == music.id && playlist[i].cid.isEmpty) {
        final newList = List<Music>.from(playlist);
        newList[i] = music;
        _currentPlaylist.value = newList;
        return;
      }
    }
    await _loadCurrentPlaylist();
  }

  /// 从当前队列移除一首曲目。
  ///
  /// 只做数据与索引记账：删的是播放器里装载着的那首时，指针落到删除位置
  /// 上的后继（删到队尾环绕回队首），播放侧由调用方接续。
  Future<void> removeFromPlaylist(Music music) async {
    final list = _currentPlaylist.value;
    final removeIdx = _findQueueIndex(list, music);
    if (removeIdx == -1) return;
    final removed = list[removeIdx];

    // 同步从内存中移除，让 UI 在同一帧 rebuild（Dismissible 要求 onDismissed
    // 触发后父级立刻把 widget 从树中移除，否则会触发 "still in tree" 断言）
    final newList = List<Music>.from(list)..removeAt(removeIdx);
    _currentPlaylist.value = newList;

    final currentIdx = _currentIndex.value;
    if (currentIdx != null) {
      if (removeIdx == currentIdx) {
        // 指针落到删除位置上的后继曲目，删到队尾时按 next 的环绕语义回到队首。
        _currentIndex.value = newList.isEmpty
            ? null
            : removeIdx % newList.length;
      } else if (removeIdx < currentIdx) {
        _currentIndex.value = currentIdx - 1;
      }
    }

    await _dbChecked.delete(
      'current_track',
      where: 'music_id = ? AND cid = ?',
      whereArgs: [removed.id, removed.cid],
    );
    await _loadCurrentPlaylist();
  }

  Future<void> clearPlaylist() async {
    await _dbChecked.delete('current_track');
    _currentPlaylist.value = [];
    _currentIndex.value = null;
  }

  Future<void> insertToPlaylist(Music music, int index) async {
    if (index < 0 || index > _currentPlaylist.value.length) return;
    final list = List<Music>.from(_currentPlaylist.value);
    list.insert(index, music);
    await _rewriteCurrentPlaylistInOrder(list);
  }

  Future<void> moveInPlaylist(int from, int to) async {
    if (from == to) return;
    final list = _currentPlaylist.value;
    if (from < 0 || from >= list.length || to < 0 || to >= list.length) return;

    final currentIdx = _currentIndex.value;
    if (currentIdx != null) {
      if (from == currentIdx) {
        _currentIndex.value = to;
      } else if (from < currentIdx && to >= currentIdx) {
        _currentIndex.value = currentIdx - 1;
      } else if (from > currentIdx && to <= currentIdx) {
        _currentIndex.value = currentIdx + 1;
      }
    }

    final moved = List<Music>.from(list);
    final m = moved.removeAt(from);
    moved.insert(to, m);
    await _rewriteCurrentPlaylistInOrder(moved);
  }

  Future<void> _rewriteCurrentPlaylistInOrder(List<Music> musics) async {
    final unique = <Music>[];
    for (final music in musics) {
      if (!unique.any((m) => m.sameTrackAs(music))) {
        unique.add(music);
      }
    }
    if (unique.isEmpty) {
      await clearPlaylist();
      return;
    }
    final db = _dbChecked;
    await db.transaction((txn) async {
      await txn.delete('current_track');
      for (final m in unique) {
        await txn.insert('current_track', {
          'music_id': m.id,
          'cid': m.cid,
          'payload': jsonEncode(m.toJson()),
        });
      }
    });
    await _loadCurrentPlaylist();
  }

  int? getNextIndex(PlayMode playMode, {Random? random}) {
    final currentIdx = _currentIndex.value;
    final list = _currentPlaylist.value;
    if (currentIdx == null || list.isEmpty) return null;
    switch (playMode) {
      case PlayMode.sequential:
        return (currentIdx + 1) % list.length;
      case PlayMode.loop:
        return currentIdx;
      case PlayMode.shuffle:
        final rng = random ?? Random();
        var idx = rng.nextInt(list.length);
        while (idx == currentIdx && list.length > 1) {
          idx = rng.nextInt(list.length);
        }
        return idx;
    }
  }

  int? getPreviousIndex(PlayMode playMode, {Random? random}) {
    final currentIdx = _currentIndex.value;
    final list = _currentPlaylist.value;
    if (currentIdx == null || list.isEmpty) return null;
    switch (playMode) {
      case PlayMode.sequential:
        return (currentIdx - 1 + list.length) % list.length;
      case PlayMode.loop:
        return currentIdx;
      case PlayMode.shuffle:
        final rng = random ?? Random();
        var idx = rng.nextInt(list.length);
        while (idx == currentIdx && list.length > 1) {
          idx = rng.nextInt(list.length);
        }
        return idx;
    }
  }

  // ==================== play history ====================

  Future<void> addToPlayHistory(Music music) async {
    final db = _dbChecked;
    await db.transaction((txn) async {
      await txn.delete(
        'play_history',
        where: 'music_id = ? AND cid = ?',
        whereArgs: [music.id, music.cid],
      );
      final maxRow = await txn.rawQuery(
        'SELECT MAX(played_at) AS mx FROM play_history',
      );
      final mx = (maxRow.first['mx'] as int?) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      final playedAt = now > mx ? now : mx + 1;

      await txn.insert('play_history', {
        'music_id': music.id,
        'cid': music.cid,
        'payload': jsonEncode(music.toJson()),
        'played_at': playedAt,
      });

      final cutoffRow = await txn.rawQuery(
        'SELECT played_at FROM play_history '
        'ORDER BY played_at DESC LIMIT 1 OFFSET ?',
        [_maxHistorySize - 1],
      );
      if (cutoffRow.isNotEmpty) {
        final cutoff = cutoffRow.first['played_at'] as int;
        await txn.delete(
          'play_history',
          where: 'played_at < ?',
          whereArgs: [cutoff],
        );
      }
    });
    await _loadPlayHistory();
  }

  /// 从播放历史移除一首曲目。
  Future<void> removeFromPlayHistory(Music music) async {
    await _dbChecked.delete(
      'play_history',
      where: 'music_id = ? AND cid = ?',
      whereArgs: [music.id, music.cid],
    );
    final newList = List<Music>.from(_playHistory.value)
      ..removeWhere((m) => m.key == music.key);
    _playHistory.value = newList;
  }

  Future<void> clearPlayHistory() async {
    await _dbChecked.delete('play_history');
    _playHistory.value = [];
  }

  // ==================== favorites ====================

  bool isFavorite(Music music) {
    return _findMusicIndex(_favorites.value, music) != -1;
  }

  Future<bool> toggleFavorite(Music music) async {
    if (isFavorite(music)) {
      await removeFromFavorites(music);
      return false;
    } else {
      await addToFavorites(music);
      return true;
    }
  }

  Future<void> addToFavorites(Music music) => addAllToFavorites([music]);

  /// 批量收藏：整块插到收藏列表最前，保持 [musics] 的来源顺序。
  ///
  /// 与队列同一条判等规则（[Music.sameTrackAs]，空 cid 视为通配符）：同一首歌
  /// 带着「先收藏时没有 cid、后来补上」的两份进来时只留一份。
  Future<void> addAllToFavorites(List<Music> musics) async {
    if (musics.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;

    final fresh = <Music>[];
    for (final m in musics) {
      final favorited = m.copyWith(isFavorite: true);
      final at = fresh.indexWhere((e) => e.sameTrackAs(favorited));
      if (at == -1) {
        fresh.add(favorited);
      } else if (fresh[at].cid.isEmpty && favorited.cid.isNotEmpty) {
        // 同一批里先来的空 cid 版本被详细信息替换，位置不变。
        fresh[at] = favorited;
      }
    }
    if (fresh.isEmpty) return;

    // 收藏表里已经被这些曲目（按 sameTrackAs）占了的行，先删掉旧行再插新行：
    // (music_id, cid) 是主键，空 cid 与已回填 cid 会是两行。
    final superseded = _favorites.value
        .where((old) => fresh.any((m) => m.sameTrackAs(old)))
        .toList();

    await _dbChecked.transaction((txn) async {
      for (final old in superseded) {
        await txn.delete(
          'favorite',
          where: 'music_id = ? AND cid = ?',
          whereArgs: [old.id, old.cid],
        );
      }
      // added_at 必须严格大于表里已有的最大值：同毫秒内连收藏两首时，
      // 并列时间戳会让加载排序把先收藏的排到前面。
      final maxRow = await txn.rawQuery(
        'SELECT MAX(added_at) AS mx FROM favorite',
      );
      final mx = (maxRow.first['mx'] as int?) ?? 0;
      final base = now > mx ? now : mx + fresh.length;
      for (var i = 0; i < fresh.length; i++) {
        final m = fresh[i];
        await txn.insert('favorite', {
          'music_id': m.id,
          'cid': m.cid,
          'payload': jsonEncode(m.toJson()),
          // 同一批用递减时间戳：加载按 added_at DESC 排序时正好还原传入顺序。
          'added_at': base + fresh.length - i,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });

    final rest = _favorites.value.where(
      (m) => !fresh.any((added) => added.sameTrackAs(m)),
    );
    _favorites.value = [...fresh, ...rest];
    for (final m in fresh) {
      await _propagateFavoriteFlag(m, true);
    }
  }

  Future<void> removeFromFavorites(Music music) async {
    if (_findMusicIndex(_favorites.value, music) == -1) return;
    final unfavorited = music.copyWith(isFavorite: false);
    await _dbChecked.delete(
      'favorite',
      where: 'music_id = ? AND cid = ?',
      whereArgs: [music.id, music.cid],
    );
    final newFavs = List<Music>.from(_favorites.value)
      ..removeWhere((m) => m.key == music.key);
    _favorites.value = newFavs;
    await _propagateFavoriteFlag(unfavorited, false);
  }

  /// 把 `isFavorite` 标志同步到当前播放列表 / 播放历史的镜像和落盘行里，
  /// 与历史 `_updateFavoriteStatusInLists` 等价。
  Future<void> _propagateFavoriteFlag(Music updated, bool isFavorite) async {
    final list = _currentPlaylist.value;
    for (var i = 0; i < list.length; i++) {
      if (list[i].key == updated.key) {
        final newList = List<Music>.from(list);
        newList[i] = updated;
        _currentPlaylist.value = newList;
        await _replacePayload('current_track', updated);
        break;
      }
    }

    final history = _playHistory.value;
    for (var i = 0; i < history.length; i++) {
      if (history[i].key == updated.key) {
        final newHistory = List<Music>.from(history);
        newHistory[i] = updated;
        _playHistory.value = newHistory;
        await _replacePayload('play_history', updated);
        break;
      }
    }

    for (final playlist in _userPlaylists.value) {
      final rows = await _dbChecked.query(
        'playlist_song',
        where: 'playlist_id = ? AND music_id = ? AND cid = ?',
        whereArgs: [playlist.id, updated.id, updated.cid],
      );
      if (rows.isNotEmpty) {
        await _replacePayload(
          'playlist_song',
          updated,
          wherePlaylistId: playlist.id,
        );
      }
    }
  }

  // ==================== user playlists (CRUD) ====================

  Playlist? getPlaylistInfo(String playlistId) {
    try {
      return _userPlaylists.value.firstWhere((p) => p.id == playlistId);
    } catch (_) {
      return null;
    }
  }

  Future<Playlist?> getPlaylistDetail(String playlistId) async {
    if (isSystemPlaylist(playlistId)) {
      return _buildSystemPlaylistDetail(playlistId);
    }
    final info = getPlaylistInfo(playlistId);
    if (info == null) return null;
    final songs = await loadPlaylistSongs(playlistId);
    return info.copyWith(songs: songs, songCount: songs.length);
  }

  Future<Playlist?> getSystemPlaylistDetail(String playlistId) async {
    if (!isSystemPlaylist(playlistId)) return null;
    return _buildSystemPlaylistDetail(playlistId);
  }

  Future<Playlist?> _buildSystemPlaylistDetail(String playlistId) async {
    final sys = DefaultPlaylists.getById(playlistId);
    if (sys == null) return null;
    final songs = await getSystemPlaylistSongs(playlistId);
    return sys.copyWith(songs: songs, songCount: songs.length);
  }

  Future<List<Music>> getSystemPlaylistSongs(String playlistId) async {
    switch (playlistId) {
      case 'favorites':
        return _favorites.value;
      case 'history':
        return _playHistory.value;
      case 'recommended':
        return loadPlaylistSongs('recommended');
      default:
        return <Music>[];
    }
  }

  Future<Playlist> createPlaylist({
    required String name,
    String? description,
    List<String> tagIds = const [],
    PlaylistSource source = PlaylistSource.user,
  }) async {
    final now = DateTime.now();
    final playlist = Playlist(
      id: 'playlist_${now.millisecondsSinceEpoch}',
      name: name,
      description: description,
      tagIds: tagIds,
      source: source,
      createdAt: now,
      updatedAt: now,
    );
    await _dbChecked.insert('playlist', _playlistRow(playlist));
    await _loadUserPlaylists();
    return playlist;
  }

  Future<void> deletePlaylist(String playlistId) async {
    if (isSystemPlaylist(playlistId)) return;
    final db = _dbChecked;
    await db.transaction((txn) async {
      await txn.delete(
        'playlist_song',
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      );
      await txn.delete(
        'playlist',
        where: 'id = ? AND is_default = 0',
        whereArgs: [playlistId],
      );
    });
    await _loadUserPlaylists();
  }

  Future<void> renamePlaylist(String playlistId, String newName) async {
    await _updateUserPlaylist(playlistId, {
      'name': newName,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> updatePlaylistDescription(
    String playlistId,
    String? description,
  ) async {
    await _updateUserPlaylist(playlistId, {
      'description': description,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> _updateUserPlaylist(
    String playlistId,
    Map<String, Object?> patch,
  ) async {
    if (isSystemPlaylist(playlistId)) return;
    final count = await _dbChecked.update(
      'playlist',
      patch,
      where: 'id = ? AND is_default = 0',
      whereArgs: [playlistId],
    );
    if (count > 0) {
      await _loadUserPlaylists();
    }
  }

  Future<void> addTagToPlaylist(String playlistId, String tagId) async {
    final info = getPlaylistInfo(playlistId);
    if (info == null || info.tagIds.contains(tagId)) return;
    await _updateUserPlaylist(playlistId, {
      'tag_ids': jsonEncode([...info.tagIds, tagId]),
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> removeTagFromPlaylist(String playlistId, String tagId) async {
    final info = getPlaylistInfo(playlistId);
    if (info == null || !info.tagIds.contains(tagId)) return;
    await _updateUserPlaylist(playlistId, {
      'tag_ids': jsonEncode(info.tagIds.where((t) => t != tagId).toList()),
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  List<Playlist> filterPlaylistsByTag(String tagId) {
    return _userPlaylists.value.where((p) => p.tagIds.contains(tagId)).toList();
  }

  void setCurrentPlaylistDetail(Playlist? playlist) {
    _currentPlaylistDetail.value = playlist;
  }

  // ==================== playlist songs ====================

  Future<List<Music>> loadPlaylistSongs(String playlistId) async {
    final rows = await _dbChecked.query(
      'playlist_song',
      where: 'playlist_id = ?',
      whereArgs: [playlistId],
      orderBy: 'position ASC',
    );
    return rows
        .map((r) => _decodeMusic(r['payload'] as String))
        .whereType<Music>()
        .toList();
  }

  Future<bool> addSongsToPlaylist(
    String playlistId,
    List<Music> newSongs,
  ) async {
    if (newSongs.isEmpty) return false;
    if (isSystemPlaylist(playlistId) && playlistId != 'recommended') {
      return false;
    }

    final db = _dbChecked;
    var added = 0;
    var updatedRowCountOrCover = false;
    await db.transaction((txn) async {
      final existingRows = await txn.query(
        'playlist_song',
        columns: ['music_id', 'cid'],
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      );
      // 与队列 / 收藏同一条判等规则：空 cid 视为通配符；
      //已有空 cid 行被详细信息原地补全，不新增。
      final existing = <({String id, String cid})>[
        for (final r in existingRows)
          (id: r['music_id'] as String, cid: (r['cid'] as String?) ?? ''),
      ];
      final fresh = <Music>[];
      final enriched = <Music>[];
      for (final m in newSongs) {
        var existingIdx = existing.indexWhere(
          (e) => e.id == m.id && e.cid == m.cid,
        );
        if (existingIdx == -1) {
          existingIdx = existing.indexWhere(
            (e) => e.id == m.id && (e.cid.isEmpty || m.cid.isEmpty),
          );
        }
        if (existingIdx == -1) {
          fresh.add(m);
          existing.add((id: m.id, cid: m.cid));
          continue;
        }
        final matched = existing[existingIdx];
        if (matched.cid.isEmpty && m.cid.isNotEmpty) {
          existing[existingIdx] = (id: matched.id, cid: m.cid);
          enriched.add(m);
        }
      }
      if (fresh.isEmpty && enriched.isEmpty) return;

      // 封面跟原来那首（导入前 position 最靠前的一首）。
      var coverUrl = await _headCoverOf(txn, playlistId);

      // 新曲目整块插到最前：先给原有行让出位置，再按来源顺序写 0..n-1。
      // 这样单曲添加落在第一位，而批量导入（收藏夹同步、推荐刷新）仍保持来源顺序。
      if (fresh.isNotEmpty) {
        await txn.rawUpdate(
          'UPDATE playlist_song SET position = position + ? WHERE playlist_id = ?',
          [fresh.length, playlistId],
        );
        for (var i = 0; i < fresh.length; i++) {
          final m = fresh[i];
          await txn.insert('playlist_song', {
            'playlist_id': playlistId,
            'music_id': m.id,
            'cid': m.cid,
            'position': i,
            'payload': jsonEncode(m.toJson()),
            'added_at': DateTime.now().millisecondsSinceEpoch,
          });
          added += 1;
        }
      }

      for (final m in enriched) {
        await txn.rawUpdate(
          'UPDATE playlist_song SET cid = ?, payload = ? '
          'WHERE playlist_id = ? AND music_id = ? '
          "AND (cid = '' OR cid IS NULL)",
          [m.cid, jsonEncode(m.toJson()), playlistId, m.id],
        );
      }

      final changedSongs = <Music>[...fresh, ...enriched];
      if (changedSongs.isNotEmpty) {
        final count = await _countPlaylistSongs(txn, playlistId);

        if (!isSystemPlaylist(playlistId) &&
            (coverUrl == null || coverUrl.isEmpty)) {
          for (final m in changedSongs) {
            if (m.safeCoverUrl.isNotEmpty) {
              coverUrl = m.safeCoverUrl;
              break;
            }
          }
        }

        final update = <String, Object?>{
          'song_count': count,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        };
        if (coverUrl != null && coverUrl.isNotEmpty) {
          update['cover_url'] = coverUrl;
        }

        final updated = await txn.update(
          'playlist',
          update,
          where: 'id = ?',
          whereArgs: [playlistId],
        );
        if (updated > 0) updatedRowCountOrCover = true;
      }
    });

    if (updatedRowCountOrCover) {
      await _loadUserPlaylists();
    }
    return added > 0;
  }

  /// 歌单当前第一首曲目的封面（没有歌单封面时的兜底来源）。
  Future<String?> _headCoverOf(DatabaseExecutor txn, String playlistId) async {
    if (isSystemPlaylist(playlistId)) return null;
    final rows = await txn.query(
      'playlist_song',
      columns: ['payload'],
      where: 'playlist_id = ?',
      whereArgs: [playlistId],
      orderBy: 'position ASC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final m = _decodeMusic(rows.first['payload'] as String);
    return m?.safeCoverUrl;
  }

  Future<bool> addSongToUserPlaylist(String playlistId, Music music) async {
    return addSongsToPlaylist(playlistId, [music]);
  }

  Future<void> removeSongsFromPlaylist(
    String playlistId,
    List<Music> songsToRemove,
  ) async {
    if (isSystemPlaylist(playlistId) && playlistId != 'recommended') return;
    final db = _dbChecked;
    var touchedPlaylistRow = false;
    await db.transaction((txn) async {
      for (final m in songsToRemove) {
        if (m.cid.isEmpty) {
          // 优先删掉同曲目下空 cid 的行；没有这样的行时再按通配语义兜底，
          // 避免删除同一视频其它已回填 cid 的分P。
          final deleted = await txn.delete(
            'playlist_song',
            where:
                'playlist_id = ? AND music_id = ? '
                "AND (cid = '' OR cid IS NULL)",
            whereArgs: [playlistId, m.id],
          );
          if (deleted == 0) {
            await txn.delete(
              'playlist_song',
              where: 'playlist_id = ? AND music_id = ?',
              whereArgs: [playlistId, m.id],
            );
          }
        } else {
          await txn.delete(
            'playlist_song',
            where:
                'playlist_id = ? AND music_id = ? '
                "AND (cid = ? OR cid IS NULL OR cid = '')",
            whereArgs: [playlistId, m.id, m.cid],
          );
        }
      }
      final count = await _countPlaylistSongs(txn, playlistId);
      final updated = await txn.update(
        'playlist',
        {
          'song_count': count,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [playlistId],
      );
      if (updated > 0) touchedPlaylistRow = true;
    });
    if (touchedPlaylistRow) {
      await _loadUserPlaylists();
    }
  }

  /// 把 CRDT 合并 / 强制推送后的快照写回本地真实歌单表。
  ///
  /// 支持全部持久化歌单：
  /// - 用户歌单：写 `playlist` + `playlist_song`；默认只更新已存在的歌单，
  ///   [createIfMissing] 为 true 时按同一 id 创建（首次拉取对端歌单 / force
  ///   push 自动追踪新歌单）；
  /// - `favorites`：写 `favorite`（`added_at` 降序即列表顺序）；
  /// - `history`：写 `play_history`（`played_at` 降序即列表顺序）；
  /// - `recommended`：写 `playlist_song`（`position` 升序）。
  ///
  /// 返回是否实际写入；未允许创建且用户歌单不存在时返回 false。
  Future<bool> applySyncedPlaylistSnapshot({
    required String playlistId,
    required String name,
    String? description,
    required List<Music> songs,
    bool createIfMissing = false,
  }) async {
    if (playlistId == 'queue') {
      throw ArgumentError.value(playlistId, 'playlistId', '播放队列不支持私有同步');
    }
    final db = _dbChecked;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (isSystemPlaylist(playlistId)) {
      switch (playlistId) {
        case 'favorites':
          await db.transaction((txn) async {
            await txn.delete('favorite');
            for (var i = 0; i < songs.length; i++) {
              final m = songs[i].copyWith(isFavorite: true);
              await txn.insert('favorite', {
                'music_id': m.id,
                'cid': m.cid,
                'payload': jsonEncode(m.toJson()),
                // 读取侧按 added_at DESC 排序；用递减时间戳保持快照顺序，
                // 且最大值不超过当前时间，后续新收藏仍然会排到最前。
                'added_at': nowMs - i,
              });
            }
          });
          await _loadFavorites();
          return true;
        case 'history':
          await db.transaction((txn) async {
            await txn.delete('play_history');
            for (var i = 0; i < songs.length; i++) {
              final m = songs[i];
              await txn.insert('play_history', {
                'music_id': m.id,
                'cid': m.cid,
                'payload': jsonEncode(m.toJson()),
                'played_at': nowMs - i,
              });
            }
          });
          await _loadPlayHistory();
          return true;
        case 'recommended':
          await db.transaction(
            (txn) =>
                _replacePlaylistSongsRows(txn, 'recommended', songs, nowMs),
          );
          return true;
      }
    }

    final coverUrl = songs.isNotEmpty ? songs.first.safeCoverUrl : null;
    final totalSeconds = songs.fold<int>(
      0,
      (sum, m) =>
          sum +
          (m.duration?.inSeconds ??
              m.currentPage?.durationValue.inSeconds ??
              0),
    );

    final applied = await db.transaction<bool>((txn) async {
      final existingRows = await txn.query(
        'playlist',
        where: 'id = ? AND COALESCE(is_default, 0) = 0',
        whereArgs: [playlistId],
        limit: 1,
      );
      if (existingRows.isEmpty) {
        if (!createIfMissing) return false;
        await txn.insert('playlist', {
          'id': playlistId,
          'name': name,
          'description': description,
          'cover_url': coverUrl,
          'song_count': songs.length,
          'total_duration_sec': totalSeconds,
          'tag_ids': '[]',
          'source': PlaylistSource.user.name,
          'play_count': 0,
          'created_at': nowMs,
          'updated_at': nowMs,
          'last_played_at': null,
          'is_default': 0,
          'created_by': null,
        });
      } else {
        final old = _rowToPlaylist(existingRows.first);
        if (old == null) return false;
        await txn.update(
          'playlist',
          {
            'name': name,
            'description': description,
            'cover_url': coverUrl ?? old.coverUrl,
            'song_count': songs.length,
            'total_duration_sec': totalSeconds,
            'updated_at': nowMs,
          },
          where: 'id = ? AND COALESCE(is_default, 0) = 0',
          whereArgs: [playlistId],
        );
      }
      await txn.delete(
        'playlist_song',
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      );
      for (var i = 0; i < songs.length; i++) {
        final m = songs[i];
        await txn.insert('playlist_song', {
          'playlist_id': playlistId,
          'music_id': m.id,
          'cid': m.cid,
          'position': i,
          'payload': jsonEncode(m.toJson()),
          'added_at': nowMs - i,
          'added_from': 'lan_sync',
        });
      }
      return true;
    });
    if (applied) await _loadUserPlaylists();
    return applied;
  }

  Future<void> _replacePlaylistSongsRows(
    DatabaseExecutor txn,
    String playlistId,
    List<Music> songs,
    int nowMs,
  ) async {
    await txn.delete(
      'playlist_song',
      where: 'playlist_id = ?',
      whereArgs: [playlistId],
    );
    for (var i = 0; i < songs.length; i++) {
      final m = songs[i];
      await txn.insert('playlist_song', {
        'playlist_id': playlistId,
        'music_id': m.id,
        'cid': m.cid,
        'position': i,
        'payload': jsonEncode(m.toJson()),
        'added_at': nowMs - i,
        'added_from': 'lan_sync',
      });
    }
  }

  /// 用传入歌曲列表的首项封面做歌单封面（仅当现有封面为空时使用）。
  /// 兼容旧 `updatePlaylistCover` 行为。
  Future<void> updatePlaylistCover(String playlistId, List<Music> songs) async {
    if (isSystemPlaylist(playlistId)) return;
    if (songs.isEmpty) return;
    final coverUrl = songs.first.safeCoverUrl;
    if (coverUrl.isEmpty) return;
    final info = getPlaylistInfo(playlistId);
    if (info == null) return;
    if ((info.coverUrl ?? '').isNotEmpty && info.coverUrl == coverUrl) {
      return;
    }
    await _updateUserPlaylist(playlistId, {
      'cover_url': coverUrl,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  // ==================== tags ====================

  Map<TagCategory, List<PlaylistTag>> getTagsByCategory() {
    final tags = _allTags.value;
    return {
      for (final c in TagCategory.values)
        c: tags.where((t) => t.category == c).toList(),
    };
  }

  PlaylistTag? getTagById(String tagId) {
    try {
      return _allTags.value.firstWhere((t) => t.id == tagId);
    } catch (_) {
      return null;
    }
  }

  Future<PlaylistTag> createCustomTag({
    required String name,
    required String nameCn,
    int colorValue = 0xFF636E72,
  }) async {
    final now = DateTime.now();
    final tag = PlaylistTag(
      id: 'custom_${now.millisecondsSinceEpoch}',
      name: name,
      nameCn: nameCn,
      category: TagCategory.custom,
      colorValue: colorValue,
      isSystem: false,
    );
    await _dbChecked.insert('custom_tag', {
      'id': tag.id,
      'payload': jsonEncode(tag.toJson()),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    _allTags.value = [..._allTags.value, tag];
    return tag;
  }

  // ==================== watch helpers (compat) ====================

  ValueListenable<List<Music>> watchPlayHistory() => _playHistory;
  ValueListenable<List<Music>> watchFavorites() => _favorites;
  ValueListenable<List<Playlist>> watchUserPlaylists() => _userPlaylists;
  ValueListenable<List<PlaylistTag>> watchTags() => _allTags;

  // ==================== export / import / clear ====================

  /// 备份导出: 返回与旧 `data_migration_page.dart` 兼容的 key 字符串 map。
  ///
  /// 除历史 / 收藏 / 歌单外，还带上当前播放队列、自定义标签和 kv 表。
  Future<Map<String, String?>> exportForBackup() async {
    final db = _dbChecked;
    final result = <String, String?>{};

    result['current_queue'] = _encodeMusicList(_currentPlaylist.value);
    result['play_history'] = _encodeMusicList(_playHistory.value);
    result['favorites'] = _encodeMusicList(_favorites.value);
    result['custom_tags'] = jsonEncode(
      _allTags.value
          .where((tag) => !tag.isSystem)
          .map((tag) => tag.toJson())
          .toList(),
    );

    final kvRows = await db.query('kv');
    result['kv'] = jsonEncode({
      for (final row in kvRows)
        if (row['k'] is String && row['v'] is String)
          row['k'] as String: row['v'] as String,
    });

    final playlistRows = await db.query('playlist');
    final playlistObjects = <Map<String, dynamic>>[];
    for (final row in playlistRows) {
      final p = _rowToPlaylist(row);
      if (p == null) continue;
      final json = p.toJson();
      playlistObjects.add(json);
      final id = p.id;
      result['playlist_info_$id'] = jsonEncode(json);
      final songs = await loadPlaylistSongs(id);
      result['playlist_songs_$id'] = _encodeMusicList(songs);
    }
    result['user_playlists_enhanced'] = jsonEncode(playlistObjects);
    result['user_playlists'] = jsonEncode(
      playlistObjects.map((j) => j['id']).toList(),
    );

    return result;
  }

  /// 备份导入: 接受 `data_migration_page.dart` 旧格式的 map。
  Future<void> importFromBackup(Map<String, dynamic> data) async {
    final db = _dbChecked;
    await db.transaction((txn) async {
      await txn.delete('current_track');
      await txn.delete('play_history');
      await txn.delete('favorite');
      await txn.delete('playlist_song');
      await txn.delete('playlist');
      await txn.delete('custom_tag');

      Future<void> insertMusicList(
        Object? raw,
        String table, {
        required bool withPlayedAt,
      }) async {
        if (raw is! String) return;
        try {
          final list = jsonDecode(raw) as List;
          var i = 0;
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final entry in list) {
            try {
              final m = Music.fromJson(entry as Map<String, dynamic>);
              final row = <String, Object?>{
                'music_id': m.id,
                'cid': m.cid,
                'payload': jsonEncode(m.toJson()),
              };
              if (withPlayedAt) {
                row['played_at'] = now - i++;
              } else if (table == 'favorite') {
                // 备份里的收藏是「最新在前」的展示顺序，导入要还原它：
                // added_at 递减，加载时按 DESC 排回来还是原样。
                row['added_at'] = now - i++;
              }
              await txn.insert(
                table,
                row,
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            } catch (_) {}
          }
        } catch (_) {}
      }

      await insertMusicList(
        data['current_queue'],
        'current_track',
        withPlayedAt: false,
      );
      await insertMusicList(
        data['play_history'],
        'play_history',
        withPlayedAt: true,
      );
      await insertMusicList(data['favorites'], 'favorite', withPlayedAt: false);

      final rawTags = data['custom_tags'];
      if (rawTags is String) {
        try {
          final tags = jsonDecode(rawTags);
          if (tags is List) {
            for (final entry in tags) {
              try {
                final tag = PlaylistTag.fromJson(
                  (entry as Map).cast<String, dynamic>(),
                );
                if (tag.isSystem) continue;
                await txn.insert('custom_tag', {
                  'id': tag.id,
                  'payload': jsonEncode(tag.toJson()),
                }, conflictAlgorithm: ConflictAlgorithm.replace);
              } catch (_) {}
            }
          }
        } catch (_) {}
      }

      // kv 表是新增的备份内容；旧备份里没有这一项时保留本机数据，
      // 避免导入旧文件顺手清掉口味画像。
      final rawKv = data['kv'];
      Object? kv = rawKv;
      if (rawKv is String) {
        try {
          kv = jsonDecode(rawKv);
        } catch (_) {
          kv = null;
        }
      }
      if (kv is Map) {
        await txn.delete('kv');
        for (final entry in kv.entries) {
          if (entry.key is String && entry.value is String) {
            await txn.insert('kv', {
              'k': entry.key,
              'v': entry.value,
            }, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        }
      }

      final playlistEntries = <Map<String, dynamic>>[];
      if (data['user_playlists_enhanced'] is String) {
        try {
          final list = jsonDecode(data['user_playlists_enhanced']) as List;
          for (final entry in list) {
            if (entry is Map<String, dynamic>) playlistEntries.add(entry);
          }
        } catch (_) {}
      }
      data.forEach((key, value) {
        if (key.startsWith('playlist_info_') && value is String) {
          try {
            final j = jsonDecode(value) as Map<String, dynamic>;
            final id = key.substring('playlist_info_'.length);
            j['id'] ??= id;
            if (!playlistEntries.any((e) => e['id'] == id)) {
              playlistEntries.add(j);
            }
          } catch (_) {}
        }
      });

      for (final raw in playlistEntries) {
        try {
          final p = Playlist.fromJson(raw);
          await txn.insert(
            'playlist',
            _playlistRow(p),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (_) {}
      }

      final songPlaylistIds = <String>{};
      for (final key in data.keys) {
        if (!key.startsWith('playlist_songs_')) continue;
        if (data[key] is! String) continue;
        final id = key.substring('playlist_songs_'.length);
        try {
          final list = jsonDecode(data[key] as String);
          if (list is! List) continue;
          songPlaylistIds.add(id);
          var pos = 0;
          for (final entry in list) {
            try {
              final m = Music.fromJson(entry as Map<String, dynamic>);
              await txn.insert('playlist_song', {
                'playlist_id': id,
                'music_id': m.id,
                'cid': m.cid,
                'position': pos++,
                'payload': jsonEncode(m.toJson()),
                'added_at': DateTime.now().millisecondsSinceEpoch,
              }, conflictAlgorithm: ConflictAlgorithm.ignore);
            } catch (_) {}
          }
        } catch (_) {}
      }

      // 一律按实际写入的行数重算 song_count。
      for (final id in songPlaylistIds) {
        final count = await _countPlaylistSongs(txn, id);
        await txn.update(
          'playlist',
          {'song_count': count},
          where: 'id = ?',
          whereArgs: [id],
        );
      }
    });

    await _loadAll();
  }

  /// 清除所有列表数据。Settings/cookies/login 不在范围内。
  Future<void> clearAllUserData() async {
    final db = _dbChecked;
    await db.transaction((txn) async {
      await txn.delete('current_track');
      await txn.delete('play_history');
      await txn.delete('favorite');
      await txn.delete('playlist_song');
      await txn.delete('playlist');
      await txn.delete('custom_tag');
      await txn.delete('kv');
    });
    await _loadAll();
  }

  Future<void> dispose() async {
    // sqflite 数据库由 AppDatabase 单例持有, 此处不需要关闭
  }
}
