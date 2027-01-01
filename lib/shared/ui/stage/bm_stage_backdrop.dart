import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import 'package:bilimusic/domain/detail_background_style.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/stage/bm_stage_cover_blur.dart';
import 'package:bilimusic/shared/ui/stage/bm_stage_fluid.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';

export 'package:bilimusic/shared/ui/stage/bm_stage_cover_blur.dart'
    show precacheStageCoverBlur;
export 'package:bilimusic/shared/ui/stage/bm_stage_fluid.dart'
    show precacheStageFluidShader;

/// 详情页 Stage 背景：不透明纯黑底 + 按样式区分的封面层。
///
/// 作为全屏背景层使用（放在 `Positioned.fill` 或紧约束里）。底座是不透明
/// 纯黑。
/// [DetailBackgroundStyle.solid] 铺封面主色压暗后的纯色底；
/// [DetailBackgroundStyle.blur] 以 [BmAlpha.stageCover] 不透明度叠预烘焙的
/// 渐进高斯模糊封面；
/// [DetailBackgroundStyle.fluid] 叠实时渲染的动态流体封面。
/// 没有封面时 blur / fluid 都退回主色色雾层。
/// 色彩过渡只在 [dominantColor] 变化时做一次 [BmMotion.backdrop]。
class BmStageBackdrop extends StatefulWidget {
  const BmStageBackdrop({
    super.key,
    this.coverUrl = '',
    this.dominantColor,
    this.fallbackColor = const Color(0xFF6D7CFF),
    this.style = DetailBackgroundStyle.fluid,
    this.cacheManager,
  });

  /// 封面地址；为空时只显示流体色层。
  final String coverUrl;

  /// 封面主色：色雾层用它的同色相加深版；纯色样式直接铺成纯色底。
  ///
  /// 为空时色雾层用 [fallbackColor]，纯色底保持纯黑。
  final Color? dominantColor;

  /// 主导色缺失 / 无彩色时的品牌色兜底。
  final Color fallbackColor;

  /// 详情页背景样式（设置里的「详情页背景样式」）。
  final DetailBackgroundStyle style;

  /// 封面纹理使用的磁盘缓存；不传则用 [CachedNetworkImage] 的默认缓存。
  final BaseCacheManager? cacheManager;

  @override
  State<BmStageBackdrop> createState() => _BmStageBackdropState();
}

class _BmStageBackdropState extends State<BmStageBackdrop>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late _StagePalette _from;
  late _StagePalette _to;

  @override
  void initState() {
    super.initState();
    _from = _StagePalette.from(
      widget.dominantColor,
      fallback: widget.fallbackColor,
    );
    _to = _from;
    _controller = AnimationController(vsync: this, duration: BmMotion.backdrop)
      ..value = 1;
  }

  @override
  void didUpdateWidget(BmStageBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dominantColor != widget.dominantColor ||
        oldWidget.fallbackColor != widget.fallbackColor) {
      final target = _StagePalette.from(
        widget.dominantColor,
        fallback: widget.fallbackColor,
      );
      final usesBlobFallback =
          widget.style != DetailBackgroundStyle.solid &&
          widget.coverUrl.isEmpty;
      if (!usesBlobFallback) {
        // 有封面（或纯色样式）时色雾层不参与绘制，直接落色，避免空跑
        // 400ms ticker。
        _from = target;
        _to = target;
        _controller.value = 1;
      } else {
        _animateTo(target);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _animateTo(_StagePalette target) {
    // 快速切歌时从上一次过渡的中间态接着走，避免颜色跳回起点。
    _from = _paletteAt(_controller.value);
    _to = target;
    if (reduceMotionOf(context)) {
      _controller.value = 1;
    } else {
      _controller.forward(from: 0);
    }
  }

  _StagePalette _paletteAt(double raw) {
    if (raw >= 1.0) return _to;
    if (raw <= 0.0) return _from;
    final t = BmMotion.standard.transform(raw);
    return _StagePalette.lerp(_from, _to, t);
  }

  @override
  Widget build(BuildContext context) {
    // 背景在稳态下完全静态：根层与封面 / 流体层各自隔离绘制，
    // 详情页随播放进度重建时不会把整幅背景重新画一遍。
    return RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(
            key: ValueKey<String>('bm-stage-base'),
            color: Colors.black,
          ),
          if (widget.style == DetailBackgroundStyle.solid) ...[
            // 纯色：封面主色纯色底，切歌时做一次颜色过渡。
            AnimatedContainer(
              key: const ValueKey<String>('bm-stage-solid'),
              duration: motionDuration(context, BmMotion.backdrop),
              curve: BmMotion.standard,
              color: _stageSolidColor(widget.dominantColor),
            ),
            const _StageVignette(),
          ] else ...[
            if (widget.coverUrl.isNotEmpty)
              RepaintBoundary(
                child: switch (widget.style) {
                  DetailBackgroundStyle.blur => _buildCoverTexture(),
                  DetailBackgroundStyle.fluid => _buildFluidTexture(),
                  DetailBackgroundStyle.solid => const SizedBox.shrink(),
                },
              )
            else
              RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, _) => CustomPaint(
                    key: const ValueKey<String>('bm-stage-fluid'),
                    painter: _StageFluidPainter(_paletteAt(_controller.value)),
                  ),
                ),
              ),
            const _StageVignette(),
          ],
        ],
      ),
    );
  }

  Widget _buildCoverTexture() {
    return Opacity(
      opacity: BmAlpha.stageCover,
      child: BmStageCoverBlur(
        coverUrl: widget.coverUrl,
        cacheManager: widget.cacheManager,
      ),
    );
  }

  Widget _buildFluidTexture() {
    return Opacity(
      opacity: BmAlpha.stageCover,
      child: BmStageFluid(
        coverUrl: widget.coverUrl,
        cacheManager: widget.cacheManager,
      ),
    );
  }
}

