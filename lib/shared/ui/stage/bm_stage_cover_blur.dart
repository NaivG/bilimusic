import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui' show Canvas, ImageFilter, Paint, Rect;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import 'package:bilimusic/domain/bili_image.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/utils/animations.dart';

/// 详情页 Stage 封面渐进模糊的着色器资源。
const String _stageCoverBlurShader = 'assets/shaders/stage_cover_blur.frag';

/// 封面放大系数：多留一圈，避免模糊采样到图片边界后四边发黑。
const double _stageCoverZoom = 1.12;

/// 封面的解码宽度上限，与列表 / 详情封面保持同一档位。
const int _stageCoverDecodeWidth = 960;

ui.FragmentProgram? _stageCoverBlurProgram;
bool _stageCoverBlurReady = false;
bool _stageCoverBlurFailed = false;
Future<bool>? _stageCoverBlurPrecache;

/// 预载 Stage 封面渐进模糊着色器（幂等）。
///
/// 返回是否已就绪；加载失败只记录日志并返回 false，由调用方退回整层高斯模糊。
Future<bool> precacheStageCoverBlur() {
  return _stageCoverBlurPrecache ??= () async {
    try {
      _stageCoverBlurProgram = await ui.FragmentProgram.fromAsset(
        _stageCoverBlurShader,
      );
      _stageCoverBlurReady = true;
      _stageCoverBlurFailed = false;
    } on Object catch (error, stack) {
      _stageCoverBlurProgram = null;
      _stageCoverBlurReady = false;
      debugPrint('[StageBackdrop] 渐进模糊着色器加载失败，回退整层高斯模糊: $error\n$stack');
      // 允许后续详情页重建时重试。
      _stageCoverBlurPrecache = null;
    }
    return _stageCoverBlurReady;
  }();
}

void _markStageCoverBlurFailed(Object error, StackTrace stack) {
  if (_stageCoverBlurFailed) return;
  _stageCoverBlurFailed = true;
  debugPrint('[StageBackdrop] 渐进模糊烘焙失败，回退整层高斯模糊: $error\n$stack');
}

/// 封面偏好设置分级模糊层：渐进模糊着色器预热后，把当前封面预烘焙成一张
/// 全分辨率贴图并缓存，后续帧只做贴图合成；跨封面切换时交叉淡入淡出。
///
/// 预烘焙后稳态每帧几乎零成本。
/// 着色器未就绪 / 加载失败 / 烘焙失败时退回整层高斯模糊（`ImageFilter.blur`）。
class BmStageCoverBlur extends StatefulWidget {
  const BmStageCoverBlur({
    super.key,
    required this.coverUrl,
    this.cacheManager,
  });

  /// 封面地址；为空时本层不绘制内容。
  final String coverUrl;

  /// 封面纹理使用的磁盘缓存；不传则用 `CachedNetworkImage` 的默认缓存。
  final BaseCacheManager? cacheManager;

  @override
  State<BmStageCoverBlur> createState() => _BmStageCoverBlurState();
}

class _BmStageCoverBlurState extends State<BmStageCoverBlur> {
  bool _ready = _stageCoverBlurReady && !_stageCoverBlurFailed;

  // 回退路径的封面子树缓存：页面每帧都会因播放进度重建，避免重复新建
  // CachedNetworkImage / ImageProvider、重新 resolve 图片。
  Widget? _fallbackChild;
  String? _fallbackUrl;
  BaseCacheManager? _fallbackCacheManager;

  @override
  void initState() {
    super.initState();
    if (!_ready) unawaited(_resolvePrecache());
  }

  Future<void> _resolvePrecache() async {
    final ready = await precacheStageCoverBlur();
    if (!mounted || !ready) return;
    setState(() => _ready = true);
  }

  void _handleBakeFailed(Object error, StackTrace stack) {
    _markStageCoverBlurFailed(error, stack);
    if (!mounted || !_ready) return;
    setState(() => _ready = false);
  }

