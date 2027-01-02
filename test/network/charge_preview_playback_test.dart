import 'dart:io';

import 'package:file/file.dart' as pfile;
import 'package:file/local.dart' as plocal;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/audio_quality.dart';
import 'package:bilimusic/domain/music.dart';

/// 充电专属视频的取流分支：
/// - 未解锁：`playurl` 没有 dash，只有单段试看 MP4，回退并标记 [kPreviewQualityId]；
/// - 已解锁：正常返回 DASH 音频，不受试看逻辑影响；
/// - 其它 MP4-only 响应：不冒充试看流。
void main() {
  late Directory cacheDir;
  late _FakeMusicCache cache;

  final music = Music(
    id: 'BV14Spx65EpM',
    cid: '42581296428',
    title: '充电视频',
    artist: const Artist(name: 'UP'),
    album: '',
    coverUrl: '',
    audioUrl: '',
  );

  setUp(() async {
    cacheDir = await Directory.systemTemp.createTemp('charge_preview_cache');
    cache = _FakeMusicCache(cacheDir);
  });

  tearDown(() async {
    if (cacheDir.existsSync()) await cacheDir.delete(recursive: true);
  });

  ApiService buildApi(_FakeBiliClient client) =>
      ApiService(client: client, musicCache: cache);

  test('未解锁充电视频回退到单段试看 MP4', () async {
    final client = _FakeBiliClient(
      playurl: {
        'durl': [
          {'url': 'https://cdn.example.com/preview.mp4', 'length': 599981},
        ],
      },
      playerV2: {
        'is_upower_exclusive': true,
        'is_upower_play': false,
        'elec_high_level': {
          'title': '该视频为「长篇故事专享」专属视频',
          'jump_url': 'https://member.bilibili.com/mall/upower-pay',
        },
      },
    );

    final audio = await buildApi(client).getAudioUrl(music, qualityId: '30280');

    expect(audio.path, isNotEmpty);
    expect(await File(audio.path).exists(), isTrue);
    expect(audio.qualityId, kPreviewQualityId);
    expect(cache.lastKey, 'BV14Spx65EpM_42581296428_preview');
    expect(client.calls, ['/x/player/playurl', '/x/player/v2']);
  });

  test('已解锁充电视频继续走 DASH 音频', () async {
    final client = _FakeBiliClient(
      playurl: {
        'dash': {
          'audio': [
            {'id': 30280, 'baseUrl': 'https://cdn.example.com/audio.m4s'},
          ],
        },
      },
    );

    final audio = await buildApi(client).getAudioUrl(music, qualityId: '30280');

    expect(audio.path, isNotEmpty);
    expect(audio.qualityId, '30280');
    expect(cache.lastKey, 'BV14Spx65EpM_42581296428_q30280_default');
    expect(client.calls, ['/x/player/playurl'], reason: '已解锁时无需查充电状态');
  });

  test('非充电的 MP4-only 响应不当作试看流', () async {
    final client = _FakeBiliClient(
      playurl: {
        'durl': [
          {'url': 'https://cdn.example.com/legacy.mp4'},
        ],
      },
      playerV2: {'is_upower_exclusive': false, 'is_upower_play': false},
    );

    final audio = await buildApi(client).getAudioUrl(music, qualityId: '30280');

    expect(audio.path, isEmpty);
    expect(audio.qualityId, isEmpty);
    expect(cache.downloadCount, 0);
  });

  test('多段 durl 不做拼接，按无流处理', () async {
    final client = _FakeBiliClient(
      playurl: {
        'durl': [
          {'url': 'https://cdn.example.com/part1.mp4'},
          {'url': 'https://cdn.example.com/part2.mp4'},
        ],
      },
      playerV2: {'is_upower_exclusive': true, 'is_upower_play': false},
    );

    final audio = await buildApi(client).getAudioUrl(music, qualityId: '30280');

    expect(audio.path, isEmpty);
    expect(cache.downloadCount, 0);
  });
}

class _FakeBiliClient extends BiliClient {
  _FakeBiliClient({required this.playurl, this.playerV2});

  final Map<String, dynamic> playurl;
  final Map<String, dynamic>? playerV2;
  final List<String> calls = [];

  @override
  Future<dynamic> get(
    String path, {
    Map<String, Object?>? query,
    bool signed = false,
    Map<String, String>? headers,
    Duration? timeout,
    String? baseUrl,
    bool retry = true,
  }) async {
    calls.add(path);
    if (path == '/x/player/playurl') return playurl;
    if (path == '/x/player/v2') return playerV2 ?? const {};
    throw UnimplementedError('测试未覆盖的接口：$path');
  }
}

class _FakeMusicCache implements CacheManager {
  _FakeMusicCache(this.cacheDir);

  static const plocal.LocalFileSystem _fs = plocal.LocalFileSystem();

  final Directory cacheDir;
  final Map<String, pfile.File> _entries = {};
  String? lastKey;
  int downloadCount = 0;

  @override
  Future<FileInfo> downloadFile(
    String url, {
    String? key,
    Map<String, String>? authHeaders,
    bool force = false,
  }) async {
    downloadCount++;
    lastKey = key;
    final file = _fs.file('${cacheDir.path}/download_$downloadCount.mp4');
    await file.writeAsString('FAKE-MP4-BYTES');
    _entries[key ?? url] = file;
    return FileInfo(
      file,
      FileSource.Online,
      DateTime.now().add(const Duration(days: 7)),
      url,
    );
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    final file = _entries[key];
    if (file == null || !await file.exists()) return null;
    return FileInfo(
      file,
      FileSource.Cache,
      DateTime.now().add(const Duration(days: 7)),
      key,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(
    '测试未实现的 CacheManager 成员：${invocation.memberName}',
  );
}
