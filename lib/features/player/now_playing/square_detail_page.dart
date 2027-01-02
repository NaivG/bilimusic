import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/shared/widgets/auto_appbar.dart';
import 'package:bilimusic/features/lyrics/widgets/lyric_section.dart';
import 'package:bilimusic/features/lyrics/lyric_source.dart';
import 'package:bilimusic/domain/bili_image.dart';
import 'package:bilimusic/domain/detail_background_style.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/domain/music.dart' as model;
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/features/player/now_playing/detail_expansion_scope.dart';
import 'package:bilimusic/features/player/now_playing/now_playing_playlist_panel.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/player/widgets/long_audio_bookmark_manager.dart';
import 'package:bilimusic/features/player/widgets/long_audio_bookmark_sheet.dart';
import 'package:bilimusic/features/player/widgets/long_audio_timeline.dart';
import 'package:bilimusic/features/player/widgets/sleep_timer_sheet.dart';
import 'package:bilimusic/features/lan_sync/lan_sync_providers.dart';
import 'package:bilimusic/features/lan_sync/ui/sync_panel.dart';
import 'package:bilimusic/features/roam/roam_providers.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/shared/ui/overlay/bm_toast.dart';
import 'package:bilimusic/shared/ui/stage/bm_stage_backdrop.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/utils/animations.dart';
import 'package:bilimusic/shared/utils/dialog_helpers.dart';
import 'package:bilimusic/shared/utils/formatters.dart';
import 'package:bilimusic/shared/utils/responsive.dart';
import 'package:bilimusic/shared/utils/share_helpers.dart';

/// 方屏详情页（手表/折叠外屏/近正方形 PiP）
/// 顶部：横向封面 + 信息（miniplayer 风格）
/// 中部：进度条
/// 底部：主控按钮
class SquareDetailPage extends ConsumerWidget {
  final model.Music music;
  final Duration position;
  final Duration? duration;
  final bool isPlaying;
  final bool isFavorite;
  final bool showLyrics;
  final List<LyricSource> lyricSources;
  final String? selectedLyricId;
  final LyricController? lyricController;
  final bool isLoadingLyrics;
  final Color? dominantColor;
  final IconData playModeIcon;

  /// 封面节点的 key 锚点。
  final GlobalKey? coverKey;
  final VoidCallback onToggleFavorite;
  final VoidCallback onShare;
  final VoidCallback onTogglePlay;
  final VoidCallback onToggleShowLyrics;
  final Function(String) onLoadLyric;
  final Function(Duration) onSeek;
  final VoidCallback onTogglePlayMode;

  /// 打开播放队列（方屏长音频的第三个 mini 键用它）。
  final VoidCallback? onPlaylist;

  /// 当前播放列表是否展开（替换专辑 / 歌词 / 长音频视图）。
  final bool showPlaylist;

  /// 关闭播放列表回到原视图；不传时退回 [onPlaylist]。
  final VoidCallback? onClosePlaylist;

