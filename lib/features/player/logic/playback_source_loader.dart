import 'dart:async';

import 'package:bilimusic/core/audio/stream/audio_stream_config.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:flutter/foundation.dart';

/// 装载成功的播放源。
final class LoadedPlaybackSource {
  const LoadedPlaybackSource({required this.path, required this.qualityId});

  /// 交给播放器的本地路径或 loopback URL。
  final String path;

  /// 实际命中的流音质（回退后可能与请求的不同）。
  final String qualityId;
}

/// 播放源装载器：解析曲目播放源、装载到活跃播放器，以及失败回退。
///
/// 在线音频统一交给 [AudioStreamManager]：`resolveStream` 只取 URL 与长度，
/// `open` 建立分片目录并返回 loopback 地址。端点起不来 / 任务启动失败时
/// 不直连 CDN，改成同一个任务的整份缓存。
/// 流在引擎里装载失败（[handleActiveSourceError]）时同样释放后回退整份缓存。
///
/// 活跃流任务的生命周期由本类持有（[clearActiveSource] / [dispose]）。
/// 「是否仍是最新播放意图」与「是否仍是当前曲目」通过回调向协调器询问。
class PlaybackSourceLoader {
  PlaybackSourceLoader({
    required DualAudioService audioService,
    required ApiService apiService,
    required SettingsManager settingsManager,
    AudioStreamManager? audioStreamManager,
    required bool Function(int intent) isCurrentIntent,
    required int Function() currentIntent,
    required bool Function(Music music) isActiveTrack,
    required void Function(String qualityId) onActualQuality,
  }) {
    _audioService = audioService;
    _apiService = apiService;
    _settingsManager = settingsManager;
    _audioStreamManager = audioStreamManager;
    _isCurrentIntent = isCurrentIntent;
    _currentIntent = currentIntent;
    _isActiveTrack = isActiveTrack;
    _onActualQuality = onActualQuality;
  }

  late final DualAudioService _audioService;
  late final ApiService _apiService;
  late final SettingsManager _settingsManager;
  late final AudioStreamManager? _audioStreamManager;
  late final bool Function(int intent) _isCurrentIntent;
  late final int Function() _currentIntent;
  late final bool Function(Music music) _isActiveTrack;
  late final void Function(String qualityId) _onActualQuality;

  // ── 音频流任务（在线播放统一入口）──────────────────────────────
  //
  // active 的 session 在切歌 / 停止 / dispose 时 release；
  // 分片目录保留，下次打开同一首会直接续传。本地流端点不可用时，改拿一个
  // 不发布地址的 download 句柄，等整份缓存完成后再用本地文件播放。
  AudioStreamSession? _activeStreamSession;
  AudioStreamDownload? _activeStreamDownload;

  // 当前播放曲目；引擎错误回退时用于重新取流 / 判断是否已经切歌。
  Music? _activeRemoteMusic;

  // 防止同一次引擎错误触发多轮回退（流任务 -> 整份缓存）。
  bool _engineFallbackInFlight = false;

  /// 在线音频是否走 [AudioStreamManager] 分段缓冲。
  ///
  /// 编译开关关闭或未注入管理器时只能走旧的整份下载；预加载也按此决定
  /// 是否跳过长音频，避免把整份长音频下载进临时缓存。
  bool get streamPlaybackEnabled =>
      _audioStreamManager != null && kAudioStreamPlaybackEnabled;

  /// 查询某个当前活跃播放源是否已经可以拿到本地完整文件。
  ///
  /// 只有播放源对应当前活跃的流任务、且该流任务已经完整下载并导出成功时
  /// 才返回本地路径；还在拉起 / 下载中，或源不是当前流时返回 null。
  Future<String?> queryLocalFileForSource(String source) {
    final manager = _audioStreamManager;
    final session = _activeStreamSession;
    if (manager == null || session == null || session.url != source) {
      return Future<String?>.value(null);
    }
    return manager.queryLocalFile(session.key);
  }

