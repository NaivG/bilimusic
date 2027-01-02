import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_task.dart';
import 'package:bilimusic/domain/audio_quality.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/offline/logic/offline_cache_index.dart';
import 'package:bilimusic/features/offline/models/offline_track.dart';
import 'package:bilimusic/features/offline/services/offline_cache_service.dart';

/// 当前进行中的下载进度（key → 进度）。
///
/// 服务内部是 ChangeNotifier + 进度流，这里桥接成 Provider 供 UI watch。
final offlineProgressProvider = StreamProvider<Map<String, DownloadProgress>>((
  ref,
) {
  return ref.watch(offlineCacheServiceProvider).progressStream;
});

/// 已下载曲目列表。
///
/// 订阅服务变更（新增/删除/目录切换）后重新查表，UI 只需 watch 这一个 Provider。
final offlineTracksProvider =
    AsyncNotifierProvider<OfflineTracksNotifier, List<OfflineTrack>>(
      OfflineTracksNotifier.new,
    );

class OfflineTracksNotifier extends AsyncNotifier<List<OfflineTrack>> {
  @override
  Future<List<OfflineTrack>> build() async {
    final svc = ref.watch(offlineCacheServiceProvider);
    void listener() => ref.invalidateSelf();
    svc.addListener(listener);
    ref.onDispose(() => svc.removeListener(listener));
    return svc.listAll();
  }

  /// 下载一首曲子到离线目录（**永久**保存，用户显式触发）。
  ///
  /// 长音频在线流优先复用 `AudioStreamManager` 的分段任务：下载自己持有
  /// session，切歌只释放播放方的引用，不会打断下载；完成后分片顺序写进
  /// 离线目录。分段流不可用时回退 `ApiService.getAudioUrl`（离线表 →
  /// 临时缓存 → 整份联网下载），再走原来的改名落盘。
  ///
  /// 失败抛异常由 UI 提示。
  Future<OfflineTrack> download(Music music) async {
    final svc = ref.read(offlineCacheServiceProvider);
    await svc.initialize();
    final qualityId = ref.read(settingsManagerProvider).audioQuality;

    // cid 缺失时先补齐：离线记录按 (bvid, cid) 建索引，且补详情能拿到
    // 真实的分 P 标题，让离线文件名有意义。
    var target = music;
    if (target.cid.isEmpty) {
      final detailed = await ref
          .read(apiServiceProvider)
          .getVideoDetails(target.id);
      if (detailed.cid.isNotEmpty) target = detailed;
    }
    // 来源偶尔不带封面（例如从播放历史恢复的条目）。离线记录里空着封面，
    // 播放时还原出的 Music 只会显示内置占位图，所以这里补一次详情。
    // 封面是锦上添花：补不到（网络失败/接口不支持）不能让整次下载失败。
    if (target.coverUrl.trim().isEmpty) {
      try {
        final detailed = await ref
            .read(apiServiceProvider)
            .getVideoDetails(target.id);
        if (detailed.coverUrl.trim().isNotEmpty) {
          target = target.copyWith(coverUrl: detailed.coverUrl);
        }
      } catch (e) {
        debugPrint('[Offline] 补封面失败 ${target.id}: $e');
      }
    }

    // 长音频优先复用分段流任务：它不随切歌取消（离线下载自己持有 session），
    // 解析失败 / 网络失败再回退到原来的整份下载。
    final streamed = await _downloadViaStream(
      target,
      qualityId: qualityId,
      svc: svc,
    );
    if (streamed != null) return streamed;

    final audio = await ref
        .read(apiServiceProvider)
        .getAudioUrl(target, qualityId: qualityId);
    if (audio.path.isEmpty) {
      throw StateError('无法获取音频流，请检查网络或稍后重试');
    }
    // 试看片段只有 10 分钟，写进离线目录会被当成完整曲目；直接拒绝。
    if (audio.qualityId == kPreviewQualityId) {
      throw StateError('该视频为充电专属，当前账号只能获取试看片段，无法下载完整音频');
    }

    final cid = svc.effectiveCid(target);
    final actualQuality = audio.qualityId.isEmpty ? qualityId : audio.qualityId;

    // 落盘：临时缓存命中时是同盘改名（瞬间），否则刚下好的那份就是源文件。
    final saved = await svc.persistFromFile(
      music: target,
      sourcePath: audio.path,
      qualityId: actualQuality,
    );
    ref.invalidateSelf();
    if (saved != null) return saved;

    // persistFromFile 返回 null 只说明"源文件不在了"（比如取流后被缓存回收/
    // 改名走）；先复查一次表，别把已经成功的落盘报成失败。
    final fallback = await svc.find(target.id, cid);
    if (fallback != null) return fallback;
    throw StateError('落盘失败，请检查离线目录是否可写');
  }

