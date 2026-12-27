import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/features/playlist/widgets/playlist_hero.dart';
import 'package:bilimusic/features/playlist/widgets/playlist_song_list.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';

/// 歌单页共享骨架：歌单头 + 曲目卡。
///
/// 横竖屏只差 Hero 方向与左右边距；横屏通栏，边距由壳层给。
class PlaylistContent extends ConsumerWidget {
  const PlaylistContent({
    super.key,
    required this.isLandscape,
    required this.songs,
    required this.isLiked,
    required this.onSongTap,
    required this.onToggleLike,
    required this.onPlayAll,
    required this.onShufflePlay,
    required this.onAddToPlaylist,
    this.onSaveAsPlaylist,
    required this.onInsertPlaylist,
    required this.onExportEntries,
    required this.onImportEntries,
    required this.onOfflineCacheAll,
    this.onLanSync,
    this.playlistId,
    this.currentPlaylist,
    this.onRemoveSong,
    this.onRemoveMany,
    required this.onCacheMany,
    this.canImportEntries = true,
  });

  final bool isLandscape;
  final String? playlistId;
  final List<Music> songs;
  final Playlist? currentPlaylist;
  final bool isLiked;
  final Function(Music) onSongTap;
  final VoidCallback onToggleLike;
  final VoidCallback onPlayAll;
  final VoidCallback onShufflePlay;
  final VoidCallback onAddToPlaylist;

  /// 仅临时曲目列表（多P视频等）提供：把当前列表另存成新歌单。
  final VoidCallback? onSaveAsPlaylist;

  /// 把当前列表插入到一个已有本地歌单。
  final VoidCallback onInsertPlaylist;
  final VoidCallback onExportEntries;
  final VoidCallback onImportEntries;
  final VoidCallback onOfflineCacheAll;
  final VoidCallback? onLanSync;
  final Function(Music)? onRemoveSong;
  final Future<bool> Function(List<Music>)? onRemoveMany;

  /// 多选后批量缓存选中曲目：与歌单是否可编辑无关，任何曲目表都能用。
  final Future<void> Function(List<Music>) onCacheMany;
  final bool canImportEntries;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final horizontal = isLandscape ? BmTokens.contentInset : BmTokens.pageInset;
    final playlist = currentPlaylist ?? _fallbackPlaylist();

    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontal,
            isLandscape ? 0 : BmTokens.s3,
            horizontal,
            0,
          ),
          sliver: SliverToBoxAdapter(
            child: PlaylistHero(
              playlist: playlist,
              songs: songs,
              isLandscape: isLandscape,
              isLiked: isLiked,
              onPlayAll: onPlayAll,
              onShufflePlay: onShufflePlay,
              onToggleLike: onToggleLike,
              onAddToPlaylist: onAddToPlaylist,
              onSaveAsPlaylist: onSaveAsPlaylist,
              onInsertPlaylist: onInsertPlaylist,
              onExportEntries: onExportEntries,
              onImportEntries: onImportEntries,
              onOfflineCacheAll: onOfflineCacheAll,
              onLanSync: onLanSync,
              canImportEntries: canImportEntries,
            ),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: BmTokens.s4)),
        // 曲目数据已在内存里给全，曲目表按滚动视口懒构建，不截断行数。
        PlaylistSongList(
          songs: songs,
          currentPlayingMusic: ref.watch(currentMusicProvider),
          onSongTap: onSongTap,
          isEditable: playlistId != null,
          onRemove: playlistId != null ? onRemoveSong : null,
          onRemoveMany: playlistId != null ? onRemoveMany : null,
          onCacheMany: onCacheMany,
          isLandscape: isLandscape,
          horizontalInset: horizontal,
        ),
        SliverToBoxAdapter(
          child: SizedBox(height: isLandscape ? 0 : BmTokens.s6),
        ),
        // 给竖屏浮动的迷你播放器 / Dock 让位；横屏该值即底部安全区。
        SliverToBoxAdapter(
          child: SizedBox(height: MediaQuery.paddingOf(context).bottom),
        ),
      ],
    );
  }

  /// 未拿到歌单详情时的兜底（搜索结果等临时列表）。
  Playlist _fallbackPlaylist() {
    final now = DateTime.now();
    return Playlist(id: 'temp', name: '播放列表', createdAt: now, updatedAt: now);
  }
}
