/// 音频播放的流任务管理器。
///
/// 职责：
///   * 持有唯一的 [LocalAudioServer]（懒启动）；
///   * 按 `(bvid, cid, quality)` 管理分片目录与 [AudioStreamTask]；
///   * 把 task 发布成 mpv 可访问的 loopback URL；
///   * 切歌时只取消任务、保留已完成分片，下次打开直接续传；
///   * 用 [AudioStreamCache] 做过期 / 预算治理，完整任务转正进音乐缓存。
///
/// 在线播放统一走这里；短音频与长音频只在预算 / 预加载策略上不同，不再
/// 走两套下载器。服务器绑定失败 / 任务不可用时，[open] 抛异常，调用方用
/// [acquireDownload] 复用同一个 task 跑整份缓存，而不是直连 CDN。
library;

// 私有字段无法用 `this._field` 从库外初始化；保留具名参数，抑制这条提示。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:bilimusic/core/audio/stream/audio_stream_cache.dart';
import 'package:bilimusic/core/media/local_media_index.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/core/audio/stream/local_audio_server.dart';
import 'package:bilimusic/core/audio/stream/range_fetcher.dart';
import 'package:bilimusic/core/network/network_config.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/domain/music.dart';

/// URL 过期后重新取流。`qualityId` / `cid` 与首次打开时一致。
typedef AudioStreamUrlResolver = Future<String> Function(
  Music music,
  String qualityId,
  String cid,
);

void _defaultStreamLog(String message) => debugPrint(message);

/// 一次播放的流会话；[release] 后 token 失效、任务停止，但分片保留。
final class AudioStreamSession {
  AudioStreamSession._({
    required this.key,
    required this.token,
    required this.url,
    required this.qualityId,
    required this.resolution,
    required this.totalBytes,
    required this.task,
    required _AudioStreamEntry entry,
    required AudioStreamManager manager,
  }) : _entry = entry,
       _manager = manager;

  final String key;

  /// 服务器路由 token；[release] 时撤销，新请求立刻 404。
  final String token;

  /// 交给 mpv 的 loopback 地址。
  final String url;

  final String qualityId;

  /// 建立任务时的解析结果；流任务失败后用同一个 URL / cid 重试整份缓存。
  final AudioStreamResolution resolution;

  /// 已知总长度；0 表示由 task 从首个 206 学。
  final int totalBytes;

  /// 诊断 / 进度用；播放链路只读 [url]。
  final AudioStreamTask task;

  final _AudioStreamEntry _entry;
  final AudioStreamManager _manager;
  Future<void>? _releaseFuture;

  /// 幂等释放。重复调用共享同一次清理。
  Future<void> release() => _releaseFuture ??= _manager._release(this);

  /// 查询这条流是否已完整下载并可导出为本地文件。
  ///
  /// 还没下完 / 正在拉起时返回 null；完成后导出到音乐缓存并返回本地路径。
  Future<String?> queryLocalFile() => _manager.queryLocalFile(key);

  /// 离线目录已经拿到完整文件：释放时直接删除分片，不再转正到音乐缓存。
  Future<void> markExternallySaved() async {
    _entry.skipPromotion = true;
    await task.markExported();
  }
}

/// 一次「整份缓存」下载；不发布 loopback 地址。
///
/// 给播放回退用：本地流端点起不来或 mpv 打不开 loopback 时，不再另起一套
/// 下载器，而是复用同一个 [AudioStreamTask] 的断点 / URL 刷新 / 预算，等
/// [materialize] 完成后再把缓存文件路径交给播放器。切歌时 [release] 取消，
/// 已完成分片保留。
final class AudioStreamDownload {
  AudioStreamDownload._({
    required this.key,
    required this.task,
    required _AudioStreamEntry entry,
    required AudioStreamManager manager,
  }) : _entry = entry,
       _manager = manager;

  final String key;

  /// 与在线播放共享的同一个分片任务。
  final AudioStreamTask task;

