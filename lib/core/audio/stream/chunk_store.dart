/// 分块缓存的磁盘后端。
///
/// 默认实现是分片目录：每块一个文件，写 `.part` 后 rename 成 `.bin`。
/// `.bin` 存在且长度正确才表示该块完成，因此崩溃最多丢一个正在写的半块；
/// 启动时扫目录即可重建覆盖位图，不需要额外的 manifest。
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// 磁盘上已经存在的一块。
final class StoredChunk {
  const StoredChunk(this.index, this.length);

  final int index;
  final int length;

  @override
  String toString() => 'StoredChunk($index, $length)';
}

/// 块存储接口。
///
/// task 只通过这个接口读写，播放路径不感知具体后端。
///
/// TODO(audio-stream): 增加 Linux/Android 的单文件稀疏后端。
abstract interface class ChunkStore {
  /// 创建目录/文件结构，清理半块，返回已经完整存在的块。
  Future<List<StoredChunk>> init();

  /// 原子写入一块；返回写入的字节数。
  Future<int> put(int index, List<int> bytes);

  /// 从第 [index] 块的 [offset] 开始读 [length] 字节。
  Future<Uint8List> read(int index, int offset, int length);

  /// 第 [index] 块的 `.bin` 是否存在。
  Future<bool> has(int index);

  /// 删除一块（`.bin` 和可能残留的 `.part`）。
  Future<void> remove(int index);

  /// 清理所有 `.part` 半块。
  Future<void> removePartials();

  /// 删除整个分片目录。
  Future<void> delete();

  /// 目录里所有文件的总字节数（包括 `.part`）。
  Future<int> diskBytes();

  /// 写入「整首已完成」标记。只用于下次启动时转正 / 清理，不参与覆盖判断。
  Future<void> markComplete(int totalBytes);

  /// 读取完成标记里的总字节数；没有标记或内容非法时返回 `null`。
  Future<int?> completedTotalBytes();

  /// 标记分片已经被外部消费（例如离线目录已经拿到完整文件）。
  ///
  /// 下次启动扫描时看到它就直接删除，不再转正到音乐缓存。
  Future<void> markExported();

  /// 是否已经有外部消费标记。
  Future<bool> isExported();
}

/// [ChunkStore] 的整首顺序读取：按块读出 `totalBytes` 对应的全部字节。
extension ChunkStoreReadAll on ChunkStore {
  /// 顺序读出整首音频。调用方必须保证所有块都已完整落盘。
  Stream<List<int>> readAll(int totalBytes, int chunkSize) async* {
    if (totalBytes <= 0 || chunkSize <= 0) {
      throw ArgumentError('totalBytes/chunkSize 必须为正');
    }
    final chunkCount = (totalBytes + chunkSize - 1) ~/ chunkSize;
    for (var index = 0; index < chunkCount; index++) {
      final length = min(chunkSize, totalBytes - index * chunkSize);
      yield await read(index, 0, length);
    }
  }
}

/// 每块一个文件的默认后端。
///
/// 文件名固定为 `chunk_000000.bin`；写路径是
/// `chunk_N.bin.part -> flush -> rename -> chunk_N.bin`。同一块重复写入会先
/// 删掉旧 `.bin` 再 rename，兼容 Windows 不允许 rename 覆盖已存在文件的行为。
final class DirectoryChunkStore implements ChunkStore {
  DirectoryChunkStore(this.directory);

  final Directory directory;

  static final RegExp _binPattern = RegExp(r'^chunk_(\d+)\.bin$');
  static final RegExp _partPattern = RegExp(r'^chunk_(\d+)\.bin\.part$');

  /// 「整首完成」标记，内容是总字节数。不属于覆盖位图。
  static const String completeFileName = '.complete';

  /// 「已被外部消费」标记。启动清理时直接删除目录。
  static const String exportedFileName = '.exported';

  /// 最近一次访问时间标记。目录治理按它做 LRU，避免用文件 mtime 误判。
  static const String accessFileName = '.access';

  String _name(int index) => 'chunk_${index.toString().padLeft(6, '0')}.bin';

  String _partName(int index) => '${_name(index)}.part';

  String _path(String name) => p.join(directory.path, name);

  @override
  Future<List<StoredChunk>> init() async {
    await directory.create(recursive: true);
    final stored = <StoredChunk>[];

    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);

