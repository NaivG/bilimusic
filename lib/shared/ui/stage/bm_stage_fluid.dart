import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import 'package:bilimusic/domain/bili_image.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/stage/bm_stage_cover_blur.dart';

/// 详情页动态流体背景的着色器资源。
const String _stageFluidShader = 'assets/shaders/stage_fluid.frag';

/// 封面预处理的尺寸：与 AMLL MeshGradientRenderer 同级的小纹理，
/// 上屏时只做采样与扭曲，避免全分辨率逐像素处理。
const int _stageFluidTextureSize = 64;

/// 封面的解码宽度上限，与列表 / 详情封面保持同一档位。
const int _stageFluidDecodeWidth = 960;

/// 流体动画帧率上限，30 FPS 足够表现慢速流动并省电。
const double _stageFluidMaxFps = 30.0;

/// 单帧最大时间步长（秒），切后台回来时不至于让动画突然跳一大段。
const double _stageFluidMaxDelta = 0.1;

ui.FragmentProgram? _stageFluidProgram;
bool _stageFluidReady = false;
bool _stageFluidFailed = false;
Future<bool>? _stageFluidPrecache;

/// 预载动态流体着色器（幂等）。
///
/// 返回是否已就绪；加载失败时返回 false，由 [BmStageFluid] 回退到高斯模糊。
Future<bool> precacheStageFluidShader() {
  return _stageFluidPrecache ??= () async {
    try {
      _stageFluidProgram = await ui.FragmentProgram.fromAsset(
        _stageFluidShader,
      );
      _stageFluidReady = true;
      _stageFluidFailed = false;
    } on Object catch (error, stack) {
      _stageFluidProgram = null;
      _stageFluidReady = false;
      _stageFluidFailed = true;
      debugPrint('[StageBackdrop] 动态流体着色器加载失败，回退高斯模糊: $error\n$stack');
      // 允许后续详情页重建时重试。
      _stageFluidPrecache = null;
    }
    return _stageFluidReady;
  }();
}

/// 详情页动态流体背景。
/// 
/// 把封面预处理成小尺寸模糊纹理，再用着色器实时绘制
/// 四层旋转 / 公转 / 扭曲的封面副本，呈现接近 Apple Music 的流动背景。
///
/// 着色器不可用时退回 [BmStageCoverBlur] 的静态高斯模糊层。
class BmStageFluid extends StatefulWidget {
  const BmStageFluid({
    super.key,
    required this.coverUrl,
    this.cacheManager,
    this.fadeDuration = BmMotion.backdrop,
  });

  /// 着色器画布的 key，测试用来确认动画层已挂上。
  static const Key shaderKey = ValueKey<String>('bm-stage-fluid-shader');

  /// 封面地址；为空时本层不绘制内容。
  final String coverUrl;

  /// 封面纹理使用的磁盘缓存；不传则用 `CachedNetworkImage` 的默认缓存。
  final BaseCacheManager? cacheManager;

  /// 切歌时新旧流体纹理的交叉淡化时长。
  final Duration fadeDuration;

  @override
  State<BmStageFluid> createState() => _BmStageFluidState();
}