/// 纯色样式的底：把封面主色压到暗色区间。
///
/// 太亮会顶掉白色文字，太暗又看不见色相；无主色时保持纯黑底座。
Color _stageSolidColor(Color? source) {
  if (source == null) return Colors.black;
  final hsl = HSLColor.fromColor(source);
  return hsl
      .withSaturation(hsl.saturation.clamp(0.0, 0.60))
      .withLightness(hsl.lightness.clamp(0.14, 0.40))
      .toColor();
}

/// 无封面时 blur / fluid 的兜底色雾层：几个大尺寸的径向色团叠在纯黑上，
/// 形成色雾。
class _StageFluidPainter extends CustomPainter {
  const _StageFluidPainter(this.palette);

  final _StagePalette palette;

  /// 构图参数：每团色雾由一个大椭圆和一颗偏移卫星组成；alpha 是流体层的
  /// 艺术化叠色，不套用 UI 状态层的固定透明度档位。
  static const List<_FluidBlob> _blobs = <_FluidBlob>[
    _FluidBlob(
      center: Offset(0.30, 0.20),
      radius: Size(0.86, 0.66),
      rotation: -0.28,
      tone: _FluidTone.primary,
      alpha: 0.66,
    ),
    _FluidBlob(
      center: Offset(0.86, 0.38),
      radius: Size(0.70, 0.58),
      rotation: 0.42,
      tone: _FluidTone.secondary,
      alpha: 0.44,
    ),
    _FluidBlob(
      center: Offset(0.18, 0.72),
      radius: Size(0.76, 0.54),
      rotation: -0.18,
      tone: _FluidTone.tertiary,
      alpha: 0.38,
    ),
    _FluidBlob(
      center: Offset(0.70, 0.86),
      radius: Size(0.82, 0.48),
      rotation: 0.16,
      tone: _FluidTone.secondary,
      alpha: 0.34,
    ),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    for (final blob in _blobs) {
      _paintBlob(canvas, size, blob);
    }
  }

  void _paintBlob(Canvas canvas, Size size, _FluidBlob blob) {
    final color = palette.colorFor(blob.tone);
    final center = Offset(
      blob.center.dx * size.width,
      blob.center.dy * size.height,
    );
    final oval = Rect.fromCenter(
      center: center,
      width: blob.radius.width * size.width * 2,
      height: blob.radius.height * size.height * 2,
    );
    final shader = RadialGradient(
      colors: <Color>[
        color.withValues(alpha: blob.alpha),
        color.withValues(alpha: blob.alpha * 0.55),
        color.withValues(alpha: 0),
      ],
      stops: const <double>[0.0, 0.46, 1.0],
    ).createShader(oval);

    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(blob.rotation);
    canvas.translate(-center.dx, -center.dy);
    canvas.drawOval(
      oval,
      Paint()
        ..shader = shader
        ..blendMode = BlendMode.screen,
    );
    canvas.restore();

    // 一颗偏移的小卫星，让色团边缘不那么像标准椭圆。
    final satellite = Rect.fromCenter(
      center: center.translate(
        blob.radius.width * size.width * 0.42,
        -blob.radius.height * size.height * 0.30,
      ),
      width: blob.radius.width * size.width * 1.05,
      height: blob.radius.height * size.height * 0.92,
    );
    final satelliteShader = RadialGradient(
      colors: <Color>[
        color.withValues(alpha: blob.alpha * 0.62),
        color.withValues(alpha: 0),
      ],
    ).createShader(satellite);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(blob.rotation + 0.45);
    canvas.translate(-center.dx, -center.dy);
    canvas.drawOval(
      satellite,
      Paint()
        ..shader = satelliteShader
        ..blendMode = BlendMode.screen,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_StageFluidPainter oldDelegate) =>
      oldDelegate.palette != palette;
}

enum _FluidTone { primary, secondary, tertiary }

class _FluidBlob {
  const _FluidBlob({
    required this.center,
    required this.radius,
    required this.rotation,
    required this.tone,
    required this.alpha,
  });

