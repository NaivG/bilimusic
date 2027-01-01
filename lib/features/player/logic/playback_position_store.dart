import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:bilimusic/core/storage/database.dart';

/// 退出时落盘的播放状态。
///
/// 只记录「当前队列位置 + 曲目身份 + 播放进度」；队列本身仍由
/// `PlaylistService` 的 `current_track` 表持久化。恢复时先按 index
/// 命中，队列顺序变了则退回到按 `(bvid, cid)` 查找。
@immutable
class PlaybackPositionSnapshot {
  const PlaybackPositionSnapshot({
    required this.musicId,
    required this.cid,
    required this.index,
    required this.position,
    required this.duration,
  });

  /// 曲目 bvid。
  final String musicId;

  /// 分 P cid（可能为空，匹配时视作通配）。
  final String cid;

  /// 在播放队列中的下标。
  final int index;

  /// 已播放到的位置。
  final Duration position;

  /// 记录时的曲目总时长；用于 UI 在未装载音源前展示进度。
  final Duration duration;

  bool matchesMusicIdAndCid(String id, String musicCid) =>
      musicId == id && (cid.isEmpty || musicCid.isEmpty || cid == musicCid);

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'version': 1,
      'music_id': musicId,
      'cid': cid,
      'index': index,
      'position_ms': position.inMilliseconds,
      'duration_ms': duration.inMilliseconds,
    };
  }

  static PlaybackPositionSnapshot? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, dynamic>();
    final musicId = map['music_id'];
    final cid = map['cid'];
    final index = map['index'];
    final positionMs = map['position_ms'];
    final durationMs = map['duration_ms'];
    if (musicId is! String || musicId.isEmpty) return null;
    if (index is! int || index < 0) return null;
    if (positionMs is! int || positionMs < 0) return null;
    if (cid is! String) return null;
    if (durationMs is! int || durationMs < 0) return null;
    return PlaybackPositionSnapshot(
      musicId: musicId,
      cid: cid,
      index: index,
      position: Duration(milliseconds: positionMs),
      duration: Duration(milliseconds: durationMs),
    );
  }
}

/// 播放位置快照的持久化层。
///
/// 落在 `AppDatabase` 的 `kv` 表里。
/// 清空使用空串覆盖，`load` 把空串当作没有快照。
class PlaybackPositionStore {
  PlaybackPositionStore({
    Future<String?> Function(String key)? kvGet,
    Future<void> Function(String key, String value)? kvSet,
  }) : _kvGet = kvGet ?? AppDatabase.instance.kvGet,
       _kvSet = kvSet ?? AppDatabase.instance.kvSet;

  static const String storageKey = 'playback_position_v1';

  final Future<String?> Function(String key) _kvGet;
  final Future<void> Function(String key, String value) _kvSet;

  Future<PlaybackPositionSnapshot?> load() async {
    final raw = await _kvGet(storageKey);
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      return PlaybackPositionSnapshot.fromJson(jsonDecode(raw));
    } catch (error) {
      debugPrint('[PlaybackPositionStore] 解析播放位置快照失败: $error');
      return null;
    }
  }

  Future<void> save(PlaybackPositionSnapshot snapshot) =>
      _kvSet(storageKey, jsonEncode(snapshot.toJson()));

  Future<void> clear() => _kvSet(storageKey, '');
}
