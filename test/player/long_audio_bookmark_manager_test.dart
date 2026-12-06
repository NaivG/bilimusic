import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/features/player/widgets/long_audio_bookmark_manager.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

const Duration _duration = Duration(hours: 2);

List<LongAudioBookmark> _bookmarks() => [
  LongAudioBookmark(
    id: 1,
    at: const Duration(minutes: 12, seconds: 20),
    note: '开头这段最好睡',
    createdAt: DateTime(2026),
  ),
  LongAudioBookmark(
    id: 2,
    at: const Duration(minutes: 38),
    note: '雷声这段',
    createdAt: DateTime(2026),
  ),
];

void main() {
  testWidgets('标记管理：列出标记，点行跳转并关闭面板', (tester) async {
    final seeks = <Duration>[];
    await _pump(tester, seeks: seeks);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('标记管理'), findsOneWidget);
    expect(find.text('2 个'), findsOneWidget);
    expect(find.text('开头这段最好睡'), findsOneWidget);
    expect(find.text('雷声这段'), findsOneWidget);

    await tester.tap(find.text('开头这段最好睡'));
    await tester.pumpAndSettle();

    expect(seeks, [_bookmarks().first.at]);
    expect(find.text('标记管理'), findsNothing);
  });

  testWidgets('标记管理：垃圾桶删除对应标记，面板保持打开', (tester) async {
    final fake = await _pump(tester, seeks: []);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('删除标记').first);
    await tester.pumpAndSettle();

    expect(fake.deleted, [1]);
    expect(find.text('开头这段最好睡'), findsNothing);
    expect(find.text('雷声这段'), findsOneWidget);
    expect(find.text('标记管理'), findsOneWidget);
  });

  testWidgets('没有标记时显示空态', (tester) async {
    await _pump(tester, seeks: [], bookmarks: const []);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('0 个'), findsOneWidget);
    expect(find.text('还没有标记'), findsOneWidget);
    expect(find.byTooltip('删除标记'), findsNothing);
  });

  testWidgets('标记很多、窗口很矮时列表在面板内滚动，不溢出', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 400);
    addTearDown(tester.view.reset);

    final bookmarks = [
      for (var i = 0; i < 20; i++)
        LongAudioBookmark(
          id: i + 1,
          at: Duration(minutes: i),
          note: '标记 $i',
          createdAt: DateTime(2026),
        ),
    ];
    await _pump(tester, seeks: [], bookmarks: bookmarks);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('20 个'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(find.text('标记 19'), findsNothing);

    await tester.drag(find.text('标记 0'), const Offset(0, -1000));
    await tester.pumpAndSettle();

    expect(find.text('标记 19'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

Future<_FakeLongAudio> _pump(
  WidgetTester tester, {
  required List<Duration> seeks,
  List<LongAudioBookmark>? bookmarks,
}) async {
  final fake = _FakeLongAudio(_stateOf(bookmarks ?? _bookmarks()));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [longAudioProvider.overrideWith(() => fake)],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeRegistry.defaultTheme.dark(),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () =>
                    showLongAudioBookmarkManager(context, onSeek: seeks.add),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return fake;
}

class _FakeLongAudio extends LongAudioController {
  _FakeLongAudio(this._initial);

  final LongAudioState _initial;
  final List<int> deleted = <int>[];

  @override
  LongAudioState build() => _initial;

  @override
  Future<void> deleteBookmark(int id) async {
    deleted.add(id);
    state = state.copyWith(
      bookmarks: state.bookmarks
          .where((bookmark) => bookmark.id != id)
          .toList(growable: false),
    );
  }
}

LongAudioState _stateOf(List<LongAudioBookmark> bookmarks) => LongAudioState(
  trackKey: 'BV1_1',
  duration: _duration,
  bookmarks: bookmarks,
  loaded: true,
);
