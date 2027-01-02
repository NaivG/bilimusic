import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/features/player/widgets/album_progress_bar.dart';
import 'package:bilimusic/features/player/widgets/long_audio_resume_chip.dart';
import 'package:bilimusic/features/player/widgets/long_audio_timeline.dart';
import 'package:bilimusic/features/player/widgets/playback_buttons.dart';
import 'package:bilimusic/features/player/widgets/crossfade_indicator.dart';
import 'package:bilimusic/features/player/now_playing/apple_cover.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/settings/settings_provider.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/stage/bm_audio_quality_badge.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/utils/animations.dart';

/// 详情页单面板
/// 这回切成自适应应该好一点
/// 封面 + 歌曲信息 + 收藏/分享 + 进度区块（可由宿主关掉）+ 5 个播放按钮 + 音量。
/// 切歌时，封面与歌曲信息行淡入 + 上滑，其余控件保持不动。
///
/// 尺寸与间距完全由实际分配到的宽高决定（[LayoutBuilder]，不读屏幕断点）：
/// - 宽度 → 共享内容列宽：封面与信息行 / 进度块 / 控制行 / 音量行同宽对齐；
///   超宽视口封顶居中，高度不足时整个列宽一起收窄（不单独压封面）；
/// - 高度 → 纵向节奏：
///   内容放得下时，富余高度落在封面与信息行之间；底部留白按同一视口下
///   普通歌曲版式的间距锚定（见 [_AlbumMetrics.bottomSpacer]），
///   长音频与歌曲的音量行 / 底部三键条才会停在同一高度；
///   收窄到下限仍放不下时（如横屏矮窗口）整体可滚动。
class AlbumSection extends ConsumerStatefulWidget {
  final String coverUrl;
  final String title;
  final String artist;
  final String album;

  /// 当前曲目总时长：进度区块的读数与比例都取自它。
  final Duration duration;
  final Color? dominantColor;
  final bool isFavorite;
  final String? trackId;
  final VoidCallback? onFavoritePressed;
  final VoidCallback? onSharePressed;
  final VoidCallback? onCoverTap;

  /// 封面节点的 key：宿主用它测量封面位置，驱动封面缩放到歌词页 hero。
  final GlobalKey? coverKey;

  /// 封面透明度：切歌词时宿主先用独立图层接管封面，这里是它留下的空位。
  final double coverOpacity;

  /// 是否播放入场动画（封面与信息行延迟淡入上滑）。
  final bool animateIn;

  // 播放控制
  final bool isPlaying;
  final IconData playModeIcon;
  final VoidCallback? onPlayPause;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final VoidCallback? onPlayModeToggle;
  final VoidCallback? onPlaylist;

  /// 播放列表是否正在显示：高亮队列按钮。
  final bool playlistActive;

  /// 长音频：是否启用位置语义版式（封面让位 / 时间轴 / 续听 chip）。
  ///
  /// 不看时长自己判，而是由宿主决定 —— 横屏 / 方屏 / 竖屏三套布局对
  /// 「多少高度该让」的判断不一样，交给它们更准确；不传时按
  /// `duration >= 15 分钟` 自动判定。
  final bool? longAudio;

  const AlbumSection({
    super.key,
    required this.coverUrl,
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    this.dominantColor,
    this.isFavorite = false,
    this.trackId,
    this.onFavoritePressed,
    this.onSharePressed,
    this.onCoverTap,
    this.coverKey,
    this.coverOpacity = 1,
    this.animateIn = true,
    required this.isPlaying,
    required this.playModeIcon,
    this.onPlayPause,
    this.onPrevious,
    this.onNext,
    this.onPlayModeToggle,
    this.onPlaylist,
    this.playlistActive = false,
    this.longAudio,
    this.showSeekBlock = true,
  });

  /// 段内容按长音频适配吗？
  bool get isLongAudio => longAudio ?? isLongAudioDuration(duration);

  /// 是否自己画进度 / 时间轴区块。横屏把它移到右栏，这里关掉。
  final bool showSeekBlock;

  /// 组件的水平内边距：宿主（横屏左栏工具条等）需要与封面 / 信息对齐时复用。
  static double horizontalPaddingFor(double width) {
    final resolved = width.isFinite ? width : 360.0;
    return (resolved * 0.055).clamp(16.0, 40.0);
  }

