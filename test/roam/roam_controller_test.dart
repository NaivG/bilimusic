import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/play_mode.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/playlist/playlist_service.dart';
import 'package:bilimusic/features/roam/logic/roam_controller.dart';
import 'package:bilimusic/features/roam/models/roam_style.dart';
import 'package:bilimusic/features/roam/roaming_service.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

class _FakeDualAudioService extends DualAudioService {
  final ValueNotifier<PlayMode> _mode = ValueNotifier(PlayMode.sequential);

  @override
  ValueNotifier<PlayMode> get playMode => _mode;

  @override
  void setPlayMode(PlayMode mode) => _mode.value = mode;
}

class _FakePlaylistService extends PlaylistService {
  _FakePlaylistService(List<Music> tracks, int? index)
    : _tracks = ValueNotifier(List.of(tracks)),
      _index = ValueNotifier(index);

  final ValueNotifier<List<Music>> _tracks;
  final ValueNotifier<int?> _index;
  final ValueNotifier<List<Music>> _history = ValueNotifier([]);
  final ValueNotifier<List<Music>> _favorites = ValueNotifier([]);
  List<Music> loadResult = const [];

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
  Future<void> addAllToPlaylist(List<Music> musics) async {
    final unique = List<Music>.of(_tracks.value);
    for (final m in musics) {
      if (!unique.any((e) => e.sameTrackAs(m))) unique.add(m);
    }
    _tracks.value = unique;
  }

  @override
  Future<List<Music>> getSystemPlaylistSongs(String playlistId) async =>
      loadResult;

  @override
  Future<List<Music>> loadPlaylistSongs(String playlistId) async => loadResult;

  @override
  Future<void> addToPlayHistory(Music music) async {}

  @override
  bool isFavorite(Music music) => false;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> dispose() async {}
}

class _FakeRoamingService extends RoamingService {
  _FakeRoamingService(PlaylistService playlistService)
    : super(client: BiliClient(), playlistService: playlistService);

  final List<String> fetchedSeeds = [];
  final Map<String, List<Music>> batches = {};

  @override
  Future<List<Music>> fetchBatch({
    required Music seed,
    required RoamStyle style,
    int size = 3,
  }) async {
    fetchedSeeds.add(seed.id);
    return batches[seed.id] ?? const [];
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('applyPlaylist 建立会话、强制顺序播放并在 stop 后保留队列', () async {
    final m1 = _music('BV1');
    final m2 = _music('BV2');
    final playlist = _FakePlaylistService([], null);
    final audio = _FakeDualAudioService();
    var resets = 0;
    var plays = 0;
    final controller = RoamController(
      playlistService: playlist,
      roamingService: _FakeRoamingService(playlist),
      settingsManager: SettingsManager(),
      audioService: audio,
      resetPlayback: () async => resets++,
      playCurrentTrack: () async => plays++,
    );
    final events = <bool>[];
    controller.roamingNotifier.addListener(
      () => events.add(controller.roamingNotifier.value),
    );
    audio.playMode.value = PlayMode.shuffle;

    await controller.applyPlaylist(
      songs: [m1, m2],
      style: RoamStyle.explore,
      seeds: [m1],
    );

    expect(resets, 1);
    expect(plays, 1);
    expect(controller.isRoaming, isTrue);
    expect(controller.style, RoamStyle.explore);
    expect(controller.refillThreshold, 2);
    expect(controller.seeds, [m1]);
    expect(playlist.currentPlaylist.value.map((m) => m.id).toList(), [
      'BV1',
      'BV2',
    ]);
    expect(playlist.currentIndexSync, 0);
    expect(audio.playMode.value, PlayMode.sequential);
    expect(events, [true]);

    controller.stop();

    expect(controller.isRoaming, isFalse);
    expect(controller.style, isNull);
    expect(controller.seeds, isEmpty);
    expect(playlist.currentPlaylist.value.map((m) => m.id).toList(), [
      'BV1',
      'BV2',
    ]);
    expect(audio.playMode.value, PlayMode.sequential);
    expect(events, [true, false]);
    controller.dispose();
  });

  test('空歌单不建立会话也不触发播放', () async {
    final m1 = _music('BV1');
    final playlist = _FakePlaylistService([], null);
    final audio = _FakeDualAudioService();
    final roaming = _FakeRoamingService(playlist);
    playlist.loadResult = const [];
    var resets = 0;
    var plays = 0;
    final controller = RoamController(
      playlistService: playlist,
      roamingService: roaming,
      settingsManager: SettingsManager(),
      audioService: audio,
      resetPlayback: () async => resets++,
      playCurrentTrack: () async => plays++,
    );

    await controller.start('favorites', RoamStyle.similar);

    expect(resets, 1);
    expect(plays, 0);
    expect(controller.isRoaming, isFalse);
    expect(playlist.currentPlaylist.value, isEmpty);

    playlist.loadResult = [m1];
    await controller.start('favorites', RoamStyle.similar);

    expect(resets, 2);
    expect(plays, 1);
    expect(controller.isRoaming, isTrue);
    expect(controller.style, RoamStyle.similar);
    expect(controller.seeds, [m1]);
    expect(playlist.currentIndexSync, 0);
    controller.dispose();
  });

  test('checkRefill 在队列余量不足时并发多种子拉取并去重追加', () async {
    final current = _music('BVcur');
    final next = _music('BVnext');
    final seed = _music('BVseed');
    final candidates = [
      _music('BVC1'),
      _music('BVC2'),
      _music('BVC3'),
      _music('BVC4'),
      _music('BVC5'),
    ];
    final playlist = _FakePlaylistService([], null);
    final roaming = _FakeRoamingService(playlist)
      ..batches[current.id] = [candidates[0], candidates[1], candidates[2]]
      ..batches[seed.id] = [
        candidates[1],
        candidates[2],
        candidates[3],
        candidates[4],
      ];
    final controller = RoamController(
      playlistService: playlist,
      roamingService: roaming,
      settingsManager: SettingsManager(),
      audioService: _FakeDualAudioService(),
      resetPlayback: () async {},
      playCurrentTrack: () async {},
    );

    await controller.applyPlaylist(
      songs: [current, next],
      style: RoamStyle.balanced,
      seeds: [seed],
    );
    controller.checkRefill();
    await pumpEventQueue();

    expect(roaming.fetchedSeeds, hasLength(2));
    expect(roaming.fetchedSeeds, containsAll([current.id, seed.id]));
    final ids = playlist.currentPlaylist.value.map((m) => m.id).toList();
    expect(ids.take(2).toList(), [current.id, next.id]);
    expect(ids, hasLength(6));
    expect(ids.skip(2).toSet(), hasLength(4));
    controller.dispose();
  });
}
