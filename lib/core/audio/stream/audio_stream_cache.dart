/// 分片目录的磁盘治理：访问标记、过期清理、全局预算与整首转正。
///
/// 分片目录不在 `musicCacheManager` 的 LRU 里，必须单独管：
///   * 启动时删除超期目录、`.part` 半块和没有 `.bin` 的空目录；
///   * 超过全局预算时按最近访问时间淘汰整首目录；
///   * 完成的目录可以在扫描时交给 [AudioStreamCache.maintain] 的 `adopt`
///     回调转正，转正成功后由本类删除分片目录。
///
/// 「正在播放 / 正在下载」的 key 由调用方通过 `protectedKeys` 保护；本类
/// 不删除、不清理它们的半块，也绝不把它们当成 LRU 淘汰候选。
///
/// 进度仍然只看 `Coverage`，这里只用目录里的 `.bin` 与完成标记做治理。
library;

// 私有字段无法用 `this._field` 从库外初始化；保留具名参数，抑制这条提示。
// ignore_for_file: prefer_initializing_formals

import 'dart:io';

import 'package:path/path.dart' as p;

import 'chunk_store.dart';

/// 一段已经被扫描出来的分片目录。
final class AudioStreamCacheTrack {
  const AudioStreamCacheTrack({
    required this.key,
    required this.directory,
    required this.bytes,
    required this.chunkFiles,
    required this.lastAccess,
    required this.completedTotalBytes,
    required this.exported,
  });

  /// 目录名，同时也是流任务 key / 音乐缓存 key。
  final String key;

  final Directory directory;

  /// `.bin` 文件总字节数（不包含 `.part` 与标记文件）。
  final int bytes;

  /// `.bin` 文件数量。
  final int chunkFiles;

  /// 最近一次访问时间（`.access` 标记优先，其次最新分片 mtime）。
  final DateTime lastAccess;

  /// 完成标记里的总长度；只有目录内容与它完全对得上时才非空。
  final int? completedTotalBytes;

  /// 是否已经被离线目录消费。
  final bool exported;

  /// 所有块是否都能对上完成标记。
  bool get isComplete => completedTotalBytes != null;

  @override
  String toString() =>
      'AudioStreamCacheTrack($key, $chunkFiles chunks, $bytes B, '
      'complete=$isComplete, exported=$exported, '
      'lastAccess=${lastAccess.toIso8601String()})';
}

/// 长音频分片目录的预算（字节）。
///
/// 全局预算默认 256 MiB；单曲预算默认 512 MiB。单曲预算只限制空闲 fill，
/// 播放器主动请求的 demand 永远优先，因此 seek 到超预算的位置仍然能播。
abstract final class AudioStreamCacheBudget {
  static const int bytesPerMb = 1024 * 1024;

  static const int defaultLimitBytes = 256 * bytesPerMb;
  static const int defaultPerTrackLimitBytes = 512 * bytesPerMb;

  /// 全局预算的可调范围：64 MiB ~ 1 GiB。
  static const int minLimitBytes = 64 * bytesPerMb;
  static const int maxLimitBytes = 1024 * bytesPerMb;

  /// 全局分片缓存预算；<= 0 表示不限量。
  static int limitBytes = defaultLimitBytes;

  /// 单曲 fill 预算；<= 0 表示不限量。
  static int perTrackLimitBytes = defaultPerTrackLimitBytes;

  /// 单曲预算实际取 `min(默认单曲预算, 全局预算)`：
  /// 全局只有 256 MiB 时，没必要让一首歌先占到 512 MiB 再等上层回收。
  static int trackLimitForGlobal(int globalLimitBytes) {
    if (globalLimitBytes <= 0) return defaultPerTrackLimitBytes;
    return globalLimitBytes < defaultPerTrackLimitBytes
        ? globalLimitBytes
        : defaultPerTrackLimitBytes;
  }

  /// 按音乐缓存预算推导分片预算：默认取一半，并夹到可调范围内。
  ///
  /// 音乐缓存设得很小（例如 64 MiB）时仍然保留 64 MiB 的分片空间，
  /// 避免长音频一 seek 就被单曲预算卡死。
  static int limitForMusicBudget(int musicLimitBytes) {
    if (musicLimitBytes <= 0) return defaultLimitBytes;
    final half = musicLimitBytes ~/ 2;
    if (half < minLimitBytes) return minLimitBytes;
    if (half > maxLimitBytes) return maxLimitBytes;
    return half;
  }