  /// 解析并装载 [music] 的播放源，失败时按降级链回退。
  ///
  /// [intent] 是协调器为本次请求分配的播放意图世代。返回 null 表示本次
  /// 请求已被新的播放意图取代（调用方直接放弃即可）。
  Future<LoadedPlaybackSource?> load(
    Music music, {
    required int intent,
    Duration startAt = Duration.zero,
  }) async {
    final source = await _resolve(music, intent);
    if (source.cancelled) {
      debugPrint('[PlaybackSourceLoader] 取流完成时已切歌，丢弃 ${music.title}');
      return null;
    }
    if (!_isCurrentIntent(intent)) {
      await source.releaseStream();
      debugPrint('[PlaybackSourceLoader] 取流完成时已切歌，丢弃 ${music.title}');
      return null;
    }
    if (source.path.isEmpty && !source.isDownload) {
      throw Exception('Failed to get audio URL');
    }

    final audio = await _playResolved(source, music, intent, startAt);
    if (!_isCurrentIntent(intent)) {
      _detachActiveStreamSession();
      debugPrint('[PlaybackSourceLoader] 播放请求已被新切歌取代 ${music.title}');
      return null;
    }
    return audio;
  }

  Future<void> _playActiveFrom(String path, Duration startAt) {
    // 起播点先写进播放器，真正 play 前的加载阶段由它消费；零位置等同
    // 显式清空，保持普通切歌从 0 起播。
    _audioService.setPendingStartPosition(startAt);
    return _audioService.playActive(path);
  }

  /// 解析本次播放的源。
  ///
  /// 在线音频统一交给 [AudioStreamManager]：`resolveStream` 只取 URL 与长度，
  /// `open` 建立分片目录并返回 loopback 地址。端点起不来 / 任务启动失败时
  /// 不直连 CDN，改成同一个任务的整份缓存。
  Future<_PlaybackSource> _resolve(Music music, int intent) async {
    final manager = _audioStreamManager;
    if (manager != null && kAudioStreamPlaybackEnabled) {
      final resolution = await _apiService.resolveStream(
        music,
        qualityId: _settingsManager.audioQuality,
      );
      if (!_isCurrentIntent(intent)) return const _PlaybackSource.cancelled();

      if (resolution.isLocal) {
        debugPrint('[PlaybackSourceLoader] 命中本地文件 ${resolution.path}');
        return _PlaybackSource.local(resolution.path, resolution.qualityId);
      }

      if (resolution.isRemote) {
        try {
          final session = await manager.open(
            music: music,
            resolution: resolution,
          );
          if (!_isCurrentIntent(intent)) {
            await session.release();
            return const _PlaybackSource.cancelled();
          }
          _activeStreamSession = session;
          _activeRemoteMusic = music;
          debugPrint(
            '[PlaybackSourceLoader] 使用本地流任务 ${session.key} '
            '(${session.totalBytes} B)',
          );
          return _PlaybackSource.stream(
            session.url,
            resolution.qualityId,
            resolution: resolution,
            session: session,
          );
        } on Object catch (error) {
          debugPrint('[PlaybackSourceLoader] 本地流端点不可用，改走整份缓存: $error');
          return _PlaybackSource.download(resolution, resolution.qualityId);
        }
      }
      debugPrint('[PlaybackSourceLoader] 没有可用在线流，回退整份下载');
    }

    // 本地流管理器不可用（编译开关关闭）：只能走旧的整份下载。
    final audio = await _apiService.getAudioUrl(
      music,
      qualityId: _settingsManager.audioQuality,
    );
    return _PlaybackSource.local(audio.path, audio.qualityId);
  }