  @override
  ConsumerState<AlbumSection> createState() => _AlbumSectionState();
}

class _AlbumSectionState extends ConsumerState<AlbumSection>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fadeAnimation;
  late final Animation<Offset> _slideAnimation;
  String? _previousTrackId;

  @override
  void initState() {
    super.initState();
    _previousTrackId = widget.trackId;

    _controller = AnimationController(
      duration: const Duration(milliseconds: 400),
      vsync: this,
      value: widget.animateIn ? 0.0 : 1.0,
    );

    _fadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.6, curve: Curves.easeOut),
      ),
    );

    _slideAnimation =
        Tween<Offset>(begin: const Offset(0, 0.1), end: Offset.zero).animate(
          CurvedAnimation(
            parent: _controller,
            curve: const Interval(0.0, 0.6, curve: Curves.easeOut),
          ),
        );

    if (widget.animateIn) {
      Future.delayed(const Duration(milliseconds: 200), () {
        if (mounted && widget.animateIn) _controller.forward();
      });
    }
  }

  @override
  void didUpdateWidget(AlbumSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.trackId != null &&
        widget.trackId != _previousTrackId &&
        widget.trackId != oldWidget.trackId) {
      _previousTrackId = widget.trackId;
      if (widget.animateIn) {
        _controller.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Widget _animated(Widget child) {
    return FadeTransition(
      opacity: _fadeAnimation,
      child: SlideTransition(position: _slideAnimation, child: child),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final metrics = _AlbumMetrics.resolve(
          maxWidth: constraints.maxWidth,
          maxHeight: constraints.maxHeight,
          textScale: MediaQuery.textScalerOf(context).scale(14) / 14,
          longAudio: widget.isLongAudio,
          showSeekBlock: widget.showSeekBlock,
        );

        // 富余高度 ≥ 估算余量才走填充模式，避免临界抖动。
        final fill =
            constraints.maxHeight.isFinite &&
            constraints.maxHeight - metrics.estimatedContentHeight >=
                _AlbumMetrics.minFillMargin;

        if (!fill) {
          // 高度不受限（外层是滚动容器）或内容放不下 → 滚动模式，间距取基础值。
          return SingleChildScrollView(
            padding: EdgeInsets.symmetric(
              horizontal: metrics.horizontalPadding,
              vertical: metrics.verticalPadding,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: _buildContent(metrics, fillHeight: false),
            ),
          );
        }

        // 填充模式：富余高度全部交给封面与信息行之间的 Spacer，底部留白
        // 由 [bottomSpacer] 定高。
        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: metrics.horizontalPadding,
            vertical: metrics.verticalPadding,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: _buildContent(metrics, fillHeight: true),
          ),
        );
      },
    );
  }

  List<Widget> _buildContent(_AlbumMetrics m, {required bool fillHeight}) {
    final longAudio = widget.isLongAudio;
    return [
      // 封面（带切歌过渡）
      _animated(
        KeyedSubtree(
          key: widget.coverKey,
          child: Opacity(
            opacity: widget.coverOpacity.clamp(0.0, 1.0),
            child: AppleMusicCover(
              coverUrl: widget.coverUrl,
              dominantColor: widget.dominantColor,
              onTap: widget.onCoverTap,
              customSize: m.coverSize,
            ),
          ),
        ),
      ),
      // 富余高度只落在这里；封面到信息行仍保持 gapCoverInfo 的固定小间距。
      if (fillHeight) const Spacer(),

      SizedBox(height: m.gapCoverInfo),
      // 歌曲信息 + 收藏/分享（带切歌过渡）
      _animated(_buildInfoRow(m)),
      if (longAudio) ...[
        // 续听 chip：只在「上次听到 ≠ 开头 ≠ 结尾」时占一行（0 高时不占位）
        const SizedBox(height: BmTokens.s2 + 2),
        LongAudioResumeChip(onSeek: _seek),
        SizedBox(height: m.gapInfoSeek - BmTokens.s2),
      ] else
        SizedBox(height: m.gapInfoSeek),
      // 进度区块：长音频走四行时间轴，歌曲走原来的「轨道 + 读数行」
      if (widget.showSeekBlock) ...[
        if (longAudio)
          LongAudioTimeline(
            duration: widget.duration,
            onSeek: _seek,
            centerLabel: _buildQualityBadge(),
          )
        else
          _buildProgressBlock(),
        SizedBox(height: m.gapSeekControls),
      ] else
        SizedBox(height: m.gapInfoSeek),
      // 5 个播放控制按钮
      _buildControlRow(m),
      SizedBox(height: m.gapControlsVolume),
      // 音量调节（喇叭图标 + 细条）
      _buildVolumeControl(m),
      SizedBox(height: m.gapVolumeLyrics), // 让底部留白更大一点，避免贴边
      // 底部定高留白：与普通歌曲版式停在同一高度。
      if (fillHeight) SizedBox(height: m.bottomSpacer),
    ];
  }

  void _seek(Duration target) {
    ref.read(playbackCommandsProvider.notifier).seek(target);
    // 用户主动跳转过：续听行完成使命（静音状态下也算）。
    ref.read(longAudioProvider.notifier).dismissResumeOffer();
  }

  /// 音质徽标位：显示实时音质（实际命中的流，由取流结果更新；尚未取流时回退设置值），
  /// crossfade 过渡时切换为「过渡中」动画。
  /// 复用共享的 [CrossfadeIndicator]，与 mini bar / PiP / 横屏底栏保持一致。
  Widget _buildQualityBadge() {
    final fading = isCrossfading(ref.watch(playerStateProvider));
    final actualQualityId = ref.watch(actualQualityProvider);
    final qualityId = actualQualityId.isEmpty
        ? ref.watch(settingsProvider).audioQuality
        : actualQualityId;
    final slotHeight =
        MediaQuery.textScalerOf(context).scale(15) + BmTokens.s1 * 2;

    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: slotHeight),
      child: Center(
        child: AnimatedSwitcher(
          duration: BmMotion.medium,
          transitionBuilder: switcherFadeTransition,
          child: fading
              ? const CrossfadeIndicator()
              : BmAudioQualityBadge(
                  key: const ValueKey<String>('quality-badge'),
                  qualityId: qualityId,
                ),
        ),
      ),
    );
  }

  /// 进度区块：轨道铺满内容宽（8px，与旧版齐高），读数与音质徽标在轨道下方一行。
  Widget _buildProgressBlock() {
    return AlbumProgressBar(
      duration: widget.duration,
      centerLabel: _buildQualityBadge(),
      activeColor: Colors.white,
      inactiveColor: Colors.white.withValues(alpha: 0.22),
      labelColor: Colors.white.withValues(alpha: 0.6),
    );
  }

  Widget _buildVolumeControl(_AlbumMetrics m) {
    final volume = ref.watch(volumeProvider);
    final commands = ref.read(playbackCommandsProvider.notifier);
    final isMuted = volume == 0;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        BmPressable(
          pressScale: 0.9,
          borderRadius: BmTokens.rPillAll,
          overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
          onTap: () => commands.toggleMute(),
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Icon(
              isMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
              size: 20,
              color: Colors.white.withValues(alpha: 0.85),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: SizedBox(
            height: 20,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 4,
                trackShape: const FullWidthTrackShape(),
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 0),
                overlayColor: Colors.transparent,
                activeTrackColor: Colors.white,
                inactiveTrackColor: Colors.white.withValues(alpha: 0.25),
              ),
              child: Slider(
                value: volume.clamp(0.0, 1.0),
                min: 0,
                max: 1,
                onChanged: commands.setVolume,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInfoRow(_AlbumMetrics m) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(child: _buildSongInfo(m)),
        const SizedBox(width: 12),
        CircleIconButton(
          icon: widget.isFavorite ? Icons.favorite : Icons.favorite_border,
          iconColor: widget.isFavorite
              ? (Colors.red[400] ?? Colors.red)
              : Colors.white,
          size: m.actionSize,
          iconSize: m.actionSize * 0.5,
          onTap: widget.onFavoritePressed,
        ),
        // 移除不常用的分享按钮
        // Column(
        //   mainAxisSize: MainAxisSize.min,
        //   children: [
        //     CircleIconButton(
        //       icon: widget.isFavorite ? Icons.favorite : Icons.favorite_border,
        //       iconColor: widget.isFavorite
        //           ? (Colors.red[400] ?? Colors.red)
        //           : Colors.white,
        //       size: m.actionSize,
        //       iconSize: m.actionSize * 0.5,
        //       onTap: widget.onFavoritePressed,
        //     ),
        //     const SizedBox(height: 4),
        //     CircleIconButton(
        //       icon: Icons.share_outlined,
        //       iconColor: Colors.white,
        //       size: m.actionSize,
        //       iconSize: m.actionSize * 0.5,
        //       onTap: widget.onSharePressed,
        //     ),
        //   ],
        // ),
      ],
    );
  }

  Widget _buildSongInfo(_AlbumMetrics m) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.title,
          style: TextStyle(
            color: Colors.white,
            fontSize: m.titleFontSize,
            fontWeight: FontWeight.bold,
            letterSpacing: -0.3,
            height: 1.25,
          ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.left,
        ),
        const SizedBox(height: 4),
        // 与 Apple Music 一致：主界面只展示标题与艺人。
        Text(
          widget.artist,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.7),
            fontSize: m.artistFontSize,
            fontWeight: FontWeight.w400,
            height: 1.35,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.left,
        ),
      ],
    );
  }

  Widget _buildControlRow(_AlbumMetrics m) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // 播放模式
        PlaybackControlButton(
          icon: widget.playModeIcon,
          size: m.sideButtonSize,
          iconSize: m.sideIconSize,
          iconColor: Colors.white.withValues(alpha: 0.7),
          onTap: widget.onPlayModeToggle,
        ),
        SizedBox(width: m.gapSide),
        // 上一曲
        PlaybackControlButton(
          icon: Icons.skip_previous_rounded,
          size: m.sideButtonSize,
          iconSize: m.sideIconSize,
          iconColor: Colors.white.withValues(alpha: 0.9),
          onTap: widget.onPrevious,
        ),
        SizedBox(width: m.gapMain),
        // 播放/暂停
        PlaybackPlayPauseButton(
          isPlaying: widget.isPlaying,
          size: m.mainButtonSize,
          iconSize: m.mainIconSize,
          iconColor: Colors.white,
          onTap: widget.onPlayPause,
        ),
        SizedBox(width: m.gapMain),
        // 下一曲
        PlaybackControlButton(
          icon: Icons.skip_next_rounded,
          size: m.sideButtonSize,
          iconSize: m.sideIconSize,
          iconColor: Colors.white.withValues(alpha: 0.9),
          onTap: widget.onNext,
        ),
        SizedBox(width: m.gapSide),
        // 播放列表
        PlaybackControlButton(
          icon: Icons.queue_music,
          size: m.sideButtonSize,
          iconSize: m.sideIconSize,
          iconColor: widget.playlistActive
              ? Colors.white
              : Colors.white.withValues(alpha: 0.7),
          semanticLabel: '播放列表',
          onTap: widget.onPlaylist,
        ),
      ],
    );
  }
}