  final _AudioStreamEntry _entry;
  final AudioStreamManager _manager;
  Future<void>? _releaseFuture;

  /// 等整首完成并转正进音乐缓存，返回本地文件路径。
  ///
  /// 失败返回 null 或抛异常；已完成的块保留，下次打开同一首可续传。
  Future<String?> materialize({
    void Function(AudioStreamTaskSnapshot snapshot)? onProgress,
  }) => _manager._materialize(this, onProgress: onProgress);

  /// 离线目录已经拿到完整文件：释放时直接删除分片，不再转正到音乐缓存。
  Future<void> markExternallySaved() async {
    _entry.skipPromotion = true;
    await task.markExported();
  }

  /// 幂等释放；未完成的任务在这里停止并保留分片。
  Future<void> release() => _releaseFuture ??= _manager._releaseDownload(this);
}

/// 音频流任务管理器（进程级单例，由 `app_providers` 持有）。
final class AudioStreamManager {
  AudioStreamManager({
    required AudioStreamUrlResolver urlResolver,
    Future<Directory> Function()? directoryProvider,
    LocalAudioServer? server,
    AudioStreamCache? cache,
    Future<bool> Function(String key, Stream<List<int>> bytes)? adoptToCache,
    Future<String?> Function(String key, Stream<List<int>> bytes)?
    materializeToCache,
    RangeFetcher Function()? fetcherFactory,
    this.chunkSize = AudioStreamTask.defaultChunkSize,
    this.maxCacheBytesPerTrack,
    this.log,
  }) : assert(chunkSize > 0),
       assert(maxCacheBytesPerTrack == null || maxCacheBytesPerTrack > 0),
       _urlResolver = urlResolver,
       _directoryProvider = directoryProvider ?? _defaultRoot,
       _server = server ?? LocalAudioServer(log: log ?? _defaultStreamLog),
       _ownsServer = server == null,
       _adoptToCache = adoptToCache ?? _defaultAdopt,
       _materializeToCache = materializeToCache ?? _defaultMaterializeToCache,
       _fetcherFactory = fetcherFactory,
       _cache =
           cache ??
           AudioStreamCache(
             rootProvider: directoryProvider ?? _defaultRoot,
             chunkSize: chunkSize,
             log: log ?? _defaultStreamLog,
           );

  /// 请求 CDN 时统一的请求头：UA / Referer + 全量 Cookie。
  ///
  /// 不区分 CDN 与回源主服务器；CDN 命中时多带 Cookie 无害，回源缺了它
  /// 才会 403。音频任务与整份缓存下载共用这一份。
  static Map<String, String> get requestHeaders =>
      NetworkConfig.mediaHeaders(Uri.parse(NetworkConfig.webBase));

  /// 分块大小；最后一块按 total 截断。
  final int chunkSize;

  /// 单曲空闲 fill 预算；`null` 时读 [AudioStreamCacheBudget.perTrackLimitBytes]。
  final int? maxCacheBytesPerTrack;

  /// 诊断日志；不会打印带签名的 CDN URL 与 loopback token。
  final void Function(String message)? log;

  final AudioStreamUrlResolver _urlResolver;
  final Future<Directory> Function() _directoryProvider;
  final LocalAudioServer _server;
  final bool _ownsServer;
  final AudioStreamCache _cache;
  final Future<bool> Function(String key, Stream<List<int>> bytes)
  _adoptToCache;
  final Future<String?> Function(String key, Stream<List<int>> bytes)
  _materializeToCache;

  /// 测试注入的 Range 客户端工厂；生产为 null，由 task 自带真实 HTTP。
  final RangeFetcher Function()? _fetcherFactory;

  final Map<String, _AudioStreamEntry> _entries = <String, _AudioStreamEntry>{};
  final Map<String, Future<_AudioStreamEntry>> _opening =
      <String, Future<_AudioStreamEntry>>{};