  /// 把解析结果交给播放器；流任务装载失败时改用整份缓存。
  Future<LoadedPlaybackSource> _playResolved(
    _PlaybackSource source,
    Music music,
    int intent,
    Duration startAt,
  ) async {
    _activeRemoteMusic = source.isRemote ? music : null;

    try {
      if (source.isDownload) {
        final path = await _materializeRemote(
          music,
          resolution: source.resolution!,
          intent: intent,
        );
        if (path == null) {
          throw StateError('音频整份缓存失败');
        }
        await _playActiveFrom(path, startAt);
        return LoadedPlaybackSource(path: path, qualityId: source.qualityId);
      }

      await _playActiveFrom(source.path, startAt);
      return LoadedPlaybackSource(
        path: source.path,
        qualityId: source.qualityId,
      );
    } on Object catch (error) {
      debugPrint('[PlaybackSourceLoader] 播放源装载失败，尝试回退: $error');
      if (!_isCurrentIntent(intent)) rethrow;
      if (!source.isStream) rethrow;

      // 流任务装载失败：释放 token / 下载，等清理结束后再用同一份解析结果跑整份缓存。
      await _releaseActiveStreamSession();
      final path = await _materializeRemote(
        music,
        resolution: source.resolution!,
        intent: intent,
      );
      if (path == null) rethrow;
      if (!_isCurrentIntent(intent)) rethrow;

      _activeRemoteMusic = music;
      await _playActiveFrom(path, startAt);
      debugPrint('[PlaybackSourceLoader] 已回退整份缓存 $path');
      return LoadedPlaybackSource(path: path, qualityId: source.qualityId);
    }
  }

  /// 用 [AudioStreamManager] 把整首拉到完成，返回音乐缓存里的本地路径。
  ///
  /// 与在线播放共享同一个 task：断点、URL 刷新、Cookie 与预算规则完全一致。
  /// 切歌时 [_detachActiveStreamSession] 会 release 这个句柄，下载随之中止。
  Future<String?> _materializeRemote(
    Music music, {
    required AudioStreamResolution resolution,
    required int intent,
  }) async {
    final manager = _audioStreamManager;
    if (manager == null || !kAudioStreamPlaybackEnabled) return null;

    AudioStreamDownload? download;
    try {
      download = await manager.acquireDownload(
        music: music,
        resolution: resolution,
      );
      if (!_isCurrentIntent(intent) || !_isActiveTrack(music)) {
        await download.release();
        return null;
      }
      _activeStreamDownload = download;
      final path = await download.materialize();
      if (path == null) {
        debugPrint('[PlaybackSourceLoader] 整份缓存没有产出本地文件 ${music.title}');
      }
      return path;
    } on Object catch (error) {
      debugPrint('[PlaybackSourceLoader] 整份缓存失败 ${music.title}: $error');
      return null;
    } finally {
      if (download != null) {
        if (identical(_activeStreamDownload, download)) {
          _activeStreamDownload = null;
        }
        await download.release();
      }
    }
  }

  /// 主动丢弃当前流 session / 整份缓存（切歌 / 停止 / 装载失败）。分片保留。
  void _detachActiveStreamSession() {
    final download = _activeStreamDownload;
    _activeStreamDownload = null;
    if (download != null) {
      unawaited(download.release());
      debugPrint('[PlaybackSourceLoader] 释放整份缓存任务 ${download.key}');
    }

    final session = _activeStreamSession;
    if (session == null) return;
    _activeStreamSession = null;
    unawaited(session.release());
    debugPrint('[PlaybackSourceLoader] 释放本地流任务 ${session.key}');
  }

  /// 同步丢弃活跃流任务并清空远程曲目记录（切歌 / 停止 / 清空队列 / 失败）。
  void clearActiveSource() {
    _detachActiveStreamSession();
    _activeRemoteMusic = null;
  }

  Future<void> _releaseActiveStreamSession() async {
    final download = _activeStreamDownload;
    _activeStreamDownload = null;
    if (download != null) {
      debugPrint('[PlaybackSourceLoader] 释放整份缓存任务 ${download.key}');
      await download.release();
    }

    final session = _activeStreamSession;
    _activeStreamSession = null;
    if (session != null) {
      debugPrint('[PlaybackSourceLoader] 释放本地流任务 ${session.key}');
      await session.release();
    }
  }

  /// 活跃流在 mpv 里装载失败：释放后改走同一任务的整份缓存。
  void handleActiveSourceError(String source) {
    if (_engineFallbackInFlight) return;
    final music = _activeRemoteMusic;
    if (music == null || !_isActiveTrack(music)) return;

    final stream = _activeStreamSession;
    if (stream == null || source != stream.url) return;

    _engineFallbackInFlight = true;
    unawaited(_recoverActiveRemote(music, failedStream: stream));
  }