/// 由实际分配到的宽高解析出的布局度量。
class _AlbumMetrics {
  /// 内容宽上限：超宽竖屏 / 平板不让封面无限放大，整体居中成列。
  static const double maxContentWidth = 520.0;

  /// 填充模式的最小富余高度；低于它时宁可略收窄内容列也不留拥挤的滚动页。
  static const double minFillMargin = 24.0;

  static const double _verticalPadding = 12.0;
  static const double _volumeRowHeight = 28.0;

  final double horizontalPadding;
  final double verticalPadding;
  final double coverSize;
  final double titleFontSize;
  final double artistFontSize;
  final double actionSize;
  final double mainButtonSize;
  final double sideButtonSize;
  final double mainIconSize;
  final double sideIconSize;
  final double gapMain;
  final double gapSide;
  final double gapCoverInfo;
  final double gapInfoSeek;
  final double gapSeekControls;
  final double gapControlsVolume;
  final double gapVolumeLyrics;
  final double estimatedContentHeight;

  /// 填充模式下、音量行下方的定高留白（不含 [gapVolumeLyrics] 与内边距）。
  final double bottomSpacer;

  const _AlbumMetrics({
    required this.horizontalPadding,
    required this.verticalPadding,
    required this.coverSize,
    required this.titleFontSize,
    required this.artistFontSize,
    required this.actionSize,
    required this.mainButtonSize,
    required this.sideButtonSize,
    required this.mainIconSize,
    required this.sideIconSize,
    required this.gapMain,
    required this.gapSide,
    required this.gapCoverInfo,
    required this.gapInfoSeek,
    required this.gapSeekControls,
    required this.gapControlsVolume,
    required this.gapVolumeLyrics,
    required this.estimatedContentHeight,
    required this.bottomSpacer,
  });

