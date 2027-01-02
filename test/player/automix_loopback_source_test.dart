import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/core/audio/automix/automix_service.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/player/logic/audio_effects_service.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/notification_service.dart';
import 'package:bilimusic/features/player/logic/player_coordinator.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

import '../audio_stream/support/fake_range_fetcher.dart';

/// 模拟边下边播的活跃播放器：active 源是流任务发布的 loopback 地址。
class _StreamingAudioService extends DualAudioService {
  final List<String> played = [];
  final List<String> preloaded = [];
  String? activeUrl;

  @override
  String? get currentAudioUrl => activeUrl;

  @override
  bool get isPlaying => true;

  @override
  bool get isFading => false;

  @override
  bool get isStandbyReady => false;

  @override
  Duration get currentDuration => const Duration(seconds: 200);

  @override
  Duration get currentPosition => const Duration(seconds: 150);

  @override
  void beginPlayRequest() {}

  @override
  Future<void> playActive(String url) async {
    played.add(url);
    activeUrl = url;
  }

  @override
  Future<void> preloadToStandby(String url) async {
    preloaded.add(url);
  }

  @override
  Future<void> discardStandby(String url) async {}

  @override
  Future<void> stop() async {}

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
  Future<void> addAllToPlaylist(List<Music> musics) async {
    final unique = List<Music>.of(_tracks.value);
    for (final m in musics) {
      if (!unique.any((e) => e.id == m.id && e.cid == m.cid)) unique.add(m);
    }
    _tracks.value = unique;
  }

  @override
  Future<void> initialize() async {}

  @override
  Future<void> dispose() async {}
}

class _FakeCacheManager implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 当前曲目走在线流解析；下一首预加载立即返回本地缓存路径。
class _CoordinatorApiService extends ApiService {
  _CoordinatorApiService({
    required this.tracksById,
    required this.remoteUrl,
    required this.remoteSize,
  }) : super(musicCache: _FakeCacheManager());

  final Map<String, Music> tracksById;
  final String remoteUrl;
  final int remoteSize;

  @override
  Future<AudioStreamResolution> resolveStream(
    Music music, {
    String qualityId = '30280',
  }) async {
    if (music.id != 'BV1') return const AudioStreamResolution.empty();
    return AudioStreamResolution.remote(
      url: remoteUrl,
      qualityId: qualityId,
      cid: music.cid,
      size: remoteSize,
    );
  }

  @override
  Future<Music> getVideoDetails(
    String bvid, {
    int? pageIndex,
    String? targetCid,
  }) async => tracksById[bvid]!;

  @override
  Future<({String path, String qualityId})> getAudioUrl(
    Music music, {
    String qualityId = '30280',
  }) async => (path: '/cache/${music.id}.m4a', qualityId: qualityId);

  @override
  Future<Music> ensureCid(Music music) async => music;
}

/// 记录 AutoMix 是否被请求，以及是否拿到了非本地源。
class _RecordingAutomixService implements AutomixService {
  final List<String> warmed = [];
  final List<(String, String)> transitions = [];

  @override
  void warmCurrent(String path) {
    warmed.add(path);
  }

  @override
  Future<AutomixCue?> prepareTransition({
    required String fromPath,
    required String toPath,
  }) async {
    transitions.add((fromPath, toPath));
    return null;
  }

  @override
  AutomixCue? cueFor(String fromPath, String toPath) => null;

  @override
  Future<AutomixSegment?> prepareSegment({
    required String fromPath,
    required String toPath,
    required AutomixCue cue,
  }) async => null;

  @override
  void releaseSegment(AutomixSegment segment) {}

  @override
  void invalidate(String path) {}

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
  duration: const Duration(seconds: 200),
  audioUrl: '',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('边下边播：轮询流任务导出本地文件后再交给 AutoMix', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final settings = SettingsManager();
    await settings.init();
    await settings.setAutomixEnabled(true);
    addTearDown(() => settings.setAutomixEnabled(false));

    final root = await Directory.systemTemp.createTemp('automix_loopback_poll');
    final payload = Uint8List.fromList(
      List<int>.generate(300 * 1024, (i) => i % 251),
    );
    final manager = AudioStreamManager(
      urlResolver: (music, qualityId, cid) async =>
          'https://cdn.example.com/audio.m4s',
      directoryProvider: () async => root,
      chunkSize: 64 * 1024,
      fetcherFactory: () => FakeRangeFetcher(payload, blockSize: 16 * 1024),
      materializeToCache: (key, bytes) async {
        final file = File(p.join(root.path, '$key.m4a'));
        await bytes.pipe(file.openWrite());
        return file.path;
      },
      log: (_) {},
    );

    final m1 = _music('BV1');
    final m2 = _music('BV2');
    final playlist = _FakePlaylistService([m1, m2], 0);
    final audio = _StreamingAudioService();
    final api = _CoordinatorApiService(
      tracksById: {'BV1': m1, 'BV2': m2},
      remoteUrl: 'https://cdn.example.com/audio.m4s',
      remoteSize: payload.length,
    );
    final automix = _RecordingAutomixService();
    final coordinator = PlayerCoordinator(
      audioService: audio,
      audioEffectsService: AudioEffectsService(),
      settingsManager: settings,
      playlistService: playlist,
      notificationService: NotificationService(),
      apiService: api,
      roamingService: RoamingService(
        client: BiliClient(),
        playlistService: playlist,
      ),
      audioStreamManager: manager,
      automix: automix,
    );

    try {
      await coordinator.playAtIndex(0);
      expect(audio.played, hasLength(1));
      expect(audio.played.single, startsWith('http://127.0.0.1:'));
      expect(automix.warmed, isEmpty, reason: '流任务还没下完，不应立刻分析');

      for (var i = 0; i < 60 && automix.warmed.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(automix.warmed, hasLength(1), reason: '轮询完成后应预热分析');
      final localWarmPath = automix.warmed.single;
      expect(localWarmPath, isNot(startsWith('http')));
      expect(await File(localWarmPath).readAsBytes(), payload);

      // 剩余 50 秒，落在 AutoMix 90 秒预载窗口内，触发下一首预载与规划。
      audio.onPositionChanged?.call(const Duration(seconds: 150));
      for (var i = 0; i < 40 && automix.transitions.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(audio.preloaded, ['/cache/BV2.m4a']);
      expect(automix.transitions, hasLength(1));
      final (fromPath, toPath) = automix.transitions.single;
      expect(fromPath, localWarmPath, reason: '规划应使用导出的本地文件路径');
      expect(toPath, '/cache/BV2.m4a');
    } finally {
      await coordinator.dispose();
      await manager.dispose();
      if (root.existsSync()) await root.delete(recursive: true);
    }
  });
}