  /// 同一 key 的清理串行化：旧任务的 `.part` 写完之前不能让新任务
  /// 同时写同一块（Windows 上 rename 会撞车）。
  final Map<String, Future<void>> _cleanup = <String, Future<void>>{};

  bool _disposed = false;
  Future<void>? _initialized;
  Future<void>? _maintaining;
  DateTime? _lastMaintain;

  /// 已经释放、但 HTTP reader 还没退出的 key。不能参与清理 / 淘汰，
  /// 否则 Linux/Android 上可能删掉下一块还没来得及打开的文件。
  final Set<String> _busyKeys = <String>{};

  Set<String> get _protectedKeys => <String>{..._entries.keys, ..._busyKeys};

  /// 分片目录的父目录，默认 `<临时目录>/audio_stream`。
  static Future<Directory> _defaultRoot() async {
    final base = await getTemporaryDirectory();
    return Directory(p.join(base.path, 'audio_stream'));
  }

  /// 启动期清一次分片目录：过期 / 半块 / 空目录，转正上次留下的完整分片，
  /// 最后按全局预算淘汰。失败只记日志，不影响播放。
  Future<void> initialize() => _initialized ??= _initializeImpl();

  Future<void> _initializeImpl() async {
    if (_disposed) return;
    try {
      await _cache.maintain(protectedKeys: _protectedKeys, adopt: _adoptTrack);
      _log('分片缓存初始化完成');
    } on Object catch (error) {
      _log('分片缓存初始化失败: $error');
    }
  }

  /// 手动治理一次；设置页清理 / 预算变化后调用。
  ///
  /// 与启动清理一样会尝试转正完整的分片；失败就保留，下次再试。
  Future<void> maintain() => _maintaining ??= _maintainImpl(adopt: true);

  /// 每次释放后的例行清理：只做过期 / 预算 / 半块，不重复尝试大文件转正。
  ///
  /// 完整任务在 [_finalizeEntry] 已经试过一次转正；如果那次失败（磁盘满 /
  /// 文件被占用），这里再拷一遍只会雪上加霜，留给下次启动的 initialize。
  Future<void> _maintainCleanup() =>
      _maintaining ??= _maintainImpl(adopt: false);

  Future<void> _maintainImpl({required bool adopt}) async {
    if (_disposed) return;
    try {
      await _cache.maintain(
        protectedKeys: _protectedKeys,
        adopt: adopt ? _adoptTrack : null,
      );
    } on Object catch (error) {
      _log('分片缓存清理失败: $error');
    } finally {
      _maintaining = null;
      _lastMaintain = DateTime.now();
    }
  }

  /// 分片目录当前占用（含 `.part`），只用于设置页展示。
  Future<int> cachedBytes() => _cache.usageBytes();

  /// 删除所有不在播放 / 下载中的分片目录。
  ///
  /// 先等启动清理跑完，避免它正在转正时又被清掉，或在清空后重新把文件
  /// 转正进音乐缓存。
  Future<void> clearCache() async {
    await initialize();
    await _cache.clear(protectedKeys: _protectedKeys);
  }

  /// 音乐缓存里已有的同 key 文件；索引残留但文件已不在时顺手清掉。
  static Future<String?> _existingCachedPath(String key) async {
    final existing = await musicCacheManager.getFileFromCache(key);
    if (existing == null) return null;
    var exists = false;
    try {
      exists = await File(existing.file.path).exists();
    } on FileSystemException {
      exists = false;
    }
    if (exists) return existing.file.path;
    await musicCacheManager.removeFile(key);
    return null;
  }

  /// 默认的转正落点：音乐临时缓存，命中则视为已经转正。
  static Future<bool> _defaultAdopt(String key, Stream<List<int>> bytes) async {
    if (await _existingCachedPath(key) != null) return true;
    await musicCacheManager.putExternalStream(key, bytes);
    return true;
  }

