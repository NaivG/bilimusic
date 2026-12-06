/// HTTP `Range` 头解析（RFC 9110 §14.1.2，只支持 `bytes` 单位）。
///
/// 本地流端点只服务 mpv，而 mpv 只会发单段 `bytes` Range；多段、未知单位
/// 都按不可满足处理。把解析结果与错误分开，服务器才能稳定回 416 而不是
/// 在读到一半时才发现范围不对。
library;

/// 一个可满足的字节范围，`start` / `end` 都是闭区间端点。
final class ByteRange {
  const ByteRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start + 1;

  @override
  String toString() => 'bytes=$start-$end';
}

/// [ByteRange] 解析失败的原因。
enum ByteRangeProblem {
  /// 语法不是 `bytes=<start>-<end>`。
  malformed,

  /// 一次请求了多段（`bytes=0-1,4-5`）。
  multipleRanges,

  /// 单位不是 `bytes`。
  unsupportedUnit,

  /// 起点越界、后缀长度为 0 等，无法映射到任何字节。
  unsatisfiable,
}

/// 解析失败时抛出；服务器据此回 `416 Content-Range: bytes */<total>`。
final class ByteRangeException implements Exception {
  const ByteRangeException(this.problem, this.header);

  final ByteRangeProblem problem;
  final String header;

  @override
  String toString() => 'ByteRangeException(${problem.name}): $header';
}

/// `Range` 头解析器。
abstract final class ByteRangeParser {
  /// 把 [header] 解析成闭区间字节范围。
  ///
  /// 返回 `null` 表示没有 `Range` 头（按整段响应处理）。
  /// [total] 必须已知，后缀范围（`bytes=-n`）和越界裁剪都需要它。
  static ByteRange? parse(String? header, {required int total}) {
    if (header == null || header.trim().isEmpty) return null;
    final value = header.trim();

    final eq = value.indexOf('=');
    if (eq <= 0) {
      throw ByteRangeException(ByteRangeProblem.malformed, value);
    }
    final unit = value.substring(0, eq).trim().toLowerCase();
    if (unit != 'bytes') {
      throw ByteRangeException(ByteRangeProblem.unsupportedUnit, value);
    }

    final spec = value.substring(eq + 1).trim();
    if (spec.isEmpty) {
      throw ByteRangeException(ByteRangeProblem.malformed, value);
    }
    if (spec.contains(',')) {
      throw ByteRangeException(ByteRangeProblem.multipleRanges, value);
    }

    final dash = spec.indexOf('-');
    if (dash < 0 || dash != spec.lastIndexOf('-')) {
      throw ByteRangeException(ByteRangeProblem.malformed, value);
    }
    final startText = spec.substring(0, dash).trim();
    final endText = spec.substring(dash + 1).trim();
    if (startText.isEmpty && endText.isEmpty) {
      throw ByteRangeException(ByteRangeProblem.malformed, value);
    }

    if (startText.isEmpty) {
      // bytes=-n：最后 n 个字节。
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) {
        throw ByteRangeException(ByteRangeProblem.unsatisfiable, value);
      }
      if (total <= 0) {
        throw ByteRangeException(ByteRangeProblem.unsatisfiable, value);
      }
      final start = suffix >= total ? 0 : total - suffix;
      return ByteRange(start, total - 1);
    }

    final start = int.tryParse(startText);
    if (start == null || start < 0) {
      throw ByteRangeException(ByteRangeProblem.malformed, value);
    }
    if (total <= 0 || start >= total) {
      throw ByteRangeException(ByteRangeProblem.unsatisfiable, value);
    }

    if (endText.isEmpty) {
      // bytes=a-：从 a 到文件末尾。
      return ByteRange(start, total - 1);
    }

    final end = int.tryParse(endText);
    if (end == null || end < start) {
      throw ByteRangeException(ByteRangeProblem.malformed, value);
    }
    return ByteRange(start, end >= total ? total - 1 : end);
  }
}
