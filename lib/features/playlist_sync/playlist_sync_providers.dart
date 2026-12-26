import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/lan_sync_mode.dart';
import 'package:bilimusic/domain/peer_device.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/features/lan_sync/lan_sync_providers.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/playlist_sync/services/playlist_sync_service.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';

final _playlistSyncServiceProvider = playlistSyncServiceProvider;

/// 可加入私有同步的歌单条目（系统歌单 + 用户歌单）。
class SyncablePlaylistEntry {
  final String id;
  final String name;
  final bool isSystem;

  const SyncablePlaylistEntry({
    required this.id,
    required this.name,
    required this.isSystem,
  });
}

/// 当前可加入同步的全部歌单（我喜欢 / 最近播放 / 每日推荐 + 用户歌单）。
///
/// 播放队列与临时列表不在其中。
final syncablePlaylistsProvider = Provider<List<SyncablePlaylistEntry>>((ref) {
  final userPlaylists = ref.watch(userPlaylistsProvider);
  return [
    for (final p in DefaultPlaylists.all)
      SyncablePlaylistEntry(id: p.id, name: p.displayName, isSystem: true),
    for (final p in userPlaylists)
      SyncablePlaylistEntry(id: p.id, name: p.displayName, isSystem: false),
  ];
});

/// 把 [PlaylistSyncService] 的 ChangeNotifier 桥接成 Riverpod 状态。
///
/// 歌单页 watch 它来感知「其他端 force push 改写了本地歌单」并静默重载。
class PlaylistSyncRevisionNotifier extends Notifier<int> {
  @override
  int build() {
    final svc = ref.read(_playlistSyncServiceProvider);
    svc.addListener(_onChanged);
    ref.onDispose(() => svc.removeListener(_onChanged));
    return svc.revision;
  }

  void _onChanged() {
    state = ref.read(_playlistSyncServiceProvider).revision;
  }
}

final playlistSyncRevisionProvider =
    NotifierProvider<PlaylistSyncRevisionNotifier, int>(
      PlaylistSyncRevisionNotifier.new,
    );

/// 某个歌单当前是否已加入私有同步。
final playlistSyncEnabledProvider = Provider.family<bool, String>((
  ref,
  playlistId,
) {
  ref.watch(playlistSyncRevisionProvider);
  return ref.watch(_playlistSyncServiceProvider).isEnabled(playlistId);
});

/// 可参与私有歌单同步的在线对端：本地处于私有模式，且对端已配对、在线、私有。
final syncablePrivatePeersProvider = Provider<List<PeerDevice>>((ref) {
  final mode = LanSyncMode.fromString(ref.watch(settingsProvider).lanSyncMode);
  if (!mode.acceptsPrivate) return const [];
  final peers = ref.watch(connectedPeersProvider);
  return peers
      .where((p) => p.isConnected && p.isPaired && p.mode.acceptsPrivate)
      .toList();
});
