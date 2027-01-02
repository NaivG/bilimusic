import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/media/local_media_index.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('local_media_index_test');
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<({String key, String path, int bytes, DateTime updatedAt})> entry(
    String key, {
    String content = 'audio',
    bool createFile = true,
  }) async {
    final file = File('${dir.path}/$key');
    if (createFile) await file.writeAsString(content);
    return (
      key: key,
      path: file.path,
      bytes: content.length,
      updatedAt: DateTime(2026),
    );
  }

  test('key 规范化与旧格式解析兼容', () {
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '', '30232'),
      'BV1abc_q30232_default',
    );
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '9988', '30280', defaultCid: '9988'),
      'BV1abc_q30280_default',
    );
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '2222', '30280', defaultCid: '9988'),
      'BV1abc_2222_q30280',
    );

    final canonical = LocalMediaKeys.parse('BV1abc_q30232_default')!;
    expect(canonical.cid, isNull);
    expect(canonical.isDefault, isTrue);
    expect(canonical.isLegacy, isFalse);

    final nocid = LocalMediaKeys.parse('BV1abc_nocid_q30232')!;
    expect(nocid.cid, isNull);
    expect(nocid.isDefault, isTrue);
    expect(nocid.isLegacy, isTrue);

    final legacy = LocalMediaKeys.parse('BV1abc_q30216')!;
    expect(legacy.cid, isNull);
    expect(legacy.isDefault, isTrue);
    expect(legacy.isLegacy, isTrue);

    final page = LocalMediaKeys.parse('BV1abc_9988_q30280')!;
    expect(page.cid, '9988');
    expect(page.isDefault, isFalse);
    expect(LocalMediaKeys.parse('not_a_media_key'), isNull);
  });

  test('无 cid 与默认分P cid 生成同一个规范 key', () {
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '', '30280'),
      LocalMediaKeys.cacheKeyFor('BV1abc', '1234', '30280', defaultCid: '1234'),
    );
  });

  test('请求高音质时默认不命中低音质缓存，允许降级时命中', () async {
    final files = [await entry('BV1abc_9988_q30232')];
    final index = LocalMediaIndex(listEntries: () async => files);

    final online = await index.findForPlayback(
      bvid: 'BV1abc',
      cid: '9988',
      preferredQualityId: '30280',
    );
    expect(online, isNull, reason: '在线音质优先，不能用 132K 冒充 192K');

    final fallback = await index.findForPlayback(
      bvid: 'BV1abc',
      cid: '9988',
      preferredQualityId: '30280',
      allowLowerQuality: true,
    );
    expect(fallback, isNotNull);
    expect(fallback!.qualityId, '30232');
    expect(fallback.cid, '9988');
  });

  test('默认分P命中规范 key 并优先于旧 nocid key', () async {
    final files = [
      await entry('BV1abc_nocid_q30232'),
      await entry('BV1abc_q30280_default'),
    ];
    final hit = await LocalMediaIndex(listEntries: () async => files)
        .findForPlayback(
          bvid: 'BV1abc',
          cid: '',
          preferredQualityId: '30280',
          isDefaultPage: true,
        );
    expect(hit?.qualityId, '30280');
    expect(hit?.cid, isNull);
  });

  test('cid 已回填但仍是默认分P时兼容旧 cid key', () async {
    final files = [await entry('BV1abc_123_q30280')];
    final hit = await LocalMediaIndex(listEntries: () async => files)
        .findForPlayback(
          bvid: 'BV1abc',
          cid: '123',
          preferredQualityId: '30280',
          defaultCid: '123',
          isDefaultPage: true,
        );
    expect(hit?.cid, '123');
    expect(hit?.qualityId, '30280');
  });

  test('默认分P与非默认分P严格隔离，非默认不回退默认 key', () async {
    final files = [
      await entry('BV1abc_q30280_default'),
      await entry('BV1abc_1111_q30280'),
      await entry('BV1abc_2222_q30216'),
    ];
    final miss = await LocalMediaIndex(
      listEntries: () async => files,
    ).findForPlayback(bvid: 'BV1abc', cid: '3333', preferredQualityId: '30280');
    expect(miss, isNull, reason: 'P3 未缓存时不能拿默认 P 或其它 P 冒充');

    final exact = await LocalMediaIndex(
      listEntries: () async => files,
    ).findForPlayback(bvid: 'BV1abc', cid: '1111', preferredQualityId: '30280');
    expect(exact?.cid, '1111');
    expect(exact?.qualityId, '30280');
  });

  test('同分P内优先匹配请求音质，其次取更高音质', () async {
    final files = [
      await entry('BV1abc_9988_q30251'),
      await entry('BV1abc_9988_q30280'),
      await entry('BV1abc_9988_q30232'),
    ];
    final exact = await LocalMediaIndex(
      listEntries: () async => files,
    ).findForPlayback(bvid: 'BV1abc', cid: '9988', preferredQualityId: '30280');
    expect(exact?.qualityId, '30280');

    final higher = await LocalMediaIndex(
      listEntries: () async => [await entry('BV1abc_9988_q30251')],
    ).findForPlayback(bvid: 'BV1abc', cid: '9988', preferredQualityId: '30280');
    expect(higher?.qualityId, '30251');
  });

  test('损坏或空文件跳过并尝试下一候选', () async {
    final files = [
      await entry('BV1abc_9988_q30232', content: ''),
      await entry('BV1abc_9988_q30216'),
    ];
    final hit = await LocalMediaIndex(
      listEntries: () async => files,
    ).findForPlayback(bvid: 'BV1abc', cid: '9988', preferredQualityId: '30216');
    expect(hit?.qualityId, '30216');
  });
}
