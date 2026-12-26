import 'dart:math';

import 'package:flutter/foundation.dart';

import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/roam/models/roam_style.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

/// 漫游会话：进入 roam 时创建，退出 roam 时置 null。
class _RoamSession {
  final RoamStyle style;
  final int refillThreshold;
  final List<Music> seeds;

  const _RoamSession({
    required this.style,
    required this.refillThreshold,
    this.seeds = const [],
  });
}

/// 漫游控制器：管理漫游会话的启停、续杯与状态广播。
///
/// 漫游期间 [PlayMode] 被固定为 [PlayMode.sequential] 且不可切换；
/// 退出 roam 后保持顺序播放，只清空本会话，队列保留。
class RoamController {
  RoamController({
    required PlaylistService playlistService,
    required RoamingService roamingService,
    required SettingsManager settingsManager,
    required DualAudioService audioService,
    required Future<void> Function() resetPlayback,
    required Future<void> Function() playCurrentTrack,
    Random? random,
  }) {
    _playlistService = playlistService;
    _roamingService = roamingService;
    _settingsManager = settingsManager;
    _audioService = audioService;
    _resetPlayback = resetPlayback;
    _playCurrentTrack = playCurrentTrack;
    _random = random ?? Random();
  }

  late final PlaylistService _playlistService;
  late final RoamingService _roamingService;
  late final SettingsManager _settingsManager;
  late final DualAudioService _audioService;

  /// 进入漫游前的播放清理（作废在途播放、停播、清空队列与预载）。
  late final Future<void> Function() _resetPlayback;

  /// 播放当前索引处的曲目。
  late final Future<void> Function() _playCurrentTrack;

  late final Random _random;

  _RoamSession? _session;
  bool _fetchInFlight = false;

  /// 漫游会话是否活跃（供 UI 订阅）。
  final ValueNotifier<bool> roamingNotifier = ValueNotifier<bool>(false);

  /// 当前是否处于漫游模式。
  bool get isRoaming => _session != null;

  /// 当前漫游会话的风格档位。
  RoamStyle? get style => _session?.style;

  /// 当前漫游会话的续杯阈值（仅当 [isRoaming] 为 true 时有意义）。
  int? get refillThreshold => _session?.refillThreshold;

  /// 当前漫游会话的用户挑选种子（1 颗 lowData / 3 颗 normal）。
  ///
  /// 仅当 [isRoaming] 为 true 时有意义。用于续杯的多种子拉取。
  List<Music> get seeds => _session?.seeds ?? const [];

  /// 进入漫游模式：以 [playlistId] 歌单为种子，清空当前队列后从首曲开始
  /// 播放，后续按 [checkRefill] 懒加载相关歌曲。
  ///
  /// 行为：
  /// - 清空当前播放列表（接受丢失当前进度，符合 网易云/Spotify RF 的 UX）
  /// - 加载歌单所有歌曲（系统 favorites / 用户自建歌单）
  /// - 从 currentIndex = 0 开始播放
  /// - 创建 [_RoamSession] 激活懒加载，并把播放模式固定为顺序播放
  ///
  /// 空歌单保护：歌单为空时直接 return，不创建 session、不抛错。
  Future<void> start(String playlistId, RoamStyle style) async {
    // 先停掉当前播放（防 crossfade 残留状态污染新队列）
    await _resetPlayback();

    // 加载种子歌曲
    final List<Music> seeds;
    if (playlistId == 'favorites') {
      seeds = await _playlistService.getSystemPlaylistSongs('favorites');
    } else {
      seeds = await _playlistService.loadPlaylistSongs(playlistId);
    }
    if (seeds.isEmpty) {
      debugPrint('[RoamController] startRoam: empty playlist $playlistId');
      return;
    }

    await _playlistService.addAllToPlaylist(seeds);
    _playlistService.setCurrentIndex(0);

    _setSession(
      _RoamSession(
        style: style,
        refillThreshold: _settingsManager.roamRefillThreshold,
        seeds: seeds,
      ),
    );

    await _playCurrentTrack();
    debugPrint('[RoamController] roam started from $playlistId, style=$style');
  }

