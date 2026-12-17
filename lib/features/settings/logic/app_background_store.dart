import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

/// 一张解码完成、可测量亮度的背景图片。
///
/// [bytes] 是落盘的 PNG 字节；亮度字段归一化到 0（黑）… 1（白），
/// 供壳层推导自适应遮罩，保证前景文字可读。
final class AppBackgroundImage {
  const AppBackgroundImage({
    required this.bytes,
    required this.width,
    required this.height,
    required this.luminance,
    required this.lowLuminance,
    required this.highLuminance,
  });

  /// 落盘的 PNG 字节。
  final Uint8List bytes;

  final int width;
  final int height;

  /// 整张图片的平均亮度。
  final double luminance;

  /// 亮度直方图的第 10 百分位。
  final double lowLuminance;

  /// 亮度直方图的第 90 百分位。
  final double highLuminance;
}

/// 管理整个应用共享的唯一一张背景图。
///
/// 文件固定落在 `<root>/background.png`：新图片覆盖旧图片而不是累积副本。
///
/// 组合根注入真实的应用数据目录；默认 [AppBackgroundStore.inert] 不读写任何
/// 磁盘。
final class AppBackgroundStore {
  const AppBackgroundStore({required String directory}) : _root = directory;

  /// 无 I/O 实例：[isReady] 为 false，[save] 抛 [StateError]。
  const AppBackgroundStore.inert() : _root = '';

  /// 每次保存都覆盖的固定文件名。
  static const String fileName = 'background.png';

  /// 落盘 PNG 允许的最长边。
  ///
  /// 4K 屏幕会把图稍微拉伸，但换来的是一张不会在每次启动时解码数 MB 的 PNG。
  static const int maxSide = 2560;

  final String _root;

  bool get isReady => _root.isNotEmpty;

  /// 背景文件的绝对路径。
  String get path => p.join(_root, fileName);

  /// 读取已保存的背景；没有文件时返回 `null`。
  ///
  /// 文件存在但无法解码时抛 [FormatException]：调用方让应用继续以主题底色
  /// 运行，并在设置卡里提示错误、允许重新选择。
  Future<AppBackgroundImage?> load() async {
    if (!isReady) return null;
    final file = File(path);
    if (!await file.exists()) return null;
    final bytes = await file.readAsBytes();
    final image = await Isolate.run(() => _inspectBackground(bytes));
    if (image == null) {
      throw const FormatException('不支持的背景图片。');
    }
    return image;
  }

  /// 把 [bytes] 缩放到最长边 [maxSide]，覆盖写入 [path] 并返回存储后的图片
  /// 及其亮度统计。
  ///
  /// 存储不可用时抛 [StateError]，字节不是可解码图片时抛 [FormatException]。
  Future<AppBackgroundImage> save(Uint8List bytes) async {
    if (!isReady) {
      throw StateError('背景存储不可用。');
    }
    final image = await Isolate.run(() => _renderBackground(bytes));
    if (image == null) throw const FormatException('无法识别的图片数据。');
    final root = Directory(_root);
    await root.create(recursive: true);
    final target = File(path);
    final temporary = File('${target.path}.tmp');
    try {
      await temporary.writeAsBytes(image.bytes, flush: true);
      try {
        await temporary.rename(target.path);
      } on FileSystemException {
        // Windows 不允许 rename 覆盖已有文件；旧图已经由调用方在内存中保留，
        // 这里先删旧文件再换上去即可。
        if (await target.exists()) await target.delete();
        await temporary.rename(target.path);
      }
    } on Object {
      await _deleteQuietly(temporary);
      rethrow;
    }
    return image;
  }

  /// 删除已保存的背景。文件不存在时是空操作。
  Future<void> clear() async {
    if (!isReady) return;
    await _deleteQuietly(File(path));
    await _deleteQuietly(File('$path.tmp'));
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // 被图片缓存占用的文件删除失败不能让用户操作报错；下次清理或保存会重试。
    }
  }
}

