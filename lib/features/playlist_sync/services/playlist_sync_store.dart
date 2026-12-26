import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/features/playlist_sync/models/playlist_op.dart';

/// 持久化到本地的歌单同步状态：启用的歌单 id + 每个歌单的 op 日志。
///
/// 不保存歌单内容本身，只保存 CRDT 日志与同步开关；启动后按需重放日志即可恢复因果上下文。
class PlaylistSyncStoredState {
  final List<String> enabledPlaylistIds;
  final Map<String, List<PlaylistOp>> opsByPlaylist;

  const PlaylistSyncStoredState({
    this.enabledPlaylistIds = const [],
    this.opsByPlaylist = const {},
  });

  bool get isEmpty => enabledPlaylistIds.isEmpty && opsByPlaylist.isEmpty;

  Map<String, dynamic> toJson() => {
    'v': 1,
    'enabled': enabledPlaylistIds,
    'replicas': {
      for (final entry in opsByPlaylist.entries)
        entry.key: [for (final op in entry.value) op.toJson()],
    },
  };

  factory PlaylistSyncStoredState.fromJson(Map<String, dynamic> json) {
    final enabled = <String>[];
    final rawEnabled = json['enabled'];
    if (rawEnabled is List) {
      for (final value in rawEnabled) {
        if (value is String && value.isNotEmpty && !enabled.contains(value)) {
          enabled.add(value);
        }
      }
    }

    final replicas = <String, List<PlaylistOp>>{};
    final rawReplicas = json['replicas'];
    if (rawReplicas is Map) {
      for (final entry in rawReplicas.entries) {
        final playlistId = entry.key.toString();
        final rawOps = entry.value;
        if (playlistId.isEmpty || rawOps is! List) continue;
        final ops = <PlaylistOp>[];
        for (final rawOp in rawOps) {
          if (rawOp is! Map) continue;
          try {
            ops.add(PlaylistOp.fromJson(Map<String, dynamic>.from(rawOp)));
          } catch (_) {
            // 单条损坏的 op 丢弃，不影响其他歌单日志加载。
          }
        }
        if (ops.isNotEmpty) replicas[playlistId] = ops;
      }
    }
    return PlaylistSyncStoredState(
      enabledPlaylistIds: enabled,
      opsByPlaylist: replicas,
    );
  }
}

abstract interface class PlaylistSyncStore {
  Future<PlaylistSyncStoredState> load();
  Future<void> save(PlaylistSyncStoredState state);
}

/// 默认实现：单独存一个 SharedPreferences 键。
///
/// 不放进数据库 `kv` 表：`exportForBackup` 会整表导出 kv，op 日志体积大且
/// 带因果上下文，不适合混进用户备份。
class SharedPreferencesPlaylistSyncStore implements PlaylistSyncStore {
  static const String prefsKey = 'playlist_sync_crdt_v1';

  const SharedPreferencesPlaylistSyncStore();

  @override
  Future<PlaylistSyncStoredState> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefsKey);
    if (raw == null || raw.isEmpty) return const PlaylistSyncStoredState();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const PlaylistSyncStoredState();
      return PlaylistSyncStoredState.fromJson(
        Map<String, dynamic>.from(decoded),
      );
    } catch (_) {
      return const PlaylistSyncStoredState();
    }
  }

  @override
  Future<void> save(PlaylistSyncStoredState state) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefsKey, jsonEncode(state.toJson()));
  }
}

/// 测试或临时场景使用的内存实现。
class MemoryPlaylistSyncStore implements PlaylistSyncStore {
  PlaylistSyncStoredState _state;

  MemoryPlaylistSyncStore([
    PlaylistSyncStoredState initial = const PlaylistSyncStoredState(),
  ]) : _state = initial;

  @override
  Future<PlaylistSyncStoredState> load() async => _state;

  @override
  Future<void> save(PlaylistSyncStoredState state) async {
    _state = state;
  }
}
