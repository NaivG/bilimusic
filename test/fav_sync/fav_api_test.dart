import 'dart:convert';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:bilimusic/core/network/api_service.dart';
import 'package:bilimusic/core/network/bili_client.dart';
import 'package:bilimusic/core/network/bili_exception.dart';
import 'package:bilimusic/core/network/cookie_jar.dart';
import 'package:bilimusic/domain/bili_fav_folder.dart';

/// 收藏夹接口不碰音频缓存，这个占位只是顶掉 [ApiService] 的默认值
/// ——`musicCacheManager` 一构造就去问 path_provider（纯 Dart 测试里没有 binding）。
class _StubMusicCache implements CacheManager {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('测试不该触碰音频缓存：${invocation.memberName}');
}

ApiService _api(BiliClient client) =>
    ApiService(client: client, musicCache: _StubMusicCache());

Map<String, Object?> _ok(Object? data, {int code = 0}) => {
  'code': code,
  'message': '0',
  'data': data,
};

Map<String, Object?> _collectedItem({
  required int id,
  required int type,
  required String title,
  int mid = 100,
  int mediaCount = 3,
}) => {
  'id': id,
  'fid': type == 21 ? 0 : id ~/ 100,
  'mid': mid,
  'attr': 0,
  'title': title,
  'cover': 'https://i0.hdslb.com/$id.jpg',
  'upper': {'mid': mid, 'name': 'UP $mid', 'face': ''},
  'intro': '',
  'state': 0,
  'media_count': mediaCount,
  'type': type,
};

Map<String, Object?> _seasonArchive(
  int aid,
  String bvid, {
  String title = '合集视频',
  int state = 0,
}) => {
  'aid': aid,
  'bvid': bvid,
  'ctime': 100,
  'duration': 123,
  'pic': 'https://i0.hdslb.com/$bvid.jpg',
  'pubdate': 100,
  'stat': {'view': 10, 'vt': 0, 'danmaku': 0},
  'state': state,
  'title': title,
};