  /// 测试用：恢复出厂默认值。
  static void resetToDefaults() {
    limitBytes = defaultLimitBytes;
    perTrackLimitBytes = defaultPerTrackLimitBytes;
  }
}

/// 分片根目录（`<临时目录>/audio_stream`）的治理器。
final class AudioStreamCache {
  AudioStreamCache({
    required Future<Directory> Function() rootProvider,
    required this.chunkSize,
    int Function()? limitBytesProvider,
    this.staleAfter = const Duration(days: 7),
    DateTime Function()? now,
    this.log,
  }) : assert(chunkSize > 0),
       _rootProvider = rootProvider,
       _limitBytesProvider =
           limitBytesProvider ?? (() => AudioStreamCacheBudget.limitBytes),
       _now = now ?? DateTime.now;

  final int chunkSize;
  final Duration staleAfter;
  final void Function(String message)? log;

  final Future<Directory> Function() _rootProvider;
  final int Function() _limitBytesProvider;
  final DateTime Function() _now;

  static final RegExp _binPattern = RegExp(r'^chunk_(\d+)\.bin$');

  Future<Directory> ensureRoot() async {
    final root = await _rootProvider();
    if (!await root.exists()) await root.create(recursive: true);
    return root;
  }

  /// 记录一次访问；目录治理的 LRU 以它为准。
  Future<void> touch(String key) async {
    try {
      final root = await ensureRoot();
      final directory = Directory(p.join(root.path, key));
      await directory.create(recursive: true);
      final marker = File(
        p.join(directory.path, DirectoryChunkStore.accessFileName),
      );
      if (!await marker.exists()) await marker.create(recursive: true);
      await marker.setLastModified(_now());
    } on FileSystemException catch (error) {
      _log('更新访问时间失败 $key: $error');
    }
  }

