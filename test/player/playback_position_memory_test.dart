import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/player/logic/audio_effects_service.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/notification_service.dart';
import 'package:bilimusic/features/player/logic/playback_position_store.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

class _MemoryKv {
  final Map<String, String> values = <String, String>{};

  Future<String?> get(String key) async => values[key];

  Future<void> set(String key, String value) async {
    values[key] = value;
  }
}

class _FakeCacheManager implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeApiService extends ApiService {
  _FakeApiService() : super(musicCache: _FakeCacheManager());

  @override
  Future<({String path, String qualityId})> getAudioUrl(
    Music music, {
    String qualityId = '30280',
  }) async => (path: '/cache/${music.id}.m4a', qualityId: '30280');

  @override
  Future<Music> ensureCid(Music music) async => music;
}

class _FakeDualAudioService extends DualAudioService {
  final ValueNotifier<PlayMode> _mode = ValueNotifier(PlayMode.sequential);
  final List<String> played = <String>[];
  final List<Duration> pendingStarts = <Duration>[];
  Duration positionValue = Duration.zero;
  Duration durationValue = Duration.zero;
  bool playing = false;
  int resumeCalls = 0;
  int seekCalls = 0;

  @override
  ValueNotifier<PlayMode> get playMode => _mode;

  @override
  bool get isPlaying => playing;

  @override
  bool get isFading => false;

  @override
  bool get isStandbyReady => false;

  @override
  Duration get currentPosition => positionValue;

  @override
  Duration get currentBufferedPosition => positionValue;

  @override
  Duration get currentDuration => durationValue;

  @override
  void beginPlayRequest() {}

  @override
  void setPendingStartPosition(Duration position) {
    pendingStarts.add(position);
    super.setPendingStartPosition(position);
  }

  @override
  Future<void> playActive(String url) async {
    played.add(url);
    playing = true;
  }

  @override
  Future<void> resume() async {
    resumeCalls++;
    playing = true;
  }

  @override
  Future<void> pause() async {
    playing = false;
  }

  @override
  Future<void> seek(Duration position) async {
    seekCalls++;
    positionValue = position;
  }

  @override
  Future<void> stop() async {
    played.add('<stop>');
    playing = false;
  }

  @override
  Future<void> discardStandby(String url) async {}

  @override
  Future<void> dispose() async {}
}

class _FakePlaylistService extends PlaylistService {
  _FakePlaylistService(List<Music> tracks, [int? index])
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

  void setIndexForTest(int? index) {
    _index.value = index;
  }

  @override
  bool isFavorite(Music music) => false;

  @override
  Future<void> addToPlayHistory(Music music) async {
    _history.value = [music, ..._history.value];
  }

  @override
  Future<void> initialize() async {}

  @override
  Future<void> dispose() async {}
}