void main() {
  test('fetchCollectedFolders 自动翻页并区分合集与普通收藏夹', () async {
    final requests = <Uri>[];
    final client = BiliClient(
      cookieJar: CookieJar(),
      httpClient: MockClient((request) async {
        requests.add(request.url);
        final pn = request.url.queryParameters['pn'];
        final page = pn == '2'
            ? {
                'count': 3,
                'list': [_collectedItem(id: 33, type: 21, title: '第三个合集')],
              }
            : {
                'count': 3,
                'list': [
                  _collectedItem(
                    id: 1008299360,
                    type: 21,
                    title: '跨圈大周报',
                    mid: 630015974,
                    mediaCount: 14,
                  ),
                  _collectedItem(
                    id: 1513762000,
                    type: 11,
                    title: '收藏夹',
                    mid: 426949000,
                    mediaCount: 138,
                  ),
                ],
              };
        return http.Response.bytes(
          utf8.encode(jsonEncode(_ok(page))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    final folders = await _api(client)
        .fetchCollectedFolders(293793435, pageSize: 2);

    expect(folders, hasLength(3));
    expect(folders[0].isSeason, isTrue);
    expect(folders[0].mediaId, 1008299360);
    expect(folders[0].mid, 630015974);
    expect(folders[0].upperName, 'UP 630015974');
    expect(folders[0].mediaCount, 14);
    expect(folders[1].isSeason, isFalse);
    expect(folders[1].type, BiliFavFolder.typeFolder);
    expect(folders[2].isSeason, isTrue);

    expect(requests.map((u) => u.path).toSet(), {
      '/x/v3/fav/folder/collected/list',
    });
    expect(requests.map((u) => u.queryParameters['pn']).toList(), ['1', '2']);
    expect(requests.first.queryParameters['platform'], 'web');
    expect(requests.first.queryParameters['up_mid'], '293793435');
  });

  test('严格分页遇到业务错误会抛出，宽松接口保持返回空页', () async {
    final client = BiliClient(
      cookieJar: CookieJar(),
      httpClient: MockClient((request) async {
        return http.Response.bytes(
          utf8.encode(jsonEncode(_ok(null, code: -404))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    final api = _api(client);
    final lenient = await api.fetchFolderResources(1248143569);
    expect(lenient.resources, isEmpty);
    await expectLater(
      api.fetchFolderResourcesStrict(1248143569),
      throwsA(isA<BiliException>()),
    );
  });

  test('fetchMedialistResourcesStrict 调视频列表接口并按游标翻页', () async {
    final requests = <Uri>[];
    final client = BiliClient(
      cookieJar: CookieJar(),
      httpClient: MockClient((request) async {
        requests.add(request.url);
        final hasCursor = request.url.queryParameters.containsKey('oid');
        final data = hasCursor
            ? {
                'title': 'UGC 合集',
                'cover': 'https://i0.hdslb.com/cover.jpg',
                'total_count': 2,
                'has_more': false,
                'media_list': [
                  {
                    'id': 102,
                    'type': 2,
                    'title': '第二集',
                    'bvid': 'BV1two',
                    'cover': 'https://i0.hdslb.com/2.jpg',
                    'duration': 90,
                    'page': 2,
                    'upper': {'mid': 7, 'name': 'UP 主', 'face': ''},
                  },
                ],
              }
            : {
                'title': 'UGC 合集',
                'cover': 'https://i0.hdslb.com/cover.jpg',
                'total_count': 2,
                'has_more': true,
                'media_list': [
                  {
                    'id': 101,
                    'type': 2,
                    'title': '第一集',
                    'bvid': 'BV1one',
                    'cover': 'https://i0.hdslb.com/1.jpg',
                    'duration': 60,
                    'page': 1,
                    'upper': {'mid': 7, 'name': 'UP 主', 'face': ''},
                  },
                ],
              };
        return http.Response.bytes(
          utf8.encode(jsonEncode(_ok(data))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    final api = _api(client);
    final first = await api.fetchMedialistResourcesStrict(
      1248143569,
      type: 8,
      pageSize: 20,
    );

    expect(first.title, 'UGC 合集');
    expect(first.mediaCount, 2);
    expect(first.hasMore, isTrue);
    expect(first.resources, hasLength(1));
    expect(first.resources.single.bvid, 'BV1one');
    expect(first.resources.single.title, '第一集');
    expect(first.resources.single.id, 101);
    expect(first.resources.single.page, 1);

    final second = await api.fetchMedialistResourcesStrict(
      1248143569,
      type: 8,
      pageSize: 20,
      oid: 101,
      otype: 2,
    );

    expect(second.hasMore, isFalse);
    expect(second.resources.single.bvid, 'BV1two');
    expect(requests, hasLength(2));
    final firstUrl = requests.first;
    expect(firstUrl.path, '/x/v2/medialist/resource/list');
    expect(firstUrl.queryParameters['type'], '8');
    expect(firstUrl.queryParameters['biz_id'], '1248143569');
    expect(firstUrl.queryParameters['ps'], '20');
    expect(firstUrl.queryParameters.containsKey('oid'), isFalse);
    final secondUrl = requests.last;
    expect(secondUrl.queryParameters['oid'], '101');
    expect(secondUrl.queryParameters['otype'], '2');
    expect(secondUrl.queryParameters['desc'], 'true');
  });

  test('fetchMedialistResourcesStrict 缺 media_list 时严格报错', () async {
    final client = BiliClient(
      cookieJar: CookieJar(),
      httpClient: MockClient((request) async {
        return http.Response.bytes(
          utf8.encode(jsonEncode(_ok({'title': 'bad'}))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    await expectLater(
      _api(client).fetchMedialistResourcesStrict(1),
      throwsA(isA<BiliException>()),
    );
  });

  test('fetchSeasonResources 调合集接口并映射分页与条目', () async {
    final requests = <Uri>[];
    final client = BiliClient(
      cookieJar: CookieJar(),
      httpClient: MockClient((request) async {
        requests.add(request.url);
        final page = int.parse(request.url.queryParameters['page_num']!);
        final data = page == 1
            ? {
                'archives': [
                  _seasonArchive(11, 'BV1season1', title: '第一集'),
                  _seasonArchive(12, 'BV1season2', title: '失效视频', state: 1),
                ],
                'meta': {
                  'name': '合集·跨圈大周报',
                  'title': '跨圈大周报',
                  'cover': 'https://i0.hdslb.com/cover.jpg',
                  'mid': 630015974,
                  'season_id': 8299360,
                  'total': 3,
                },
                'page': {'page_num': 1, 'page_size': 2, 'total': 3},
              }
            : {
                'archives': [_seasonArchive(13, 'BV1season3', title: '第三集')],
                'meta': {
                  'name': '合集·跨圈大周报',
                  'title': '跨圈大周报',
                  'cover': 'https://i0.hdslb.com/cover.jpg',
                  'mid': 630015974,
                  'season_id': 8299360,
                  'total': 3,
                },
                'page': {'page_num': 2, 'page_size': 2, 'total': 3},
              };
        return http.Response.bytes(
          utf8.encode(jsonEncode(_ok(data))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    final api = _api(client);
    final first = await api.fetchSeasonResources(
      8299360,
      mid: 630015974,
      page: 1,
      pageSize: 2,
    );

    expect(first.title, '合集·跨圈大周报');
    expect(first.cover, 'https://i0.hdslb.com/cover.jpg');
    expect(first.mediaCount, 3);
    expect(first.hasMore, isTrue);
    expect(first.resources, hasLength(2));
    expect(first.resources[0].id, 11);
    expect(first.resources[0].type, 2);
    expect(first.resources[0].bvid, 'BV1season1');
    expect(first.resources[0].title, '第一集');
    expect(first.resources[0].cover, 'https://i0.hdslb.com/BV1season1.jpg');
    expect(first.resources[0].duration, 123);
    expect(first.resources[0].upperMid, 630015974);
    expect(first.resources[0].isPlayable, isTrue);
    expect(first.resources[1].attr, 1);
    expect(first.resources[1].isPlayable, isFalse);

    final second = await api.fetchSeasonResources(
      8299360,
      mid: 630015974,
      page: 2,
      pageSize: 2,
    );

    expect(second.hasMore, isFalse);
    expect(second.resources.single.bvid, 'BV1season3');

    expect(requests, hasLength(2));
    final url = requests.first;
    expect(url.path, '/x/polymer/web-space/seasons_archives_list');
    expect(url.queryParameters['mid'], '630015974');
    expect(url.queryParameters['season_id'], '8299360');
    expect(url.queryParameters['page_num'], '1');
    expect(url.queryParameters['page_size'], '2');
  });
}
