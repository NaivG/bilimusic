import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 就地展开的精调面板（长按时间轴触发）。
///
/// 只负责「在 ±30 / ±60 秒的窗口里挑一个位置」：
/// - 窗口铺满整条轨道，拖动就是减速（竖屏约 0.19 秒/像素）；
/// - 轨道内容跟手：向右拖时刻度 / 标签跟着右移，指针下的时刻往回调，
///   与「直接拖动时间轴」的方向一致；
/// - 拖动过程只更新读数，**松手才返回结果**；
/// - 点遮罩 / 上滑取消，返回 null，播放完全不受影响。
///
/// 用 [OverlayEntry] 而不是新路由：它就地盖住时间轴原来的槽位，
/// 不跳页、不换位置，「我在抓这根条」的心智模型保持不变。
///
/// [anchor] 是时间轴在屏幕上的矩形，用来对齐面板；为空时贴屏幕左右边距。
Future<Duration?> showLongAudioPrecisionOverlay({
  required BuildContext context,
  required Rect? anchor,
  required Duration duration,
  required Duration initial,
  required Duration heardEdge,
  Duration span = kPrecisionSpanPortrait,
  Duration? currentPosition,
}) async {
  if (duration <= Duration.zero) return null;
  final overlay = Overlay.of(context, rootOverlay: true);
  final completer = Completer<Duration?>();
  late final OverlayEntry entry;

  void finish(Duration? value) {
    if (entry.mounted) entry.remove();
    if (!completer.isCompleted) completer.complete(value);
  }

  entry = OverlayEntry(
    builder: (overlayContext) => _PrecisionLayer(
      anchor: anchor,
      duration: duration,
      initial: initial,
      heardEdge: heardEdge,
      span: span,
      onDone: finish,
    ),
  );
  overlay.insert(entry);
  return completer.future;
}

class _PrecisionLayer extends StatefulWidget {
  const _PrecisionLayer({
    required this.anchor,
    required this.duration,
    required this.initial,
    required this.heardEdge,
    required this.span,
    required this.onDone,
  });

  final Rect? anchor;
  final Duration duration;
  final Duration initial;
  final Duration heardEdge;
  final Duration span;
  final ValueChanged<Duration?> onDone;

  @override
  State<_PrecisionLayer> createState() => _PrecisionLayerState();
}