  _AlbumMetrics _withBottomSpacer(double value) {
    return _AlbumMetrics(
      horizontalPadding: horizontalPadding,
      verticalPadding: verticalPadding,
      coverSize: coverSize,
      titleFontSize: titleFontSize,
      artistFontSize: artistFontSize,
      actionSize: actionSize,
      mainButtonSize: mainButtonSize,
      sideButtonSize: sideButtonSize,
      mainIconSize: mainIconSize,
      sideIconSize: sideIconSize,
      gapMain: gapMain,
      gapSide: gapSide,
      gapCoverInfo: gapCoverInfo,
      gapInfoSeek: gapInfoSeek,
      gapSeekControls: gapSeekControls,
      gapControlsVolume: gapControlsVolume,
      gapVolumeLyrics: gapVolumeLyrics,
      estimatedContentHeight: estimatedContentHeight,
      bottomSpacer: value,
    );
  }

  /// 给定内容列宽时的全部度量；[bottomSpacer] 先留 0，由 [resolve] 收尾计算。
  static _AlbumMetrics _measure({
    required double contentWidth,
    required double horizontalPadding,
    required double textScale,
    required bool longAudio,
    required bool showSeekBlock,
  }) {
    // 只有收藏按钮，占一行高度
    final actionSize = (contentWidth * 0.14).clamp(40.0, 52.0);

    // 封面宽高都取内容宽：与信息行、进度区块等后续组件左右边缘落在同一条
    // 垂直线上。
    final coverSize = contentWidth;

    // 进度区块：轨道命中区 + 间距 + 读数行（读数行按音质徽标胶囊高度估）。
    final readoutRowHeight = 15.0 * textScale + 8;
    final progressBlockHeight =
        AlbumProgressBar.defaultHitHeight +
        AlbumProgressBar.defaultGap +
        readoutRowHeight;

    // 长音频：四行时间轴比旧进度块高出约 58，再给续听 chip 预留一行。
    final longAudioBlockHeight = 104.0 * textScale;
    final resumeReserve = longAudio ? LongAudioResumeChip.height + 10.0 : 0.0;
    // 进度块被宿主移到右栏时（showSeekBlock=false）不能再占左栏高度。
    final seekBlockHeight = !showSeekBlock
        ? 0.0
        : longAudio
        ? longAudioBlockHeight
        : progressBlockHeight;

    // 字号跟随封面（原横屏策略，封顶到原竖屏字号）
    final titleFontSize = (coverSize * 0.11).clamp(16.0, 22.0);
    final artistFontSize = (coverSize * 0.07).clamp(12.0, 15.0);

    // 控制行总宽 ≈ 5.06 × 主按钮（4 副按钮×0.65 + 主按钮 + 4 间距），
    // 多留 0.4% 余量，保证圆钮与间距不会被裁掉；主按钮封顶 64 更紧凑。
    final mainButtonSize = math.max(
      36.0,
      math.min(coverSize * 0.28, math.min(contentWidth / 5.08, 64.0)),
    );
    final sideButtonSize = mainButtonSize * 0.65;

    // 信息区合并为「标题 + 单行元信息」、操作圆钮横排，让整页在常见手机高度内完整放下。
    final gapCoverInfo = (coverSize * 0.04).clamp(10.0, 16.0);
    final gapInfoSeek = (coverSize * 0.045).clamp(14.0, 20.0);
    final gapSeekControls = (coverSize * 0.06).clamp(14.0, 22.0);
    final gapControlsVolume = (coverSize * 0.05).clamp(12.0, 18.0);
    final gapVolumeLyrics = (coverSize * 0.025).clamp(6.0, 10.0);

    // 信息行高度：标题最多两行 + 4 + 单行元信息；右侧横排圆钮不会更高。
    final infoTextHeight =
        (2 * titleFontSize * 1.25 + 4 + artistFontSize * 1.35) * textScale;
    final infoRowHeight = math.max(infoTextHeight, actionSize);
    final estimatedContentHeight =
        _verticalPadding * 2 +
        coverSize +
        gapCoverInfo +
        gapInfoSeek +
        gapSeekControls +
        gapControlsVolume +
        gapVolumeLyrics +
        infoRowHeight +
        seekBlockHeight +
        resumeReserve +
        mainButtonSize +
        _volumeRowHeight;

    return _AlbumMetrics(
      horizontalPadding: horizontalPadding,
      verticalPadding: _verticalPadding,
      coverSize: coverSize,
      titleFontSize: titleFontSize,
      artistFontSize: artistFontSize,
      actionSize: actionSize,
      mainButtonSize: mainButtonSize,
      sideButtonSize: sideButtonSize,
      mainIconSize: mainButtonSize * 0.8,
      sideIconSize: sideButtonSize * 0.85,
      gapMain: mainButtonSize * 0.35,
      gapSide: mainButtonSize * 0.38,
      gapCoverInfo: gapCoverInfo,
      gapInfoSeek: gapInfoSeek,
      gapSeekControls: gapSeekControls,
      gapControlsVolume: gapControlsVolume,
      gapVolumeLyrics: gapVolumeLyrics,
      estimatedContentHeight: estimatedContentHeight,
      bottomSpacer: 0,
    );
  }

