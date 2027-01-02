import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/fav_sync/collection_link_parser.dart';

void main() {
  test('解析收藏夹 /list/ml 链接', () async {
    final link = await parseCollectionLink(
      'https://www.bilibili.com/list/ml1248143569?spm_id_from=333.1007',
    );
    expect(link.kind, CollectionLinkKind.favorite);
    expect(link.id, 1248143569);
    expect(link.pageType, 3);
  });

  test('解析移动端视频列表 /playlist/pl 链接', () async {
    final link = await parseCollectionLink(
      'https://m.bilibili.com/playlist/pl1248143569',
    );
    expect(link.kind, CollectionLinkKind.playlist);
    expect(link.id, 1248143569);
    expect(link.pageType, 3);
  });

  test('视频列表 / /list/pl 链接保留 page_type', () async {
    final withType = await parseCollectionLink(
      'https://m.bilibili.com/playlist/pl8299360?page_type=8&spm_id_from=1',
    );
    expect(withType.kind, CollectionLinkKind.playlist);
    expect(withType.pageType, 8);

    final listPath = await parseCollectionLink(
      'https://www.bilibili.com/list/pl8299360?page_type=8',
    );
    expect(listPath.kind, CollectionLinkKind.playlist);
    expect(listPath.pageType, 8);
  });

  test('从分享文案中提取链接并支持旧 medialist 路径', () async {
    final link = await parseCollectionLink(
      '快来看 https://www.bilibili.com/medialist/detail/ml9988 这个收藏夹',
    );
    expect(link.kind, CollectionLinkKind.favorite);
    expect(link.id, 9988);
  });

  test('支持空间收藏夹 favlist?fid', () async {
    final link = await parseCollectionLink(
      'https://space.bilibili.com/123/favlist?fid=456&ftype=create',
    );
    expect(link.kind, CollectionLinkKind.favorite);
    expect(link.id, 456);
  });

  test('b23 短链通过回调解析重定向目标', () async {
    String? requested;
    final link = await parseCollectionLink(
      'https://b23.tv/abc123',
      resolveShortLink: (url) async {
        requested = url;
        return 'https://www.bilibili.com/list/ml1248143569?share_source=copy';
      },
    );
    expect(requested, 'https://b23.tv/abc123');
    expect(link.kind, CollectionLinkKind.favorite);
    expect(link.id, 1248143569);
  });

  test('拒绝非 B 站域名与单视频链接', () async {
    expect(
      () => parseCollectionLink('https://example.com/list/ml123'),
      throwsA(isA<CollectionLinkParseException>()),
    );
    expect(
      () => parseCollectionLink('https://www.bilibili.com/video/BV1xx411c7mD'),
      throwsA(isA<CollectionLinkParseException>()),
    );
  });
}
