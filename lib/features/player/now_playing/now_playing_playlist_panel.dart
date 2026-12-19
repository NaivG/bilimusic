import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/motion/spring_curve.dart';
import 'package:bilimusic/shared/ui/overlay/bm_dialog.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/formatters.dart';
import 'package:bilimusic/shared/widgets/music_cover.dart';

/// 队列跟随滚动的弹簧曲线。
final Curve _followScrollCurve = SpringCurve.lyricScroll();

/// 列表上下留白；顶部留白参与当前项居中计算。
const EdgeInsets _listPadding = EdgeInsets.only(top: 4, bottom: 6);

/// 详情页内联的当前播放列表。
class NowPlayingPlaylistPanel extends ConsumerStatefulWidget {
  const NowPlayingPlaylistPanel({
    super.key,
    required this.onClose,
    this.safeTop = true,
    this.safeLeft = false,
    this.safeBottom = true,
    this.topInset = 0,
  });

  /// 关闭面板（横屏回到歌词区，竖屏 / 方屏回到播放页）。
  final VoidCallback onClose;

  /// 内容是否让出顶部安全区（竖屏 / 方屏 / 横屏均位于页面顶层时 true）。
  final bool safeTop;

  /// 内容是否让出左侧安全区。
  final bool safeLeft;

  /// 内容是否让出底部安全区（竖屏底部操作条已处理安全区时传 false）。
  final bool safeBottom;

  /// 内容是否还要为保留的 AppBar 让出工具栏高度。
  final double topInset;

  @override
  ConsumerState<NowPlayingPlaylistPanel> createState() =>
      _NowPlayingPlaylistPanelState();
}

