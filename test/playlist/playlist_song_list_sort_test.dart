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

/// 歌单曲目表纯前端排序：名称 / 修改时间 / 时长，正序与倒序。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void stubPathProvider() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async =>
          Directory.systemTemp.createTempSync('bilimusic_song_list_sort').path,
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
    Duration? duration = const Duration(seconds: 180),
  }) => Music(
    id: id,
    cid: '1000',
    title: title,
    artist: const Artist(mid: 9, name: '测试歌手'),
    album: '测试专辑',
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

  Future<void> chooseSort(
    WidgetTester tester,
    String label, {
    bool openMenu = true,
  }) async {
    if (openMenu) {
      await tester.tap(find.text('排序'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  testWidgets('默认沿用后端时间戳顺序；名称 / 修改时间可切正序倒序', (tester) async {
    stubPathProvider();
    // 传入顺序即后端时间戳倒序（最新在前）：Charlie 最新，Bravo 最旧。
    final songs = [
      music('BV1', 'Charlie'),
      music('BV2', 'alpha'),
      music('BV3', 'Bravo'),
    ];
    await pumpList(tester, songs);

    // 默认「修改时间倒序」：原样保持后端顺序。
    expect(visibleTitles(tester), ['Charlie', 'alpha', 'Bravo']);

    // 名称正序（忽略大小写）；浮层同时高亮当前字段与当前方向。
    await tester.tap(find.text('排序'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(2));
    await tester.tap(find.text('名称'));
    await tester.pumpAndSettle();
    expect(visibleTitles(tester), ['alpha', 'Bravo', 'Charlie']);

    // 名称倒序。
    await chooseSort(tester, '倒序');
    expect(visibleTitles(tester), ['Charlie', 'Bravo', 'alpha']);

    // 切回修改时间：默认倒序即后端原顺序。
    await chooseSort(tester, '修改时间');
    expect(visibleTitles(tester), ['Charlie', 'alpha', 'Bravo']);

    // 修改时间正序：由旧到新，翻转原顺序。
    await chooseSort(tester, '正序');
    expect(visibleTitles(tester), ['Bravo', 'alpha', 'Charlie']);

    // 切回倒序恢复原顺序。
    await chooseSort(tester, '倒序');
    expect(visibleTitles(tester), ['Charlie', 'alpha', 'Bravo']);

    // 只是展示排序，不修改传入列表本身。
    expect(songs.map((song) => song.title).toList(), [
      'Charlie',
      'alpha',
      'Bravo',
    ]);
  });

  testWidgets('时长正序 / 倒序，缺失时长按 0 处理且同值保持稳定', (tester) async {
    stubPathProvider();
    final songs = [
      music('BV1', 'A', duration: const Duration(seconds: 40)),
      music('BV2', 'B', duration: const Duration(seconds: 10)),
      music('BV3', 'C', duration: null),
      music('BV4', 'D', duration: const Duration(seconds: 20)),
      music('BV5', 'E', duration: const Duration(seconds: 10)),
    ];
    await pumpList(tester, songs);

    await chooseSort(tester, '时长');
    expect(visibleTitles(tester), ['C', 'B', 'E', 'D', 'A']);

    await chooseSort(tester, '倒序');
    expect(visibleTitles(tester), ['A', 'D', 'B', 'E', 'C']);
  });

  testWidgets('排序后表头固定单行序号与当前高亮仍按显示顺序', (tester) async {
    stubPathProvider();
    final songs = [
      music('BV1', 'A', duration: const Duration(seconds: 40)),
      music('BV2', 'C', duration: const Duration(seconds: 10)),
      music('BV3', 'B', duration: const Duration(seconds: 20)),
    ];
    await pumpList(tester, songs);
    await chooseSort(tester, '名称');

    expect(visibleTitles(tester), ['A', 'B', 'C']);
    final rows = tester
        .widgetList<PlaylistTrackRow>(find.byType(PlaylistTrackRow))
        .toList();
    expect(rows.map((row) => row.index).toList(), [0, 1, 2]);
  });

  testWidgets('多选缓存回调按当前排序后的曲目表顺序给选中曲目', (tester) async {
    stubPathProvider();
    final songs = [music('BV1', 'C'), music('BV2', 'A'), music('BV3', 'B')];
    List<Music>? received;
    await pumpList(
      tester,
      songs,
      onCacheMany: (selected) async => received = selected,
    );

    await chooseSort(tester, '名称');
    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    // 显示顺序是 A、B、C；故意先点 C 再点 A，回调仍应按显示顺序给 A、C。
    await tester.tap(find.text('C'));
    await tester.pump();
    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('缓存'));
    await tester.pumpAndSettle();
    expect(received?.map((song) => song.title).toList(), ['A', 'C']);
  });

  testWidgets('窄屏大字号下表头带排序入口不溢出', (tester) async {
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
      expect(tester.takeException(), isNull, reason: '$viewport');
      expect(find.text('排序'), findsOneWidget);
      expect(find.textContaining('6 首'), findsOneWidget);
    }
  });
}

class _FakeOfflineTracksNotifier extends OfflineTracksNotifier {
  @override
  Future<List<OfflineTrack>> build() async => const [];
}
