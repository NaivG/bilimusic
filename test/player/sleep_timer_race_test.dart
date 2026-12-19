import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/player/logic/audio_effects_service.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/notification_service.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/player/logic/sleep_timer_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

/// 只记录播放器调用与可控状态，不建 libmpv。
class _FakeDualAudioService extends DualAudioService {
  final ValueNotifier<PlayMode> _mode = ValueNotifier(PlayMode.sequential);
  final ValueNotifier<PlayerState> _state = ValueNotifier(
    const PlayerPlaying(),
  );
  final List<String> played = [];
  int pauseCalls = 0;
  bool playing = true;

  @override
  ValueNotifier<PlayMode> get playMode => _mode;

  @override
  ValueListenable<PlayerState> get playerState => _state;

  void setPlaybackState(PlayerState state, {required bool isPlaying}) {
    _state.value = state;
    playing = isPlaying;
  }

  @override
  void setPlayMode(PlayMode mode) => _mode.value = mode;

  @override
  void togglePlayMode() {
    final next = (_mode.value.index + 1) % PlayMode.values.length;
    _mode.value = PlayMode.values[next];
  }

  @override
  bool get isPlaying => playing;

  @override
  bool get isFading => false;

  @override
  bool get isStandbyReady => false;

  @override
  Duration get currentPosition => Duration.zero;

  @override
  Duration get currentBufferedPosition => Duration.zero;

  @override
  Duration get currentDuration => Duration.zero;

  @override
  void beginPlayRequest() {}

  @override
  Future<void> playActive(String url) async {
    played.add(url);
    playing = true;
    _state.value = const PlayerPlaying();
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    playing = false;
    _state.value = const PlayerPaused();
  }

  @override
  Future<void> resume() async {
    playing = true;
    _state.value = const PlayerPlaying();
  }

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<void> stop() async {
    played.add('<stop>');
    playing = false;
    _state.value = const PlayerIdle();
  }

  @override
  Future<void> discardStandby(String url) async {}

  @override
  Future<void> dispose() async {}
}

/// 内存版队列，避免测试碰 SQLite。
class _FakePlaylistService extends PlaylistService {
  _FakePlaylistService(List<Music> tracks, int index)
    : _tracks = ValueNotifier(List.of(tracks)),
      _index = ValueNotifier(index);

  final ValueNotifier<List<Music>> _tracks;
  final ValueNotifier<int?> _index;
  final ValueNotifier<List<Music>> _history = ValueNotifier([]);
  final ValueNotifier<List<Music>> _favorites = ValueNotifier([]);

  @override
  ValueListenable<List<Music>> get currentPlaylist => _tracks;

  @override
  ValueListenable<int?> get currentIndex => _index;

  @override
  ValueListenable<List<Music>> get playHistory => _history;

  @override
  ValueListenable<List<Music>> get favorites => _favorites;

  @override
  Music? get currentMusic {
    final i = _index.value;
    if (i == null || i < 0 || i >= _tracks.value.length) return null;
    return _tracks.value[i];
  }

  @override
  int get playlistLength => _tracks.value.length;

  @override
  int? get currentIndexSync => _index.value;

  @override
  void setCurrentIndex(int index) {
    if (index >= 0 && index < _tracks.value.length) {
      _index.value = index;
    }
  }

  @override
  int? getNextIndex(PlayMode playMode, {Random? random}) {
    final i = _index.value;
    if (i == null || _tracks.value.isEmpty) return null;
    return (i + 1) % _tracks.value.length;
  }

  @override
  bool isFavorite(Music music) => false;

  @override
  Future<void> addToPlayHistory(Music music) async {
    _history.value = [music, ..._history.value];
  }

  @override
  Future<void> clearPlaylist() async {
    _tracks.value = [];
    _index.value = null;
  }

  @override
  Future<void> initialize() async {}

  @override
  Future<void> dispose() async {}
}

/// 不落盘的缓存实现，绕开 [ApiService] 默认构造里的音乐缓存。
class _FakeCacheManager implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 取流结果由测试手动放行，用来制造「切歌还在取流」的在途窗口。
class _ControllableApiService extends ApiService {
  _ControllableApiService() : super(musicCache: _FakeCacheManager());

  final Map<String, Completer<({String path, String qualityId})>> pending = {};

  @override
  Future<({String path, String qualityId})> getAudioUrl(
    Music music, {
    String qualityId = '30280',
  }) {
    final completer = Completer<({String path, String qualityId})>();
    pending[music.id] = completer;
    return completer.future;
  }

  @override
  Future<Music> ensureCid(Music music) async => music;