class _NowPlayingPlaylistPanelState
    extends ConsumerState<NowPlayingPlaylistPanel>
    with SingleTickerProviderStateMixin {
  final ScrollController _scrollController = ScrollController();

  /// 面板内部的进场编排：标题 → 队列行（stagger）→ 底栏依次滚入。
  static final int _enterMs = BmMotion.xlarge.inMilliseconds;
  static final int _maxStaggerMs =
      BmMotion.stagger.inMilliseconds * BmMotion.staggerMax;
  static final int _rowWindowMs = _enterMs - _maxStaggerMs;

  late final AnimationController _enterController = AnimationController(
    vsync: this,
    duration: BmMotion.xlarge,
  );
  bool _enterStarted = false;

  late _PanelMetrics _metrics = _PanelMetrics.resolve(360, 640);

  /// 已经跟随过的当前行 key（含重复曲目的出现序号）。
  String? _trackedCurrentKey;
  bool _hasRevealedCurrent = false;
  bool _reduceMotion = false;

  int? _pendingScrollIndex;
  bool _pendingScrollAnimate = false;
  bool _scrollScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = reduceMotionOf(context);
    if (_reduceMotion && _enterController.value != 1) {
      _enterController.value = 1;
    }
    if (!_enterStarted) {
      _enterStarted = true;
      if (!_reduceMotion) _enterController.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _enterController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// 监听当前项变化，首次显示直接定位到当前曲目，之后每次切歌用弹簧滚到新当前项并居中。
  void _trackCurrent(String? currentKey, int? currentIndex) {
    if (currentKey == null || currentIndex == null) {
      _trackedCurrentKey = null;
      _hasRevealedCurrent = false;
      _pendingScrollIndex = null;
      return;
    }
    if (currentKey == _trackedCurrentKey) {
      // 同一首歌的 index 因队列编辑变化：同步仍在等待中的定位目标。
      if (_pendingScrollIndex != null) _pendingScrollIndex = currentIndex;
      return;
    }
    _trackedCurrentKey = currentKey;
    _pendingScrollIndex = currentIndex;
    _pendingScrollAnimate = _hasRevealedCurrent;
    _hasRevealedCurrent = true;
    _schedulePendingScroll();
  }

  void _schedulePendingScroll() {
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (!mounted) return;
      final index = _pendingScrollIndex;
      final animate = _pendingScrollAnimate;
      _pendingScrollIndex = null;
      if (index == null) return;
      if (_scrollToCurrent(index, animate: animate)) return;
      // 列表还没拿到布局尺寸：允许下一次 build 重新跟踪并定位。
      _trackedCurrentKey = null;
      _hasRevealedCurrent = false;
    });
  }

  /// 把第 [index] 项滚到列表视口中间；返回是否拿到了可滚动的列表。
  bool _scrollToCurrent(int index, {required bool animate}) {
    if (!_scrollController.hasClients) return false;
    final position = _scrollController.position;
    if (!position.hasContentDimensions) return false;
    final rowHeight = _metrics.rowHeight;
    final target =
        (_listPadding.top +
                index * rowHeight -
                (position.viewportDimension - rowHeight) / 2)
            .clamp(0.0, position.maxScrollExtent)
            .toDouble();
    if ((target - position.pixels).abs() < 0.5) return true;
    if (!animate || _reduceMotion) {
      _scrollController.jumpTo(target);
      return true;
    }
    unawaited(
      _scrollController.animateTo(
        target,
        duration: BmMotion.lyricScrollMax,
        curve: _followScrollCurve,
      ),
    );
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final playlist = ref.watch(currentPlaylistProvider);
    final rawIndex = ref.watch(currentIndexProvider) ?? -1;
    final currentIndex = rawIndex >= 0 && rawIndex < playlist.length
        ? rawIndex
        : -1;
    final itemKeys = _rowKeys(playlist);
    _reduceMotion = reduceMotionOf(context);
    _trackCurrent(
      currentIndex >= 0 ? itemKeys[currentIndex] : null,
      currentIndex >= 0 ? currentIndex : null,
    );
    final isPlaying = ref.watch(playerStateProvider) is PlayerPlaying;
    final total = playlist.fold(
      Duration.zero,
      (sum, music) => sum + _durationOf(music),
    );

    return SafeArea(
      top: widget.safeTop,
      bottom: widget.safeBottom,
      left: widget.safeLeft,
      right: true,
      child: Padding(
        padding: EdgeInsets.only(top: widget.topInset),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final metrics = _PanelMetrics.resolve(
              constraints.maxWidth,
              constraints.maxHeight,
            );
            _metrics = metrics;
            return Column(
              children: [
                _PanelReveal(
                  animation: _enterController,
                  begin: 0,
                  end: 0.42,
                  rise: 10,
                  reduceMotion: _reduceMotion,
                  child: _buildHeader(playlist, total, metrics, colors, type),
                ),
                _PanelReveal(
                  animation: _enterController,
                  begin: 0,
                  end: 0.42,
                  rise: 0,
                  reduceMotion: _reduceMotion,
                  child: _buildDivider(),
                ),
                Expanded(
                  child: playlist.isEmpty
                      ? _PanelReveal(
                          animation: _enterController,
                          begin: 0.12,
                          end: 0.78,
                          reduceMotion: _reduceMotion,
                          child: _buildEmpty(metrics, colors, type),
                        )
                      : _buildList(
                          context,
                          playlist,
                          itemKeys,
                          currentIndex,
                          isPlaying,
                          metrics,
                          colors,
                          type,
                        ),
                ),
                _PanelReveal(
                  animation: _enterController,
                  begin: 0.42,
                  end: 0.95,
                  rise: 0,
                  reduceMotion: _reduceMotion,
                  child: _buildDivider(),
                ),
                _PanelReveal(
                  animation: _enterController,
                  begin: 0.48,
                  end: 1,
                  rise: 10,
                  reduceMotion: _reduceMotion,
                  child: _buildFooter(context, playlist, metrics, colors, type),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildDivider() {
    return Container(
      height: BmTokens.hairlineWidth,
      color: Colors.white.withValues(alpha: 0.10),
    );
  }

  Widget _buildHeader(
    List<Music> playlist,
    Duration total,
    _PanelMetrics metrics,
    BmColors colors,
    BmTypographySet type,
  ) {
    final titleSize = metrics.ultraCompact
        ? 15.0
        : (metrics.compact ? 18.0 : 22.0);
    final kickerSize = metrics.ultraCompact
        ? 10.0
        : (metrics.compact ? 11.0 : 12.0);
    final padding = metrics.ultraCompact
        ? const EdgeInsets.fromLTRB(10, 6, 6, 8)
        : metrics.compact
        ? const EdgeInsets.fromLTRB(12, 10, 8, 10)
        : EdgeInsets.fromLTRB(
            metrics.contentInset,
            16,
            metrics.contentInset - 6,
            12,
          );

    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '当前播放列表',
                  style: type.title.copyWith(
                    fontSize: titleSize,
                    color: colors.stageText,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  _kicker(playlist, total),
                  style: type.caption.copyWith(
                    fontSize: kickerSize,
                    color: colors.stageText.withValues(alpha: 0.56),
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: BmTokens.s2),
          _StageIconButton(
            icon: Icons.close_rounded,
            tooltip: '关闭播放列表',
            filled: true,
            hitSize: metrics.ultraCompact ? 32 : (metrics.compact ? 34 : 38),
            visualSize: metrics.ultraCompact ? 28 : (metrics.compact ? 30 : 34),
            iconSize: metrics.ultraCompact ? 17 : 19,
            color: colors.stageText,
            onTap: widget.onClose,
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(
    _PanelMetrics metrics,
    BmColors colors,
    BmTypographySet type,
  ) {
    final iconSize = metrics.ultraCompact
        ? 28.0
        : (metrics.compact ? 36.0 : 48.0);
    final showMessage = !metrics.ultraCompact || metrics.height >= 230;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.queue_music_rounded,
              size: iconSize,
              color: colors.stageText.withValues(alpha: 0.28),
            ),
            SizedBox(height: metrics.ultraCompact ? 6 : 12),
            Text(
              '播放列表为空',
              textAlign: TextAlign.center,
              style: type.bodyStrong.copyWith(
                fontSize: metrics.compact ? 13 : 15,
                color: colors.stageText.withValues(alpha: 0.82),
              ),
            ),
            if (showMessage) ...[
              const SizedBox(height: 4),
              Text(
                '从任意列表点一首歌开始播放',
                textAlign: TextAlign.center,
                style: type.caption.copyWith(
                  fontSize: metrics.compact ? 10.5 : 12,
                  color: colors.stageText.withValues(alpha: 0.46),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 重复曲目用「出现序号」给稳定 key。
  static List<String> _rowKeys(List<Music> playlist) {
    final keys = <String>[];
    final occurrences = <String, int>{};
    for (final music in playlist) {
      final base = '${music.id}_${music.cid}';
      final occurrence = occurrences.update(
        base,
        (count) => count + 1,
        ifAbsent: () => 0,
      );
      keys.add('$base-$occurrence');
    }
    return keys;
  }

  Widget _buildList(
    BuildContext context,
    List<Music> playlist,
    List<String> itemKeys,
    int currentIndex,
    bool isPlaying,
    _PanelMetrics metrics,
    BmColors colors,
    BmTypographySet type,
  ) {
    return ReorderableListView.builder(
      scrollController: _scrollController,
      padding: _listPadding,
      itemCount: playlist.length,
      buildDefaultDragHandles: false,
      proxyDecorator: (child, index, animation) {
        return AnimatedBuilder(
          animation: animation,
          child: child,
          builder: (context, child) {
            final t = Curves.easeOutCubic.transform(animation.value);
            return Transform.scale(
              scale: 1 + 0.02 * t,
              child: Material(
                elevation: 0,
                color: Colors.black.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(BmTokens.r12),
                clipBehavior: Clip.antiAlias,
                child: child,
              ),
            );
          },
        );
      },
      onReorderItem: (oldIndex, newIndex) {
        ref
            .read(playlistCommandsProvider.notifier)
            .moveInPlaylist(oldIndex, newIndex);
      },
      itemBuilder: (context, index) {
        final music = playlist[index];
        // 行按出现顺序 stagger 滚入：最多错开 [BmMotion.staggerMax] 项，
        // 之后的项整组一起进场，收敛窗口与面板进场时长对齐。
        final delayMs =
            math.min(index, BmMotion.staggerMax) *
            BmMotion.stagger.inMilliseconds;
        return _PanelReveal(
          key: ValueKey(itemKeys[index]),
          animation: _enterController,
          begin: delayMs / _enterMs,
          end: (delayMs + _rowWindowMs) / _enterMs,
          rise: 16,
          reduceMotion: _reduceMotion,
          child: _PlaylistRow(
            music: music,
            index: index,
            isCurrent: index == currentIndex,
            isPlaying: index == currentIndex && isPlaying,
            metrics: metrics,
            colors: colors,
            type: type,
            onTap: () =>
                ref.read(playbackCommandsProvider.notifier).playAtIndex(index),
            onRemove: () => ref
                .read(playbackCommandsProvider.notifier)
                .removeFromPlaylist(music),
          ),
        );
      },
    );
  }

  Widget _buildFooter(
    BuildContext context,
    List<Music> playlist,
    _PanelMetrics metrics,
    BmColors colors,
    BmTypographySet type,
  ) {
    final padding = metrics.ultraCompact
        ? const EdgeInsets.fromLTRB(10, 4, 6, 4)
        : metrics.compact
        ? const EdgeInsets.fromLTRB(12, 6, 8, 6)
        : EdgeInsets.fromLTRB(
            metrics.contentInset,
            8,
            metrics.contentInset - 6,
            8,
          );
    final hint = metrics.showDragHint ? '拖动可调整顺序' : '拖动排序';
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: Text(
              hint,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: type.micro.copyWith(
                fontSize: metrics.compact ? 10 : 11,
                color: colors.stageText.withValues(alpha: 0.42),
              ),
            ),
          ),
          _StageTextButton(
            label: '清空列表',
            onTap: playlist.isEmpty ? null : () => _confirmClear(context),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmClear(BuildContext context) async {
    final confirmed = await showBmDialog<bool>(
      context: context,
      builder: (dialogContext) => BmDialog(
        title: '清空播放列表',
        message: '清空后当前歌曲会继续播放，队列将变为空。',
        destructive: true,
        actions: [
          BmDialogAction(
            label: '取消',
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          BmDialogAction(
            label: '清空',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(playbackCommandsProvider.notifier).clearPlaylist();
    }
  }

  String _kicker(List<Music> playlist, Duration total) {
    if (playlist.isEmpty) return '队列为空';
    return '${playlist.length} 首歌曲 · ${_totalLabel(total)}';
  }

  String _totalLabel(Duration total) {
    final hours = total.inHours;
    final minutes = total.inMinutes.remainder(60);
    if (hours > 0) return '$hours 小时 ${minutes.toString().padLeft(2, '0')} 分';
    return '${total.inMinutes} 分钟';
  }

  static Duration _durationOf(Music music) {
    final duration = music.duration;
    if (duration != null) return duration;
    if (music.pages.isNotEmpty) return music.pages.first.durationValue;
    return Duration.zero;
  }
}

/// 播放列表面板的进入 / 退出编排。
///
/// 进场 [BmMotion.xlarge]（320ms）、退场 [BmMotion.large]（240ms），
/// 退场永远比进场快。reduce motion 下去掉裁切与位移，只保留
/// [BmMotion.small] 的线性淡入淡出。
class NowPlayingPlaylistSwitcher extends StatefulWidget {
  const NowPlayingPlaylistSwitcher({
    super.key,
    required this.showPlaylist,
    required this.panel,
    required this.child,
  });

  /// 是否展开播放列表。
  final bool showPlaylist;

  /// 播放列表内容；只在展开与退场期间挂载。
  final Widget panel;

  /// 未展开时的原内容；播放列表展开期间不挂载，退场时重新淡入。
  final Widget child;

  /// 两个槽位在内部 Stack 中的稳定 key，退场改变子项顺序时保住各自状态。
  static const ValueKey<String> _panelSlotKey = ValueKey(
    'now-playing-playlist-panel-slot',
  );
  static const ValueKey<String> _childSlotKey = ValueKey(
    'now-playing-playlist-child-slot',
  );

  @override
  State<NowPlayingPlaylistSwitcher> createState() =>
      _NowPlayingPlaylistSwitcherState();
}

class _NowPlayingPlaylistSwitcherState extends State<NowPlayingPlaylistSwitcher>
    with SingleTickerProviderStateMixin {
  static const Duration _enterDuration = BmMotion.xlarge;
  static const Duration _exitDuration = BmMotion.large;
  static const Duration _reduceFadeDuration = BmMotion.small;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _enterDuration,
    reverseDuration: _exitDuration,
  )..addStatusListener(_onStatus);

  late Widget _panel;
  bool _panelMounted = false;
  bool _reduceMotion = false;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _panel = widget.panel;
    _panelMounted = widget.showPlaylist;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = reduceMotionOf(context);
    if (_started) return;
    _started = true;
    if (_panelMounted) _startOpen();
  }

  @override
  void didUpdateWidget(covariant NowPlayingPlaylistSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_panelMounted) _panel = widget.panel;
    if (widget.showPlaylist == oldWidget.showPlaylist) return;
    if (widget.showPlaylist) {
      _startOpen();
    } else {
      _startClose();
    }
  }

  void _configureDurations() {
    _controller.duration = _reduceMotion ? _reduceFadeDuration : _enterDuration;
    _controller.reverseDuration = _reduceMotion
        ? _reduceFadeDuration
        : _exitDuration;
  }

  void _startOpen() {
    final wasMounted = _panelMounted;
    _panelMounted = true;
    _panel = widget.panel;
    _configureDurations();
    if (!wasMounted) _controller.value = 0;
    _controller.forward();
  }

  void _startClose() {
    if (!_panelMounted) return;
    _configureDurations();
    _controller.reverse();
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.dismissed) return;
    if (!mounted || !_panelMounted || widget.showPlaylist) return;
    setState(() => _panelMounted = false);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 当前显现程度：1 = 完全在场，0 = 完全退场。
  double get _appearance {
    final raw = _controller.value;
    if (_reduceMotion) return raw;
    if (widget.showPlaylist) return BmMotion.standard.transform(raw);
    return 1 - BmMotion.exit.transform(1 - raw);
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        // 展开期间原内容不挂载（歌词 / 专辑不构建、不渲染）；退场时先回到
        // 下层并淡入，面板留在上层继续卷出。
        if (!widget.showPlaylist)
          KeyedSubtree(
            key: NowPlayingPlaylistSwitcher._childSlotKey,
            child: _buildUnderlying(),
          ),
        if (_panelMounted)
          KeyedSubtree(
            key: NowPlayingPlaylistSwitcher._panelSlotKey,
            child: _buildPanel(),
          ),
      ],
    );
  }

  Widget _buildUnderlying() {
    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) {
        // 退场期间由 0 → 1 淡入；正常隐藏时保持完全可见。
        final opacity = _panelMounted ? 1 - _appearance : 1.0;
        return Opacity(opacity: opacity, child: child);
      },
    );
  }

  Widget _buildPanel() {
    if (_reduceMotion) {
      return FadeTransition(opacity: _controller, child: _panel);
    }
    return AnimatedBuilder(
      animation: _controller,
      child: _panel,
      builder: (context, child) {
        final t = _appearance;
        final closing = !widget.showPlaylist;
        final dy = closing ? -12.0 * (1 - t) : 16.0 * (1 - t);
        return Opacity(
          opacity: t,
          child: ClipRect(
            clipper: _RollRevealClipper(t),
            child: Transform.translate(offset: Offset(0, dy), child: child),
          ),
        );
      },
    );
  }
}

/// 顶部锚定的展开裁切：进度 0→1 时可见区域自上而下长满整块面板。
class _RollRevealClipper extends CustomClipper<Rect> {
  const _RollRevealClipper(this.progress);

  final double progress;

  @override
  Rect getClip(Size size) {
    return Rect.fromLTWH(0, 0, size.width, size.height * progress);
  }

  @override
  bool shouldReclip(covariant _RollRevealClipper oldClipper) {
    return oldClipper.progress != progress;
  }
}

/// 面板内单个区块 / 队列行的进场显现：淡入 + 向上归位。
///
/// [begin] / [end] 是 0–1 的进场时间窗，按 [BmMotion.standard] 收敛。
/// 始终保留同一层 [Opacity] / [Transform]，动画结束后不改变子树结构，
/// 行内的按压态 / 跳动条状态不会被重挂载。
class _PanelReveal extends StatelessWidget {
  const _PanelReveal({
    super.key,
    required this.animation,
    required this.begin,
    required this.end,
    required this.child,
    this.rise = 12,
    this.reduceMotion = false,
  });

  final Animation<double> animation;
  final double begin;
  final double end;
  final Widget child;
  final double rise;
  final bool reduceMotion;

  double _valueAt(double raw) {
    if (raw <= begin) return 0;
    if (raw >= end) return 1;
    return BmMotion.standard.transform((raw - begin) / (end - begin));
  }

  @override
  Widget build(BuildContext context) {
    if (reduceMotion) return child;
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (context, child) {
        final t = _valueAt(animation.value);
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, rise * (1 - t)),
            child: child,
          ),
        );
      },
    );
  }
}

/// 面板的一组响应式尺寸。
class _PanelMetrics {
  const _PanelMetrics({
    required this.width,
    required this.height,
    required this.compact,
    required this.ultraCompact,
    required this.contentInset,
    required this.rowHeight,
    required this.coverSize,
    required this.showDuration,
    required this.showBars,
    required this.showDragHint,
  });

  final double width;
  final double height;
  final bool compact;
  final bool ultraCompact;
  final double contentInset;
  final double rowHeight;
  final double coverSize;
  final bool showDuration;
  final bool showBars;
  final bool showDragHint;

  factory _PanelMetrics.resolve(double width, double height) {
    final safeWidth = width.isFinite ? width : 360.0;
    final safeHeight = height.isFinite ? height : 640.0;
    final ultraCompact = safeWidth < 250 || safeHeight < 270;
    final compact = ultraCompact || safeWidth < 320 || safeHeight < 380;
    final contentInset = safeWidth < 280
        ? 10.0
        : compact
        ? 12.0
        : (safeWidth >= 720 ? 32.0 : 20.0);
    return _PanelMetrics(
      width: safeWidth,
      height: safeHeight,
      compact: compact,
      ultraCompact: ultraCompact,
      contentInset: contentInset,
      rowHeight: ultraCompact ? 42 : (compact ? 48 : 56),
      coverSize: ultraCompact ? 26 : (compact ? 32 : 40),
      showDuration: safeWidth >= 300,
      showBars: safeWidth >= 260,
      showDragHint: safeWidth >= 300,
    );
  }
}

/// 队列行：封面 / 标题 + UP 主 / 当前项跳动条 / 时长 / 移除 / 拖拽手柄。
class _PlaylistRow extends StatelessWidget {
  const _PlaylistRow({
    required this.music,
    required this.index,
    required this.isCurrent,
    required this.isPlaying,
    required this.metrics,
    required this.colors,
    required this.type,
    required this.onTap,
    required this.onRemove,
  });

  final Music music;
  final int index;
  final bool isCurrent;
  final bool isPlaying;
  final _PanelMetrics metrics;
  final BmColors colors;
  final BmTypographySet type;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final compact = metrics.compact;
    final gap = compact ? 8.0 : 12.0;
    final actionHit = metrics.ultraCompact ? 30.0 : (compact ? 32.0 : 36.0);
    final handleWidth = metrics.ultraCompact ? 22.0 : (compact ? 26.0 : 30.0);
    final duration = _formatDurationOf(music);
    final motion = motionDuration(context, BmMotion.large);
    final curve = motionCurve(context, BmMotion.standard);

    return BmPressable(
      onTap: onTap,
      borderRadius: BorderRadius.zero,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      semanticLabel:
          '${music.title}，${music.artist.displayName}${isCurrent ? '，正在播放' : ''}',
      child: AnimatedContainer(
        duration: motion,
        curve: curve,
        height: metrics.rowHeight,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: isCurrent ? 0.10 : 0.0),
          border: Border(
            bottom: BorderSide(
              color: Colors.white.withValues(alpha: 0.08),
              width: BmTokens.hairlineWidth,
            ),
          ),
        ),
        padding: EdgeInsets.only(
          left: metrics.contentInset,
          right: metrics.ultraCompact
              ? 2
              : (compact ? 4 : metrics.contentInset - 8),
        ),
        child: Row(
          children: [
            _buildCover(),
            SizedBox(width: gap),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AnimatedDefaultTextStyle(
                    duration: motion,
                    curve: curve,
                    style: type.label.copyWith(
                      fontSize: compact ? 12.5 : 14,
                      fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                      color: colors.stageText.withValues(
                        alpha: isCurrent ? 1 : 0.92,
                      ),
                    ),
                    child: Text(
                      music.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(height: 2),
                  AnimatedDefaultTextStyle(
                    duration: motion,
                    curve: curve,
                    style: type.caption.copyWith(
                      fontSize: compact ? 10.5 : 12,
                      color: colors.stageText.withValues(
                        alpha: isCurrent ? 0.78 : 0.52,
                      ),
                    ),
                    child: Text(
                      isCurrent
                          ? '${music.artist.displayName} · 正在播放'
                          : music.artist.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            // 给跳动条留固定槽位，当前项切换时标题与右侧列不会横向跳动，
            // 旧项的条淡出缩小、新项的条淡入并开始跳动。
            if (metrics.showBars) ...[
              const SizedBox(width: BmTokens.s2),
              SizedBox(
                width: _PlayingBars.widthFor(compact),
                height: 11,
                child: IgnorePointer(
                  child: AnimatedScale(
                    scale: isCurrent ? 1 : 0.6,
                    duration: motion,
                    curve: curve,
                    child: AnimatedOpacity(
                      opacity: isCurrent ? 1 : 0,
                      duration: motion,
                      curve: curve,
                      child: _PlayingBars(
                        active: isCurrent && isPlaying,
                        compact: compact,
                      ),
                    ),
                  ),
                ),
              ),
            ],
            if (metrics.showDuration) ...[
              const SizedBox(width: BmTokens.s2),
              Text(
                duration,
                style: BmTypography.numeric(
                  type.micro.copyWith(
                    fontSize: compact ? 10 : 11,
                    color: colors.stageText.withValues(alpha: 0.48),
                  ),
                ),
              ),
            ],
            const SizedBox(width: BmTokens.s1),
            _StageIconButton(
              icon: Icons.close_rounded,
              tooltip: '从队列中移除',
              semanticLabel: '从队列中移除 ${music.title}',
              hitSize: actionHit,
              visualSize: compact ? 26 : 30,
              iconSize: compact ? 15 : 17,
              color: colors.stageText.withValues(alpha: 0.55),
              onTap: onRemove,
            ),
            ReorderableDragStartListener(
              index: index,
              child: MouseRegion(
                cursor: SystemMouseCursors.grab,
                child: SizedBox(
                  width: handleWidth,
                  height: metrics.rowHeight,
                  child: Center(
                    child: Icon(
                      Icons.drag_handle_rounded,
                      size: compact ? 16 : 18,
                      color: colors.stageText.withValues(alpha: 0.38),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCover() {
    final size = metrics.coverSize;
    final radius = metrics.compact ? 7.0 : 9.0;
    if (music.safeCoverUrl.trim().isEmpty) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(radius),
        ),
        alignment: Alignment.center,
        child: Icon(
          Icons.music_note_rounded,
          size: size * 0.5,
          color: Colors.white.withValues(alpha: 0.48),
        ),
      );
    }
    return MusicCover(
      music: music,
      size: size,
      radius: radius,
      placeholderColor: Colors.white.withValues(alpha: 0.12),
      placeholderIconColor: Colors.white.withValues(alpha: 0.48),
    );
  }

  static String _formatDurationOf(Music music) {
    final duration = music.duration;
    if (duration != null) return formatDuration(duration);
    if (music.pages.isNotEmpty) {
      return formatDuration(music.pages.first.durationValue);
    }
    return '--:--';
  }
}

/// 当前曲目的三根跳动条（舞台白）。
class _PlayingBars extends StatefulWidget {
  const _PlayingBars({required this.active, required this.compact});

  final bool active;
  final bool compact;

  static double widthFor(bool compact) => (compact ? 2.0 : 2.5) * 3 + 4;

  @override
  State<_PlayingBars> createState() => _PlayingBarsState();
}

class _PlayingBarsState extends State<_PlayingBars>
    with SingleTickerProviderStateMixin {
  static const List<double> _heights = <double>[6, 11, 8];

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BmMotion.xlarge,
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _controller.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant _PlayingBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active == oldWidget.active) return;
    if (widget.active) {
      _controller.repeat(reverse: true);
    } else {
      _controller
        ..stop()
        ..value = 0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final barWidth = widget.compact ? 2.0 : 2.5;
    return SizedBox(
      width: _PlayingBars.widthFor(widget.compact),
      height: _heights.reduce((a, b) => a > b ? a : b),
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          return Row(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < _heights.length; i++) ...[
                if (i > 0) const SizedBox(width: 2),
                Transform.scale(
                  scaleY: widget.active
                      ? 0.55 + 0.45 * ((_controller.value + i * 0.2) % 1.0)
                      : 0.7,
                  alignment: Alignment.bottomCenter,
                  child: Container(
                    width: barWidth,
                    height: _heights[i],
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BmTokens.rPillAll,
                    ),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// 圆形 / 方形图标按钮（白字 + 白色状态层，不跟随浅色主题）。
class _StageIconButton extends StatelessWidget {
  const _StageIconButton({
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.semanticLabel,
    this.hitSize = 40,
    this.visualSize = 32,
    this.iconSize = 18,
    this.color,
    this.filled = false,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final String? semanticLabel;
  final double hitSize;
  final double visualSize;
  final double iconSize;
  final Color? color;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final button = BmPressable(
      onTap: onTap,
      enabled: onTap != null,
      borderRadius: filled ? BmTokens.rPillAll : BmTokens.r10All,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      semanticLabel: semanticLabel ?? tooltip,
      child: SizedBox(
        width: hitSize,
        height: hitSize,
        child: Center(
          child: Container(
            width: visualSize,
            height: visualSize,
            decoration: filled
                ? BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.10),
                    shape: BoxShape.circle,
                  )
                : null,
            alignment: Alignment.center,
            child: Icon(
              icon,
              size: iconSize,
              color: color ?? colors.stageTextSecondary,
            ),
          ),
        ),
      ),
    );
    final tip = tooltip;
    if (tip == null || tip.isEmpty) return button;
    return Tooltip(message: tip, child: button);
  }
}

/// 舞台上的文字按钮（清空列表）。
class _StageTextButton extends StatelessWidget {
  const _StageTextButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return BmPressable(
      onTap: onTap,
      enabled: onTap != null,
      borderRadius: BmTokens.r9All,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      semanticLabel: label,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Text(
          label,
          style: type.caption.copyWith(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: colors.stageText.withValues(alpha: 0.68),
          ),
        ),
      ),
    );
  }
}
