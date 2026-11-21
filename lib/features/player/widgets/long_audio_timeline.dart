import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/player/widgets/long_audio_precision_overlay.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 长音频时间轴 —— 详情页里的进度条升级版。
///
/// ```
/// −30s   1:05:12        剩余 59:01      +30s   ← 大读数 / 剩余
/// ━━━▓▓▓▓▓▓▓▓━┃━▓▓▓▓▓━━━━━━━▓┃━━━━━━━━━━      ← 已听区段 / 标记 / 游标
/// 0:00        0:30      1:00      1:30   2:00  ← 刻度
/// [192K HQ]  共 2:04:13 · 已听 56%             ← 音质 / 总长 / 已听占比
/// ```
///
/// 点按 / 拖动仍是粗调（与旧进度条一致），**长按 0.4 秒**就地展开精调面板。
/// 播放进度只由内部的 `_Playhead` 订阅，父级不读 [positionProvider]，
/// 因此每 200ms 的进度更新只重绘读数与游标两小块。
class LongAudioTimeline extends ConsumerStatefulWidget {
  const LongAudioTimeline({
    super.key,
    required this.duration,
    required this.onSeek,
    this.centerLabel,
    this.showRuler = true,
    this.compact = false,
    this.readoutFontSize = 22,
    this.legend,
    this.showNudge = true,
  });

  /// 曲目总时长。
  final Duration duration;

  /// 粗调提交 / 精调提交。
  final ValueChanged<Duration> onSeek;

  /// 读数行中间的品牌位（音质徽标 / crossfade 指示）。
  final Widget? centerLabel;

  /// 是否画刻度行；方屏空间紧张时关掉。
  final bool showRuler;

  /// 紧凑模式（方屏）：读数与刻度都收一档。
  final bool compact;

  /// 大读数字号：竖屏 22，横屏 44（设计稿右栏）。
  final double readoutFontSize;

  /// 刻度下方的图例行（横屏：已听 / 标记 / 长按提示）。
  final Widget? legend;

  /// 读数行两端的 −30s / +30s 胶囊。方屏把 ±30 放进自己的控制行时关掉。
  final bool showNudge;

  static const double trackHeight = 12;
  static const double trackHitHeight = 30;

  /// 标记竖线宽；横屏用 3，方屏 2.5。
  static const double markerWidth = 3;

  /// 轨道手势层的 key：测试与无障碍检查据此取轨道矩形。
  static const Key trackGestureKey = ValueKey<String>('long-audio-track');

  @override
  ConsumerState<LongAudioTimeline> createState() => _LongAudioTimelineState();
}

class _LongAudioTimelineState extends ConsumerState<LongAudioTimeline> {
  /// 拖动中的目标毫秒；null 表示未拖动。
  double? _dragMs;
  bool _dragging = false;

  /// 时间轴在屏幕上的矩形，精调面板盖在它头上。
  final GlobalKey _trackKey = GlobalKey();

  // ── 粗调（点按 / 拖动）────────────────────────────────────────

  void _previewAt(double dx, double width) {
    final durationMs = widget.duration.inMilliseconds;
    if (durationMs <= 0 || width <= 0) return;
    setState(() {
      _dragging = true;
      _dragMs = (dx / width).clamp(0.0, 1.0) * durationMs;
    });
  }

  void _commit() {
    final target = _dragMs;
    setState(() {
      _dragging = false;
      _dragMs = null;
    });
    if (target == null) return;
    widget.onSeek(Duration(milliseconds: target.round()));
  }

  void _cancel() {
    if (!_dragging && _dragMs == null) return;
    setState(() {
      _dragging = false;
      _dragMs = null;
    });
  }

  // ── 精调（长按）──────────────────────────────────────────────

