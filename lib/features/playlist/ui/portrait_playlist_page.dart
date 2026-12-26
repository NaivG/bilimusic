import 'package:flutter/material.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/playlist.dart';
import 'package:bilimusic/features/playlist/ui/playlist_content.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/widgets/auto_appbar.dart';

/// 竖屏歌单页：顶栏 + 共享歌单骨架。
class PortraitPlaylistPage extends StatelessWidget {
  final String? playlistId;
  final List<Music> songs;
  final Playlist? currentPlaylist;
  final bool isLiked;
  final Function(Music) onSongTap;
  final Function(Music)? onRemoveSong;
  final Future<bool> Function(List<Music>)? onRemoveMany;
  final Future<void> Function(List<Music>) onCacheMany;
  final VoidCallback onPlayAll;
  final VoidCallback onShufflePlay;
  final VoidCallback onToggleLike;
  final VoidCallback onAddToPlaylist;
  final VoidCallback? onSaveAsPlaylist;
  final VoidCallback onInsertPlaylist;
  final VoidCallback onExportEntries;
  final VoidCallback onImportEntries;
  final VoidCallback onOfflineCacheAll;
  final VoidCallback? onLanSync;
  final bool canImportEntries;

  const PortraitPlaylistPage({
    super.key,
    this.playlistId,
    required this.songs,
    this.currentPlaylist,
    this.isLiked = false,
    required this.onSongTap,
    this.onRemoveSong,
    this.onRemoveMany,
    required this.onCacheMany,
    required this.onPlayAll,
    required this.onShufflePlay,
    required this.onToggleLike,
    required this.onAddToPlaylist,
    this.onSaveAsPlaylist,
    required this.onInsertPlaylist,
    required this.onExportEntries,
    required this.onImportEntries,
    required this.onOfflineCacheAll,
    this.onLanSync,
    this.canImportEntries = true,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 透出壳层背景。
      backgroundColor: context.bmColors.bg.withValues(alpha: 0),
      appBar: AutoAppBar.generateAppBar(context: context, title: '歌单详情'),
      body: PlaylistContent(
        isLandscape: false,
        playlistId: playlistId,
        songs: songs,
        currentPlaylist: currentPlaylist,
        isLiked: isLiked,
        onSongTap: onSongTap,
        onRemoveSong: onRemoveSong,
        onRemoveMany: onRemoveMany,
        onCacheMany: onCacheMany,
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
    );
  }
}