class _PrecisionLayerState extends State<_PrecisionLayer>
    with SingleTickerProviderStateMixin {
  late PrecisionSeekWindow _window;
  late final AnimationController _enter;
  late final Animation<double> _fade;
  late final Animation<double> _scale;

  /// 拖动起点（全局 x）与当时的窗口，拖动时按总位移换算，避免累积误差。
  double? _dragStartX;
  late PrecisionSeekWindow _dragStartWindow;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _window = PrecisionSeekWindow(
      center: _initialCenter(),
      span: widget.span,
      duration: widget.duration,
      heardEdge: widget.heardEdge,
    );
    _enter = AnimationController(
      vsync: this,
      duration: BmMotion.medium,
      value: 0,
    );
    final curve = CurvedAnimation(parent: _enter, curve: BmMotion.standard);
    _fade = curve;
    _scale = Tween<double>(begin: 0.94, end: 1).animate(curve);
  }

  bool _entranceStarted = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_entranceStarted) return;
    _entranceStarted = true;
    // reduce motion 要读 MediaQuery，只能在依赖就绪之后取 —— 不能放 initState。
    if (reduceMotionOf(context)) {
      _enter.value = 1;
    } else {
      _enter.forward();
    }
  }

  /// 窗口中心夹在 `[半跨度, 总长 - 半跨度]`；曲目太短时取中点。
  Duration _initialCenter() => _clampCenter(widget.initial);

  Duration _clampCenter(Duration value) {
    final half = widget.span ~/ 2;
    final min = half;
    final max = widget.duration - half;
    if (max <= min) return widget.duration ~/ 2;
    if (value < min) return min;
    if (value > max) return max;
    return value;
  }

  @override
  void dispose() {
    _enter.dispose();
    super.dispose();
  }

  void _finish(Duration? value) {
    if (_finished) return;
    _finished = true;
    widget.onDone(value);
  }

  void _cancel() => _finish(null);

  void _commit() => _finish(_window.center);

  void _shiftByPixels(double dxPixels, double railWidth) {
    if (railWidth <= 0) return;
    final before = _window.start;
    setState(() {
      _window = _dragStartWindow.draggedByPixels(dxPixels, railWidth);
    });
    // 每跨过一整秒震一次。
    if ((_window.start - before).inSeconds.abs() >= 1) {
      HapticFeedback.selectionClick();
    }
  }

  /// 上滑取消（专用纵向拖动）。
  double? _vDragStartY;

  void _onVerticalDragUpdate(double globalY) {
    final start = _vDragStartY;
    if (start == null) return;
    if (globalY - start < -28) _cancel();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final size = MediaQuery.sizeOf(context);
    final anchor = widget.anchor;

    // 面板与时间轴同宽、顶部对齐时间轴块。
    final left = anchor == null
        ? BmTokens.s5
        : (anchor.left - BmTokens.s2).clamp(0.0, size.width);
    final right = anchor == null
        ? BmTokens.s5
        : (size.width - anchor.right - BmTokens.s2).clamp(0.0, size.width);
    final top = anchor == null
        ? size.height * 0.4
        : anchor.top.clamp(0.0, size.height - 120);

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _cancel,
            child: ColoredBox(
              color: Colors.black.withValues(alpha: 0.62 * _fade.value),
            ),
          ),
        ),
        Positioned(
          left: left,
          right: right,
          top: top,
          child: FadeTransition(
            opacity: _fade,
            child: ScaleTransition(
              scale: _scale,
              alignment: Alignment.topCenter,
              child: Semantics(
                container: true,
                label: '精调定位',
                value: formatDuration(_window.center),
                child: GestureDetector(
                  // 面板内上滑 = 取消；水平拖动由轨道自己处理。
                  onVerticalDragStart: (details) =>
                      _vDragStartY = details.globalPosition.dy,
                  onVerticalDragUpdate: (details) =>
                      _onVerticalDragUpdate(details.globalPosition.dy),
                  onVerticalDragEnd: (_) => _vDragStartY = null,
                  onVerticalDragCancel: () => _vDragStartY = null,
                  child: _buildPanel(colors),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPanel(BmColors colors) {
    // OverlayEntry 挂在 Navigator 的 overlay 上，需要补一层 Material。
    return Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.fromLTRB(
          BmTokens.s3 + 2,
          BmTokens.s3 + 2,
          BmTokens.s3 + 2,
          BmTokens.s3,
        ),
        decoration: BoxDecoration(
          color: const Color(0xFF18181B).withValues(alpha: 0.97),
          borderRadius: BmTokens.r18All,
          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.65),
              blurRadius: 60,
              offset: const Offset(0, 24),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(colors),
            const SizedBox(height: BmTokens.s2),
            _buildRail(colors),
            const SizedBox(height: BmTokens.s1 + 2),
            _buildFooter(colors),
            const SizedBox(height: BmTokens.s1 + 2),
            _buildActions(colors),
          ],
        ),
      ),
    );
  }

  /// 松手 / 上滑手势路径。
  Widget _buildActions(BmColors colors) {
    final type = context.bmType;
    Widget button(String label, {required bool solid}) {
      return Expanded(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: solid ? _commit : _cancel,
          child: Container(
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: solid
                  ? Colors.white
                  : Colors.white.withValues(alpha: 0.07),
              borderRadius: BmTokens.r10All,
            ),
            child: Text(
              label,
              style: type.label.copyWith(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: solid
                    ? Colors.black87
                    : Colors.white.withValues(alpha: 0.82),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        button('取消', solid: false),
        const SizedBox(width: BmTokens.s2),
        button('定位到 ${formatDuration(_window.center)}', solid: true),
      ],
    );
  }

  Widget _buildHeader(BmColors colors) {
    final type = context.bmType;
    final delta = _window.deltaFrom(widget.initial);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          formatDuration(_window.center),
          style: BmTypography.numeric(
            TextStyle(
              fontSize: 26,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.5,
              color: colors.stageText,
            ),
          ),
        ),
        const SizedBox(width: BmTokens.s2 + 1),
        Container(
          height: 19,
          padding: const EdgeInsets.symmetric(horizontal: BmTokens.s2 - 1),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.09),
            borderRadius: BmTokens.rPillAll,
          ),
          alignment: Alignment.center,
          child: Text(
            formatSignedDelta(delta),
            style: BmTypography.numeric(
              type.micro.copyWith(
                fontSize: 11,
                color: Colors.white.withValues(alpha: 0.72),
              ),
            ),
          ),
        ),
        const Spacer(),
        Text(
          '窗口 ±${widget.span.inSeconds ~/ 2} 秒',
          style: type.micro.copyWith(
            fontSize: 10.5,
            color: Colors.white.withValues(alpha: 0.40),
          ),
        ),
      ],
    );
  }

  Widget _buildRail(BmColors colors) {
    final type = context.bmType;
    final labels = _window.labels;
    final edge = _window.heardEdgeFraction;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (details) {
            // 点哪儿就把窗口中心挪到哪儿（按窗口内比例换算）。
            final fraction = width <= 0
                ? 0.5
                : (details.localPosition.dx / width).clamp(0.0, 1.0);
            final target =
                _window.start +
                Duration(
                  milliseconds: (fraction * widget.span.inMilliseconds).round(),
                );
            setState(() {
              _window = PrecisionSeekWindow(
                center: _clampCenter(target),
                span: widget.span,
                duration: widget.duration,
                heardEdge: widget.heardEdge,
              );
            });
          },
          onHorizontalDragStart: (details) {
            _dragStartX = details.globalPosition.dx;
            _dragStartWindow = _window;
          },
          onHorizontalDragUpdate: (details) {
            final start = _dragStartX;
            if (start == null) return;
            _shiftByPixels(details.globalPosition.dx - start, width);
          },
          onHorizontalDragEnd: (_) => _dragStartX = null,
          onHorizontalDragCancel: () => _dragStartX = null,
          child: Container(
            height: 56,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.04),
              borderRadius: BmTokens.r9All,
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              children: [
                // 已听边界：指针落在它右边就是「还没听过」的位置。
                if (edge != null)
                  Positioned(
                    left: edge * width,
                    top: 0,
                    bottom: 0,
                    child: IgnorePointer(
                      child: Container(
                        width: 1,
                        color: Colors.white.withValues(alpha: 0.22),
                      ),
                    ),
                  ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 7,
                  child: IgnorePointer(
                    child: CustomPaint(
                      painter: _TickPainter(
                        minorCount: _window.minorTickCount,
                        majorEvery: 5,
                        minorColor: Colors.white.withValues(alpha: 0.22),
                        majorColor: Colors.white.withValues(alpha: 0.40),
                      ),
                    ),
                  ),
                ),
                for (final at in labels)
                  Positioned(
                    left: (_window.fractionOf(at) * width).clamp(0, width),
                    top: 7,
                    child: IgnorePointer(
                      child: FractionalTranslation(
                        translation: const Offset(-0.5, 0),
                        child: Text(
                          formatDuration(at),
                          style: BmTypography.numeric(
                            type.micro.copyWith(
                              fontSize: 10,
                              color: Colors.white.withValues(alpha: 0.44),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  left: (_window.needleFraction * width - 1).clamp(0, width),
                  top: 0,
                  bottom: 0,
                  width: 2,
                  child: IgnorePointer(
                    child: Column(
                      children: [
                        // 指针头：8×8 圆点用 Transform 居中。
                        SizedBox(
                          width: 2,
                          height: 8,
                          child: OverflowBox(
                            maxWidth: 8,
                            alignment: Alignment.center,
                            child: Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: colors.marker,
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                        ),
                        Expanded(
                          child: Container(
                            color: colors.marker,
                            // 指针竖线加一点发光，方便在暗轨上找。
                            foregroundDecoration: const BoxDecoration(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildFooter(BmColors colors) {
    final type = context.bmType;
    final style = type.micro.copyWith(
      fontSize: 11,
      color: Colors.white.withValues(alpha: 0.42),
    );
    return Row(
      children: [
        Text('每秒一格', style: style),
        const Spacer(),
        Text(
          '松手定位 · 上滑取消',
          style: style.copyWith(
            color: Colors.white.withValues(alpha: 0.74),
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

/// 精调轨道底部的秒刻度。
class _TickPainter extends CustomPainter {
  const _TickPainter({
    required this.minorCount,
    required this.majorEvery,
    required this.minorColor,
    required this.majorColor,
  });

  final int minorCount;
  final int majorEvery;
  final Color minorColor;
  final Color majorColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (minorCount <= 0 || size.width <= 0) return;
    final minor = Paint()
      ..color = minorColor
      ..strokeWidth = 1;
    final major = Paint()
      ..color = majorColor
      ..strokeWidth = 1;
    for (var i = 0; i <= minorCount; i++) {
      final x = size.width * i / minorCount;
      final isMajor = i % majorEvery == 0;
      final h = isMajor ? size.height : size.height * 0.55;
      canvas.drawLine(
        Offset(x, size.height - h),
        Offset(x, size.height),
        isMajor ? major : minor,
      );
    }
  }

  @override
  bool shouldRepaint(_TickPainter old) =>
      old.minorCount != minorCount ||
      old.minorColor != minorColor ||
      old.majorColor != majorColor;
}