  /// 当前分片根目录占用的全部字节（含 `.part` 与标记文件）。
  ///
  /// 只用于设置页展示；缓存进度绝不能用它代替。
  Future<int> usageBytes() async {
    try {
      final root = await _rootProvider();
      if (!await root.exists()) return 0;
      var total = 0;
      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        try {
          total += await entity.length();
        } on FileSystemException {
          // 刚被删除 / 被占用：忽略。
        }
      }
      return total;
    } on FileSystemException catch (error) {
      _log('统计分片缓存失败: $error');
      return 0;
    }
  }

  /// 删除除 [protectedKeys] 以外的所有分片目录。
  Future<void> clear({Set<String> protectedKeys = const <String>{}}) async {
    try {
      final root = await _rootProvider();
      if (!await root.exists()) return;
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        if (protectedKeys.contains(p.basename(entity.path))) continue;
        try {
          await entity.delete(recursive: true);
        } on FileSystemException catch (error) {
          _log('删除分片目录 ${entity.path} 失败: $error');
        }
      }
    } on FileSystemException catch (error) {
      _log('清空分片缓存失败: $error');
    }
  }

  /// 扫描并治理一次分片根目录。
  ///
  /// [protectedKeys]：正在播放 / 下载的 key。它们的 `.part` 不会被删，
  /// 也不会因过期或预算被淘汰。
  ///
  /// [adopt]：对完整的目录调用。返回 true 表示已经转正，可以删除分片；
  /// 返回 false 或抛异常时保留目录，等待下次扫描。
  Future<void> maintain({
    Set<String> protectedKeys = const <String>{},
    Future<bool> Function(AudioStreamCacheTrack track)? adopt,
    int? limitBytes,
  }) async {
    final root = await ensureRoot();
    final now = _now();
    final tracks = <AudioStreamCacheTrack>[];

    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final key = p.basename(entity.path);
      final isProtected = protectedKeys.contains(key);
      final track = await _inspect(entity, key, cleanPartials: !isProtected);
      if (track == null) continue;

      if (isProtected) {
        tracks.add(track);
        continue;
      }

      // 离线目录已经拿到完整文件：分片没有保留价值。
      if (track.exported) {
        if (await _deleteTrack(track)) continue;
        tracks.add(track);
        continue;
      }

      // 过期目录直接丢，不再花一次拷贝转正到音乐缓存。
      if (track.lastAccess.isBefore(now.subtract(staleAfter))) {
        _log('清理过期分片 ${track.key}（最后访问 ${track.lastAccess}）');
        if (await _deleteTrack(track)) continue;
      }

      if (track.isComplete && adopt != null) {
        var adopted = false;
        try {
          adopted = await adopt(track);
        } on Object catch (error) {
          _log('转正 ${track.key} 失败: $error');
        }
        if (adopted) {
          if (await _deleteTrack(track)) continue;
          // 删除失败（Windows 上可能还开着）：保留目录，下次再试。
        }
      }

      tracks.add(track);
    }

    final limit = limitBytes ?? _limitBytesProvider();
    if (limit <= 0) return;

    var total = 0;
    for (final track in tracks) {
      total += track.bytes;
    }
    if (total <= limit) return;

    tracks.sort((a, b) => a.lastAccess.compareTo(b.lastAccess));
    for (final track in tracks) {
      if (total <= limit) break;
      if (protectedKeys.contains(track.key)) continue;
      if (await _deleteTrack(track)) {
        total -= track.bytes;
        _log('按预算淘汰分片 ${track.key}（${track.bytes} B）');
      }
    }
    _log('分片缓存占用 $total B / 上限 $limit B');
  }

  Future<AudioStreamCacheTrack?> _inspect(
    Directory directory,
    String key, {
    required bool cleanPartials,
  }) async {
    final lengths = <int, int>{};
    var bytes = 0;
    DateTime? newestChunk;
    int? completedRaw;
    var exported = false;

    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);

        if (name == DirectoryChunkStore.completeFileName) {
          try {
            completedRaw = int.tryParse((await entity.readAsString()).trim());
          } on FileSystemException {
            // 标记损坏按没有处理。
          }
          continue;
        }
        if (name == DirectoryChunkStore.exportedFileName) {
          exported = true;
          continue;
        }
        if (name == DirectoryChunkStore.accessFileName) continue;

        if (name.endsWith('.part')) {
          if (cleanPartials) {
            try {
              await entity.delete();
            } on FileSystemException {
              // 留给下一次清理。
            }
          }
          continue;
        }

        final match = _binPattern.firstMatch(name);
        if (match == null) continue;
        final index = int.tryParse(match.group(1)!);
        if (index == null || index < 0) continue;

        try {
          lengths[index] = await entity.length();
          final modified = await entity.lastModified();
          if (newestChunk == null || modified.isAfter(newestChunk)) {
            newestChunk = modified;
          }
        } on FileSystemException {
          continue;
        }
      }
    } on FileSystemException catch (error) {
      _log('扫描分片目录 $key 失败: $error');
      return null;
    }

    if (lengths.isEmpty) {
      // 没有完整块：空目录 / 只有 `.part` 与标记的目录都不值得保留。
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // 被占用就留给下一次。
      }
      return null;
    }

    for (final length in lengths.values) {
      bytes += length;
    }
    final lastAccess = await _lastAccess(directory, newestChunk);
    final completed = _verifiedTotal(completedRaw, lengths);

    return AudioStreamCacheTrack(
      key: key,
      directory: directory,
      bytes: bytes,
      chunkFiles: lengths.length,
      lastAccess: lastAccess,
      completedTotalBytes: completed,
      exported: exported,
    );
  }

  /// 只有分片数量与每一块的长度都和标记对得上才认为完成。
  int? _verifiedTotal(int? raw, Map<int, int> lengths) {
    if (raw == null || raw <= 0) return null;
    final count = (raw + chunkSize - 1) ~/ chunkSize;
    if (lengths.length != count) return null;
    for (var index = 0; index < count; index++) {
      final expected = index == count - 1 ? raw - index * chunkSize : chunkSize;
      if (lengths[index] != expected) return null;
    }
    return raw;
  }

  Future<DateTime> _lastAccess(
    Directory directory,
    DateTime? newestChunk,
  ) async {
    final marker = File(
      p.join(directory.path, DirectoryChunkStore.accessFileName),
    );
    try {
      if (await marker.exists()) return await marker.lastModified();
    } on FileSystemException {
      // 退回到分片 mtime。
    }
    if (newestChunk != null) return newestChunk;
    try {
      return (await directory.stat()).modified;
    } on FileSystemException {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  Future<bool> _deleteTrack(AudioStreamCacheTrack track) async {
    try {
      await track.directory.delete(recursive: true);
      return true;
    } on FileSystemException catch (error) {
      _log('删除分片目录 ${track.key} 失败: $error');
      return false;
    }
  }

  void _log(String message) => log?.call('[AudioStreamCache] $message');
}
