import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/core/audio/stream/audio_stream_manager.dart';
import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/offline/offline_providers.dart';
import 'package:bilimusic/features/offline/services/offline_cache_service.dart';

import '../audio_stream/support/fake_cdn_server.dart';

Uint8List _payload(int length) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (i * 13 + 5) % 251));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late Directory baseDir;
  late Directory streamRoot;
  late OfflineCacheService service;
  late FakeCdnServer cdn;
  late ApiService api;
  late AudioStreamManager manager;
  late ProviderContainer container;

  final bytes = _payload(400 * 1024 + 37);

  Music sampleMusic() => Music(
    id: 'BV1streamoffline',
    cid: '55555',
    title: '离线分段下载',
    artist: const Artist(name: 'UP'),
    album: '',
    coverUrl: 'https://i0.hdslb.com/bfs/archive/cover.jpg',
    audioUrl: '',
    duration: const Duration(minutes: 30),
  );

  setUp(() async {
    // flutter_test 默认把所有 HttpClient 请求改成 400；这条路要真的连
    // 本机 FakeCdnServer / LocalAudioServer，所以恢复真实网络实现。
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();

    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE downloads (
              bvid TEXT NOT NULL,
              cid TEXT NOT NULL,
              title TEXT,
              artist TEXT,
              cover_url TEXT,
              duration_sec INTEGER,
              file_path TEXT NOT NULL,
              quality_id TEXT,
              file_size INTEGER DEFAULT 0,
              downloaded_at INTEGER NOT NULL,
              PRIMARY KEY (bvid, cid)
            )
          ''');
        },
      ),
    );
    baseDir = await Directory.systemTemp.createTemp('offline_stream_base');
    streamRoot = await Directory.systemTemp.createTemp('offline_stream_chunks');

    service = OfflineCacheService();
    service.overrideForTest(db: db, baseDir: baseDir.path);

    cdn = FakeCdnServer(bytes, bodyChunkSize: 8 * 1024);
    await cdn.start();
    api = ApiService(
      client: _FakeBiliClient(cdn.uri.toString(), bytes.length),
      musicCache: _EmptyMusicCache(),
    );

    manager = AudioStreamManager(
      urlResolver: (music, qualityId, cid) async => cdn.uri.toString(),
      directoryProvider: () async => streamRoot,
      chunkSize: 16 * 1024,
      // 故意压得很低：离线下载必须通过 ensureComplete 突破单曲 fill 预算。
      maxCacheBytesPerTrack: 8 * 1024,
      adoptToCache: (key, stream) async {
        throw StateError('离线导出后不该再转正到音乐缓存');
      },
      log: (_) {},
    );

    container = ProviderContainer(
      overrides: [
        offlineCacheServiceProvider.overrideWithValue(service),
        apiServiceProvider.overrideWithValue(api),
        audioStreamManagerProvider.overrideWithValue(manager),
      ],
    );
    addTearDown(container.dispose);
  });

  tearDown(() async {
    service.dispose();
    await db.close();
    await cdn.close();
    for (final dir in [baseDir, streamRoot]) {
      if (dir.existsSync()) await dir.delete(recursive: true);
    }
  });

  test('离线下载复用分段任务：完整落盘，进度清理，分片删除', () async {
    final track = await container
        .read(offlineTracksProvider.notifier)
        .download(sampleMusic());

    final file = File(track.filePath);
    expect(await file.exists(), isTrue);
    expect(p.isWithin(baseDir.path, track.filePath), isTrue);
    expect(await file.readAsBytes(), bytes);
    expect(track.qualityId, '30280');
    expect(track.duration, const Duration(minutes: 30));
    expect(await service.count(), 1);
    expect(service.progress, isEmpty);

    final chunkDirs = await streamRoot
        .list()
        .where((entity) => entity is Directory)
        .toList();
    expect(chunkDirs, isEmpty, reason: '离线目录已经拿到完整文件，分片应被删除');
    // 走的是 Range 请求，不是整份 GET。
    expect(cdn.requests, isNotEmpty);
    expect(
      cdn.requests.every((request) => request.rangeHeader != null),
      isTrue,
    );
  });
}

class _FakeBiliClient extends BiliClient {
  _FakeBiliClient(this.url, this.size);

  final String url;
  final int size;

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
    if (path == '/x/player/playurl') {
      return {
        'dash': {
          'audio': [
            {'id': 30280, 'baseUrl': url, 'size': size},
          ],
        },
      };
    }
    throw UnimplementedError('测试未覆盖的接口：$path');
  }
}

/// resolveStream 的临时缓存查找永远落空，逼它走在线流。
class _EmptyMusicCache implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #getFileFromCache) {
      return Future<FileInfo?>.value(null);
    }
    throw UnimplementedError('测试未实现的 CacheManager 成员：${invocation.memberName}');
  }
}
