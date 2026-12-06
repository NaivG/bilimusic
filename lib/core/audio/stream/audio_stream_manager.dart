/// 长音频播放的流任务管理器。
///
/// 职责：
///   * 持有唯一的 [LocalAudioServer]（懒启动）；
///   * 按 `(bvid, cid, quality)` 管理分片目录与 [AudioStreamTask]；
///   * 把 task 发布成 mpv 可访问的 loopback URL；
///   * 切歌时只取消任务、保留已完成分片，下次打开直接续传；
///   * 用 [AudioStreamCache] 做过期 / 预算治理，完整任务转正进音乐缓存。
///
/// 它不决定「用不用流」：是否把长音频交给这里由 `PlayerCoordinator` 判断。
/// 服务器绑定失败 / 任务不可用时，[open] 抛异常，调用方回退 direct URL。
library;

// 私有字段无法用 `this._field` 从库外初始化；保留具名参数，抑制这条提示。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:bilimusic/core/audio/stream/audio_stream_cache.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/core/audio/stream/local_audio_server.dart';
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

  /// 已知总长度；0 表示由 task 从首个 206 学。
  final int totalBytes;

  /// 诊断 / 进度用；播放链路只读 [url]。
  final AudioStreamTask task;

  final _AudioStreamEntry _entry;
  final AudioStreamManager _manager;
  Future<void>? _releaseFuture;

  /// 幂等释放。重复调用共享同一次清理。
  Future<void> release() => _releaseFuture ??= _manager._release(this);

  /// 离线目录已经拿到完整文件：释放时直接删除分片，不再转正到音乐缓存。
  Future<void> markExternallySaved() async {
    _entry.skipPromotion = true;
    await task.markExported();
  }
}

/// 长音频流任务管理器（进程级单例，由 `app_providers` 持有）。
final class AudioStreamManager {
  AudioStreamManager({
    required AudioStreamUrlResolver urlResolver,
    Future<Directory> Function()? directoryProvider,
    LocalAudioServer? server,
    AudioStreamCache? cache,
    Future<bool> Function(String key, Stream<List<int>> bytes)? adoptToCache,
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
       _cache =
           cache ??
           AudioStreamCache(
             rootProvider: directoryProvider ?? _defaultRoot,
             chunkSize: chunkSize,
             log: log ?? _defaultStreamLog,
           );

  /// 请求 CDN 时统一的 UA / Referer。direct URL 回退也复用它。
  static const Map<String, String> requestHeaders = <String, String>{
    'User-Agent': NetworkConfig.userAgent,
    'Referer': 'https://www.bilibili.com',
  };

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

  /// 默认的转正落点：音乐临时缓存，命中则视为已经转正。
  static Future<bool> _defaultAdopt(String key, Stream<List<int>> bytes) async {
    final existing = await musicCacheManager.getFileFromCache(key);
    if (existing != null) {
      // 缓存索引可能留下已不存在的文件；这时不能把分片当成“已转正”删掉。
      var exists = false;
      try {
        exists = await File(existing.file.path).exists();
      } on FileSystemException {
        exists = false;
      }
      if (exists) return true;
      await musicCacheManager.removeFile(key);
    }
    await musicCacheManager.putExternalStream(key, bytes);
    return true;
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

  /// 分片目录名 / 任务 key：`bvid_cid_q<quality>`，清洗掉文件名非法字符。
  static String cacheKeyFor(Music music, AudioStreamResolution resolution) {
    final cid = resolution.cid.isNotEmpty ? resolution.cid : music.cid;
    final raw =
        '${music.id}_${cid.isEmpty ? 'nocid' : cid}_q${resolution.qualityId}';
    final safe = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return safe.length <= 120 ? safe : safe.substring(0, 120);
  }

  /// 打开（或复用）一个流，并返回给 mpv 的 loopback 地址。
  ///
  /// 同一个 key 的并发调用共享一个 task；task 完成后再次打开会直接读磁盘。
  /// 失败（端口绑定 / 目录不可写 / task 启动失败）抛异常，由调用方回退。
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

  /// 离线目录已经拿到完整文件：释放时删除分片，不转正到音乐缓存。
  bool skipPromotion = false;
}