  Future<void> _openPrecision(Duration from) async {
    final state = ref.read(longAudioProvider);
    if (widget.duration <= Duration.zero) return;
    HapticFeedback.selectionClick();
    final box = _trackKey.currentContext?.findRenderObject();
    final anchor = box is RenderBox && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
    final picked = await showLongAudioPrecisionOverlay(
      context: context,
      anchor: anchor,
      duration: widget.duration,
      initial: from,
      heardEdge: state.heardEdge,
      // 横屏（大读数 / 更宽的栏）给 ±60 秒，竖屏与方屏 ±30 秒。
      span: widget.legend == null
          ? kPrecisionSpanPortrait
          : kPrecisionSpanLandscape,
    );
    if (picked == null || !mounted) return;
    ref.read(longAudioProvider.notifier).dismissResumeOffer();
    widget.onSeek(picked);
  }

  void _nudge(Duration delta) {
    final position = ref.read(positionProvider);
    var target = position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (target > widget.duration) target = widget.duration;
    HapticFeedback.selectionClick();
    ref.read(longAudioProvider.notifier).dismissResumeOffer();
    widget.onSeek(target);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final state = ref.watch(longAudioProvider);
    final duration = widget.duration;

    // 整块（读数 / 轨道 / 刻度 / 元信息）都用同一个 key 锚定。
    return Column(
      key: _trackKey,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildReadoutRow(colors, duration),
        const SizedBox(height: BmTokens.s1),
        _buildTrack(colors, state, duration),
        if (widget.showRuler) ...[
          const SizedBox(height: BmTokens.s1),
          _buildRuler(colors, duration),
        ],
        if (widget.legend != null) ...[
          const SizedBox(height: BmTokens.s1),
          widget.legend!,
        ],
        const SizedBox(height: BmTokens.s2 - 2),
        _buildMetaRow(colors, state, duration),
      ],
    );
  }

  // ── 第一行 ──────────────────────────────────────────────────

  Widget _buildReadoutRow(BmColors colors, Duration duration) {
    final type = context.bmType;
    final durationMs = duration.inMilliseconds;
    return Row(
      children: [
        if (widget.showNudge) ...[
          _NudgeCapsule(
            label: '−30s',
            semanticLabel: '后退 30 秒',
            onTap: () => _nudge(const Duration(seconds: -30)),
          ),
          const SizedBox(width: BmTokens.s2),
        ],
        Expanded(
          child: _Playhead(
            builder: (context, position) {
              final shown = _dragMs == null
                  ? position
                  : Duration(milliseconds: _dragMs!.round());
              final clamped = durationMs <= 0
                  ? Duration.zero
                  : Duration(
                      milliseconds: shown.inMilliseconds.clamp(0, durationMs),
                    );
              // 大读数保持字号
              return Row(
                children: [
                  Text(
                    formatDuration(clamped),
                    maxLines: 1,
                    style: BmTypography.numeric(
                      TextStyle(
                        fontSize: widget.readoutFontSize,
                        fontWeight: FontWeight.w700,
                        letterSpacing: widget.readoutFontSize >= 36
                            ? -1.2
                            : -0.5,
                        height: 1.1,
                        color: colors.stageText,
                      ),
                    ),
                  ),
                  const SizedBox(width: BmTokens.s2),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Text(
                        formatRemainingLabel(duration - clamped),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BmTypography.numeric(
                          type.caption.copyWith(
                            color: colors.stageTextSecondary.withValues(
                              alpha: 0.68,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        const SizedBox(width: BmTokens.s2),
        _NudgeCapsule(
          label: '+30s',
          semanticLabel: '前进 30 秒',
          onTap: () => _nudge(const Duration(seconds: 30)),
        ),
      ],
    );
  }

  // ── 第二行 ──────────────────────────────────────────────────

  Widget _buildTrack(BmColors colors, LongAudioState state, Duration duration) {
    final durationMs = duration.inMilliseconds.toDouble();
    const hitH = LongAudioTimeline.trackHitHeight;
    const trackH = LongAudioTimeline.trackHeight;

    return Semantics(
      slider: true,
      label: '播放进度',
      hint: '长按进入精调',
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          double xOf(int ms) => durationMs <= 0 ? 0 : ms / durationMs * width;

          return GestureDetector(
            key: LongAudioTimeline.trackGestureKey,
            behavior: HitTestBehavior.opaque,
            onTapDown: (details) => _previewAt(details.localPosition.dx, width),
            onTapUp: (_) => _commit(),
            onTapCancel: _cancel,
            // 长按取「按住的位置」作为精调起点，而不是当前播放位置。
            onLongPressStart: (details) {
              _cancel();
              final ms = durationMs <= 0
                  ? 0
                  : (details.localPosition.dx / width * durationMs)
                        .clamp(0.0, durationMs)
                        .round();
              _openPrecision(Duration(milliseconds: ms));
            },
            onHorizontalDragStart: (details) =>
                _previewAt(details.localPosition.dx, width),
            onHorizontalDragUpdate: (details) =>
                _previewAt(details.localPosition.dx, width),
            onHorizontalDragEnd: (_) => _commit(),
            onHorizontalDragCancel: _cancel,
            child: SizedBox(
              height: hitH,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  // 底槽
                  Positioned(
                    left: 0,
                    right: 0,
                    top: (hitH - trackH) / 2,
                    height: trackH,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.26),
                        borderRadius: BorderRadius.circular(trackH / 2),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.10),
                        ),
                      ),
                    ),
                  ),
                  // 已听区段：与「当前进度」分开画 —— 长音频里两者不是一回事
                  for (final range in state.heard)
                    Positioned(
                      left: xOf(range.startMs),
                      width: (xOf(range.endMs) - xOf(range.startMs)).clamp(
                        2.0,
                        width,
                      ),
                      top: (hitH - trackH) / 2,
                      height: trackH,
                      child: const IgnorePointer(child: _HeardBar()),
                    ),
                  // 我的标记
                  for (final bookmark in state.bookmarks)
                    Positioned(
                      left:
                          xOf(bookmark.at.inMilliseconds) -
                          LongAudioTimeline.markerWidth / 2,
                      top: 0,
                      child: IgnorePointer(
                        child: _MarkerLine(
                          color: colors.marker,
                          height: LongAudioTimeline.trackHitHeight,
                        ),
                      ),
                    ),
                  // 游标
                  _Playhead(
                    builder: (context, position) {
                      final shown =
                          _dragMs ?? position.inMilliseconds.toDouble();
                      final fraction = durationMs <= 0
                          ? 0.0
                          : (shown / durationMs).clamp(0.0, 1.0);
                      return Positioned(
                        left: fraction * width - 2.5,
                        top: (hitH - 16) / 2,
                        child: IgnorePointer(
                          child: Container(
                            width: 5,
                            height: 16,
                            decoration: BoxDecoration(
                              color: colors.stageText,
                              borderRadius: BorderRadius.circular(3),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.45),
                                  spreadRadius: 2,
                                ),
                                BoxShadow(
                                  color: Colors.white.withValues(alpha: 0.55),
                                  blurRadius: 14,
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // ── 第三行 ──────────────────────────────────────────────────

  Widget _buildRuler(BmColors colors, Duration duration) {
    final type = context.bmType;
    final ticks = timelineTicks(duration, maxTicks: widget.compact ? 2 : 4);
    final totalMs = duration.inMilliseconds;
    final labelStyle = BmTypography.numeric(
      type.micro.copyWith(
        fontSize: 10,
        color: colors.stageText.withValues(alpha: 0.40),
      ),
    );

    return SizedBox(
      height: 15,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          double xOf(Duration at) =>
              totalMs <= 0 ? 0 : at.inMilliseconds / totalMs * width;

          return Stack(
            clipBehavior: Clip.none,
            children: [
              for (final tick in ticks)
                Positioned(
                  left: xOf(tick).clamp(0.0, width),
                  top: 0,
                  child: Container(
                    width: 1,
                    height: 4,
                    color: colors.stageText.withValues(alpha: 0.20),
                  ),
                ),
              for (final tick in ticks)
                _rulerLabel(tick, ticks, xOf(tick), width, labelStyle),
            ],
          );
        },
      ),
    );
  }

  /// 首末刻度贴边（否则最右那个会被裁掉），中间居中。
  Widget _rulerLabel(
    Duration tick,
    List<Duration> ticks,
    double x,
    double width,
    TextStyle style,
  ) {
    final label = Text(
      formatTimelineLabel(tick, widget.duration),
      style: style,
    );
    if (tick == Duration.zero) {
      return Positioned(left: 0, top: 3, child: label);
    }
    if (tick == ticks.last) {
      return Positioned(right: 0, top: 3, child: label);
    }
    return Positioned(
      left: x,
      top: 3,
      child: FractionalTranslation(
        translation: const Offset(-0.5, 0),
        child: label,
      ),
    );
  }

  // ── 第四行 ──────────────────────────────────────────────────

  Widget _buildMetaRow(
    BmColors colors,
    LongAudioState state,
    Duration duration,
  ) {
    final type = context.bmType;
    final style = BmTypography.numeric(
      type.micro.copyWith(color: colors.stageText.withValues(alpha: 0.46)),
    );
    final ratio = (state.heardRatio * 100).round();
    // 横屏把「已听占比」放进图例了（与标记图例并列），这里不再重复一遍；
    // 竖屏 / 方屏没有图例，占比就落在这行。
    final showRatio = widget.legend == null && state.heard.isNotEmpty;
    return Row(
      children: [
        if (widget.centerLabel != null) ...[
          widget.centerLabel!,
          const SizedBox(width: BmTokens.s2 + 2),
        ],
        Text('共 ${formatDuration(duration)}', style: style),
        if (showRatio) ...[
          const SizedBox(width: BmTokens.s2),
          Container(
            width: 2,
            height: 2,
            decoration: BoxDecoration(
              color: colors.stageText.withValues(alpha: 0.30),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: BmTokens.s2),
          Text('已听 $ratio%', style: style),
        ],
      ],
    );
  }
}

/// 只订阅播放进度的最小单元：读数与游标各用一个，详情页本身不读进度。
class _Playhead extends ConsumerWidget {
  const _Playhead({required this.builder});

  final Widget Function(BuildContext context, Duration position) builder;

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      builder(context, ref.watch(positionProvider));
}

/// 已听区段（灰带）。
class _HeardBar extends StatelessWidget {
  const _HeardBar();

  @override
  Widget build(BuildContext context) {
    const trackH = LongAudioTimeline.trackHeight;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.44),
        borderRadius: BorderRadius.circular(trackH / 2),
      ),
    );
  }
}

/// 标记竖线（金），上下各超出轨道一点，方便在小屏上点中。
class _MarkerLine extends StatelessWidget {
  const _MarkerLine({required this.color, required this.height});

  final Color color;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: LongAudioTimeline.markerWidth,
      height: height,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(2),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.40),
            spreadRadius: 2,
          ),
        ],
      ),
    );
  }
}

/// −30s / +30s 胶囊。
class _NudgeCapsule extends StatelessWidget {
  const _NudgeCapsule({
    required this.label,
    required this.onTap,
    this.semanticLabel,
  });

  final String label;
  final VoidCallback onTap;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return BmPressable(
      onTap: onTap,
      borderRadius: BmTokens.rPillAll,
      pressScale: BmMotion.pressScale,
      overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
      semanticLabel: semanticLabel,
      child: Container(
        height: 26,
        constraints: const BoxConstraints(minWidth: 46),
        padding: const EdgeInsets.symmetric(horizontal: BmTokens.s2 + 1),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.08),
          borderRadius: BmTokens.rPillAll,
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: BmTypography.numeric(
            type.micro.copyWith(
              fontSize: 11,
              color: colors.stageText.withValues(alpha: 0.78),
            ),
          ),
        ),
      ),
    );
  }
}
