import 'package:flutter/material.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:bilimusic/domain/detail_background_style.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/now_playing/album_section.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_scope.dart';
import 'package:bilimusic/features/player/now_playing/long_audio_landscape_column.dart';
import 'package:bilimusic/features/player/now_playing/now_playing_playlist_panel.dart';
import 'package:bilimusic/features/lan_sync/lan_sync_providers.dart';
import 'package:bilimusic/features/lyrics/widgets/lyric_section.dart';
import 'package:bilimusic/features/lyrics/lyric_source.dart';
import 'package:bilimusic/domain/music.dart' as model;
import 'package:bilimusic/app/shells/navigation_providers.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/player/widgets/long_audio_bookmark_manager.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart'
    show currentIndexProvider, currentPlaylistProvider;
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/features/player/widgets/sleep_timer_sheet.dart';
import 'package:bilimusic/features/lan_sync/ui/sync_panel.dart';
import 'package:bilimusic/shared/utils/dialog_helpers.dart';
import 'package:bilimusic/shared/utils/responsive.dart';
import 'package:bilimusic/shared/utils/share_helpers.dart';
import 'package:bilimusic/shared/ui/stage/bm_stage_backdrop.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/widgets/window_drag_area.dart';
import 'package:bilimusic/app/app_providers.dart';

/// 横屏详情页 —— 纯视图：左侧专辑区 + 右侧歌词面板（Apple Music 左右分栏布局）。
/// 状态与业务回调由 [DetailPage] 宿主下发，与 Portrait/Square 同一套 props 模式。
class LandscapeDetailPage extends ConsumerWidget {
  final model.Music music;
  final Duration? duration;
  final bool isPlaying;
  final bool isFavorite;
  final List<LyricSource> lyricSources;
  final String? selectedLyricId;
  final LyricController? lyricController;
  final bool isLoadingLyrics;
  final Color? dominantColor;
  final IconData playModeIcon;

  /// 专辑封面节点的 key。
  final GlobalKey? coverKey;
  final VoidCallback onToggleFavorite;
  final VoidCallback onShare;
  final VoidCallback onTogglePlay;
  final VoidCallback onPlaylist;

  /// 当前播放列表是否在右栏展开（替换歌词 / 长音频区）。
  final bool showPlaylist;

  /// 关闭右栏播放列表回到原内容；不传时退回 [onPlaylist]。
  final VoidCallback? onClosePlaylist;

  final Function(String) onLoadLyric;
  final Function(Duration) onSeek;
  final VoidCallback onTogglePlayMode;

