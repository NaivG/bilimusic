/// 长音频播放的流任务管理器。
///
/// 职责：
///   * 持有唯一的 [LocalAudioServer]（懒启动）；
///   * 按 `(bvid, cid, quality)` 管理分片目录与 [AudioStreamTask]；
///   * 把 task 发布成 mpv 可访问的 loopback URL；
///   * 切歌时只取消任务、保留已完成分片，下次打开直接续传。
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

import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/core/audio/stream/chunk_store.dart';
import 'package:bilimusic/core/audio/stream/local_audio_server.dart';
import 'package:bilimusic/core/network/network_config.dart';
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
}

/// 长音频流任务管理器（进程级单例，由 `app_providers` 持有）。
final class AudioStreamManager {
  AudioStreamManager({
    required AudioStreamUrlResolver urlResolver,
    Future<Directory> Function()? directoryProvider,
    LocalAudioServer? server,
    this.chunkSize = AudioStreamTask.defaultChunkSize,
    this.log,
  }) : _urlResolver = urlResolver,
       _directoryProvider = directoryProvider ?? _defaultRoot,
       _server = server ?? LocalAudioServer(log: log ?? _defaultStreamLog),
       _ownsServer = server == null {
    assert(chunkSize > 0);
  }

  /// 请求 CDN 时统一的 UA / Referer。direct URL 回退也复用它。
  static const Map<String, String> requestHeaders = <String, String>{
    'User-Agent': NetworkConfig.userAgent,
    'Referer': 'https://www.bilibili.com',
  };

  /// 分块大小；最后一块按 total 截断。
  final int chunkSize;

  /// 诊断日志；不会打印带签名的 CDN URL 与 loopback token。
  final void Function(String message)? log;

  final AudioStreamUrlResolver _urlResolver;
  final Future<Directory> Function() _directoryProvider;
  final LocalAudioServer _server;
  final bool _ownsServer;

  final Map<String, _AudioStreamEntry> _entries = <String, _AudioStreamEntry>{};
  final Map<String, Future<_AudioStreamEntry>> _opening =
      <String, Future<_AudioStreamEntry>>{};

  /// 同一 key 的清理串行化：旧任务的 `.part` 写完之前不能让新任务
  /// 同时写同一块（Windows 上 rename 会撞车）。
  final Map<String, Future<void>> _cleanup = <String, Future<void>>{};

  bool _disposed = false;

  /// 分片目录的父目录，默认 `<临时目录>/audio_stream`。
  static Future<Directory> _defaultRoot() async {
    final base = await getTemporaryDirectory();
    return Directory(p.join(base.path, 'audio_stream'));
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
    final cid = resolution.cid.isNotEmpty ? resolution.cid : music.cid;
    // 第一次直接用调用方刚解析出的 URL（不再打一遍 playurl）；之后 403/410
    // 才通过 urlResolver 重新取流。
    var usedInitialUrl = false;
    final task = AudioStreamTask(
      key: key,
      store: DirectoryChunkStore(directory),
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

    final entry = _AudioStreamEntry(key, task, directory);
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
        })
        .whenComplete(() {
          if (identical(_cleanup[key], next)) _cleanup.remove(key);
        });
    _cleanup[key] = next;
    return next;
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
  _AudioStreamEntry(this.key, this.task, this.directory);

  final String key;
  final AudioStreamTask task;
  final Directory directory;

  /// 引用计数：active 与 standby 可以共享同一个 task。
  int refs = 0;
}