  Future<void> _recoverActiveRemote(
    Music music, {
    required AudioStreamSession failedStream,
  }) async {
    final intent = _currentIntent();
    // 引擎报错后 active 的实时 position 可能已经被复位到 0；取最近一次
    // 200ms ticker 的值兜底，回退后尽量回到原来的位置。
    final livePosition = _audioService.currentPosition;
    final tickedPosition = _audioService.position.value;
    final position = livePosition > tickedPosition
        ? livePosition
        : tickedPosition;
    try {
      if (identical(_activeStreamSession, failedStream)) {
        _activeStreamSession = null;
      }
      await failedStream.release();
      if (!_isCurrentIntent(intent) || !_isActiveTrack(music)) return;

      // 不再重新取 direct URL：用失败会话的解析结果跑整份缓存。
      final path = await _materializeRemote(
        music,
        resolution: failedStream.resolution,
        intent: intent,
      );
      if (!_isCurrentIntent(intent) || !_isActiveTrack(music)) return;
      if (path == null) return;

      _activeRemoteMusic = music;
      await _audioService.playActive(path);
      _onActualQuality(failedStream.qualityId);
      debugPrint('[PlaybackSourceLoader] 流任务失败，已回退整份缓存 $path');
      await _seekAfterReload(position, intent);
    } on Object catch (error) {
      debugPrint('[PlaybackSourceLoader] 活跃流回退失败: $error');
    } finally {
      _engineFallbackInFlight = false;
    }
  }

  /// 回退装载后回到原位置。mpv 对加载中的 seek 会报错，先等它真正就绪。
  Future<void> _seekAfterReload(Duration position, int intent) async {
    if (position <= const Duration(seconds: 1)) return;
    for (var i = 0; i < 80; i++) {
      if (!_isCurrentIntent(intent)) return;
      final state = _audioService.playerState.value;
      if ((state is PlayerPlaying || state is PlayerPaused) &&
          _audioService.currentDuration > Duration.zero) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!_isCurrentIntent(intent)) return;
    try {
      await _audioService.seek(position);
      debugPrint('[PlaybackSourceLoader] 回退后已 seek 到 $position');
    } on Object catch (error) {
      debugPrint('[PlaybackSourceLoader] 回退后 seek 失败: $error');
    }
  }

  /// 释放资源。
  Future<void> dispose() async {
    _activeRemoteMusic = null;
    await _releaseActiveStreamSession();
  }
}

enum _PlaybackSourceKind { local, stream, download, cancelled }

/// `load` 解析出的本次播放源。
///
/// 在线源只分两种：已经发布成本地 HTTP 的流任务，和流端点不可用时直接跑
/// 整份缓存的下载句柄。
/// 对 mpv 播放源属于映射关系。
final class _PlaybackSource {
  const _PlaybackSource.local(this.path, this.qualityId)
    : kind = _PlaybackSourceKind.local,
      resolution = null,
      session = null;

  const _PlaybackSource.stream(
    this.path,
    this.qualityId, {
    required this.resolution,
    required this.session,
  }) : kind = _PlaybackSourceKind.stream;

  const _PlaybackSource.download(this.resolution, this.qualityId)
    : kind = _PlaybackSourceKind.download,
      path = '',
      session = null;

  const _PlaybackSource.cancelled()
    : kind = _PlaybackSourceKind.cancelled,
      path = '',
      qualityId = '',
      resolution = null,
      session = null;

  /// 本地路径或 loopback URL；整份缓存时为空。
  final String path;

  final String qualityId;

  final _PlaybackSourceKind kind;

  /// 在线源的解析结果；本地源为空。流失败后用它重跑整份缓存。
  final AudioStreamResolution? resolution;

  /// 流任务会话；本地 / 整份缓存为空。
  final AudioStreamSession? session;

  bool get cancelled => kind == _PlaybackSourceKind.cancelled;

  bool get isStream => kind == _PlaybackSourceKind.stream;

  bool get isDownload => kind == _PlaybackSourceKind.download;

  bool get isRemote => isStream || isDownload;

  Future<void> releaseStream() async {
    await session?.release();
  }
}
