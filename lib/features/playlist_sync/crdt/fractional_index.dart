/// 字典序分数索引：在任意两个 key 之间生成一个新 key。
///
/// 字符集按 ASCII 升序（`0-9A-Za-z`），即 key 的全序比较。
/// 并发插入可能生成相同 key，由调用方用 trackKey 做确定性 tie-break。
abstract final class FractionalIndex {
  static const String _digits =
      '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';

  /// 在 [before] 与 [after] 之间生成 key。
  ///
  /// 任一端为 null 表示列表头 / 尾；两端都为 null 时返回中间键 `V`。
  static String between(String? before, String? after) {
    if (before != null && after != null && before.compareTo(after) >= 0) {
      throw ArgumentError('before ($before) must be < after ($after)');
    }
    if (before == null && after == null) return 'V';
    return _midpoint(before ?? '', after);
  }

  static String _midpoint(String a, String? b) {
    if (b != null) {
      var common = 0;
      while (common < b.length) {
        final digit = common < a.length ? a[common] : '0';
        if (digit != b[common]) break;
        common++;
      }
      if (common > 0) {
        final restB = b.substring(common);
        if (restB.isEmpty) {
          // 正常不会走到：between 已保证 before < after，且不会生成全 0 结尾的 key。
          return b;
        }
        return b.substring(0, common) +
            _midpoint(common < a.length ? a.substring(common) : '', restB);
      }
    }

    final digitA = a.isNotEmpty ? _digits.indexOf(a[0]) : 0;
    final digitB = b != null ? _digits.indexOf(b[0]) : _digits.length;
    if (digitB - digitA > 1) {
      final middle = (digitA + digitB + 1) >> 1;
      return _digits[middle];
    }
    if (b != null && b.length > 1) {
      // b 与 a 的首位相邻（或相同），直接借用 b 的首位并停止继续逼近。
      return b.substring(0, 1);
    }
    return _digits[digitA] +
        _midpoint(a.isNotEmpty ? a.substring(1) : '', null);
  }
}