  /// 尝试用分段流任务完成一次离线下载。
  ///
  /// 返回 null 表示“这条路走不通，调用方回退整份下载”；试看片段、重复下载
  /// 这类不该回退的情况直接抛异常。
  Future<OfflineTrack?> _downloadViaStream(
    Music music, {
    required String qualityId,
    required OfflineCacheService svc,
  }) async {
    // 短音频整份下载只要几秒，没必要为它建分片目录；离线复用只跟长音频
    // 灰度的范围保持一致。
    if (!isLongAudioDuration(music.duration)) return null;
    final manager = ref.read(audioStreamManagerProvider);
    if (manager == null) return null;

    final api = ref.read(apiServiceProvider);
    AudioStreamResolution resolution;
    try {
      resolution = await api.resolveStream(music, qualityId: qualityId);
    } on Object catch (error) {
      debugPrint('[Offline] 解析音频流失败，回退整份下载 ${music.title}: $error');
      return null;
    }

    // 播放语义下 resolveStream 会优先返回任意音质的本地文件；显式下载
    // 若目标音质更高，则改用网络流重新解析，避免把低音质本地文件当成升级结果。
    if (resolution.isLocal &&
        !svc.isQualityCodeSufficient(resolution.qualityId, qualityId)) {
      resolution = await api.resolveRemoteStream(music, qualityId: qualityId);
    }

    if (resolution.isLocal) {
      if (resolution.qualityId == kPreviewQualityId) {
        throw StateError('该视频为充电专属，当前账号只能获取试看片段，无法下载完整音频');
      }
      final saved = await svc.persistFromFile(
        music: music,
        sourcePath: resolution.path,
        qualityId: resolution.qualityId,
      );
      ref.invalidateSelf();
      return saved;
    }
    if (!resolution.isRemote) return null;

    if (!svc.beginStreamingDownload(music)) {
      throw StateError('该曲目正在下载中');
    }

    AudioStreamDownload? download;
    StreamSubscription<AudioStreamTaskSnapshot>? snapshots;
    try {
      try {
        // 离线下载不需要 loopback 地址：直接用不发布的下载句柄，连端口
        // 绑定失败都不影响。
        download = await manager.acquireDownload(
          music: music,
          resolution: resolution,
        );
        final task = download.task;
        snapshots = task.snapshots.listen((snapshot) {
          svc.reportStreamingProgress(
            music: music,
            received: snapshot.cachedBytes,
            total: snapshot.totalBytes,
          );
        });
        final initial = task.snapshot();
        svc.reportStreamingProgress(
          music: music,
          received: initial.cachedBytes,
          total: initial.totalBytes,
        );
        await task.ensureComplete();
      } on Object catch (error) {
        debugPrint('[Offline] 分段流下载失败，回退整份下载 ${music.title}: $error');
        await download?.release();
        download = null;
        return null;
      }

      final saved = await svc.persistFromStream(
        music: music,
        source: download.task.readAllBytes(),
        qualityId: resolution.qualityId,
      );
      // 离线目录已经拿到完整文件：释放时直接删分片，不再转正到音乐缓存。
      await download.markExternallySaved();
      ref.invalidateSelf();
      if (saved != null) return saved;
      throw StateError('落盘失败，请检查离线目录是否可写');
    } finally {
      await snapshots?.cancel();
      if (download != null) await download.release();
      svc.finishStreamingDownload(music);
    }
  }

