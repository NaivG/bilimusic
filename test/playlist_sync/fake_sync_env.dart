import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/features/lan_sync/services/device_identity.dart';
import 'package:bilimusic/features/lan_sync/services/sync_protocol.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_backend.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_store.dart';

/// 纯内存的单设备歌单后端，支持用户歌单与系统歌单（favorites/history/recommended）。
class FakePlaylistBackend implements PlaylistSyncBackend {
  FakePlaylistBackend({Set<String>? systemIds})
    : systemIds = systemIds ?? const {'favorites', 'history', 'recommended'};

  final Set<String> systemIds;
  final Map<String, Playlist> _entries = {};
  final ValueNotifier<List<Playlist>> _userPlaylists = ValueNotifier(const []);

  int applyCount = 0;
  bool failApply = false;

  /// 测试钩子：在物化读取旧歌单之前触发，可用来模拟「检查通过后歌单被删」竞态。
  void Function()? beforeApply;

  @override
  Future<void> initialize() async {}

  @override
  ValueListenable<List<Playlist>> get userPlaylists => _userPlaylists;

  @override
  bool isSystemPlaylist(String playlistId) => systemIds.contains(playlistId);

  @override
  Playlist? getPlaylistInfo(String playlistId) {
    final playlist = _entries[playlistId];
    if (playlist == null || isSystemPlaylist(playlistId)) return null;
    return playlist.copyWith(songCount: playlist.songs.length);
  }

  @override
  Future<Playlist?> getPlaylistDetail(String playlistId) async {
    final playlist = _entries[playlistId];
    if (playlist == null) return null;
    return playlist.copyWith(
      songs: List.of(playlist.songs),
      songCount: playlist.songs.length,
    );
  }

  @override
  Future<bool> applySyncedPlaylistSnapshot({
    required String playlistId,
    required String name,
    String? description,
    required List<Music> songs,
    bool createIfMissing = false,
  }) async {
    if (failApply) throw StateError('injected apply failure');
    final hook = beforeApply;
    beforeApply = null;
    hook?.call();
    final old = _entries[playlistId];
    if (old == null && !createIfMissing) return false;
    applyCount++;
    final system = isSystemPlaylist(playlistId);
    final now = DateTime.now();
    final base =
        old ??
        Playlist(
          id: playlistId,
          name: system ? name : name,
          description: description,
          source: system ? PlaylistSource.system : PlaylistSource.user,
          createdAt: now,
          updatedAt: now,
          isDefault: system,
        );
    _entries[playlistId] = Playlist(
      id: playlistId,
      name: system ? base.name : name,
      description: system ? base.description : description,
      coverUrl: songs.isNotEmpty ? songs.first.safeCoverUrl : base.coverUrl,
      songCount: songs.length,
      totalDuration: songs.fold(
        Duration.zero,
        (sum, m) => sum + (m.duration ?? Duration.zero),
      ),
      tagIds: base.tagIds,
      source: system ? PlaylistSource.system : PlaylistSource.user,
      createdAt: base.createdAt,
      updatedAt: now,
      isDefault: system,
    )..songs = List.of(songs);
    _notify();
    return true;
  }

  @override
  Future<void> deletePlaylist(String playlistId) async {
    if (isSystemPlaylist(playlistId)) return;
    _entries.remove(playlistId);
    _notify();
  }

  void putPlaylist({
    required String id,
    required String name,
    String? description,
    List<Music> songs = const [],
    bool? system,
  }) {
    final now = DateTime(2026, 1, 1);
    final isSystem = system ?? isSystemPlaylist(id);
    _entries[id] = Playlist(
      id: id,
      name: name,
      description: description,
      songCount: songs.length,
      totalDuration: songs.fold(
        Duration.zero,
        (sum, m) => sum + (m.duration ?? Duration.zero),
      ),
      source: isSystem ? PlaylistSource.system : PlaylistSource.user,
      createdAt: now,
      updatedAt: now,
      isDefault: isSystem,
    )..songs = List.of(songs);
    _notify();
  }

  void setSongs(String playlistId, List<Music> songs) {
    final old = _entries[playlistId]!;
    old.songs = List.of(songs);
    _entries[playlistId] = old.copyWith(songCount: songs.length);
    _notify();
  }