  void complete(String id, String path) {
    final completer = pending.remove(id);
    expect(completer, isNotNull, reason: '没有等待中的取流：$id');
    completer!.complete((path: path, qualityId: '30280'));
  }
}

Music _music(String id) => Music(
  id: id,
  cid: 'cid-$id',
  title: 'track-$id',
  artist: const Artist(name: 'artist'),
  album: 'album',
  coverUrl: '',
  audioUrl: '',
);

PlayerCoordinator _newCoordinator(
  _FakePlaylistService playlist,
  _FakeDualAudioService audio, {
  ApiService? api,
}) {
  return PlayerCoordinator(
    audioService: audio,
    audioEffectsService: AudioEffectsService(),
    settingsManager: SettingsManager(),
    playlistService: playlist,
    notificationService: NotificationService(),
    apiService: api ?? _ControllableApiService(),
    roamingService: RoamingService(
      client: BiliClient(),
      playlistService: playlist,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('从「等待本曲播完」重启定时时保留播完本曲开关', () async {
    final playlist = _FakePlaylistService([_music('BV1')], 0);
    final audio = _FakeDualAudioService();
    final coordinator = _newCoordinator(playlist, audio);
    final service = SleepTimerService(coordinator: coordinator);

    service.start(
      const Duration(milliseconds: 1),
      finishCurrentTrack: true,
    );
    // StopWatchTimer 每 250ms 才检查一次倒计时。
    await Future<void>.delayed(const Duration(milliseconds: 320));
    expect(service.state.value.phase, SleepTimerPhase.waitingTrackEnd);
    expect(coordinator.pauseAfterCurrentTrack.value, isTrue);

    // 弹层在等待阶段点击预设会传入当前状态里的 finishCurrentTrack。
    service.start(
      const Duration(minutes: 30),
      finishCurrentTrack: service.state.value.finishCurrentTrack,
    );
    expect(service.state.value.phase, SleepTimerPhase.counting);
    expect(service.state.value.finishCurrentTrack, isTrue);
    expect(coordinator.pauseAfterCurrentTrack.value, isFalse);

    await service.dispose();
    await coordinator.dispose();
  });

  test('曲目已播完（completed）时到点直接暂停，不进入等待', () async {
    final playlist = _FakePlaylistService([_music('BV1'), _music('BV2')], 0);
    final audio = _FakeDualAudioService()
      ..setPlaybackState(const PlayerCompleted(), isPlaying: true);
    final coordinator = _newCoordinator(playlist, audio);
    final service = SleepTimerService(coordinator: coordinator);

    service.start(
      const Duration(milliseconds: 1),
      finishCurrentTrack: true,
    );
    await Future<void>.delayed(const Duration(milliseconds: 320));

    expect(service.state.value.phase, SleepTimerPhase.idle);
    expect(coordinator.pauseAfterCurrentTrack.value, isFalse);
    expect(audio.pauseCalls, 1);

    await service.dispose();
    await coordinator.dispose();
  });

  test('自动续播防抖窗口内到点：立即暂停并取消待切下一首', () async {
    final playlist = _FakePlaylistService([_music('BV1'), _music('BV2')], 0);
    final audio = _FakeDualAudioService();
    final coordinator = _newCoordinator(playlist, audio);

    // 第一首自然播完：降级路径会挂一个 100ms 的自动切歌防抖。
    audio.onPlaybackCompleted?.call();
    expect(coordinator.canWaitForCurrentTrackEnd, isFalse);
    expect(coordinator.pauseAfterCurrentTrack.value, isFalse);

    await coordinator.pauseForSleepTimer();
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(audio.pauseCalls, 1);
    expect(audio.played, isEmpty);
    expect(playlist.currentIndexSync, 0);

    await coordinator.dispose();
  });

  test('立即暂停作废还在取流的切歌请求，之后不再起播', () async {
    final m1 = _music('BV1');
    final m2 = _music('BV2');
    final playlist = _FakePlaylistService([m1, m2], 0);
    final audio = _FakeDualAudioService();
    final api = _ControllableApiService();
    final coordinator = _newCoordinator(playlist, audio, api: api);

    final pendingPlay = coordinator.playAtIndex(1);
    expect(api.pending.keys, contains('BV2'));

    await coordinator.pauseForSleepTimer();
    api.complete('BV2', '/cache/BV2.m4a');
    await pumpEventQueue();
    await pendingPlay;

    expect(audio.played, isEmpty);
    expect(audio.pauseCalls, 1);

    await coordinator.dispose();
  });
}
