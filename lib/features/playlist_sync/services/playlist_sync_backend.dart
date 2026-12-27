import 'package:flutter/foundation.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';

/// 同步服务需要的歌单读写面。
///
/// 生产环境由 [PlaylistServiceSyncBackend] 包住 [PlaylistService]；
/// 测试可以注入纯内存实现，驱动多台「设备」端到端跑通 ops 交换与强推。
abstract interface class PlaylistSyncBackend {
  Future<void> initialize();

  ValueListenable<List<Playlist>> get userPlaylists;

  bool isSystemPlaylist(String playlistId);

  Playlist? getPlaylistInfo(String playlistId);

  Future<Playlist?> getPlaylistDetail(String playlistId);

  /// 删除本地用户歌单（系统歌单忽略）。用于追踪不对称冲突选择「丢弃本机」。
  Future<void> deletePlaylist(String playlistId);

  /// 把同步快照物化到本地歌单。
  ///
  /// [createIfMissing] 为 true 时，本机不存在的用户歌单会按同一 id 创建
  /// （首次拉取对端歌单 / force push 自动追踪新歌单）；为 false 时只更新
  /// 已存在的歌单，不存在返回 false。
  Future<bool> applySyncedPlaylistSnapshot({
    required String playlistId,
    required String name,
    String? description,
    required List<Music> songs,
    bool createIfMissing = false,
  });
}

/// [PlaylistSyncBackend] 的生产实现：全部委托给唯一的歌单数据源。
class PlaylistServiceSyncBackend implements PlaylistSyncBackend {
  PlaylistServiceSyncBackend(this.service);

  final PlaylistService service;

  @override
  Future<void> initialize() => service.initialize();

  @override
  ValueListenable<List<Playlist>> get userPlaylists => service.userPlaylists;

  @override
  bool isSystemPlaylist(String playlistId) =>
      service.isSystemPlaylist(playlistId);

  @override
  Playlist? getPlaylistInfo(String playlistId) =>
      service.getPlaylistInfo(playlistId);

  @override
  Future<Playlist?> getPlaylistDetail(String playlistId) =>
      service.getPlaylistDetail(playlistId);

  @override
  Future<bool> applySyncedPlaylistSnapshot({
    required String playlistId,
    required String name,
    String? description,
    required List<Music> songs,
    bool createIfMissing = false,
  }) {
    return service.applySyncedPlaylistSnapshot(
      playlistId: playlistId,
      name: name,
      description: description,
      songs: songs,
      createIfMissing: createIfMissing,
    );
  }

  @override
  Future<void> deletePlaylist(String playlistId) =>
      service.deletePlaylist(playlistId);
}
