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

  test('key 规范化与解析兼容旧格式', () {
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '', '30232'),
      'BV1abc_nocid_q30232',
    );
    expect(LocalMediaKeys.parse('BV1abc_nocid_q30232')!.cid, isNull);
    expect(LocalMediaKeys.parse('BV1abc_9988_q30280')!.cid, '9988');
    expect(LocalMediaKeys.parse('BV1abc_q30216')!.qualityId, '30216');
    expect(LocalMediaKeys.parse('not_a_media_key'), isNull);
  });

  test('实际音质低于请求音质仍命中本地缓存', () async {
    final files = [await entry('BV1abc_9988_q30232')];
    final index = LocalMediaIndex(listEntries: () async => files);

    final hit = await index.findForPlayback(
      bvid: 'BV1abc',
      cid: '9988',
      preferredQualityId: '30280',
    );

    expect(hit, isNotNull);
    expect(hit!.qualityId, '30232');
    expect(hit.cid, '9988');
  });

  test('cid 缺失时命中 nocid 与旧版无 cid key', () async {
    final nocid = [await entry('BV1abc_nocid_q30232')];
    final hit = await LocalMediaIndex(listEntries: () async => nocid)
        .findForPlayback(bvid: 'BV1abc', cid: '', preferredQualityId: '30280');
    expect(hit?.qualityId, '30232');

    final legacy = [await entry('BV1abc_q30216')];
    final legacyHit = await LocalMediaIndex(listEntries: () async => legacy)
        .findForPlayback(bvid: 'BV1abc', cid: '', preferredQualityId: '30280');
    expect(legacyHit?.qualityId, '30216');
  });

  test('精确 cid 优先于 nocid，同档位取更高音质', () async {
    final files = [
      await entry('BV1abc_nocid_q30280'),
      await entry('BV1abc_9988_q30216'),
      await entry('BV1abc_9988_q30232'),
    ];
    final hit = await LocalMediaIndex(
      listEntries: () async => files,
    ).findForPlayback(bvid: 'BV1abc', cid: '9988', preferredQualityId: '30280');
    expect(hit?.cid, '9988');
    expect(hit?.qualityId, '30232');
  });

  test('损坏或空文件跳过并尝试下一候选', () async {
    final files = [
      await entry('BV1abc_9988_q30280', content: ''),
      await entry('BV1abc_9988_q30232'),
      await entry('BV1abc_9988_q30216', createFile: false),
    ];
    final hit = await LocalMediaIndex(listEntries: () async => files)
        .findForPlayback(bvid: 'BV1abc', cid: '9988');
    expect(hit?.qualityId, '30232');
  });
}
