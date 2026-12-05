/// HTTP `Content-Range` 响应头解析。
///
/// 只处理 `bytes` 单位：`bytes <start>-<end>/<total>` 与 `bytes */<total>`。
/// task 用 `start` 校验服务器是否真的从请求的位置开始，用 `total` 学习/对账
/// 文件总长。
library;

/// 解析后的 `Content-Range`。
final class ContentRange {
  const ContentRange({this.start, this.end, this.total});

  /// 响应体的闭区间起点；`bytes */total` 时为 null。
  final int? start;

  /// 响应体的闭区间终点；`bytes */total` 时为 null。
  final int? end;

  /// 文件总字节数；`bytes <range>/*` 时为 null。
  final int? total;

  /// 解析失败返回 null。
  static ContentRange? parse(String? header) {
    if (header == null) return null;
    final value = header.trim();
    if (value.isEmpty) return null;
    final lower = value.toLowerCase();
    if (!lower.startsWith('bytes ')) return null;
    final spec = value.substring(6).trim();
    final slash = spec.indexOf('/');
    if (slash < 0 || slash != spec.lastIndexOf('/')) return null;

    final rangePart = spec.substring(0, slash).trim();
    final totalPart = spec.substring(slash + 1).trim();

    int? total;
    if (totalPart != '*') {
      total = int.tryParse(totalPart);
      if (total == null || total < 0) return null;
    }

    if (rangePart == '*') {
      return ContentRange(total: total);
    }

    final dash = rangePart.indexOf('-');
    if (dash <= 0 || dash != rangePart.lastIndexOf('-')) return null;
    final start = int.tryParse(rangePart.substring(0, dash).trim());
    final end = int.tryParse(rangePart.substring(dash + 1).trim());
    if (start == null || end == null || start < 0 || end < start) return null;

    return ContentRange(start: start, end: end, total: total);
  }

  @override
  String toString() => 'ContentRange(${start ?? '*'}-${end ?? '*'}/$total)';
}