  /// 默认的整份缓存落点：音乐缓存文件路径。
  static Future<String?> _defaultMaterializeToCache(
    String key,
    Stream<List<int>> bytes,
  ) async {
    final existing = await _existingCachedPath(key);
    if (existing != null) return existing;
    final file = await musicCacheManager.putExternalStream(key, bytes);
    return file.path;
  }

  Future<bool> _adoptTrack(AudioStreamCacheTrack track) {
    final total = track.completedTotalBytes;
    if (total == null) return Future<bool>.value(false);
    final store = DirectoryChunkStore(track.directory);
    return _adopt(track.key, store.readAll(total, chunkSize));
  }

  Future<bool> _adopt(String key, Stream<List<int>> bytes) async {
    try {
      return await _adoptToCache(key, bytes);
    } on Object catch (error) {
      _log('转正 $key 失败: $error');
      return false;
    }
  }

  void _scheduleMaintain() {
    final now = DateTime.now();
    final last = _lastMaintain;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    if (_maintaining != null) return;
    _lastMaintain = now;
    unawaited(_maintainCleanup());
  }

  /// 分片目录名 / 任务 key：默认分 P 统一为 `bvid_q<actualQuality>_default`，
  /// 其它分 P 为 `bvid_<cid>_q<actualQuality>`。
  static String cacheKeyFor(Music music, AudioStreamResolution resolution) {
    final cid = resolution.cid.isNotEmpty ? resolution.cid : music.cid;
    final defaultCid =
        music.pages.isNotEmpty && music.pages.first.cid.isNotEmpty
        ? music.pages.first.cid
        : null;
    return LocalMediaKeys.cacheKeyFor(
      music.id,
      cid,
      resolution.qualityId,
      defaultCid: defaultCid,
      isDefaultPage: LocalMediaKeys.isDefaultPage(
        cid: cid,
        defaultCid: defaultCid,
        currentPageIndex: music.currentPageIndex,
      ),
    );
  }

  /// 打开（或复用）一个流，并返回给 mpv 的 loopback 地址。
  ///
  /// 同一个 key 的并发调用共享一个 task；task 完成后再次打开会直接读磁盘。
  /// 失败（端口绑定 / 目录不可写 / task 启动失败）抛异常，由调用方改用
  /// [acquireDownload] 跑整份缓存。
  Future<AudioStreamSession> open({
    required Music music,
    required AudioStreamResolution resolution,
  }) async {
    if (_disposed) {
      throw StateError('AudioStreamManager 已 dispose');
    }
    if (!resolution.isRemote) {
      throw ArgumentError.value(resolution, 'resolution', '不是在线流');
    }

    final key = cacheKeyFor(music, resolution);
    final entry = await _entryFor(key, music, resolution);
    entry.refs++;
    // 目录治理按访问时间做 LRU；失败不影响播放。
    unawaited(_cache.touch(key));

    try {
      final published = await _server.publish(
        entry.task,
        contentType: 'audio/mp4',
      );
      _log('open $key (refs=${entry.refs})');
      return AudioStreamSession._(
        key: key,
        token: published.token,
        url: published.url,
        qualityId: resolution.qualityId,
        resolution: resolution,
        totalBytes: resolution.size,
        task: entry.task,
        entry: entry,
        manager: this,
      );
    } on Object {
      entry.refs--;
      if (entry.refs <= 0) {
        if (identical(_entries[key], entry)) _entries.remove(key);
        unawaited(_scheduleCleanup(key, entry));
      }
      rethrow;
    }
  }

