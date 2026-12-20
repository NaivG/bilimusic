import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';

// 引入 playlist providers 的 currentPlaylistProvider / currentIndexProvider，
// 供本文件的派生 provider 监听 playlist 变化。
import 'package:bilimusic/features/playlist/playlist_providers.dart'
    show currentPlaylistProvider, currentIndexProvider;

final _dualAudioServiceProvider = dualAudioServiceProvider;
final _playerCoordinatorProvider = playerCoordinatorProvider;

class _PlayerStateWatcher extends Notifier<PlayerState> {
  @override
  PlayerState build() {
    final vn =
        ref.read(_dualAudioServiceProvider).playerState
            as ValueNotifier<PlayerState>;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() => state =
      (ref.read(_dualAudioServiceProvider).playerState
              as ValueNotifier<PlayerState>)
          .value;
}

final playerStateProvider = NotifierProvider<_PlayerStateWatcher, PlayerState>(
  _PlayerStateWatcher.new,
);

class _PositionWatcher extends Notifier<Duration> {
  @override
  Duration build() {
    final vn = ref.read(_dualAudioServiceProvider).position;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() =>
      state = ref.read(_dualAudioServiceProvider).position.value;
}

final positionProvider = NotifierProvider<_PositionWatcher, Duration>(
  _PositionWatcher.new,
);

class _DurationWatcher extends Notifier<Duration> {
  @override
  Duration build() {
    final vn = ref.read(_dualAudioServiceProvider).duration;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() =>
      state = ref.read(_dualAudioServiceProvider).duration.value;
}

final durationProvider = NotifierProvider<_DurationWatcher, Duration>(
  _DurationWatcher.new,
);

class _PlayModeWatcher extends Notifier<PlayMode> {
  @override
  PlayMode build() {
    final vn = ref.read(_dualAudioServiceProvider).playMode;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() =>
      state = ref.read(_dualAudioServiceProvider).playMode.value;
}

final playModeProvider = NotifierProvider<_PlayModeWatcher, PlayMode>(
  _PlayModeWatcher.new,
);

class _VolumeWatcher extends Notifier<double> {
  @override
  double build() {
    final vn = ref.read(_dualAudioServiceProvider).volume;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() => state = ref.read(_dualAudioServiceProvider).volume.value;
}

final volumeProvider = NotifierProvider<_VolumeWatcher, double>(
  _VolumeWatcher.new,
);

class _ActualQualityWatcher extends Notifier<String> {
  @override
  String build() {
    final vn = ref.read(_dualAudioServiceProvider).actualQualityId;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() =>
      state = ref.read(_dualAudioServiceProvider).actualQualityId.value;
}

/// 当前实际播放流的音质代码（30xxx）；空串表示尚未取流。
final actualQualityProvider = NotifierProvider<_ActualQualityWatcher, String>(
  _ActualQualityWatcher.new,
);

class _ChargePreviewNoticeWatcher extends Notifier<int> {
  @override
  int build() {
    final vn = ref.read(_playerCoordinatorProvider).chargePreviewNotice;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() =>
      state = ref.read(_playerCoordinatorProvider).chargePreviewNotice.value;
}

/// 充电试看提示的世代号：值变化即表示一首试看曲开始播放。
///
/// UI 只负责弹一次提示，不持有「是否试看」的业务判断；判断在取流层。
final chargePreviewNoticeProvider =
    NotifierProvider<_ChargePreviewNoticeWatcher, int>(
      _ChargePreviewNoticeWatcher.new,
    );

/// 最近一次上报给系统媒体会话的曲目。
///
/// null 表示媒体会话尚未建立或已停止。crossfade / 取流期间队列索引可能
/// 先于通知元数据切换，下游用它判断系统侧实际认的是哪一首。
class _MediaSessionMusicWatcher extends Notifier<Music?> {
  @override
  Music? build() {
    final vn = ref.read(notificationServiceProvider).mediaMusic;
    vn.addListener(_onChanged);
    ref.onDispose(() => vn.removeListener(_onChanged));
    return vn.value;
  }

  void _onChanged() =>
      state = ref.read(notificationServiceProvider).mediaMusic.value;
}

final mediaSessionMusicProvider =
    NotifierProvider<_MediaSessionMusicWatcher, Music?>(
      _MediaSessionMusicWatcher.new,
    );

/// 派生：当前正在播放的音乐（来自 PlayerCoordinator 内部的 playlist+index 组合）
final currentMusicFromCoordinatorProvider = Provider<Music?>((ref) {
  final pc = ref.read(_playerCoordinatorProvider);
  ref.watch(currentPlaylistProvider);
  ref.watch(currentIndexProvider);
  return pc.currentMusic;
});

/// 派生：当前播放列表 + index 的同步快照（用于 UI 非监听场景）
final coordinatorPlaylistProvider = Provider<List<Music>>((ref) {
  final pc = ref.read(_playerCoordinatorProvider);
  ref.watch(currentPlaylistProvider);
  return pc.playlist.value;
});

/// 播放器命令 - UI 操作 PlayerCoordinator 的统一入口。
class PlaybackCommands extends Notifier<void> {
  PlayerCoordinator get _pc => ref.read(_playerCoordinatorProvider);
  DualAudioService get _dual => ref.read(_dualAudioServiceProvider);

  @override
  void build() {}

  Future<void> playMusic(Music music) => _pc.playMusic(music);
  Future<void> pause() => _pc.pause();
  Future<void> resume() => _pc.resume();
  Future<void> stop() => _pc.stop();
  Future<void> seek(Duration position) => _pc.seek(position);
  void togglePlayMode() => _pc.togglePlayMode();
  Future<void> playNext() => _pc.playNext();
  Future<void> playPrevious() => _pc.playPrevious();
  Future<void> playAtIndex(int index) => _pc.playAtIndex(index);

  // 会改变「当前播哪首」的队列操作留在 Coordinator
  Future<void> clearPlaylist() => _pc.clearPlaylist();
  Future<void> removeFromPlaylist(Music music) => _pc.removeFromPlaylist(music);
  Future<void> playNextFromIndex(Music music) => _pc.playNextFromIndex(music);

  Future<void> setVolume(double value) => _dual.setVolume(value);
  Future<void> toggleMute() => _dual.toggleMute();

  Duration get currentPosition => _dual.currentPosition;
  Duration get currentDuration => _dual.currentDuration;
  bool get isPlaying => _dual.isPlaying;
  bool get isFading => _dual.isFading;
  double get progressPercentage => _dual.progressPercentage;
}

final playbackCommandsProvider = NotifierProvider<PlaybackCommands, void>(
  PlaybackCommands.new,
);