Music _music(String id) => Music(
  id: id,
  cid: 'cid-$id',
  title: 'track-$id',
  artist: const Artist(name: 'artist'),
  album: 'album',
  coverUrl: '',
  audioUrl: '',
  duration: const Duration(minutes: 3),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<SettingsManager> bootSettings([
    Map<String, Object> initial = const <String, Object>{},
  ]) async {
    SharedPreferences.setMockInitialValues(initial);
    final manager = SettingsManager();
    await manager.init();
    return manager;
  }

  PlaybackPositionStore memoryStore(_MemoryKv kv) =>
      PlaybackPositionStore(kvGet: kv.get, kvSet: kv.set);

  PlayerCoordinator newCoordinator({
    required SettingsManager settings,
    required PlaybackPositionStore store,
    required _FakePlaylistService playlist,
    required _FakeDualAudioService audio,
  }) {
    return PlayerCoordinator(
      audioService: audio,
      audioEffectsService: AudioEffectsService(),
      settingsManager: settings,
      playlistService: playlist,
      notificationService: NotificationService(),
      apiService: _FakeApiService(),
      roamingService: RoamingService(
        client: BiliClient(),
        playlistService: playlist,
      ),
      playbackPositionStore: store,
    );
  }

  group('PlaybackPositionStore', () {
    test('快照 JSON 往返与清空', () async {
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      expect(await store.load(), isNull);

      const snapshot = PlaybackPositionSnapshot(
        musicId: 'BV1',
        cid: '123',
        index: 2,
        position: Duration(seconds: 42),
        duration: Duration(minutes: 3),
      );
      await store.save(snapshot);
      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(loaded!.musicId, 'BV1');
      expect(loaded.cid, '123');
      expect(loaded.index, 2);
      expect(loaded.position, const Duration(seconds: 42));
      expect(loaded.duration, const Duration(minutes: 3));

      await store.clear();
      expect(await store.load(), isNull);
    });

    test('损坏或字段缺失的快照按无记录处理', () async {
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      kv.values[PlaybackPositionStore.storageKey] = '{bad';
      expect(await store.load(), isNull);
      kv.values[PlaybackPositionStore.storageKey] = '{"music_id":"BV1"}';
      expect(await store.load(), isNull);
    });

    test('曲目匹配允许空 cid 作通配', () {
      const snapshot = PlaybackPositionSnapshot(
        musicId: 'BV1',
        cid: '',
        index: 0,
        position: Duration.zero,
        duration: Duration.zero,
      );
      expect(snapshot.matchesMusicIdAndCid('BV1', '123'), isTrue);
      expect(snapshot.matchesMusicIdAndCid('BV2', '123'), isFalse);
    });
  });

  group('启动恢复与退出落盘', () {
    test('按保存的曲目与进度恢复当前曲目、暂停态与时间线', () async {
      final settings = await bootSettings();
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      await store.save(
        const PlaybackPositionSnapshot(
          musicId: 'BV2',
          cid: 'cid-BV2',
          index: 1,
          position: Duration(seconds: 42),
          duration: Duration(minutes: 3),
        ),
      );
      final m1 = _music('BV1');
      final m2 = _music('BV2');
      final m3 = _music('BV3');
      final playlist = _FakePlaylistService([m1, m2, m3]);
      final audio = _FakeDualAudioService();
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);

      await coordinator.restorePlaybackPosition();

      expect(playlist.currentIndexSync, 1);
      expect(coordinator.currentMusic?.id, 'BV2');
      expect(coordinator.playerState.value, isA<PlayerPaused>());
      expect(coordinator.position.value, const Duration(seconds: 42));
      expect(coordinator.duration.value, const Duration(minutes: 3));
    });

    test('队列顺序变化时按曲目身份找回位置而非盲信旧下标', () async {
      final settings = await bootSettings();
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      await store.save(
        const PlaybackPositionSnapshot(
          musicId: 'BV3',
          cid: 'cid-BV3',
          index: 0,
          position: Duration(seconds: 12),
          duration: Duration(minutes: 3),
        ),
      );
      final playlist = _FakePlaylistService([
        _music('BV1'),
        _music('BV2'),
        _music('BV3'),
      ]);
      final audio = _FakeDualAudioService();
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);

      await coordinator.restorePlaybackPosition();

      expect(playlist.currentIndexSync, 2);
      expect(coordinator.currentMusic?.id, 'BV3');
      expect(coordinator.position.value, const Duration(seconds: 12));
    });

    test('关闭设置时既不恢复也清掉旧快照', () async {
      final settings = await bootSettings(<String, Object>{
        SettingsManager.KEY_REMEMBER_PLAYBACK_POSITION: false,
      });
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      await store.save(
        const PlaybackPositionSnapshot(
          musicId: 'BV2',
          cid: 'cid-BV2',
          index: 1,
          position: Duration(seconds: 42),
          duration: Duration(minutes: 3),
        ),
      );
      final playlist = _FakePlaylistService([_music('BV1'), _music('BV2')]);
      final audio = _FakeDualAudioService();
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);

      await coordinator.restorePlaybackPosition();

      expect(playlist.currentIndexSync, isNull);
      expect(coordinator.currentMusic, isNull);
      expect(kv.values[PlaybackPositionStore.storageKey], isEmpty);
    });

    test('恢复态按播放键时真正装载并从恢复位置起播', () async {
      final settings = await bootSettings();
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      await store.save(
        const PlaybackPositionSnapshot(
          musicId: 'BV2',
          cid: 'cid-BV2',
          index: 1,
          position: Duration(seconds: 42),
          duration: Duration(minutes: 3),
        ),
      );
      final playlist = _FakePlaylistService([_music('BV1'), _music('BV2')]);
      final audio = _FakeDualAudioService();
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);

      await coordinator.restorePlaybackPosition();
      await coordinator.resume();

      expect(audio.played, ['/cache/BV2.m4a']);
      expect(audio.pendingStarts, [const Duration(seconds: 42)]);
      expect(audio.resumeCalls, 0, reason: '恢复态没有已装载音源，不能直接 resume');
      expect(playlist.currentIndexSync, 1);
    });

    test('恢复态下拖动进度只更新待恢复位置，不碰空播放器', () async {
      final settings = await bootSettings();
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      await store.save(
        const PlaybackPositionSnapshot(
          musicId: 'BV1',
          cid: 'cid-BV1',
          index: 0,
          position: Duration(seconds: 42),
          duration: Duration(minutes: 3),
        ),
      );
      final playlist = _FakePlaylistService([_music('BV1')]);
      final audio = _FakeDualAudioService();
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);

      await coordinator.restorePlaybackPosition();
      await coordinator.seek(const Duration(seconds: 20));

      expect(audio.seekCalls, 0);
      expect(coordinator.position.value, const Duration(seconds: 20));

      await coordinator.resume();
      expect(audio.pendingStarts, [const Duration(seconds: 20)]);
    });

    test('接近结尾的保存进度启动时回到开头', () async {
      final settings = await bootSettings();
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      await store.save(
        const PlaybackPositionSnapshot(
          musicId: 'BV1',
          cid: 'cid-BV1',
          index: 0,
          position: Duration(seconds: 179, milliseconds: 500),
          duration: Duration(minutes: 3),
        ),
      );
      final playlist = _FakePlaylistService([_music('BV1')]);
      final audio = _FakeDualAudioService();
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);

      await coordinator.restorePlaybackPosition();

      expect(coordinator.position.value, Duration.zero);
    });

    test('退出时保存当前曲目、下标与位置；播完则从 0 记', () async {
      final settings = await bootSettings();
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      final playlist = _FakePlaylistService([_music('BV1'), _music('BV2')])
        ..setCurrentIndex(1);
      final audio = _FakeDualAudioService()
        ..positionValue = const Duration(seconds: 65)
        ..durationValue = const Duration(seconds: 200);
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);
      await coordinator.restorePlaybackPosition();

      await coordinator.savePlaybackPosition();
      var saved = await store.load();
      expect(saved, isNotNull);
      expect(saved!.musicId, 'BV2');
      expect(saved.cid, 'cid-BV2');
      expect(saved.index, 1);
      expect(saved.position, const Duration(seconds: 65));
      expect(saved.duration, const Duration(seconds: 200));

      audio.positionValue = const Duration(seconds: 200);
      await coordinator.savePlaybackPosition();
      saved = await store.load();
      expect(saved!.position, Duration.zero, reason: '播完/接近结尾应从 0 恢复');

      playlist.setIndexForTest(null);
      await coordinator.savePlaybackPosition();
      expect(await store.load(), isNull, reason: '没有当前曲目时应清掉记录');
    });

    test('运行中关闭设置会清掉已保存的快照', () async {
      final settings = await bootSettings();
      final kv = _MemoryKv();
      final store = memoryStore(kv);
      final playlist = _FakePlaylistService([_music('BV1')], 0);
      final audio = _FakeDualAudioService();
      final coordinator = newCoordinator(
        settings: settings,
        store: store,
        playlist: playlist,
        audio: audio,
      );
      addTearDown(coordinator.dispose);
      await coordinator.restorePlaybackPosition();
      await coordinator.savePlaybackPosition();
      expect(await store.load(), isNotNull);

      await settings.setRememberPlaybackPosition(false);
      await pumpEventQueue();

      expect(await store.load(), isNull);

      await coordinator.savePlaybackPosition();
      expect(await store.load(), isNull, reason: '关闭后退出也不再写入');
    });
  });
}