  /// 查询某个流任务 key 是否已完整下载，并在完成后导出成本地文件路径。
  ///
  /// 任务还在拉起或下载中时返回 null；完成后导出到音乐缓存并返回路径。查询会先
  /// 等待 `_opening` 里正在拉起的任务。
  Future<String?> queryLocalFile(String key) async {
    if (_disposed || key.isEmpty) return null;

    final opening = _opening[key];
    if (opening != null) {
      try {
        await opening;
      } on Object {
        return null;
      }
      if (_disposed) return null;
    }

    final entry = _entries[key];
    if (entry == null) return null;

    final cachedPath = entry.localFilePath;
    if (cachedPath != null) {
      try {
        if (await File(cachedPath).exists()) return cachedPath;
      } on FileSystemException {
        // 当作导出文件已被淘汰，下面尝试从分片重新导出。
      }
      entry.localFilePath = null;
    }

    if (entry.task.state != AudioStreamTaskState.complete) return null;

    final pending = entry.localFileExport;
    if (pending != null) return pending;

    late final Future<String?> future;
    future = _exportLocalFile(key, entry).whenComplete(() {
      if (identical(entry.localFileExport, future)) {
        entry.localFileExport = null;
      }
    });
    entry.localFileExport = future;
    return future;
  }

  Future<String?> _exportLocalFile(String key, _AudioStreamEntry entry) async {
    if (entry.task.state != AudioStreamTaskState.complete) return null;
    entry.beginExport();
    try {
      final path = await _materializeToCache(key, entry.task.readAllBytes());
      if (path == null || path.isEmpty) return null;
      entry.localFilePath = path;
      // 已经落到音乐缓存：播放结束释放分片时直接删除，不必再转正一次。
      entry.skipPromotion = true;
      _log('按需导出本地文件 $key');
      return path;
    } on Object catch (error) {
      _log('按需导出本地文件 $key 失败: $error');
      return null;
    } finally {
      entry.endExport();
    }
  }

  /// 获取一个不发布 loopback 地址的整份缓存句柄。
  ///
  /// 本地流端点不可用时用它兜底：同一个 task 先 `ensureComplete()`，再
  /// 转正成音乐缓存文件。与 [open] 共享 `_entries`，同一首曲目的在线播放
  /// 和整份缓存不会重复写同一批分片。
  Future<AudioStreamDownload> acquireDownload({
    required Music music,
    required AudioStreamResolution resolution,
  }) async {
    if (_disposed) {
      throw StateError('AudioStreamManager 已 dispose');
    }
    if (!resolution.isRemote) {
      throw ArgumentError.value(resolution, 'resolution', '不是在线流');
    }

    final key = cacheKeyFor(music, resolution);
    final entry = await _entryFor(key, music, resolution);
    entry.refs++;
    unawaited(_cache.touch(key));
    _log('acquire download $key (refs=${entry.refs})');
    return AudioStreamDownload._(
      key: key,
      task: entry.task,
      entry: entry,
      manager: this,
    );
  }

  Future<_AudioStreamEntry> _entryFor(
    String key,
    Music music,
    AudioStreamResolution resolution,
  ) async {
    final existing = _entries[key];
    if (existing != null && _isReusable(existing.task.state)) {
      return existing;
    }
    if (existing != null) {
      // failed / paused 的 task 不会再产出字节，丢掉映射后重建；它已经停止
      // 写盘，新 task 扫描同一个目录是安全的。
      _entries.remove(key);
    }

    // 上一次释放可能还在取消旧任务 / 删 .part，等它收尾再创建新任务。
    final cleanup = _cleanup[key];
    if (cleanup != null) {
      try {
        await cleanup;
      } on Object {
        // 清理失败不该挡住新的播放；下次 init() 会再扫一遍。
      }
    }
    final afterCleanup = _entries[key];
    if (afterCleanup != null && _isReusable(afterCleanup.task.state)) {
      return afterCleanup;
    }

    final opening = _opening[key];
    if (opening != null) return opening;

    late final Future<_AudioStreamEntry> future;
    future = _createEntry(key, music, resolution).whenComplete(() {
      if (identical(_opening[key], future)) _opening.remove(key);
    });
    _opening[key] = future;
    return future;
  }