  factory _AlbumMetrics.resolve({
    required double maxWidth,
    required double maxHeight,
    required double textScale,
    bool longAudio = false,
    bool showSeekBlock = true,
  }) {
    final width = maxWidth.isFinite ? maxWidth : 360.0;
    final basePadding = AlbumSection.horizontalPaddingFor(width);
    final availableWidth = math.max(0.0, width - basePadding * 2);
    final baseContentWidth = math.min(availableWidth, maxContentWidth);

    _AlbumMetrics measureAt(double contentWidth) {
      return _measure(
        contentWidth: contentWidth,
        horizontalPadding: (width - contentWidth) / 2,
        textScale: textScale,
        longAudio: longAudio,
        showSeekBlock: showSeekBlock,
      );
    }

    var metrics = measureAt(baseContentWidth);

    // 高度不足时先尝试整体收窄内容列（封面与后续组件一起等宽收窄）
    // 能放下就避免滚动；收窄到可读下限仍放不下则保持
    // 基准宽度进入滚动模式。
    if (maxHeight.isFinite && baseContentWidth > 0) {
      final heightBudget = maxHeight - minFillMargin;
      if (metrics.estimatedContentHeight > heightBudget) {
        final minContentWidth = math.min(
          baseContentWidth,
          math.max(200.0, baseContentWidth * 0.78),
        );
        final floorMetrics = measureAt(minContentWidth);
        if (floorMetrics.estimatedContentHeight <= heightBudget) {
          var lo = minContentWidth;
          var hi = baseContentWidth;
          for (var i = 0; i < 14; i++) {
            final mid = (lo + hi) / 2;
            if (measureAt(mid).estimatedContentHeight <= heightBudget) {
              lo = mid;
            } else {
              hi = mid;
            }
          }
          metrics = measureAt(lo);
        }
      }
    }

    // 底部留白：填充模式下音量行与内容区底边之间的额外间距。
    //
    // 长音频统一按「同一视口下普通歌曲版式」的音量行位置锚定，
    // 把多出来的高度全部还给封面与信息行之间的 Spacer。
    final spare = maxHeight.isFinite
        ? maxHeight - metrics.estimatedContentHeight
        : 0.0;
    double bottomSpacer;
    if (longAudio) {
      final reference = _AlbumMetrics.resolve(
        maxWidth: maxWidth,
        maxHeight: maxHeight,
        textScale: textScale,
        // 宿主只在长音频里把进度块移走；参考的普通歌曲版式总有进度块。
        showSeekBlock: true,
      );
      final referenceGap =
          reference.verticalPadding +
          reference.gapVolumeLyrics +
          reference.bottomSpacer +
          _volumeRowHeight / 2;
      final selfGap =
          metrics.verticalPadding +
          metrics.gapVolumeLyrics +
          _volumeRowHeight / 2;
      // 估算内容高偏保守，用 spare 兜底，保证上方 Spacer 不会被挤成负值。
      bottomSpacer = (referenceGap - selfGap).clamp(
        0.0,
        spare > 0 ? spare : 0.0,
      );
    } else {
      bottomSpacer = spare >= minFillMargin
          ? math.min(spare / 2, metrics.coverSize * 0.5)
          : 0.0;
    }
    return metrics._withBottomSpacer(bottomSpacer);
  }
}