  /// 应用漫游播放列表（供 onboarding 完成步骤使用）。
  ///
  /// 与 [start] 的区别：
  /// - 不再从歌单加载种子，调用方已准备好完整播放列表 [songs]（种子 + 推荐 shuffle 后）。
  /// - 显式传入用户挑选的 [seeds]（数量 = 1 或 3），用于续杯时的多种子拉取。
  Future<void> applyPlaylist({
    required List<Music> songs,
    required RoamStyle style,
    required List<Music> seeds,
  }) async {
    // 先停掉当前播放（防 crossfade 残留状态污染新队列）
    await _resetPlayback();

    if (songs.isEmpty) {
      debugPrint('[RoamController] applyRoamPlaylist: empty songs');
      return;
    }

    await _playlistService.addAllToPlaylist(songs);
    _playlistService.setCurrentIndex(0);

    _setSession(
      _RoamSession(
        style: style,
        refillThreshold: _settingsManager.roamRefillThreshold,
        seeds: seeds,
      ),
    );

    await _playCurrentTrack();
    debugPrint(
      '[RoamController] roam applied: ${songs.length} songs, ${seeds.length} seeds, style=$style',
    );
  }

  /// 退出漫游模式：停用 session，播放模式切回顺序播放，队列保留。
  void stop() {
    if (_session == null) return;
    _setSession(null);
    debugPrint('[RoamController] roam stopped');
  }

  /// 统一的漫游会话写入点：切换会话并同步 [roamingNotifier]。
  ///
  /// 所有漫游会话变更都必须走这里，否则漫游 UI 会与实际状态脱节。
  /// 进入与退出都强制回到 [PlayMode.sequential]。
  void _setSession(_RoamSession? session) {
    if (identical(_session, session)) return;
    _session = session;
    roamingNotifier.value = session != null;
    _audioService.setPlayMode(PlayMode.sequential);
  }

  /// 检查队列余量，触发 roam 懒加载。
  ///
  /// 由协调器在每次曲目切换时调用。
  void checkRefill() {
    final session = _session;
    if (session == null || _fetchInFlight) return;
    final idx = _playlistService.currentIndexSync;
    if (idx == null) return;

    final playlist = _playlistService.currentPlaylist.value;
    final remaining = playlist.length - idx - 1;
    if (remaining < session.refillThreshold) {
      _triggerFetch();
    }
  }

  /// 拉一批候选歌曲并追加到当前队列。
  ///
  /// 多种子 refill：
  /// - 主种子 = 当前播放的歌曲
  /// - 副种子 = 从 session.seeds 中随机抽 1 颗（避免与当前曲重复）
  /// - 两个种子并发 fetchBatch(size: 2) → 合并 → shuffle → take 4
  /// - `_fetchInFlight` 防重入
  /// - 失败 / 0 候选：debugPrint 留痕，下次 currentIndex 变化再用新 seed 重试
  Future<void> _triggerFetch() async {
    final session = _session;
    final current = _playlistService.currentMusic;
    if (session == null || current == null) return;

    // 副种子：从 session.seeds 中随机抽 1 颗（剔除与 currentMusic 同一首的）
    final pool = session.seeds.where((s) => !s.sameTrackAs(current)).toList();
    final companion = pool.isNotEmpty
        ? pool[_random.nextInt(pool.length)]
        : null;
    final seeds = companion != null && !companion.sameTrackAs(current)
        ? [current, companion]
        : [current];

    _fetchInFlight = true;
    try {
      final futures = seeds.map(
        (s) =>
            _roamingService.fetchBatch(seed: s, style: session.style, size: 2),
      );
      final batches = await Future.wait(futures);
      final merged = batches.expand((l) => l).toList()..shuffle(_random);
      final unique = _dedupByIdCid(merged).take(4).toList();
      if (unique.isNotEmpty) {
        await _playlistService.addAllToPlaylist(unique);
        debugPrint(
          '[RoamController] roam refilled +${unique.length} (seeds=${seeds.length}, style=${session.style.name})',
        );
      } else {
        debugPrint('[RoamController] roam refill: 0 candidates');
      }
    } catch (e) {
      debugPrint('[RoamController] roam refill failed: $e');
    } finally {
      _fetchInFlight = false;
    }
  }

  /// 按 (bvid, cid) 去重；空 cid 视为通配。
  List<Music> _dedupByIdCid(List<Music> list) {
    final out = <Music>[];
    for (final m in list) {
      if (!out.any((e) => e.sameTrackAs(m))) out.add(m);
    }
    return out;
  }

  /// 释放资源。
  void dispose() {
    roamingNotifier.dispose();
  }
}