  Future<_AudioStreamEntry> _createEntry(
    String key,
    Music music,
    AudioStreamResolution resolution,
  ) async {
    final root = await _directoryProvider();
    if (_disposed) {
      throw StateError('AudioStreamManager 已 dispose');
    }
    final directory = Directory(p.join(root.path, key));
    final store = DirectoryChunkStore(directory);
    final cid = resolution.cid.isNotEmpty ? resolution.cid : music.cid;
    final perTrackLimit =
        maxCacheBytesPerTrack ?? AudioStreamCacheBudget.perTrackLimitBytes;
    // 第一次直接用调用方刚解析出的 URL（不再打一遍 playurl）；之后 403/410
    // 才通过 urlResolver 重新取流。
    var usedInitialUrl = false;
    final task = AudioStreamTask(
      key: key,
      store: store,
      urlProvider: () {
        if (!usedInitialUrl) {
          usedInitialUrl = true;
          return Future<String>.value(resolution.url);
        }
        return _urlResolver(music, resolution.qualityId, cid);
      },
      headers: requestHeaders,
      totalBytes: resolution.size > 0 ? resolution.size : null,
      chunkSize: chunkSize,
      maxCacheBytes: perTrackLimit > 0 ? perTrackLimit : null,
      fetcher: _fetcherFactory?.call(),
      log: log ?? _defaultStreamLog,
    );

    try {
      await task.start();
    } on Object {
      await task.dispose();
      rethrow;
    }

    if (_disposed) {
      await task.dispose();
      throw StateError('AudioStreamManager 已 dispose');
    }

    final entry = _AudioStreamEntry(key, task, store);
    _entries[key] = entry;
    _log('created $key (total=${resolution.size})');
    return entry;
  }

  bool _isReusable(AudioStreamTaskState state) =>
      state == AudioStreamTaskState.running ||
      state == AudioStreamTaskState.complete;

  Future<void> _release(AudioStreamSession session) async {
    await _server.withdraw(session.token);
    final entry = session._entry;
    entry.refs--;
    _log('release ${session.key} (refs=${entry.refs})');
    if (entry.refs > 0) return;

    if (identical(_entries[entry.key], entry)) _entries.remove(entry.key);
    await _scheduleCleanup(entry.key, entry);
  }

  Future<void> _releaseDownload(AudioStreamDownload download) async {
    final entry = download._entry;
    entry.refs--;
    _log('release download ${download.key} (refs=${entry.refs})');
    if (entry.refs > 0) return;

    if (identical(_entries[entry.key], entry)) _entries.remove(entry.key);
    await _scheduleCleanup(entry.key, entry);
  }

  /// 等整首完成并转正；成功后把 entry 标成「已消费」，释放时直接删分片。
  Future<String?> _materialize(
    AudioStreamDownload download, {
    void Function(AudioStreamTaskSnapshot snapshot)? onProgress,
  }) async {
    final task = download.task;
    final entry = download._entry;
    StreamSubscription<AudioStreamTaskSnapshot>? subscription;
    try {
      if (onProgress != null) {
        subscription = task.snapshots.listen(onProgress);
        onProgress(task.snapshot());
      }
      await task.ensureComplete();

      // 导出期间不能删分片：切歌可能同时在 release 这个句柄，清理流程要等
      // 这里读完再动手。等待只耗磁盘 I/O，不会再占 CDN 带宽。
      final export = _materializeToCache(download.key, task.readAllBytes());
      entry.beginExport();
      try {
        final path = await export;
        if (path == null) return null;
        entry.skipPromotion = true;
        _log('整份缓存完成 ${download.key}: $path');
        return path;
      } finally {
        entry.endExport();
      }
    } finally {
      await subscription?.cancel();
    }
  }

  Future<void> _scheduleCleanup(String key, _AudioStreamEntry entry) {
    final previous = _cleanup[key] ?? Future<void>.value();
    late final Future<void> next;
    next = previous
        .catchError((Object _) {
          // 上一条清理的失败不能阻断这一条。
        })
        .then((_) async {
          // cancel 只停止下载；已完成分片留在磁盘上，下次 open 扫描后续传。
          await entry.task.cancel();
          // 导出（materialize / 离线写盘）还在读分片时不能删：等它结束再收尾。
          await entry.waitForExports();
          await entry.task.dispose();
          await _finalizeEntry(entry);
        })
        .whenComplete(() {
          if (identical(_cleanup[key], next)) _cleanup.remove(key);
        });
    _cleanup[key] = next;
    return next;
  }