  Widget _buildFallbackCover() {
    if (_fallbackChild != null &&
        _fallbackUrl == widget.coverUrl &&
        identical(_fallbackCacheManager, widget.cacheManager)) {
      return _fallbackChild!;
    }
    _fallbackUrl = widget.coverUrl;
    _fallbackCacheManager = widget.cacheManager;
    return _fallbackChild = KeyedSubtree(
      key: ValueKey<String>(widget.coverUrl),
      child: Transform.scale(
        scale: _stageCoverZoom,
        child: CachedNetworkImage(
          imageUrl: biliWideUrl(widget.coverUrl, _stageCoverDecodeWidth),
          memCacheWidth: _stageCoverDecodeWidth,
          fit: BoxFit.cover,
          fadeInDuration: BmMotion.medium,
          fadeOutDuration: Duration.zero,
          placeholder: (context, url) => const SizedBox.shrink(),
          errorWidget: (context, url, error) => const SizedBox.shrink(),
          cacheManager: widget.cacheManager,
        ),
      ),
    );
  }

  Widget _buildSwitcher(Widget child) {
    return AnimatedSwitcher(
      duration: fadeDuration(context, BmMotion.backdrop),
      switchInCurve: BmMotion.linear,
      switchOutCurve: BmMotion.linear,
      transitionBuilder: switcherFadeTransition,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        fit: StackFit.expand,
        children: [...previousChildren, ?currentChild],
      ),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_ready && _stageCoverBlurProgram != null) {
      return _buildSwitcher(
        _StageCoverBaked(
          key: ValueKey<String>(widget.coverUrl),
          coverUrl: widget.coverUrl,
          cacheManager: widget.cacheManager,
          onBakeFailed: _handleBakeFailed,
        ),
      );
    }
    return ImageFiltered(
      imageFilter: ImageFilter.blur(
        sigmaX: BmTokens.stageCoverBlurSigma,
        sigmaY: BmTokens.stageCoverBlurSigma,
      ),
      child: _buildSwitcher(_buildFallbackCover()),
    );
  }
}

/// 单张封面的解析 + 预烘焙 + 显示。
///
/// 按 `(coverUrl, cacheManager)` 解析出解码后的 `ui.Image`，按当前布局物理
/// 像素尺寸烘焙一次渐进模糊；窗口尺寸 / DPR 变化时重建贴图，URL 变化时由
/// 外层 `AnimatedSwitcher` 保留旧实例直到淡出结束。
class _StageCoverBaked extends StatefulWidget {
  const _StageCoverBaked({
    super.key,
    required this.coverUrl,
    required this.onBakeFailed,
    this.cacheManager,
  });

  final String coverUrl;
  final BaseCacheManager? cacheManager;
  final void Function(Object error, StackTrace stack) onBakeFailed;

  @override
  State<_StageCoverBaked> createState() => _StageCoverBakedState();
}

