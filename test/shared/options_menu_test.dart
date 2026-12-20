import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/shared/motion/bm_overlay_routes.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';
import 'package:bilimusic/shared/ui/menu/bm_menu_row.dart';
import 'package:bilimusic/shared/ui/menu/bm_menu_surface.dart';
import 'package:bilimusic/shared/ui/overlay/bm_overlays.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/utils/dialog_helpers.dart';

/// 详情页「更多」弹出菜单：锚定定位、行样式、回调、关闭与滚动。
void main() {
  testWidgets('锚定锚点下方：右缘对齐、不出现底部单，点操作先关菜单再回调', (tester) async {
    final taps = <String>[];
    final host = await _pumpHost(
      tester,
      anchorRect: const Rect.fromLTWH(600, 40, 48, 48),
      actions: [
        SheetAction(
          icon: Icons.favorite_border,
          label: '收藏',
          onTap: () => taps.add('favorite'),
        ),
        SheetAction(
          icon: Icons.share,
          label: '分享',
          onTap: () => taps.add('share'),
        ),
        SheetAction(
          icon: Icons.info_outline,
          label: '歌曲信息',
          onTap: () => taps.add('info'),
        ),
      ],
    );

    await tester.tap(find.byKey(_anchorKey));
    await tester.pumpAndSettle();

    expect(host.pushed.last, isA<BmSelectMenuRoute<void>>());
    expect(find.byType(BmMenuSurface), findsOneWidget);
    expect(find.byType(BmSheet), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('收藏'), findsOneWidget);

    final anchor = tester.getRect(find.byKey(_anchorKey));
    final panel = tester.getRect(find.byType(BmMenuSurface));
    expect(panel.top, closeTo(anchor.bottom + BmTokens.s1, 0.01));
    expect(panel.right, closeTo(anchor.right, 0.01));
    expect(panel.width, BmTokens.selectMenuWidth);

    // 行高沿用触屏操作单的 44，图标在行首。
    final row = find.ancestor(
      of: find.text('收藏'),
      matching: find.byType(BmMenuRow),
    );
    expect(tester.getSize(row).height, BmTokens.touchScreen);

    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();

    expect(taps, ['favorite']);
    expect(find.byType(BmMenuSurface), findsNothing);
  });

  testWidgets('labelListenable：菜单打开期间文案实时刷新', (tester) async {
    final label = ValueNotifier<String>('定时关闭');
    addTearDown(label.dispose);

    await _pumpHost(
      tester,
      anchorRect: const Rect.fromLTWH(600, 40, 48, 48),
      actions: [
        SheetAction(
          icon: Icons.timer_outlined,
          labelListenable: label,
          onTap: () {},
        ),
      ],
    );

    await tester.tap(find.byKey(_anchorKey));
    await tester.pumpAndSettle();
    expect(find.text('定时关闭'), findsOneWidget);

    label.value = '定时关闭 · 00:30';
    await tester.pump();
    expect(find.text('定时关闭 · 00:30'), findsOneWidget);
    expect(find.text('定时关闭'), findsNothing);
  });

  testWidgets('下方空间不足时翻到上方：底缘贴锚点上方', (tester) async {
    final host = await _pumpHost(
      tester,
      anchorRect: const Rect.fromLTWH(600, 520, 48, 48),
      actions: [
        for (var i = 0; i < 4; i++)
          SheetAction(icon: Icons.share, label: '操作 $i', onTap: () {}),
      ],
    );

    await tester.tap(find.byKey(_anchorKey));
    await tester.pumpAndSettle();

    final route = host.pushed.last as BmSelectMenuRoute<void>;
    expect(route.opensUp, isTrue);

    final anchor = tester.getRect(find.byKey(_anchorKey));
    final panel = tester.getRect(find.byType(BmMenuSurface));
    expect(panel.bottom, closeTo(anchor.top - BmTokens.s1, 0.01));
    expect(panel.top, greaterThanOrEqualTo(0));

    final scale = tester.widget<ScaleTransition>(
      find.ancestor(
        of: find.byType(BmMenuSurface),
        matching: find.byType(ScaleTransition),
      ),
    );
    expect(scale.alignment, Alignment.bottomRight);
  });

  testWidgets('Esc 关闭菜单，不触发操作', (tester) async {
    var tapped = false;
    await _pumpHost(
      tester,
      anchorRect: const Rect.fromLTWH(600, 40, 48, 48),
      actions: [
        SheetAction(icon: Icons.share, label: '分享', onTap: () => tapped = true),
      ],
    );

    await tester.tap(find.byKey(_anchorKey));
    await tester.pumpAndSettle();
    expect(find.byType(BmMenuSurface), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(BmMenuSurface), findsNothing);
    expect(tapped, isFalse);
  });

  testWidgets('点菜单外关闭，不触发操作', (tester) async {
    var tapped = false;
    await _pumpHost(
      tester,
      anchorRect: const Rect.fromLTWH(600, 40, 48, 48),
      actions: [
        SheetAction(icon: Icons.share, label: '分享', onTap: () => tapped = true),
      ],
    );

    await tester.tap(find.byKey(_anchorKey));
    await tester.pumpAndSettle();
    expect(find.byType(BmMenuSurface), findsOneWidget);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(BmMenuSurface), findsNothing);
    expect(tapped, isFalse);
  });

  testWidgets('选项超过最大高度时面板内部滚动', (tester) async {
    await _pumpHost(
      tester,
      anchorRect: const Rect.fromLTWH(600, 40, 48, 48),
      actions: [
        for (var i = 0; i < 14; i++)
          SheetAction(icon: Icons.share, label: '操作 $i', onTap: () {}),
      ],
    );

    await tester.tap(find.byKey(_anchorKey));
    await tester.pumpAndSettle();

    final panel = tester.getRect(find.byType(BmMenuSurface));
    expect(panel.height, lessThanOrEqualTo(BmTokens.selectMenuMaxHeight));
    expect(
      find.descendant(
        of: find.byType(BmMenuSurface),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
  });
}

const Key _anchorKey = Key('options-menu-anchor');

class _RouteProbe extends NavigatorObserver {
  final List<Route<dynamic>> pushed = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route);
    super.didPush(route, previousRoute);
  }
}

class _Host {
  const _Host(this.observer);

  final _RouteProbe observer;

  List<Route<dynamic>> get pushed => observer.pushed;
}

Future<_Host> _pumpHost(
  WidgetTester tester, {
  required Rect anchorRect,
  required List<SheetAction> actions,
}) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final observer = _RouteProbe();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeRegistry.defaultTheme.light(),
      navigatorObservers: [observer],
      home: Scaffold(
        body: Stack(
          children: [
            Positioned(
              left: anchorRect.left,
              top: anchorRect.top,
              width: anchorRect.width,
              height: anchorRect.height,
              child: Builder(
                builder: (anchorContext) => GestureDetector(
                  key: _anchorKey,
                  behavior: HitTestBehavior.opaque,
                  onTap: () => showOptionsMenu(anchorContext, actions: actions),
                  child: const ColoredBox(color: Colors.blue),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  return _Host(observer);
}