  const LandscapeDetailPage({
    super.key,
    required this.music,
    required this.duration,
    required this.isPlaying,
    required this.isFavorite,
    required this.lyricSources,
    required this.selectedLyricId,
    required this.lyricController,
    required this.isLoadingLyrics,
    required this.dominantColor,
    required this.playModeIcon,
    this.coverKey,
    required this.onToggleFavorite,
    required this.onShare,
    required this.onTogglePlay,
    required this.onPlaylist,
    this.showPlaylist = false,
    this.onClosePlaylist,
    required this.onLoadLyric,
    required this.onSeek,
    required this.onTogglePlayMode,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final leftRatio = LandscapeBreakpoints.getLeftSectionRatio(context);
    final backgroundStyle = ref.watch(
      settingsProvider.select(
        (settings) =>
            DetailBackgroundStyle.fromString(settings.detailBackgroundStyle),
      ),
    );
    final longAudio = isLongAudioDuration(duration ?? music.duration);

    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      body: Stack(
        children: [
          Positioned.fill(
            child: BmStageBackdrop(
              coverUrl: music.coverUrl,
              dominantColor: dominantColor,
              fallbackColor: Theme.of(context).colorScheme.primary,
              style: backgroundStyle,
              cacheManager: imageCacheManager,
            ),
          ),
          Column(
            children: [
              _buildAppBar(context, ref),
              Expanded(
                child: Row(
                  children: [
                    SizedBox(
                      width: MediaQuery.of(context).size.width * leftRatio,
                      child: longAudio
                          ? _buildLongAudioLeftColumn(context, ref)
                          : _buildAlbumColumn(context, ref),
                    ),
                    Expanded(
                      child: NowPlayingPlaylistSwitcher(
                        showPlaylist: showPlaylist,
                        // 播放列表展开期间歌词 / 长音频右栏不挂载、不构建。
                        panel: NowPlayingPlaylistPanel(
                          onClose: onClosePlaylist ?? onPlaylist,
                          safeTop: false,
                          safeLeft: false,
                        ),
                        child: longAudio
                            ? _buildLongAudioRightColumn(context, ref)
                            : _buildLyricsColumn(context),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 普通歌曲：左栏专辑区（含自己的进度条），右栏歌词。
  Widget _buildAlbumColumn(BuildContext context, WidgetRef ref) {
    final expansion = DetailExpansionScope.maybeOf(context);
    return AlbumSection(
      coverUrl: music.coverUrl,
      title: music.title,
      artist: music.artist.displayName,
      album: music.album,
      duration: duration ?? Duration.zero,
      dominantColor: dominantColor,
      isFavorite: isFavorite,
      trackId: music.key,
      coverKey: coverKey,
      coverOpacity: (expansion?.coverHidden ?? false) ? 0 : 1,
      animateIn: !(expansion?.active ?? false),
      onFavoritePressed: onToggleFavorite,
      onSharePressed: onShare,
      isPlaying: isPlaying,
      playModeIcon: playModeIcon,
      onPlayPause: onTogglePlay,
      onPrevious: () =>
          ref.read(playbackCommandsProvider.notifier).playPrevious(),
      onNext: () => ref.read(playbackCommandsProvider.notifier).playNext(),
      onPlayModeToggle: onTogglePlayMode,
      onPlaylist: onPlaylist,
      playlistActive: showPlaylist,
    );
  }

  /// 长音频左栏：封面 / 标题 / 5 键 / 音量。
  ///
  /// 除了拿掉进度块，其余完全复用 [AlbumSection]。
  Widget _buildLongAudioLeftColumn(BuildContext context, WidgetRef ref) {
    final expansion = DetailExpansionScope.maybeOf(context);
    return Column(
      children: [
        Expanded(
          child: AlbumSection(
            coverUrl: music.coverUrl,
            title: music.title,
            artist: music.artist.displayName,
            album: music.album,
            duration: duration ?? Duration.zero,
            dominantColor: dominantColor,
            isFavorite: isFavorite,
            trackId: music.key,
            coverKey: coverKey,
            coverOpacity: (expansion?.coverHidden ?? false) ? 0 : 1,
            animateIn: !(expansion?.active ?? false),
            longAudio: true,
            showSeekBlock: false,
            onFavoritePressed: onToggleFavorite,
            onSharePressed: onShare,
            isPlaying: isPlaying,
            playModeIcon: playModeIcon,
            onPlayPause: onTogglePlay,
            onPrevious: () =>
                ref.read(playbackCommandsProvider.notifier).playPrevious(),
            onNext: () =>
                ref.read(playbackCommandsProvider.notifier).playNext(),
            onPlayModeToggle: onTogglePlayMode,
            onPlaylist: onPlaylist,
            playlistActive: showPlaylist,
          ),
        ),
      ],
    );
  }

  Widget _buildLongAudioRightColumn(BuildContext context, WidgetRef ref) {
    final playlist = ref.watch(currentPlaylistProvider);
    final index = ref.watch(currentIndexProvider);
    return Padding(
      padding: EdgeInsets.only(
        right: LandscapeBreakpoints.getHorizontalPadding(context),
        left: BmTokens.s2,
      ),
      child: LongAudioLandscapeColumn(
        music: music,
        duration: duration ?? Duration.zero,
        qualityBadge: null,
        onSeek: onSeek,
        onOpenQueue: onPlaylist,
        nextUp: nextUpTracks(playlist, index),
        queueLength: playlist.length,
      ),
    );
  }

  Widget _buildLyricsColumn(BuildContext context) {
    return LyricSection(
      title: music.title,
      artist: music.artist.displayName,
      album: music.album,
      lyricController: lyricController,
      lyricSources: lyricSources,
      selectedLyricId: selectedLyricId,
      isLoadingLyrics: isLoadingLyrics,
      showHeader: false,
      onLyricSourceChanged: onLoadLyric,
      onLyricTap: onSeek,
    );
  }

  Widget _buildAppBar(BuildContext context, WidgetRef ref) {
    // 详情页隐藏了外壳标题栏（见 LandscapeShell._showShellChrome），窗口又是
    // 无边框模式，所以这条自绘标题栏必须自带拖动区，否则详情页整页拖不动窗口。
    return WindowDragArea(
      child: SafeArea(
        bottom: false,
        child: Container(
          height: 56,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              IconButton(
                icon: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.3),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.keyboard_arrow_down,
                    color: Colors.white,
                    size: 24,
                  ),
                ),
                onPressed: () => ref
                    .read(shellNavigationProvider.notifier)
                    .maybePop(context),
              ),
              const Spacer(),
              Text(
                '正在播放',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.9),
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const Spacer(),
              Builder(
                builder: (anchorContext) => IconButton(
                  icon: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.3),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.more_horiz,
                      color: Colors.white,
                      size: 20,
                    ),
                  ),
                  onPressed: () => _showOptionsMenu(anchorContext, ref),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showOptionsMenu(BuildContext anchorContext, WidgetRef ref) {
    final longAudio = isLongAudioDuration(duration ?? music.duration);
    showOptionsMenu(
      anchorContext,
      actions: [
        SheetAction(
          icon: isFavorite ? Icons.favorite : Icons.favorite_border,
          iconColor: isFavorite ? Colors.red : null,
          label: isFavorite ? '取消收藏' : '收藏',
          onTap: onToggleFavorite,
        ),
        SheetAction(icon: Icons.share, label: '分享', onTap: onShare),
        if (music.id.isNotEmpty)
          SheetAction(
            icon: Icons.open_in_new,
            label: '打开原网页',
            onTap: () => openOriginalPage(music),
          ),
        syncPanelSheetAction(
          anchorContext,
          onlinePeers: ref.read(connectedPeersProvider).length,
        ),
        SheetAction(
          icon: Icons.timer_outlined,
          // 实时文案：倒计时进行中随剩余时间刷新。
          labelListenable: ref.read(sleepTimerServiceProvider).menuLabel,
          onTap: () => showSleepTimerDialog(anchorContext),
        ),
        if (longAudio)
          SheetAction(
            icon: Icons.bookmarks_outlined,
            iconColor: BmColors.markerGold,
            label: '标记管理',
            onTap: () =>
                showLongAudioBookmarkManager(anchorContext, onSeek: onSeek),
          ),
        SheetAction(
          icon: Icons.info_outline,
          label: '歌曲信息',
          onTap: () => _showSongInfo(anchorContext),
        ),
      ],
    );
  }

  void _showSongInfo(BuildContext context) {
    showSongInfoDialog(
      context,
      title: music.title,
      artist: music.artist.displayName,
      album: music.album,
      duration: duration ?? Duration.zero,
    );
  }
}
