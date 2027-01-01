import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/domain/offline_track.dart';
import 'package:bilimusic/features/offline/offline_providers.dart';
import 'package:bilimusic/features/playlist/widgets/playlist_song_list.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

/// 歌单曲目表即时搜索：本地过滤、匹配标题 / 歌手 / 专辑 / BV 号。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void stubPathProvider() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => Directory.systemTemp
          .createTempSync('bilimusic_song_list_search')
          .path,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        null,
      ),
    );
  }

  Music music(
    String id,
    String title, {
    String artist = '测试歌手',
    String album = '测试专辑',
    Duration? duration = const Duration(seconds: 180),
  }) => Music(
    id: id,
    cid: '1000',
    title: title,
    artist: Artist(mid: 9, name: artist),
    album: album,
    coverUrl: '',
    duration: duration,
    audioUrl: '',
  );

  Future<void> pumpList(
    WidgetTester tester,
    List<Music> songs, {
    bool isLandscape = false,
    Size viewport = const Size(412, 892),
    double textScale = 1,
    Future<void> Function(List<Music>)? onCacheMany,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = viewport;
    addTearDown(tester.view.reset);

    final container = ProviderContainer(
      overrides: [
        offlineTracksProvider.overrideWith(_FakeOfflineTracksNotifier.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(offlineTracksProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(textScale)),
              child: Scaffold(
                body: CustomScrollView(
                  slivers: [
                    PlaylistSongList(
                      key: UniqueKey(),
                      songs: songs,
                      isLandscape: isLandscape,
                      onSongTap: (_) {},
                      onCacheMany: onCacheMany,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  List<String> visibleTitles(WidgetTester tester) => tester
      .widgetList<PlaylistTrackRow>(find.byType(PlaylistTrackRow))
      .map((row) => row.music.title)
      .toList();

  final searchField = find.byKey(const ValueKey('playlist-song-search-field'));

  Future<void> openSearch(WidgetTester tester) async {
    await tester.tap(find.byTooltip('搜索歌曲'));
    await tester.pumpAndSettle();
    expect(searchField, findsOneWidget);
  }

  testWidgets('即时搜索匹配标题 / 歌手 / 专辑 / BV 号，输入即过滤', (tester) async {
    stubPathProvider();
    final songs = [
      music('BV1AAA', '晴天', artist: '周杰伦', album: '叶惠美'),
      music('BV2BBB', '稻香', artist: '周杰伦', album: '魔杰座'),
      music('BV3CCC', 'Lemon', artist: '米津玄師', album: 'BOOTLEG'),
    ];
    await pumpList(tester, songs);

    await openSearch(tester);
    expect(visibleTitles(tester), ['晴天', '稻香', 'Lemon']);

    await tester.enterText(searchField, '周杰伦');
    await tester.pump();
    expect(visibleTitles(tester), ['晴天', '稻香']);
    expect(find.textContaining('2 / 3 首'), findsOneWidget);

    // 多关键词按空白分词，全部命中才算匹配。
    await tester.enterText(searchField, '周杰伦 稻香');
    await tester.pump();
    expect(visibleTitles(tester), ['稻香']);

    // 大小写不敏感，并匹配专辑名。
    await tester.enterText(searchField, 'bootleg');
    await tester.pump();
    expect(visibleTitles(tester), ['Lemon']);

    // 匹配 BV 号。
    await tester.enterText(searchField, 'bv1aaa');
    await tester.pump();
    expect(visibleTitles(tester), ['晴天']);

    // 清空后恢复全量，表头统计也回到全量。
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pump();
    expect(visibleTitles(tester), ['晴天', '稻香', 'Lemon']);
    expect(find.textContaining('3 首'), findsOneWidget);
  });

  testWidgets('无匹配结果时显示空态，清空搜索可恢复', (tester) async {
    stubPathProvider();
    final songs = [music('BV1', '晴天'), music('BV2', '稻香')];
    await pumpList(tester, songs);

    await openSearch(tester);
    await tester.enterText(searchField, '不存在的歌');
    await tester.pump();

    expect(find.byType(PlaylistTrackRow), findsNothing);
    expect(find.text('没有找到匹配的歌曲'), findsOneWidget);
    expect(find.textContaining('0 / 2 首'), findsOneWidget);

    await tester.tap(find.text('清空搜索'));
    await tester.pump();
    expect(find.text('没有找到匹配的歌曲'), findsNothing);
    expect(visibleTitles(tester), ['晴天', '稻香']);
  });

  testWidgets('关闭搜索会清空关键词并恢复完整列表', (tester) async {
    stubPathProvider();
    final songs = [music('BV1', '晴天'), music('BV2', '稻香')];
    await pumpList(tester, songs);

    await openSearch(tester);
    await tester.enterText(searchField, '晴天');
    await tester.pump();
    expect(visibleTitles(tester), ['晴天']);

    await tester.tap(find.byTooltip('关闭搜索'));
    await tester.pumpAndSettle();
    expect(searchField, findsNothing);
    expect(visibleTitles(tester), ['晴天', '稻香']);
  });

  testWidgets('搜索与排序叠加：过滤结果仍按当前排序展示', (tester) async {
    stubPathProvider();
    final songs = [
      music('BV1', 'Apricot'),
      music('BV2', 'Banana'),
      music('BV3', 'Apple'),
    ];
    await pumpList(tester, songs);

    await tester.tap(find.text('排序'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('名称'));
    await tester.pumpAndSettle();

    await openSearch(tester);
    await tester.enterText(searchField, 'ap');
    await tester.pump();
    expect(visibleTitles(tester), ['Apple', 'Apricot']);
  });

  testWidgets('多选全选只作用于当前搜索结果', (tester) async {
    stubPathProvider();
    final songs = [
      music('BV1', 'Apricot'),
      music('BV2', 'Banana'),
      music('BV3', 'Apple'),
    ];
    List<Music>? received;
    await pumpList(
      tester,
      songs,
      onCacheMany: (selected) async => received = selected,
    );

    await openSearch(tester);
    await tester.enterText(searchField, 'ap');
    await tester.pump();

    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 首'), findsOneWidget);

    await tester.tap(find.text('缓存'));
    await tester.pumpAndSettle();
    expect(received?.map((song) => song.title).toList(), ['Apricot', 'Apple']);
  });

  testWidgets('窄屏大字号与横屏下打开搜索行不溢出', (tester) async {
    stubPathProvider();
    final songs = List.generate(6, (index) => music('BV$index', '曲目 $index'));
    for (final viewport in const [Size(320, 700), Size(780, 360)]) {
      await pumpList(
        tester,
        songs,
        viewport: viewport,
        isLandscape: viewport.width > viewport.height,
        textScale: 1.3,
      );
      await openSearch(tester);
      expect(tester.takeException(), isNull, reason: '$viewport');
      expect(searchField, findsOneWidget);
    }
  });
}

class _FakeOfflineTracksNotifier extends OfflineTracksNotifier {
  @override
  Future<List<OfflineTrack>> build() async => const [];
}