  void setMeta(String playlistId, {String? name, String? description}) {
    final old = _entries[playlistId]!;
    _entries[playlistId] = Playlist(
      id: old.id,
      name: name ?? old.name,
      description: description ?? old.description,
      coverUrl: old.coverUrl,
      songCount: old.songs.length,
      totalDuration: old.totalDuration,
      tagIds: old.tagIds,
      source: old.source,
      createdAt: old.createdAt,
      updatedAt: DateTime(2026, 1, 2),
      isDefault: old.isDefault,
    )..songs = List.of(old.songs);
    _notify();
  }

  void deleteUserPlaylist(String playlistId) {
    _entries.remove(playlistId);
    _notify();
  }

  List<String> songsOf(String playlistId) => [
    for (final m in _entries[playlistId]?.songs ?? const <Music>[]) m.key,
  ];

  void _notify() {
    _userPlaylists.value = [
      for (final p in _entries.values)
        if (!isSystemPlaylist(p.id)) p.copyWith(songCount: p.songs.length),
    ];
  }
}

/// 通过 SharedPreferences mock 创建不同设备身份；已加载的 identity 不会互相覆盖。
Future<DeviceIdentity> testIdentity(String id) async {
  SharedPreferences.setMockInitialValues({
    'lan_device_id': id,
    'lan_device_name': id,
  });
  final identity = DeviceIdentity();
  await identity.load();
  return identity;
}

/// 内存局域网：消息经过真实的 [SyncProtocol] 编解码后异步投递。
class FakeSyncNetwork {
  final Map<String, PlaylistSyncService> _nodes = {};
  final Set<String> _edges = {};
  final Set<String> dropMessages = {};

  void addNode(String id, PlaylistSyncService service, {bool connect = true}) {
    _nodes[id] = service;
    service.attachTransport(
      send: (peerId, message) => _send(id, peerId, message),
      peerIds: () => peersOf(id),
    );
    for (final other in _nodes.keys) {
      if (other != id && connect) link(id, other);
    }
  }

  void link(String a, String b) {
    _edges.add(_edge(a, b));
  }

  void unlink(String a, String b) {
    _edges.remove(_edge(a, b));
  }

  bool isLinked(String a, String b) => _edges.contains(_edge(a, b));

  List<String> peersOf(String id) => [
    for (final other in _nodes.keys)
      if (other != id && isLinked(id, other)) other,
  ];

  static String _edge(String a, String b) {
    final list = [a, b]..sort();
    return '${list[0]}|${list[1]}';
  }

  bool _send(String from, String to, SyncMessage message) {
    if (from == to || !_nodes.containsKey(to) || !isLinked(from, to)) {
      return false;
    }
    final tagged = '$from->$to:${message.runtimeType}';
    if (dropMessages.any((pattern) => tagged.contains(pattern))) return true;

    // 模拟网络：完整 encode/decode 一帧，并异步送达。
    final (decoded, _) = SyncProtocol.tryDecode(SyncProtocol.encode(message));
    scheduleMicrotask(() {
      if (!isLinked(from, to)) return;
      _nodes[to]?.handleMessage(from, decoded!);
    });
    return true;
  }
}

/// 一条测试设备：内存歌单后端 + 同步服务 + 独立持久化存储。
class FakeDevice {
  FakeDevice({
    required this.id,
    required this.backend,
    required this.identity,
    required this.store,
    required this.service,
  });

  final String id;
  final FakePlaylistBackend backend;
  final DeviceIdentity identity;
  final MemoryPlaylistSyncStore store;
  final PlaylistSyncService service;

  /// 模拟应用重启：沿用同一份持久化 store 与歌单后端，新建同步服务。
  Future<FakeDevice> restart({FakeSyncNetwork? network}) async {
    final next = await buildFakeDevice(id: id, backend: backend, store: store);
    network?.addNode(id, next.service);
    return next;
  }
}

Future<FakeDevice> buildFakeDevice({
  required String id,
  FakePlaylistBackend? backend,
  MemoryPlaylistSyncStore? store,
  Duration requestTimeout = const Duration(milliseconds: 300),
  Duration pushTimeout = const Duration(milliseconds: 300),
}) async {
  final identity = await testIdentity(id);
  final actualBackend = backend ?? FakePlaylistBackend();
  final actualStore = store ?? MemoryPlaylistSyncStore();
  final service = PlaylistSyncService(
    playlists: actualBackend,
    identity: identity,
    store: actualStore,
    requestTimeout: requestTimeout,
    pushTimeout: pushTimeout,
  );
  await service.initialize();
  return FakeDevice(
    id: id,
    backend: actualBackend,
    identity: identity,
    store: actualStore,
    service: service,
  );
}