  const SquareDetailPage({
    super.key,
    required this.music,
    required this.position,
    required this.duration,
    required this.isPlaying,
    required this.isFavorite,
    required this.showLyrics,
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
    required this.onToggleShowLyrics,
    required this.onLoadLyric,
    required this.onSeek,
    required this.onTogglePlayMode,
    this.onPlaylist,
    this.showPlaylist = false,
    this.onClosePlaylist,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backgroundStyle = ref.watch(
      settingsProvider.select(
        (settings) =>
            DetailBackgroundStyle.fromString(settings.detailBackgroundStyle),
      ),
    );
    final longAudio = isLongAudioDuration(duration ?? music.duration);
    final lyricsOnly = showLyrics && !longAudio;

    // 歌词页与专辑页共用同一层 Scaffold + Switcher：播放列表展开 / 收回时
    // 歌词区也能走同一段卷轴过渡，不会因为切换 Scaffold 把退场动画丢掉。
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: _buildAppBar(context, ref),
      body: Stack(
        children: [
          Positioned.fill(child: _buildBackground(context, backgroundStyle)),
          Positioned.fill(
            child: NowPlayingPlaylistSwitcher(
              showPlaylist: showPlaylist,
              panel: _buildPlaylistView(context),
              child: lyricsOnly
                  ? _buildLyricsContent(context)
                  : SafeArea(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final outerPadding =
                              SquareBreakpoints.getOuterPadding(context);
                          return Padding(
                            padding: EdgeInsets.all(outerPadding),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _buildHeaderRow(context),
                                SizedBox(height: outerPadding),
                                if (longAudio)
                                  _buildLongAudioBlock(
                                    context,
                                    ref,
                                    outerPadding,
                                  )
                                else ...[
                                  _buildProgressBar(context),
                                  SizedBox(height: outerPadding),
                                  _buildMainControls(context, ref),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// 方屏长音频：一条时间轴 + −30 / 播放 / +30 + 标记 / 定时 / 队列。
  ///
  /// 表盘不需要第二列：只留「我在哪」和三个能立刻按的键（设计稿 S1）。
  Widget _buildLongAudioBlock(BuildContext context, WidgetRef ref, double gap) {
    final bookmarks = ref.watch(
      longAudioProvider.select((s) => s.bookmarks.length),
    );
    final mainSize = SquareBreakpoints.getMainPlayButtonSize(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LongAudioTimeline(
          duration: duration ?? Duration.zero,
          onSeek: onSeek,
          compact: true,
          readoutFontSize: 30,
          showRuler: true,
          // 方屏的 ±30 与播放键在同一行（表盘空间只够一行），
          // 所以关掉读数行两端的胶囊，避免两套 ±30。
          showNudge: false,
        ),
        SizedBox(height: gap),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _Nudge(
              label: '−30s',
              onTap: () {
                final target = ref.read(positionProvider) - kLongAudioNudge;
                onSeek(target < Duration.zero ? Duration.zero : target);
              },
            ),
            SizedBox(width: gap),
            _MainPlayButton(
              isPlaying: isPlaying,
              size: mainSize,
              iconSize: mainSize * 0.55,
              onTap: onTogglePlay,
            ),
            SizedBox(width: gap),
            _Nudge(
              label: '+30s',
              onTap: () {
                final total = duration ?? Duration.zero;
                var target = ref.read(positionProvider) + kLongAudioNudge;
                if (target > total) target = total;
                onSeek(target);
              },
            ),
          ],
        ),
        SizedBox(height: gap * 0.5),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _MiniAction(
              icon: Icons.bookmark_rounded,
              active: bookmarks > 0,
              onTap: () => _bookmarkNow(context, ref),
              onLongPress: () => _bookmarkWithNote(context, ref),
            ),
            SizedBox(width: gap),
            _MiniAction(
              icon: Icons.timer_outlined,
              onTap: () => showSleepTimerSheet(context),
            ),
            SizedBox(width: gap),
            _MiniAction(
              icon: Icons.queue_music_rounded,
              onTap: () => _showPlaylist(context, ref),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _bookmarkNow(BuildContext context, WidgetRef ref) async {
    final at = await addBookmarkAtCurrentPosition(
      ref,
      position: ref.read(positionProvider),
    );
    if (at == null || !context.mounted) return;
    showBmToast(context, '已标记 ${formatDuration(at)}');
  }

  Future<void> _bookmarkWithNote(BuildContext context, WidgetRef ref) async {
    final position = ref.read(positionProvider);
    final total = duration ?? Duration.zero;
    final note = await showLongAudioBookmarkSheet(
      context,
      at: position,
      title: music.title,
      remaining: total - position,
    );
    if (note == null) return;
    await ref
        .read(longAudioProvider.notifier)
        .addBookmark(position, note: note);
    if (context.mounted) {
      showBmToast(context, '已标记 ${formatDuration(position)}');
    }
  }

  void _showPlaylist(BuildContext context, WidgetRef ref) {
    onPlaylist?.call();
  }

  PreferredSizeWidget _buildAppBar(BuildContext context, WidgetRef ref) {
    return AutoAppBar(
      backgroundColor: Colors.transparent,
      elevation: 0,
      // body 始终延伸到工具栏后方（歌词页也共用这层定位），关掉滚动染色
      // 才能让透明栏下的封面背景不被切出一条底色。
      scrolledUnderElevation: 0,
      toolbarHeight: 48,
      leading: IconButton(
        padding: EdgeInsets.zero,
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
        onPressed: () => ShellPageManager.instance.pop(),
      ),
      actions: [
        IconButton(
          padding: EdgeInsets.zero,
          icon: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.3),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.more_horiz, color: Colors.white, size: 22),
          ),
          onPressed: () => _showOptionsSheet(context, ref),
        ),
        const SizedBox(width: 8),
      ],
    );
  }

  Widget _buildBackground(BuildContext context, DetailBackgroundStyle style) {
    return BmStageBackdrop(
      coverUrl: music.coverUrl,
      dominantColor: dominantColor,
      fallbackColor: Theme.of(context).colorScheme.primary,
      style: style,
      cacheManager: imageCacheManager,
    );
  }

  Widget _buildHeaderRow(BuildContext context) {
    final coverSize = SquareBreakpoints.getCoverSize(context);
    final placeholderIconSize = coverSize * 0.4;
    final coverHidden =
        DetailExpansionScope.maybeOf(context)?.coverHidden ?? false;
    return Row(
      children: [
        KeyedSubtree(
          key: coverKey,
          child: Opacity(
            opacity: coverHidden ? 0 : 1,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox(
                width: coverSize,
                height: coverSize,
                child: music.coverUrl.isNotEmpty
                    ? CachedNetworkImage(
                        imageUrl: biliSquareUrl(music.coverUrl, 640),
                        memCacheWidth: 640,
                        fit: BoxFit.cover,
                        placeholder: (context, url) =>
                            Container(color: Colors.grey[800]),
                        errorWidget: (context, url, error) => Container(
                          color: Colors.grey[800],
                          child: Icon(
                            Icons.music_note,
                            color: Colors.white,
                            size: placeholderIconSize,
                          ),
                        ),
                      )
                    : Container(
                        color: Colors.grey[800],
                        child: Icon(
                          Icons.music_note,
                          color: Colors.white,
                          size: placeholderIconSize,
                        ),
                      ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                music.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.3,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                music.artist.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.75),
                  fontSize: 14,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildProgressBar(BuildContext context) {
    final progress = duration != null && duration!.inSeconds > 0
        ? position.inSeconds / duration!.inSeconds
        : 0.0;

    return Column(
      children: [
        SliderTheme(
          data: SliderThemeData(
            trackHeight: 5,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
            activeTrackColor: Colors.white,
            inactiveTrackColor: Colors.white.withValues(alpha: 0.3),
            thumbColor: Colors.white,
            overlayColor: Colors.white.withValues(alpha: 0.2),
          ),
          child: Slider(
            value: progress.clamp(0.0, 1.0),
            onChanged: (value) {
              if (duration != null) {
                onSeek(
                  Duration(seconds: (value * duration!.inSeconds).toInt()),
                );
              }
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                formatDuration(position),
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.7),
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
              Text(
                formatDuration(duration ?? Duration.zero),
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.7),
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMainControls(BuildContext context, WidgetRef ref) {
    final mainSize = SquareBreakpoints.getMainPlayButtonSize(context);
    final sideSize = SquareBreakpoints.getSideButtonSize(context);
    final sideIconSize = sideSize * 0.55;
    final mainIconSize = mainSize * 0.55;
    final commands = ref.read(playbackCommandsProvider.notifier);

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        _SideButton(
          icon: Icons.skip_previous_rounded,
          size: sideSize,
          iconSize: sideIconSize,
          onTap: () => commands.playPrevious(),
        ),
        _MainPlayButton(
          isPlaying: isPlaying,
          size: mainSize,
          iconSize: mainIconSize,
          onTap: onTogglePlay,
        ),
        _SideButton(
          icon: Icons.skip_next_rounded,
          size: sideSize,
          iconSize: sideIconSize,
          onTap: () => commands.playNext(),
        ),
      ],
    );
  }

  /// 当前播放列表：替换 AppBar 以下的整块内容区，AppBar 与背景保持原样。
  /// 进入 / 退出由 [NowPlayingPlaylistSwitcher] 做卷轴展开与收回。
  Widget _buildPlaylistView(BuildContext context) {
    final appBarHeight = MediaQuery.paddingOf(context).top + 48;
    return Padding(
      padding: EdgeInsets.only(top: appBarHeight),
      child: NowPlayingPlaylistPanel(
        onClose: onClosePlaylist ?? onPlaylist ?? () {},
        safeTop: false,
        safeLeft: true,
        safeBottom: false,
      ),
    );
  }

  /// 方屏歌词内容：保留原先「AppBar 之下」的占位。
  ///
  /// 现在整页 body 延伸到 AppBar 后面（播放列表要占满表盘），这里补回工具栏
  /// 高度，歌词排版与旧版从 AppBar 下方开始完全一致。
  Widget _buildLyricsContent(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 48),
      child: LyricSection(
        lyricController: lyricController,
        lyricSources: lyricSources,
        selectedLyricId: selectedLyricId,
        isLoadingLyrics: isLoadingLyrics,
        onLyricSourceChanged: onLoadLyric,
        onLyricTap: onSeek,
      ),
    );
  }

  void _showOptionsSheet(BuildContext context, WidgetRef ref) {
    final longAudio = isLongAudioDuration(duration ?? music.duration);
    // 漫游中播放模式固定，按钮语义随宿主回调改为「漫游设置」快捷入口。
    final isRoaming = ref.read(isRoamingProvider);
    showOptionsSheet(
      context,
      dense: true,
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
          context,
          onlinePeers: ref.read(connectedPeersProvider).length,
        ),
        SheetAction(
          icon: Icons.timer_outlined,
          // 实时文案：倒计时进行中随剩余时间刷新。
          labelListenable: ref.read(sleepTimerServiceProvider).menuLabel,
          onTap: () => showSleepTimerSheet(context),
        ),
        SheetAction(
          icon: showLyrics ? Icons.lyrics : Icons.lyrics_outlined,
          label: showLyrics ? '隐藏歌词' : '显示歌词',
          onTap: onToggleShowLyrics,
        ),
        SheetAction(
          icon: playModeIcon,
          label: isRoaming ? '漫游设置' : '切换播放模式',
          onTap: onTogglePlayMode,
        ),
        if (longAudio)
          SheetAction(
            icon: Icons.bookmarks_outlined,
            iconColor: BmColors.markerGold,
            label: '标记管理',
            onTap: () => showLongAudioBookmarkManager(context, onSeek: onSeek),
          ),
        SheetAction(
          icon: Icons.info_outline,
          label: '歌曲信息',
          onTap: () => _showSongInfo(context),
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

// ── 方屏长音频的 −30s / +30s 胶囊与 mini 键 ─────────────────────

/// −30s / +30s 胶囊（方屏：30 高、54 最小宽）。
class _Nudge extends StatelessWidget {
  const _Nudge({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return BmPressable(
      onTap: onTap,
      borderRadius: BmTokens.rPillAll,
      pressScale: 0.94,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      semanticLabel: label == '−30s' ? '后退 30 秒' : '前进 30 秒',
      child: Container(
        height: 30,
        constraints: const BoxConstraints(minWidth: 54),
        padding: const EdgeInsets.symmetric(horizontal: BmTokens.s3),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.10),
          borderRadius: BmTokens.rPillAll,
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: BmTypography.numeric(
            const TextStyle(fontSize: 12, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

/// 方屏底部的一排小图标键（标记 / 定时 / 队列）。
class _MiniAction extends StatelessWidget {
  const _MiniAction({
    required this.icon,
    required this.onTap,
    this.onLongPress,
    this.active = false,
  });

  final IconData icon;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return BmPressable(
      onTap: onTap,
      onLongPress: onLongPress,
      borderRadius: BmTokens.rPillAll,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      child: SizedBox(
        width: 44,
        height: 44,
        child: Center(
          child: Icon(
            icon,
            size: 21,
            color: active ? BmColors.markerGold : Colors.white70,
          ),
        ),
      ),
    );
  }
}

class _SideButton extends StatelessWidget {
  final IconData icon;
  final double size;
  final double iconSize;
  final VoidCallback onTap;

  const _SideButton({
    required this.icon,
    required this.size,
    required this.iconSize,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox(
        width: size,
        height: size,
        child: Center(
          child: Icon(
            icon,
            color: Colors.white.withValues(alpha: 0.9),
            size: iconSize,
          ),
        ),
      ),
    );
  }
}

class _MainPlayButton extends StatelessWidget {
  final bool isPlaying;
  final double size;
  final double iconSize;
  final VoidCallback onTap;

  const _MainPlayButton({
    required this.isPlaying,
    required this.size,
    required this.iconSize,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Colors.white, Color(0xFFE0E0E0)],
          ),
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: Colors.white.withValues(alpha: 0.35),
              blurRadius: 28,
              spreadRadius: 3,
            ),
          ],
        ),
        child: Center(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            transitionBuilder: switcherFadeTransition,
            child: Icon(
              isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              key: ValueKey(isPlaying),
              color: Colors.black87,
              size: iconSize,
            ),
          ),
        ),
      ),
    );
  }
}