class _StageCoverBakedState extends State<_StageCoverBaked> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageInfo? _sourceInfo;
  ui.Image? _baked;
  int _bakedWidth = 0;
  int _bakedHeight = 0;
  bool _resolved = false;
  bool _reportedBakeFailure = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_resolved) return;
    _resolved = true;
    _resolveCover();
  }

  @override
  void didUpdateWidget(_StageCoverBaked oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coverUrl != widget.coverUrl ||
        !identical(oldWidget.cacheManager, widget.cacheManager)) {
      _resolveCover();
    }
  }

  @override
  void dispose() {
    _detachStream();
    _sourceInfo?.dispose();
    _baked?.dispose();
    super.dispose();
  }

  void _detachStream() {
    final listener = _listener;
    if (listener != null) _stream?.removeListener(listener);
    _listener = null;
    _stream = null;
  }

  void _resolveCover() {
    _detachStream();
    _sourceInfo?.dispose();
    _sourceInfo = null;
    _replaceBaked(null);
    _reportedBakeFailure = false;
    if (widget.coverUrl.isEmpty) return;

    final ImageProvider provider = ResizeImage.resizeIfNeeded(
      _stageCoverDecodeWidth,
      null,
      CachedNetworkImageProvider(
        biliWideUrl(widget.coverUrl, _stageCoverDecodeWidth),
        cacheManager: widget.cacheManager,
      ),
    );
    final stream = provider.resolve(createLocalImageConfiguration(context));
    final listener = ImageStreamListener(_handleImage, onError: _handleError);
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _handleImage(ImageInfo info, bool synchronousCall) {
    if (!mounted) {
      info.dispose();
      return;
    }
    final old = _sourceInfo;
    _sourceInfo = info;
    old?.dispose();
    if (!synchronousCall) setState(() {});
  }

  void _handleError(Object error, StackTrace? stackTrace) {
    // 与旧 CachedNetworkImage 的 errorWidget 一致：加载失败时不画封面层。
  }

  void _replaceBaked(ui.Image? next) {
    final old = _baked;
    _baked = next;
    if (old != null && !identical(old, next)) _disposeAfterFrame(old);
  }

  void _disposeAfterFrame(ui.Image image) {
    WidgetsBinding.instance.addPostFrameCallback((_) => image.dispose());
  }

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: const ValueKey<String>('bm-stage-cover-blur'),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final logical = constraints.biggest;
          if (logical.isEmpty || !logical.isFinite) {
            return const SizedBox.shrink();
          }
          final dpr = MediaQuery.devicePixelRatioOf(context);
          final width = math.max(1, (logical.width * dpr).round());
          final height = math.max(1, (logical.height * dpr).round());
          final source = _sourceInfo?.image;
          final program = _stageCoverBlurProgram;
          if (source != null && program != null) {
            if (_baked == null ||
                _bakedWidth != width ||
                _bakedHeight != height) {
              try {
                final image = _bakeStageCoverBlur(
                  program: program,
                  source: source,
                  width: width,
                  height: height,
                  sigma: BmTokens.stageCoverBlurSigma,
                );
                final old = _baked;
                _baked = image;
                _bakedWidth = width;
                _bakedHeight = height;
                if (old != null) _disposeAfterFrame(old);
              } on Object catch (error, stack) {
                if (!_reportedBakeFailure) {
                  _reportedBakeFailure = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    widget.onBakeFailed(error, stack);
                  });
                }
              }
            }
          }
          final image = _baked;
          return AnimatedOpacity(
            opacity: image == null ? 0.0 : 1.0,
            duration: fadeDuration(context, BmMotion.medium),
            curve: BmMotion.linear,
            child: RawImage(
              key: const ValueKey<String>('bm-stage-cover-image'),
              image: image,
              fit: BoxFit.fill,
              filterQuality: FilterQuality.low,
            ),
          );
        },
      ),
    );
  }
}

/// 将封面按 `BoxFit.cover * 1.12` 画进全分辨率底图，再做两 pass 渐进模糊。
ui.Image _bakeStageCoverBlur({
  required ui.FragmentProgram program,
  required ui.Image source,
  required int width,
  required int height,
  required double sigma,
}) {
  final base = _drawCoverBase(source, width, height);
  try {
    final horizontal = _blurPass(program, base, width, height, sigma, 0);
    try {
      return _blurPass(program, horizontal, width, height, sigma, 1);
    } finally {
      horizontal.dispose();
    }
  } finally {
    base.dispose();
  }
}

ui.Image _drawCoverBase(ui.Image source, int width, int height) {
  final w = width.toDouble();
  final h = height.toDouble();
  final scale = math.max(w / source.width, h / source.height) * _stageCoverZoom;
  final dstWidth = source.width * scale;
  final dstHeight = source.height * scale;
  final rect = Rect.fromLTWH(0, 0, w, h);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, rect);
  canvas.drawImageRect(
    source,
    Rect.fromLTWH(0, 0, source.width.toDouble(), source.height.toDouble()),
    Rect.fromCenter(
      center: Offset(w / 2, h / 2),
      width: dstWidth,
      height: dstHeight,
    ),
    Paint()..filterQuality = FilterQuality.low,
  );
  final picture = recorder.endRecording();
  try {
    return picture.toImageSync(width, height);
  } finally {
    picture.dispose();
  }
}

ui.Image _blurPass(
  ui.FragmentProgram program,
  ui.Image input,
  int width,
  int height,
  double sigma,
  double direction,
) {
  final shader = program.fragmentShader();
  final rect = Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, rect);
  try {
    shader.setImageSampler(0, input);
    shader.setFloat(0, width.toDouble());
    shader.setFloat(1, height.toDouble());
    shader.setFloat(2, sigma);
    shader.setFloat(3, direction);
    canvas.drawRect(rect, Paint()..shader = shader);
    final picture = recorder.endRecording();
    try {
      return picture.toImageSync(width, height);
    } finally {
      picture.dispose();
    }
  } finally {
    shader.dispose();
  }
}