  /// 批量下载一组曲目到离线目录（歌单「离线缓存全部」的入口）。
  ///
  /// - 已有且音质足够的曲目直接跳过，不重复联网；
  /// - 单曲失败不中断整批，原因记入 [OfflineBatchResult.errors]；
  /// - 串行下载，避免同时抢占带宽；
  /// - [onProgress] 在每个曲目开始前调用（[current] 从 1 开始）；
  /// - [shouldCancel] 返回 true 时，在当前曲目完成后停止。
  Future<OfflineBatchResult> downloadMany(
    List<Music> songs, {
    void Function(int current, int total, Music music)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final svc = ref.read(offlineCacheServiceProvider);
    await svc.initialize();
    final qualityId = ref.read(settingsManagerProvider).audioQuality;

    var downloaded = 0;
    var skipped = 0;
    var failed = 0;
    final errors = <String>[];
    var cancelled = false;

    for (var i = 0; i < songs.length; i++) {
      if (shouldCancel?.call() ?? false) {
        cancelled = true;
        break;
      }

      final music = songs[i];
      onProgress?.call(i + 1, songs.length, music);

      // 已缓存且音质够用 → 跳过。这里先查一次表，避免 download() 为补
      // cid/封面而发起不必要的详情请求。稿件卡片不带 cid（落库时补的真实
      // cid 查不到）按 bvid 兜底。
      final cid = svc.effectiveCid(music);
      final existing =
          await svc.find(music.id, cid) ??
          (cid.isEmpty ? await svc.findFirstByBvid(music.id) : null);
      if (existing != null && svc.isQualitySufficient(existing, qualityId)) {
        skipped++;
        continue;
      }

      try {
        await download(music);
        downloaded++;
      } catch (e) {
        failed++;
        debugPrint('[Offline] 批量下载失败 ${music.title}: $e');
        if (errors.length < 3) {
          final message = e is StateError ? e.message : '$e';
          errors.add('${music.title}：$message');
        }
      }
    }

    ref.invalidateSelf();
    return OfflineBatchResult(
      downloaded: downloaded,
      skipped: skipped,
      failed: failed,
      cancelled: cancelled,
      errors: errors,
    );
  }

  /// 删除单条离线记录及其文件。
  Future<void> remove(OfflineTrack track) async {
    await ref.read(offlineCacheServiceProvider).remove(track.bvid, track.cid);
    ref.invalidateSelf();
  }

  /// 清空全部离线内容（文件 + 记录）。
  Future<void> clearAll() async {
    await ref.read(offlineCacheServiceProvider).clearAll();
    ref.invalidateSelf();
  }

  /// 清理记录了但文件已不在的悬挂条目。
  Future<int> purgeMissing() async {
    final removed = await ref.read(offlineCacheServiceProvider).purgeMissing();
    if (removed > 0) ref.invalidateSelf();
    return removed;
  }
}

/// 已缓存曲目索引，供列表项判断"是否已下载"。
///
/// 派生自 [offlineTracksProvider]，下载/删除后自动重算；cid 缺失的稿件卡片
/// 按 bvid 兜底匹配。
final offlineCacheIndexProvider = Provider<OfflineCacheIndex>((ref) {
  final tracks = ref.watch(offlineTracksProvider).value ?? const [];
  return OfflineCacheIndex(tracks);
});

/// 下载一首曲子到离线目录（UI 入口，含用户提示）。
///
/// 复用 [offlineTracksProvider] 的下载链路；成功/失败都就地弹 SnackBar，
/// 调用方只需要在菜单或按钮回调里 `await` 一次。
Future<void> performOfflineDownload({
  required WidgetRef ref,
  required Music music,
  required BuildContext context,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  messenger.showSnackBar(
    SnackBar(
      content: Text('开始下载「${music.title}」'),
      duration: const Duration(seconds: 2),
    ),
  );
  try {
    final track = await ref
        .read(offlineTracksProvider.notifier)
        .download(music);
    messenger.showSnackBar(
      SnackBar(
        content: Text('「${music.title}」已离线缓存到 ${track.filePath}'),
        duration: const Duration(seconds: 4),
      ),
    );
  } catch (e) {
    final message = e is StateError ? e.message : '$e';
    messenger.showSnackBar(SnackBar(content: Text('离线下载失败：$message')));
  }
}
