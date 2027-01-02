import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/core/media/local_media_keys.dart';
import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';

void main() {
  Music music({
    String cid = '',
    int pageIndex = 0,
    List<Page> pages = const [],
  }) => Music(
    id: 'BV1abc',
    cid: cid,
    title: '歌',
    artist: const Artist(),
    album: '',
    coverUrl: '',
    audioUrl: '',
    currentPageIndex: pageIndex,
    pages: pages,
  );

  test('规范 key 带真实 cid，默认分 P 带 _default 标记', () {
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '', '30232'),
      'BV1abc_nocid_q30232_default',
    );
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '9988', '30280', defaultCid: '9988'),
      'BV1abc_9988_q30280_default',
    );
    expect(
      LocalMediaKeys.cacheKeyFor('BV1abc', '2222', '30280', defaultCid: '9988'),
      'BV1abc_2222_q30280',
    );
  });

  test('解析出真实 cid 后写入唯一 cid key，而不是 nocid 重复 key', () {
    expect(
      LocalMediaKeys.keyForMusic(music(), '30280', cid: '1234'),
      'BV1abc_1234_q30280_default',
    );
  });

  test('非默认分 P 保留 cid，并清洗非法字符', () {
    final key = LocalMediaKeys.cacheKeyFor(
      'BV1/../x',
      '12:3',
      '30280',
      currentPageIndex: 1,
    );
    expect(key, 'BV1_.._x_12_3_q30280');
    expect(key, isNot(contains('/')));
    expect(key, isNot(contains(':')));
  });

  test('默认分 P 候选 key：带 cid 规范 key 优先，并兼容旧 cid / 无 cid key', () {
    final defaultMusic = music(
      cid: '',
      pages: [Page(cid: '1234', duration: '180', part: 'P1')],
    );
    expect(
      LocalMediaKeys.keyForMusic(defaultMusic, '30280'),
      'BV1abc_1234_q30280_default',
    );
    expect(LocalMediaKeys.candidateKeysFor(defaultMusic, '30280'), [
      'BV1abc_1234_q30280_default',
      'BV1abc_1234_q30280',
      'BV1abc_q30280_default',
      'BV1abc_q30280',
    ]);
  });

  test('真正无 cid 时仍兼容旧 nocid / 无 cid key', () {
    expect(LocalMediaKeys.candidateKeysFor(music(), '30280'), [
      'BV1abc_nocid_q30280_default',
      'BV1abc_nocid_q30280',
      'BV1abc_q30280_default',
      'BV1abc_q30280',
    ]);
  });

  test('无 cid 反查只认带真实 cid 的 _default 规范 key', () {
    final keys = [
      'BV1abc_1234_q30280_default',
      'BV1abc_nocid_q30280_default',
      'BV1abc_1234_q30280',
      'BV1abc_2222_q30280_default',
      'BV1other_999_q30280_default',
      'BV1abc_1234_q30232_default',
    ];
    expect(
      LocalMediaKeys.defaultKeysIn(keys, bvid: 'BV1abc', qualityId: '30280'),
      ['BV1abc_1234_q30280_default', 'BV1abc_2222_q30280_default'],
    );
  });

  test('非默认分 P 只查自己的 key，不映射到默认分 P', () {
    final secondPage = music(
      cid: '2222',
      pageIndex: 1,
      pages: [
        Page(cid: '1234', duration: '180', part: 'P1'),
        Page(cid: '2222', duration: '180', part: 'P2'),
      ],
    );
    expect(LocalMediaKeys.candidateKeysFor(secondPage, '30280'), [
      'BV1abc_2222_q30280',
    ]);
  });
}