class _BmStageFluidState extends State<BmStageFluid>
    with SingleTickerProviderStateMixin {
  // 着色器与动画资源
  ui.FragmentShader? _shader;
  Ticker? _ticker;
  bool _shaderReady = _stageFluidReady && !_stageFluidFailed;
  bool _shaderLoadFailed = _stageFluidFailed;

  final ValueNotifier<double> _time = ValueNotifier<double>(0);
  final ValueNotifier<double> _blend = ValueNotifier<double>(1);
  late final Listenable _repaint = Listenable.merge(<Listenable>[
    _time,
    _blend,
  ]);

  Duration? _lastTick;
  double _timeSinceEmit = 0;
  double _blendProgress = 1;
  double _blendSeconds = 0.4;
  bool _reduceMotion = false;

  // 封面纹理
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageInfo? _sourceInfo;
  ui.Image? _current;
  ui.Image? _previous;
  int _bakeToken = 0;
  bool _resolved = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    if (_shaderReady) {
      _createShader();
    } else if (!_shaderLoadFailed) {
      unawaited(_resolveShader());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = reduceMotionOf(context);
    _blendSeconds = widget.fadeDuration.inMicroseconds / 1000000.0;
    if (_reduceMotion) {
      _finishBlendImmediately();
    }
    if (!_resolved) {
      _resolved = true;
      _resolveCover();
    }
    _syncTicker();
  }

  @override
  void didUpdateWidget(BmStageFluid oldWidget) {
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
    _ticker?.dispose();
    _shader?.dispose();
    _current?.dispose();
    _previous?.dispose();
    _time.dispose();
    _blend.dispose();
    super.dispose();
  }

  Future<void> _resolveShader() async {
    final ready = await precacheStageFluidShader();
    if (!mounted) return;
    if (ready) {
      _createShader();
      setState(() => _shaderReady = true);
      _syncTicker();
    } else {
      setState(() => _shaderLoadFailed = true);
    }
  }

  void _createShader() {
    final program = _stageFluidProgram;
    if (_shader == null && program != null) {
      _shader = program.fragmentShader();
    }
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
    _bakeToken++;
    if (widget.coverUrl.isEmpty) {
      _disposeTextures();
      if (mounted) setState(() {});
      _syncTicker();
      return;
    }

    final provider = ResizeImage.resizeIfNeeded(
      _stageFluidDecodeWidth,
      null,
      CachedNetworkImageProvider(
        biliWideUrl(widget.coverUrl, _stageFluidDecodeWidth),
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
    unawaited(_bakeTexture());
  }

  void _handleError(Object error, StackTrace? stackTrace) {
    // 与高斯模糊层一致：加载失败时保留上一张纹理（没有则不绘制）。
  }

  Future<void> _bakeTexture() async {
    final source = _sourceInfo?.image;
    if (source == null) return;
    final token = ++_bakeToken;
    try {
      final texture = await _bakeStageFluidTexture(
        source,
        _stageFluidTextureSize,
      );
      if (!mounted || token != _bakeToken) {
        texture.dispose();
        return;
      }
      _applyTexture(texture);
    } on Object catch (error, stack) {
      debugPrint('[StageBackdrop] 动态流体纹理烘焙失败: $error\n$stack');
    }
  }

  void _applyTexture(ui.Image next) {
    final old = _current;
    if (old != null && !_reduceMotion && _blendSeconds > 0) {
      final stale = _previous;
      _previous = old;
      _current = next;
      _blendProgress = 0;
      _blend.value = 0;
      if (stale != null) _disposeLater(stale);
    } else {
      _current = next;
      _previous = null;
      _blendProgress = 1;
      _blend.value = 1;
      if (old != null) _disposeLater(old);
    }
    if (!mounted) {
      next.dispose();
      return;
    }
    setState(() {});
    _syncTicker();
  }

  void _disposeTextures() {
    final current = _current;
    final previous = _previous;
    _current = null;
    _previous = null;
    _blendProgress = 1;
    _blend.value = 1;
    if (current != null) _disposeLater(current);
    if (previous != null) _disposeLater(previous);
  }

  void _disposeLater(ui.Image image) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!identical(image, _current) && !identical(image, _previous)) {
        image.dispose();
      }
    });
  }

  void _finishBlendImmediately() {
    if (_previous == null) return;
    final previous = _previous;
    _previous = null;
    _blendProgress = 1;
    _blend.value = 1;
    _disposeLater(previous!);
  }

  void _syncTicker() {
    final ticker = _ticker;
    if (ticker == null) return;
    final shouldRun =
        _shaderReady &&
        !_shaderLoadFailed &&
        !_reduceMotion &&
        _shader != null &&
        _current != null;
    if (shouldRun) {
      if (!ticker.isActive) {
        _lastTick = null;
        _timeSinceEmit = 0;
        ticker.start();
      }
    } else if (ticker.isActive) {
      ticker.stop();
      _lastTick = null;
    }
  }

  void _onTick(Duration elapsed) {
    final last = _lastTick;
    _lastTick = elapsed;
    if (last == null) return;

    final now = elapsed.inMicroseconds / 1000000.0;
    final prev = last.inMicroseconds / 1000000.0;
    final delta = (now - prev).clamp(0.0, _stageFluidMaxDelta);

    // 动画时间按 30 FPS 节流累积，低帧率下仍保持匀速。阈值略小于 1/30 秒，
    // 避免 60Hz 屏幕上两帧刚好差一点、退化成 20 FPS。
    _timeSinceEmit += delta;
    final frameInterval = math.max(1.0 / _stageFluidMaxFps - 0.001, 0.001);
    if (_timeSinceEmit >= frameInterval) {
      _time.value += _timeSinceEmit;
      _timeSinceEmit = 0;
    }

    if (_blendProgress < 1) {
      if (_blendSeconds <= 0) {
        _finishBlendImmediately();
        setState(() {});
      } else {
        _blendProgress = (_blendProgress + delta / _blendSeconds).clamp(
          0.0,
          1.0,
        );
        // 平滑一下首尾，避免交叉淡入淡出出现折角。
        final eased =
            _blendProgress * _blendProgress * (3 - 2 * _blendProgress);
        _blend.value = eased;
        if (_blendProgress >= 1) {
          _finishBlend();
        }
      }
    }
  }

  void _finishBlend() {
    _blendProgress = 1;
    _blend.value = 1;
    final previous = _previous;
    if (previous == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 期间若又换了新封面，_previous 已被替换，不能清掉新的旧纹理。
      if (identical(_previous, previous)) {
        setState(() => _previous = null);
      }
      if (!identical(previous, _current) && !identical(previous, _previous)) {
        previous.dispose();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_shaderLoadFailed) {
      return BmStageCoverBlur(
        coverUrl: widget.coverUrl,
        cacheManager: widget.cacheManager,
      );
    }
    final current = _current;
    final shader = _shader;
    if (!_shaderReady || shader == null || current == null) {
      return const SizedBox.expand();
    }
    final from = _previous ?? current;
    return RepaintBoundary(
      child: CustomPaint(
        key: BmStageFluid.shaderKey,
        painter: _BmStageFluidPainter(
          shader: shader,
          from: from,
          to: current,
          time: _time,
          blend: _blend,
          repaint: _repaint,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _BmStageFluidPainter extends CustomPainter {
  _BmStageFluidPainter({
    required this.shader,
    required this.from,
    required this.to,
    required this.time,
    required this.blend,
    required super.repaint,
  });

  final ui.FragmentShader shader;
  final ui.Image from;
  final ui.Image to;
  final ValueListenable<double> time;
  final ValueListenable<double> blend;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    shader
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, time.value)
      ..setFloat(3, blend.value);
    shader.setImageSampler(0, from);
    shader.setImageSampler(1, to);
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(_BmStageFluidPainter oldDelegate) =>
      !identical(oldDelegate.shader, shader) ||
      !identical(oldDelegate.from, from) ||
      !identical(oldDelegate.to, to);
}

/// 把封面画成正方形、过饱和 / 调对比 / 压暗，再做 4 遍盒式模糊。
Future<ui.Image> _bakeStageFluidTexture(ui.Image source, int size) async {
  final side = size.toDouble();
  final rect = Rect.fromLTWH(0, 0, side, side);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, rect);
  canvas.drawRect(rect, Paint()..color = const Color(0xFF000000));
  final sw = source.width.toDouble();
  final sh = source.height.toDouble();
  final scale = math.max(side / sw, side / sh);
  final dw = sw * scale;
  final dh = sh * scale;
  canvas.drawImageRect(
    source,
    Rect.fromLTWH(0, 0, sw, sh),
    Rect.fromLTWH((side - dw) / 2, (side - dh) / 2, dw, dh),
    Paint()..filterQuality = FilterQuality.medium,
  );
  final picture = recorder.endRecording();
  final ui.Image drawn;
  try {
    drawn = picture.toImageSync(size, size);
  } finally {
    picture.dispose();
  }

  try {
    final data = await drawn.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) {
      throw StateError('empty pixel data');
    }
    final pixels = Uint8List.fromList(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
    _gradeAndBlurStageCover(pixels, size, size);
    return await _decodeStageFluidPixels(pixels, size, size);
  } finally {
    drawn.dispose();
  }
}

Future<ui.Image> _decodeStageFluidPixels(
  Uint8List pixels,
  int width,
  int height,
) {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    pixels,
    width,
    height,
    ui.PixelFormat.rgba8888,
    (image) => completer.complete(image),
  );
  return completer.future;
}

/// 复刻 AMLL MeshGradientRenderer 的封面预处理链：
/// contrast 0.4 → saturate 3.0 → contrast 1.7，
/// 再用 radius=2 的盒式模糊做 4 遍近似高斯模糊。
/// 
/// 这里不处理 brightness，亮度由图案层统一压暗。
void _gradeAndBlurStageCover(Uint8List pixels, int width, int height) {
  for (var i = 0; i + 3 < pixels.length; i += 4) {
    var r = pixels[i].toDouble();
    var g = pixels[i + 1].toDouble();
    var b = pixels[i + 2].toDouble();

    r = (r - 128) * 0.4 + 128;
    g = (g - 128) * 0.4 + 128;
    b = (b - 128) * 0.4 + 128;

    final gray = r * 0.3 + g * 0.59 + b * 0.11;
    r = gray * -2.0 + r * 3.0;
    g = gray * -2.0 + g * 3.0;
    b = gray * -2.0 + b * 3.0;

    r = (r - 128) * 1.7 + 128;
    g = (g - 128) * 1.7 + 128;
    b = (b - 128) * 1.7 + 128;

    pixels[i] = r.round().clamp(0, 255);
    pixels[i + 1] = g.round().clamp(0, 255);
    pixels[i + 2] = b.round().clamp(0, 255);
    pixels[i + 3] = 255;
  }
  _boxBlurStageCover(pixels, width, height, radius: 2, passes: 4);
}

void _boxBlurStageCover(
  Uint8List pixels,
  int width,
  int height, {
  required int radius,
  required int passes,
}) {
  final temp = Uint8List(pixels.length);
  final window = 2 * radius + 1;

  for (var pass = 0; pass < passes; pass++) {
    // 横向：pixels -> temp
    for (var y = 0; y < height; y++) {
      final row = y * width * 4;
      for (var channel = 0; channel < 3; channel++) {
        var sum = 0;
        for (var k = -radius; k <= radius; k++) {
          final x = k.clamp(0, width - 1);
          sum += pixels[row + x * 4 + channel];
        }
        for (var x = 0; x < width; x++) {
          temp[row + x * 4 + channel] = (sum / window).round().clamp(0, 255);
          final removeX = (x - radius).clamp(0, width - 1);
          final addX = (x + radius + 1).clamp(0, width - 1);
          sum +=
              pixels[row + addX * 4 + channel] -
              pixels[row + removeX * 4 + channel];
        }
      }
      for (var x = 0; x < width; x++) {
        temp[row + x * 4 + 3] = 255;
      }
    }

    // 纵向：temp -> pixels
    for (var x = 0; x < width; x++) {
      final col = x * 4;
      for (var channel = 0; channel < 3; channel++) {
        var sum = 0;
        for (var k = -radius; k <= radius; k++) {
          final y = k.clamp(0, height - 1);
          sum += temp[y * width * 4 + col + channel];
        }
        for (var y = 0; y < height; y++) {
          pixels[y * width * 4 + col + channel] = (sum / window).round().clamp(
            0,
            255,
          );
          final removeY = (y - radius).clamp(0, height - 1);
          final addY = (y + radius + 1).clamp(0, height - 1);
          sum +=
              temp[addY * width * 4 + col + channel] -
              temp[removeY * width * 4 + col + channel];
        }
      }
      for (var y = 0; y < height; y++) {
        pixels[y * width * 4 + col + 3] = 255;
      }
    }
  }
}