/// 在 worker isolate 里解码并测量磁盘上已有的图片。
AppBackgroundImage? _inspectBackground(Uint8List bytes) {
  final decoded = _decode(bytes);
  if (decoded == null) return null;
  final stats = _measureLuminance(decoded);
  return AppBackgroundImage(
    bytes: bytes,
    width: decoded.width,
    height: decoded.height,
    luminance: stats.mean,
    lowLuminance: stats.low,
    highLuminance: stats.high,
  );
}

/// 在 worker isolate 里解码、缩放并重新编码一张图片。
///
/// 顶层函数以便通过 [Isolate.run] 执行；字节不是内置编解码器认识的图片时
/// 返回 `null`。
AppBackgroundImage? _renderBackground(Uint8List bytes) {
  final decoded = _decode(bytes);
  if (decoded == null) return null;
  final scale = math.min(
    1.0,
    math.min(
      AppBackgroundStore.maxSide / decoded.width,
      AppBackgroundStore.maxSide / decoded.height,
    ),
  );
  final resized = scale < 1
      ? img.copyResize(
          decoded,
          width: math.max(1, (decoded.width * scale).round()),
          height: math.max(1, (decoded.height * scale).round()),
          interpolation: img.Interpolation.average,
        )
      : decoded;
  final stats = _measureLuminance(resized);
  final png = Uint8List.fromList(img.encodePng(resized));
  return AppBackgroundImage(
    bytes: png,
    width: resized.width,
    height: resized.height,
    luminance: stats.mean,
    lowLuminance: stats.low,
    highLuminance: stats.high,
  );
}

/// 解码图片并按 EXIF 方向摆正。
///
/// 手机照片常把旋转角写在 EXIF 里而不是旋转像素，不处理的话背景会横躺。
img.Image? _decode(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  final ifd = decoded.exif.imageIfd;
  return ifd.hasOrientation && ifd.orientation != 1
      ? img.bakeOrientation(decoded)
      : decoded;
}

/// 图片亮度的直方图统计。
final class _LuminanceStats {
  const _LuminanceStats(this.mean, this.low, this.high);

  final double mean;
  final double low;
  final double high;
}

_LuminanceStats _measureLuminance(img.Image image) {
  const int bins = 256;
  final histogram = List<int>.filled(bins, 0);
  // 抽样让 2560×1440 的图片也足够便宜，同时保持百分位稳定（最多约 25 万采样点）。
  final pixels = image.width * image.height;
  final stride = math.max(1, math.sqrt(pixels / 250000).ceil());
  var samples = 0;
  var sum = 0.0;
  for (var y = 0; y < image.height; y += stride) {
    for (var x = 0; x < image.width; x += stride) {
      final pixel = image.getPixel(x, y);
      final alpha = pixel.aNormalized.toDouble();
      // 透明图片背后会露出主题底色；按叠在白底上测量，宁可选更强的深色遮罩。
      final luma =
          (0.299 * pixel.rNormalized +
                  0.587 * pixel.gNormalized +
                  0.114 * pixel.bNormalized) *
              alpha +
          (1 - alpha);
      final clamped = luma.clamp(0.0, 1.0);
      histogram[(clamped * (bins - 1)).round()]++;
      sum += clamped;
      samples++;
    }
  }
  if (samples == 0) return const _LuminanceStats(0, 0, 0);
  return _LuminanceStats(
    sum / samples,
    _percentile(histogram, samples, 0.10),
    _percentile(histogram, samples, 0.90),
  );
}

double _percentile(List<int> histogram, int total, double fraction) {
  final target = math.max(1, (total * fraction).ceil());
  var seen = 0;
  for (var index = 0; index < histogram.length; index++) {
    seen += histogram[index];
    if (seen >= target) return index / (histogram.length - 1);
  }
  return 1;
}
