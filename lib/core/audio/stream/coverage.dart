/// 分块缓存的覆盖位图。
///
/// 每个 bit 对应一个 [chunkSize] 字节的块：`1` 表示该块已经完整落盘且
/// flush 过，`0` 表示缺失或只写了一半。它是缓存进度的唯一正确来源，
/// **不要**用 `File.length()` 代替：seek 后写高偏移会把文件长度撑到高水位，
/// 洞里的零字节并不代表已缓存。
library;

import 'dart:typed_data';

/// 定长分块的覆盖情况。
///
/// 块编号从 0 开始，最后一块长度按 [totalBytes] 截断。位图只记录「完整块」，
/// 不记录正在写的半块。
final class Coverage {
  Coverage({required int totalBytes, required this.chunkSize})
    : assert(totalBytes >= 0),
      assert(chunkSize > 0),
      _totalBytes = totalBytes,
      _words = Uint32List((_chunkCountOf(totalBytes, chunkSize) + 31) >> 5);

  final int chunkSize;

  int _totalBytes;
  Uint32List _words;
  int _coveredCount = 0;

  static int _chunkCountOf(int totalBytes, int chunkSize) =>
      totalBytes <= 0 ? 0 : (totalBytes + chunkSize - 1) ~/ chunkSize;

  /// 文件总字节数。`0` 表示长度未知；此时 [chunkCount] 也是 0。
  int get totalBytes => _totalBytes;

  /// 块数量：`ceil(totalBytes / chunkSize)`。
  int get chunkCount => _chunkCountOf(_totalBytes, chunkSize);

  /// 完整块数量，O(1)。
  int get coveredCount => _coveredCount;

  /// [popCount] 的 getter 形式。
  int get coveredChunks => _coveredCount;

  /// 完整块数量。
  int popCount() => _coveredCount;

  /// 已缓存的精确字节数：最后一块按实际长度计算，不会把尾块补成整块。
  int get coveredBytes {
    if (_coveredCount == 0) return 0;
    var bytes = _coveredCount * chunkSize;
    if (_hasChunk(chunkCount - 1) && isCovered(chunkCount - 1)) {
      bytes -= chunkSize - chunkLength(chunkCount - 1);
    }
    return bytes;
  }

  /// 所有块是否都已完成。长度为 0 时视为已完整（调用方应自行拒绝空文件）。
  bool get isComplete => _coveredCount == chunkCount;

  /// 第 [index] 块的字节长度；越界抛 [RangeError]。
  int chunkLength(int index) {
    if (index < 0 || index >= chunkCount) {
      throw RangeError.index(index, this, 'index', null, chunkCount);
    }
    final length = _totalBytes - index * chunkSize;
    return length < chunkSize ? length : chunkSize;
  }

  /// [index] 是否已完成。越界返回 false。
  bool isCovered(int index) {
    if (index < 0 || index >= chunkCount) return false;
    return _hasChunk(index);
  }

  /// 标记一块完成；返回是否从 0 变成了 1。
  bool mark(int index) {
    if (index < 0 || index >= chunkCount) {
      throw RangeError.index(index, this, 'index', null, chunkCount);
    }
    final word = index >> 5;
    final mask = 1 << (index & 31);
    if ((_words[word] & mask) != 0) return false;
    _words[word] |= mask;
    _coveredCount++;
    return true;
  }

  /// 清除一块；返回是否从 1 变成了 0。
  bool clear(int index) {
    if (index < 0 || index >= chunkCount) {
      throw RangeError.index(index, this, 'index', null, chunkCount);
    }
    final word = index >> 5;
    final mask = 1 << (index & 31);
    if ((_words[word] & mask) == 0) return false;
    _words[word] &= ~mask;
    _coveredCount--;
    return true;
  }

  /// 从 [from] 开始找第一个缺口；到末尾后绕回 0。
  ///
  /// 全部完成或无块时返回 `null`。[from] 允许超出范围，会按块数取模。
  int? firstGap([int from = 0]) {
    final count = chunkCount;
    if (count == 0) return null;
    var start = from % count;
    if (start < 0) start += count;
    for (var i = start; i < count; i++) {
      if (!_hasChunk(i)) return i;
    }
    for (var i = 0; i < start; i++) {
      if (!_hasChunk(i)) return i;
    }
    return null;
  }

  /// 总长度对账：保留仍然有效的块，丢掉长度不再匹配的块。
  ///
  /// 服务端的总长度变化通常只发生在首次 206 与已知 `size` 不一致时：
  /// 变长会让旧的尾块「少一截」，必须重新拉；变短则旧尾块的前缀仍然有效。
  void reconcileTotal(int newTotalBytes) {
    if (newTotalBytes <= 0) {
      throw ArgumentError.value(newTotalBytes, 'newTotalBytes');
    }
    if (newTotalBytes == _totalBytes) return;

    final oldTotal = _totalBytes;
    final oldCount = chunkCount;
    final newCount = _chunkCountOf(newTotalBytes, chunkSize);
    final oldWords = _words;
    final newWords = Uint32List((newCount + 31) >> 5);
    var covered = 0;

    final common = oldCount < newCount ? oldCount : newCount;
    for (var i = 0; i < common; i++) {
      final oldWord = oldWords[i >> 5];
      if ((oldWord & (1 << (i & 31))) == 0) continue;
      final oldLength = oldTotal - i * chunkSize;
      final newLength = newTotalBytes - i * chunkSize;
      final oldChunkLength = oldLength < chunkSize ? oldLength : chunkSize;
      final newChunkLength = newLength < chunkSize ? newLength : chunkSize;
      // 新长度更大 -> 旧块少一截，不能算完成；否则已有的字节仍是有效前缀。
      if (newChunkLength > oldChunkLength) continue;
      newWords[i >> 5] |= 1 << (i & 31);
      covered++;
    }

    _totalBytes = newTotalBytes;
    _words = newWords;
    _coveredCount = covered;
  }

  bool _hasChunk(int index) {
    if (index < 0) return false;
    final word = index >> 5;
    if (word >= _words.length) return false;
    return (_words[word] & (1 << (index & 31))) != 0;
  }

  @override
  String toString() =>
      'Coverage($_coveredCount/$chunkCount, '
      '$coveredBytes/${_totalBytes}B, chunk=$chunkSize)';
}