  /// 任务停止写盘后的收尾：完整任务转正，外部已消费的任务直接删，未完成
  /// 的保留分片等待续传。
  Future<void> _finalizeEntry(_AudioStreamEntry entry) async {
    final task = entry.task;
    try {
      if (entry.skipPromotion) {
        // 播放器可能还开着响应；等它们退出再删，超时就留给下次启动。
        await task.waitForReaders(timeout: const Duration(seconds: 2));
        if (task.activeReaders > 0) {
          _busyKeys.add(entry.key);
          return;
        }
        await entry.store.delete();
        _log('已删除外部消费的分片 ${entry.key}');
        return;
      }

      if (task.state != AudioStreamTaskState.complete) {
        // 没下完：保留分片，下次 open 从缺口续传。
        await _cache.touch(entry.key);
        return;
      }

      await task.waitForReaders();
      final adopted = await _adopt(entry.key, task.readAllBytes());
      if (task.activeReaders > 0) {
        // 转正已经完成，但旧响应还在读分片；保留目录，等进程结束再删。
        _busyKeys.add(entry.key);
        return;
      }
      if (adopted) {
        try {
          await entry.store.delete();
          _log('已转正并删除分片 ${entry.key}');
        } on FileSystemException catch (error) {
          // Windows 上文件可能还被 mpv 打开：保留目录，下次启动再删。
          _log('删除已转正分片 ${entry.key} 失败: $error');
        }
      }
    } on Object catch (error) {
      _log('收尾 ${entry.key} 失败: $error');
    } finally {
      _scheduleMaintain();
    }
  }

  /// 关闭服务器并停止所有任务。未完成的分片保留。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;

    // 等创建中的 task 落地，否则它会在清理之后才插进 _entries。
    final openings = _opening.values.toList();
    for (final opening in openings) {
      try {
        await opening;
      } on Object {
        // 启动失败已经在 _createEntry 里清理过。
      }
    }

    final entries = _entries.values.toList();
    _entries.clear();
    for (final entry in entries) {
      entry.refs = 0;
      try {
        await entry.task.cancel();
        await entry.task.dispose();
      } on Object catch (error) {
        _log('dispose ${entry.key} 失败: $error');
      }
    }

    if (_ownsServer) await _server.close();
    _log('disposed');
  }

  void _log(String message) {
    (log ?? _defaultStreamLog)('[AudioStreamManager] $message');
  }
}

final class _AudioStreamEntry {
  _AudioStreamEntry(this.key, this.task, this.store);

  final String key;
  final AudioStreamTask task;
  final DirectoryChunkStore store;

  /// 引用计数：active、standby 与离线下载可以共享同一个 task。
  int refs = 0;

  /// 离线目录已经拿到完整文件 / 已按需导出到音乐缓存：释放时删除分片，
  /// 不再转正到音乐缓存。
  bool skipPromotion = false;

  /// 完整任务按需导出的本地文件路径（[AudioStreamManager.queryLocalFile]）。
  String? localFilePath;

  /// 同一条任务的导出单飞。
  Future<String?>? localFileExport;

  int exports = 0;
  Completer<void>? _exportsDrained;

  void beginExport() => exports++;

  void endExport() {
    if (exports > 0) exports--;
    if (exports != 0) return;
    final drained = _exportsDrained;
    _exportsDrained = null;
    if (drained != null && !drained.isCompleted) drained.complete();
  }

  /// 等所有分片导出结束；只是本地磁盘读取，不占 CDN 带宽。
  Future<void> waitForExports() {
    if (exports == 0) return Future<void>.value();
    return (_exportsDrained ??= Completer<void>()).future;
  }
}
