import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_resolution.dart';
import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/logic/playback_source_loader.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';

import '../audio_stream/support/fake_range_fetcher.dart';

/// 记录交给播放器的 URL；首个 loopback 地址可控制为装载失败。
class _FakeDualAudioService extends DualAudioService {
  final List<String> played = [];
  bool failLoopbackOnce = false;

  @override
  Future<void> playActive(String url) async {
    if (failLoopbackOnce && url.startsWith('http')) {
      failLoopbackOnce = false;
      throw StateError('mpv 装载 loopback 失败');
    }
    played.add(url);
  }
}

class _FakeCacheManager implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeApiService extends ApiService {
  _FakeApiService({required this.resolution})
    : super(musicCache: _FakeCacheManager());

  final AudioStreamResolution resolution;
  int resolveStreamCalls = 0;

  @override
  Future<AudioStreamResolution> resolveStream(
    Music music, {
    String qualityId = '30280',
  }) async {
    resolveStreamCalls++;
    return resolution;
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

  test('流任务装载失败时释放会话并用同一任务整份缓存后播放本地文件', () async {
    final root = await Directory.systemTemp.createTemp('loader_fallback');
    final payload = Uint8List.fromList(
      List<int>.generate(300 * 1024, (i) => i % 251),
    );
    final fetcher = FakeRangeFetcher(payload, blockSize: 16 * 1024);
    final manager = AudioStreamManager(
      urlResolver: (music, qualityId, cid) async =>
          'https://cdn.example.com/audio.m4s',
      directoryProvider: () async => root,
      fetcherFactory: () => fetcher,
      materializeToCache: (key, bytes) async {
        final file = File('${root.path}${Platform.pathSeparator}$key.m4a');
        await bytes.pipe(file.openWrite());
        return file.path;
      },
      log: (_) {},
    );

    final music = _music('BVloader');
    final playlistMusic = music;
    final audio = _FakeDualAudioService()..failLoopbackOnce = true;
    final api = _FakeApiService(
      resolution: AudioStreamResolution.remote(
        url: 'https://cdn.example.com/audio.m4s',
        qualityId: '30280',
        cid: music.cid,
        size: payload.length,
      ),
    );
    final loader = PlaybackSourceLoader(
      audioService: audio,
      apiService: api,
      settingsManager: SettingsManager(),
      audioStreamManager: manager,
      isCurrentIntent: (intent) => intent == 1,
      currentIntent: () => 1,
      isActiveTrack: (m) => m.sameTrackAs(playlistMusic),
      onActualQuality: (_) {},
    );

    try {
      final result = await loader.load(music, intent: 1);

      expect(result, isNotNull);
      expect(api.resolveStreamCalls, 1);
      expect(result!.qualityId, '30280');
      expect(result.path, isNot(startsWith('http')));
      expect(audio.played, [result.path]);
      expect(await File(result.path).readAsBytes(), payload);
    } finally {
      await loader.dispose();
      await manager.dispose();
      if (root.existsSync()) await root.delete(recursive: true);
    }
  });
}
