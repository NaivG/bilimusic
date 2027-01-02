import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/features/player/now_playing/cover_artwork.dart';
import 'package:bilimusic/features/player/now_playing/detail_cover_overlay.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

void main() {
  testWidgets('DetailCoverOverlay 随进度在 mini / detail 封面矩形之间插值', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 800);
    addTearDown(tester.view.reset);

    final controller = AnimationController(vsync: const TestVSync(), value: 0);
    addTearDown(controller.dispose);
    const from = Rect.fromLTWH(20, 720, 36, 36);
    const to = Rect.fromLTWH(40, 140, 320, 320);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [currentMusicProvider.overrideWithValue(null)],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: Scaffold(
            body: SizedBox.expand(
              child: Stack(
                children: [
                  DetailCoverOverlay(progress: controller, from: from, to: to),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(NowPlayingCoverArtwork), findsOneWidget);
    expect(tester.getRect(find.byType(NowPlayingCoverArtwork)), from);

    controller.value = 0.5;
    await tester.pump();
    expect(
      tester.getRect(find.byType(NowPlayingCoverArtwork)),
      Rect.lerp(from, to, 0.5),
    );

    controller.value = 1;
    await tester.pump();
    expect(tester.getRect(find.byType(NowPlayingCoverArtwork)), to);
    expect(tester.takeException(), isNull);
  });

  testWidgets('DetailCoverOverlay 可指定入口封面圆角', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 800);
    addTearDown(tester.view.reset);

    final controller = AnimationController(vsync: const TestVSync(), value: 0);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [currentMusicProvider.overrideWithValue(null)],
        child: MaterialApp(
          theme: ThemeRegistry.defaultTheme.light(),
          home: Scaffold(
            body: SizedBox.expand(
              child: Stack(
                children: [
                  DetailCoverOverlay(
                    progress: controller,
                    from: const Rect.fromLTWH(20, 720, 48, 48),
                    to: const Rect.fromLTWH(40, 140, 320, 320),
                    fromRadius: 10,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      tester
          .widget<NowPlayingCoverArtwork>(find.byType(NowPlayingCoverArtwork))
          .borderRadius,
      10,
    );
    expect(tester.takeException(), isNull);
  });
}
