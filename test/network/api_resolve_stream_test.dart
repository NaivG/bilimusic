import 'dart:io';

import 'package:file/local.dart' as plocal;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/core/storage/cache_manager.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';

void main() {
  late Directory cacheDir;
  late _FakeMusicCache cache;

  final music = Music(
    id: 'BV1resolve',
    cid: '9988',
    title: '长音频',
    artist: const Artist(name: 'UP'),
    album: '',
    coverUrl: '',
    audioUrl: '',
    duration: const Duration(minutes: 30),
  );

  setUp(() async {
    cacheDir = await Directory.systemTemp.createTemp('api_resolve_stream');
    cache = _FakeMusicCache();
  });

  tearDown(() async {
    if (cacheDir.existsSync()) await cacheDir.delete(recursive: true);
  });

  ApiService buildApi(_FakeBiliClient client) =>
      ApiService(client: client, musicCache: cache);

  test('resolveStream 只返回 URL / 实际音质 / size，不下载', () async {
    final client = _FakeBiliClient({
      'dash': {
        'audio': [
          {
            'id': 30216,
            'baseUrl': 'https://cdn.example.com/64k.m4s',
            'size': 1,
          },
          {
            'id': 30232,
            'baseUrl': 'https://cdn.example.com/132k.m4s',
            'size': 1234567,
          },
        ],
      },
    });

    final resolved = await buildApi(client)
        .resolveStream(music, qualityId: '30280');

    expect(resolved.isRemote, isTrue);
    expect(resolved.url, 'https://cdn.example.com/132k.m4s');
    expect(resolved.qualityId, '30232', reason: '请求档位不可用时回退到最高标准档');
    expect(resolved.size, 1234567);
    expect(resolved.cid, '9988');
    expect(cache.downloadCount, 0);
    expect(client.calls, ['/x/player/playurl']);
  });

  test('临时缓存命中直接返回本地路径，不请求 playurl', () async {
    final file = File('${cacheDir.path}/cached.m4s');
    await file.writeAsString('cached');
    cache.hitKey = 'BV1resolve_9988_q30280';
    cache.hitFile = plocal.LocalFileSystem().file(file.path);

    final client = _FakeBiliClient({
      'dash': {
        'audio': [
          {'id': 30280, 'baseUrl': 'https://cdn.example.com/audio.m4s'},
        ],
      },
    });

    final resolved = await buildApi(client)
        .resolveStream(music, qualityId: '30280');

    expect(resolved.isLocal, isTrue);
    expect(resolved.path, file.path);
    expect(resolved.qualityId, '30280');
    expect(client.calls, isEmpty);
    expect(cache.downloadCount, 0);
  });

  test('请求高音质时不用低音质本地缓存替代，在线解析请求音质', () async {
    final file = File('${cacheDir.path}/cached_132k.m4s');
    await file.writeAsString('cached');
    cache.hitKey = 'BV1resolve_9988_q30232';
    cache.hitFile = plocal.LocalFileSystem().file(file.path);

    final client = _FakeBiliClient({
      'dash': {
        'audio': [
          {
            'id': 30280,
            'baseUrl': 'https://cdn.example.com/192k.m4s',
            'size': 2000,
          },
        ],
      },
    });
    final resolved = await buildApi(client)
        .resolveStream(music, qualityId: '30280');

    expect(resolved.isRemote, isTrue);
    expect(resolved.url, 'https://cdn.example.com/192k.m4s');
    expect(resolved.qualityId, '30280');
    expect(client.calls, ['/x/player/playurl']);
  });

  test('远端解析失败时降级使用已缓存的低音质文件', () async {
    final file = File('${cacheDir.path}/cached_132k.m4s');
    await file.writeAsString('cached');
    cache.hitKey = 'BV1resolve_9988_q30232';
    cache.hitFile = plocal.LocalFileSystem().file(file.path);

    final client = _FakeBiliClient(const {});
    final resolved = await buildApi(client)
        .resolveStream(music, qualityId: '30280');

    expect(resolved.isLocal, isTrue);
    expect(resolved.path, file.path);
    expect(resolved.qualityId, '30232');
    expect(client.calls, contains('/x/player/playurl'));
  });

  test('有 cid 的默认分 P 命中带 cid 与 _default 的规范 key', () async {
    final file = File('${cacheDir.path}/cached_cid_default.m4s');
    await file.writeAsString('cached');
    cache.hitKey = 'BV1resolve_9988_q30280_default';
    cache.hitFile = plocal.LocalFileSystem().file(file.path);

    final resolved = await buildApi(_FakeBiliClient(const {}))
        .resolveStream(music, qualityId: '30280');

    expect(resolved.isLocal, isTrue);
    expect(resolved.path, file.path);
    expect(resolved.qualityId, '30280');
  });

  test('cid 缺失时按 _default 标记反查到带 cid 的默认分 P 缓存', () async {
    final file = File('${cacheDir.path}/cached_cid_default.m4s');
    await file.writeAsString('cached');
    final noCidMusic = music.copyWith(cid: '');
    cache.cachedKeys = ['BV1resolve_9988_q30280_default'];
    cache.hitKey = 'BV1resolve_9988_q30280_default';
    cache.hitFile = plocal.LocalFileSystem().file(file.path);

    final resolved = await buildApi(_FakeBiliClient(const {}))
        .resolveStream(noCidMusic, qualityId: '30280');

    expect(resolved.isLocal, isTrue);
    expect(resolved.path, file.path);
    expect(resolved.qualityId, '30280');
  });

  test('cid 缺失时不会把非默认分 P 的缓存当默认分 P', () async {
    final file = File('${cacheDir.path}/cached_other_page.m4s');
    await file.writeAsString('cached');
    final noCidMusic = music.copyWith(cid: '');
    cache.cachedKeys = ['BV1resolve_9988_q30280'];
    cache.hitKey = 'BV1resolve_9988_q30280';
    cache.hitFile = plocal.LocalFileSystem().file(file.path);

    final client = _FakeBiliClient(const {});
    final resolved = await buildApi(client)
        .resolveStream(noCidMusic, qualityId: '30280');

    expect(resolved.isEmpty, isTrue);
    expect(client.calls, isNotEmpty);
  });

  test('cid 缺失时兼容新 _default、旧 nocid 与无 cid 缓存 key', () async {
    final file = File('${cacheDir.path}/cached_default.m4s');
    await file.writeAsString('cached');
    final noCidMusic = music.copyWith(cid: '');
    cache.hitKey = 'BV1resolve_q30280_default';
    cache.hitFile = plocal.LocalFileSystem().file(file.path);

    final client = _FakeBiliClient(const {});
    final canonical = await buildApi(client)
        .resolveStream(noCidMusic, qualityId: '30280');
    expect(canonical.isLocal, isTrue);
    expect(canonical.qualityId, '30280');
    expect(client.calls, isEmpty);

    cache.hitKey = 'BV1resolve_nocid_q30280';
    final nocid = await buildApi(client)
        .resolveStream(noCidMusic, qualityId: '30280');
    expect(nocid.isLocal, isTrue);
    expect(nocid.qualityId, '30280');
    expect(client.calls, isEmpty);

    cache.hitKey = 'BV1resolve_q30280';
    final legacy = await buildApi(client)
        .resolveStream(noCidMusic, qualityId: '30280');
    expect(legacy.isLocal, isTrue);
    expect(legacy.qualityId, '30280');
    expect(client.calls, isEmpty);
  });

  test('没有 DASH 的普通响应返回 empty，不触发下载', () async {
    final client = _FakeBiliClient({
      'durl': [
        {'url': 'https://cdn.example.com/legacy.mp4'},
      ],
    });

    final resolved = await buildApi(client)
        .resolveStream(music, qualityId: '30280');

    expect(resolved.isEmpty, isTrue);
    expect(cache.downloadCount, 0);
  });
}

class _FakeBiliClient extends BiliClient {
  _FakeBiliClient(this.playurl);

  final Map<String, dynamic> playurl;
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
    if (path == '/x/player/v2') return <String, dynamic>{};
    throw UnimplementedError('测试未覆盖的接口：$path');
  }
}

class _FakeMusicCache implements CacheManager, CachedKeyLister {
  String? hitKey;
  dynamic hitFile;
  int downloadCount = 0;
  List<String> cachedKeys = const [];

  @override
  Future<List<String>> listCachedKeys() async => cachedKeys;

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    if (key != hitKey) return null;
    return FileInfo(
      hitFile,
      FileSource.Cache,
      DateTime.now().add(const Duration(days: 1)),
      key,
    );
  }

  @override
  Future<FileInfo> downloadFile(
    String url, {
    String? key,
    Map<String, String>? authHeaders,
    bool force = false,
  }) async {
    downloadCount++;
    throw UnimplementedError('resolveStream 不该下载');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(
    '测试未实现的 CacheManager 成员：${invocation.memberName}',
  );
}