  final Offset center;
  final Size radius;
  final double rotation;
  final _FluidTone tone;
  final double alpha;
}

/// 由封面主导色推导出的三档色雾：同色相加深、邻近色相偏移、更暗的补色。
class _StagePalette {
  const _StagePalette({
    required this.primary,
    required this.secondary,
    required this.tertiary,
  });

  final Color primary;
  final Color secondary;
  final Color tertiary;

  Color colorFor(_FluidTone tone) {
    switch (tone) {
      case _FluidTone.primary:
        return primary;
      case _FluidTone.secondary:
        return secondary;
      case _FluidTone.tertiary:
        return tertiary;
    }
  }

  static _StagePalette from(Color? source, {required Color fallback}) {
    var hsl = HSLColor.fromColor(source ?? fallback);
    // 黑白封面没有可用的色相，直接借用主题主色，避免画面只剩一团灰。
    if (source != null && hsl.saturation < 0.08) {
      hsl = HSLColor.fromColor(fallback);
    }
    final lightness = hsl.lightness.clamp(0.24, 0.56);
    final saturation = hsl.saturation.clamp(0.12, 0.78);

    Color tone(double hueShift, double saturationScale, double lightnessScale) {
      final shifted = (hsl.hue + hueShift + 360) % 360;
      return hsl
          .withHue(shifted)
          .withSaturation((saturation * saturationScale).clamp(0.0, 1.0))
          .withLightness((lightness * lightnessScale).clamp(0.06, 0.52))
          .toColor();
    }

    return _StagePalette(
      primary: tone(0, 1.0, 1.0),
      secondary: tone(36, 0.9, 0.82),
      tertiary: tone(-46, 0.8, 0.62),
    );
  }

  static _StagePalette lerp(_StagePalette a, _StagePalette b, double t) {
    return _StagePalette(
      primary: Color.lerp(a.primary, b.primary, t)!,
      secondary: Color.lerp(a.secondary, b.secondary, t)!,
      tertiary: Color.lerp(a.tertiary, b.tertiary, t)!,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is _StagePalette &&
        other.primary == primary &&
        other.secondary == secondary &&
        other.tertiary == tertiary;
  }

  @override
  int get hashCode => Object.hash(primary, secondary, tertiary);
}

/// 顶部轻压暗 + 底部/右侧渐暗，保证白色文字在明亮封面色上也可读。
///
/// 把两层渐变离屏烘焙成一张小图再拉伸贴上去，烘焙图按 1/4 分辨率生成。
class _StageVignette extends StatelessWidget {
  const _StageVignette();

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest;
          if (size.isEmpty || !size.isFinite) return const SizedBox.shrink();
          return CustomPaint(
            key: const ValueKey<String>('bm-stage-vignette'),
            painter: _VignetteImagePainter(_vignetteImageOf(size)),
          );
        },
      ),
    );
  }
}

const LinearGradient _vertical = LinearGradient(
  begin: Alignment.topCenter,
  end: Alignment.bottomCenter,
  colors: <Color>[
    Color(0x24000000),
    Color(0x00000000),
    Color(0x00000000),
    Color(0x52000000),
    Color(0xB8000000),
  ],
  stops: <double>[0.0, 0.12, 0.55, 0.78, 1.0],
);

const LinearGradient _horizontal = LinearGradient(
  begin: Alignment.centerLeft,
  end: Alignment.centerRight,
  colors: <Color>[Color(0x00000000), Color(0x4D000000)],
  stops: <double>[0.40, 1.0],
);

/// 烘焙图缓存：窗口尺寸变化时才重新生成。
final Map<String, ui.Image> _vignetteCache = <String, ui.Image>{};

/// 取（必要时生成）一张按 [size] 等比缩小的渐隐图。
ui.Image _vignetteImageOf(Size size) {
  final key = '${size.width.round()}x${size.height.round()}';
  final cached = _vignetteCache[key];
  if (cached != null) return cached;

  // 线性渐变做双线性放大几乎无损，1/4 分辨率足够；上限再压一手防止超宽屏太大。
  final width = (size.width * 0.25).clamp(8.0, 512.0).round();
  final height = (size.height * 0.25).clamp(8.0, 512.0).round();
  final rect = Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, rect);
  canvas.drawRect(rect, Paint()..shader = _vertical.createShader(rect));
  canvas.drawRect(rect, Paint()..shader = _horizontal.createShader(rect));
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  picture.dispose();

  // 窗口尺寸变化时挪到帧末回收，避免画到已释放的图。
  final stale = _vignetteCache.values.toList();
  _vignetteCache
    ..clear()
    ..[key] = image;
  if (stale.isNotEmpty) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final old in stale) {
        old.dispose();
      }
    });
  }
  return image;
}

class _VignetteImagePainter extends CustomPainter {
  const _VignetteImagePainter(this.image);

  final ui.Image image;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint()..filterQuality = FilterQuality.low,
    );
  }

  @override
  bool shouldRepaint(_VignetteImagePainter oldDelegate) =>
      !identical(oldDelegate.image, image);
}