      // 崩溃留下的半块直接删掉：它本来就不算覆盖，避免启动扫描误判。
      if (_partPattern.hasMatch(name)) {
        try {
          await entity.delete();
        } on FileSystemException {
          // 被占用/权限不足：留给下一次清理。
        }
        continue;
      }

      final match = _binPattern.firstMatch(name);
      if (match == null) continue;
      final index = int.tryParse(match.group(1)!);
      if (index == null) continue;
      int length;
      try {
        length = await entity.length();
      } on FileSystemException {
        continue;
      }
      stored.add(StoredChunk(index, length));
    }

    stored.sort((a, b) => a.index.compareTo(b.index));
    return stored;
  }

  @override
  Future<int> put(int index, List<int> bytes) async {
    if (index < 0) {
      throw RangeError.value(index, 'index', '块编号不能为负');
    }
    await directory.create(recursive: true);
    final part = File(_path(_partName(index)));
    final bin = File(_path(_name(index)));

    try {
      await part.writeAsBytes(bytes, flush: true);
      // Windows 上 rename 不能覆盖已存在的目标；先删旧的。旧块在覆盖位图
      // 里本来就没有置位，删掉不会影响正在读的已完成块。
      if (await bin.exists()) {
        await bin.delete();
      }
      await part.rename(bin.path);
    } on Object {
      try {
        if (await part.exists()) await part.delete();
      } on FileSystemException {
        // 清不掉就留给下次 init()。
      }
      rethrow;
    }

    return bytes.length;
  }

  @override
  Future<Uint8List> read(int index, int offset, int length) async {
    if (index < 0) {
      throw RangeError.value(index, 'index', '块编号不能为负');
    }
    if (offset < 0) {
      throw RangeError.value(offset, 'offset', '偏移不能为负');
    }
    if (length < 0) {
      throw RangeError.value(length, 'length', '长度不能为负');
    }
    if (length == 0) return Uint8List(0);

    final file = File(_path(_name(index)));
    final handle = await file.open();
    try {
      final fileLength = await handle.length();
      if (offset + length > fileLength) {
        throw RangeError(
          '读取 ${file.path} 越界: offset=$offset length=$length '
          'fileLength=$fileLength',
        );
      }
      await handle.setPosition(offset);
      final bytes = await handle.read(length);
      if (bytes.length != length) {
        throw StateError('短读 ${file.path}: 期望 $length 字节，实际 ${bytes.length}');
      }
      return bytes;
    } finally {
      await handle.close();
    }
  }

  @override
  Future<bool> has(int index) => File(_path(_name(index))).exists();

  @override
  Future<void> remove(int index) async {
    for (final name in <String>[_name(index), _partName(index)]) {
      final file = File(_path(name));
      try {
        if (await file.exists()) await file.delete();
      } on FileSystemException {
        // Windows 上可能还被 reader 打开；交给调用方/下次清理。
        rethrow;
      }
    }
  }

  @override
  Future<void> removePartials() async {
    if (!await directory.exists()) return;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!_partPattern.hasMatch(p.basename(entity.path))) continue;
      try {
        await entity.delete();
      } on FileSystemException {
        // 留给下一次清理。
      }
    }
  }

  @override
  Future<void> delete() async {
    try {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } on FileSystemException {
      // 目录被占用时不要打断播放；调用方会保留目录并在下次启动重试。
      rethrow;
    }
  }

  @override
  Future<int> diskBytes() async {
    if (!await directory.exists()) return 0;
    var total = 0;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      try {
        total += await entity.length();
      } on FileSystemException {
        // 刚被删掉的文件忽略即可。
      }
    }
    return total;
  }

  @override
  Future<void> markComplete(int totalBytes) async {
    if (totalBytes <= 0) {
      throw ArgumentError.value(totalBytes, 'totalBytes', '必须为正');
    }
    await directory.create(recursive: true);
    await File(_path(completeFileName))
        .writeAsString('$totalBytes', flush: true);
  }

  @override
  Future<int?> completedTotalBytes() async {
    final file = File(_path(completeFileName));
    try {
      if (!await file.exists()) return null;
      final value = int.tryParse((await file.readAsString()).trim());
      return value != null && value > 0 ? value : null;
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<void> markExported() async {
    await directory.create(recursive: true);
    await File(_path(exportedFileName)).writeAsString('1', flush: true);
  }

  @override
  Future<bool> isExported() async {
    try {
      return await File(_path(exportedFileName)).exists();
    } on FileSystemException {
      return false;
    }
  }
}
