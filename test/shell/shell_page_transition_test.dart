import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/app/shells/landscape/landscape_content_stage.dart';
import 'package:bilimusic/app/shells/shell_widgets.dart';
import 'package:bilimusic/features/settings/settings_manager.dart';
import 'package:bilimusic/shared/motion/bm_page_switcher.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';

/// 壳层页面栈的回归测试：过渡行为 + 返回时不重建下层页面。
void main() {
  test('有效默认值：alwaysShowMiniPlayer 为 false（SettingsState 的 true 只是兜底）', () {
    // SettingsState 构造参数默认 true（settings_provider.dart:52），但真实
    // 状态来自 SettingsManager（settings_provider.dart:132），其后端默认
    // 值是 false（settings_manager.dart:62、259-260）。
    expect(SettingsManager.DEFAULT_ALWAYS_SHOW_MINI_PLAYER, isFalse);
  });

  testWidgets('push：过渡期旧页仍在树上，结束后只是 offstage 而不是销毁', (tester) async {
    final harness = await _pumpSlot(tester, bottom: 158);
    final before = tester.state<_ProbePageState>(_stateFinder('a'));

    harness.push('b', bottom: 0);
    await tester.pump();

    // t=0：旧页仍在树上，新页自右侧整幅滑入。
    expect(_page('a'), findsOneWidget);
    expect(_page('b'), findsOneWidget);
    expect(_translation(tester, 'b'), const Offset(1, 0));

    await tester.pump(const Duration(milliseconds: 100));
    expect(_translation(tester, 'b').dx, inExclusiveRange(0, 1));
    expect(_translation(tester, 'a').dx, lessThan(0));

    await tester.pumpAndSettle();
    expect(_translation(tester, 'b'), Offset.zero);

    // 默认 finder 跳过 offstage；带上 skipOffstage: false 仍能找到旧页。
    expect(_page('a'), findsNothing);
    expect(_page('a', skipOffstage: false), findsOneWidget);

    final after = tester.state<_ProbePageState>(_stateFinder('a'));
    expect(after.instanceId, before.instanceId);
    expect(before.mounted, isTrue);
  });

  testWidgets('pop：返回下层页面复用同一 State / 滚动位置', (tester) async {
    final harness = await _pumpSlot(tester, bottom: 158);
    final before = tester.state<_ProbePageState>(_stateFinder('a'));

    harness.push('b', bottom: 0);
    await tester.pumpAndSettle();
    expect(_page('b'), findsOneWidget);

    harness.pop(bottom: 158);
    await tester.pump();

    // 回归页在过渡开始时就已 onstage，旧页（b）盖在上面退场。
    expect(_page('a'), findsOneWidget);
    expect(_page('b'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 100));
    expect(_translation(tester, 'a').dx, inExclusiveRange(-1, 0));

    await tester.pumpAndSettle();
    expect(_translation(tester, 'a'), Offset.zero);
    expect(_page('b'), findsNothing);

    final after = tester.state<_ProbePageState>(_stateFinder('a'));
    expect(after.instanceId, before.instanceId);
    expect(before.mounted, isTrue);
  });

  testWidgets('pop：返回下层页面时滚动位置原样恢复', (tester) async {
    final harness = await _pumpSlot(tester, bottom: 158);

    final list = find.byKey(const ValueKey('scroll-a'));
    final scrollable = find.descendant(
      of: list,
      matching: find.byType(Scrollable),
    );
    await tester.drag(list, const Offset(0, -240));
    await tester.pumpAndSettle();

    final offset = tester.state<ScrollableState>(scrollable).position.pixels;
    expect(offset, greaterThan(0));

    harness.push('b', bottom: 0);
    await tester.pumpAndSettle();
    harness.pop(bottom: 158);
    await tester.pumpAndSettle();

    expect(tester.state<ScrollableState>(scrollable).position.pixels, offset);
  });

  testWidgets('过渡未完成就返回：状态不丢，插队页面被丢弃', (tester) async {
    final harness = await _pumpSlot(tester, bottom: 158);
    final before = tester.state<_ProbePageState>(_stateFinder('a'));

    harness.push('b', bottom: 0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // 动画还没结束就 pop，栈切回 a；b 只是插队帧，不能留下。
    harness.pop(bottom: 158);
    await tester.pumpAndSettle();

    expect(
      tester.state<_ProbePageState>(_stateFinder('a')).instanceId,
      before.instanceId,
    );
    expect(_page('b', skipOffstage: false), findsNothing);
  });

  testWidgets('多层 push / pop：每一层都保留自己的 State', (tester) async {
    final harness = await _pumpSlot(tester, bottom: 158);
    final a = tester.state<_ProbePageState>(_stateFinder('a'));

    harness.push('b', bottom: 0);
    await tester.pumpAndSettle();
    final b = tester.state<_ProbePageState>(_stateFinder('b'));

    harness.push('c', bottom: 0);
    await tester.pumpAndSettle();
    final c = tester.state<_ProbePageState>(_stateFinder('c'));

    harness.pop(bottom: 0);
    await tester.pumpAndSettle();
    expect(
      tester.state<_ProbePageState>(_stateFinder('b')).instanceId,
      b.instanceId,
    );
    expect(c.mounted, isFalse);

    harness.pop(bottom: 158);
    await tester.pumpAndSettle();
    expect(
      tester.state<_ProbePageState>(_stateFinder('a')).instanceId,
      a.instanceId,
    );
    expect(b.mounted, isFalse);
  });

  testWidgets('回归：同一 pageKey 下 chromeInset 158 → 0，页面状态保留', (tester) async {
    // 真实场景：从主页面进入详情页。basePageKey 不变（detail 被 baseEntry
    // 跳过），但 currentPage == detail 让底层页的 chromeInset 变 0；底层页面
    // 不能被重建，否则滚动位置、列表状态全部丢失。
    final harness = await _pumpSlot(tester, bottom: 158);
    final before = tester.state<_ProbePageState>(_stateFinder('a'));

    harness.changeInset(0);
    await tester.pump();

    final after = tester.state<_ProbePageState>(_stateFinder('a'));
    expect(after.instanceId, before.instanceId);
    expect(before.mounted, isTrue);
  });

  testWidgets('横屏内容区（LandscapeContentStage）：换页正常播过渡且旧页保留', (tester) async {
    final key = GlobalKey<_LandscapeHarnessState>();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeRegistry.defaultTheme.light(),
        home: Scaffold(body: _LandscapeHarness(key: key)),
      ),
    );
    await tester.pumpAndSettle();

    final before = tester.state<_ProbePageState>(_stateFinder('a'));
    key.currentState!.push('b');
    await tester.pump();

    expect(_page('a'), findsOneWidget);
    expect(_page('b'), findsOneWidget);
    expect(_translation(tester, 'b'), const Offset(1, 0));

    await tester.pump(const Duration(milliseconds: 100));
    expect(_translation(tester, 'b').dx, inExclusiveRange(0, 1));

    await tester.pumpAndSettle();
    expect(_page('a'), findsNothing);
    expect(_page('a', skipOffstage: false), findsOneWidget);

    final after = tester.state<_ProbePageState>(_stateFinder('a'));
    expect(after.instanceId, before.instanceId);
    expect(before.mounted, isTrue);
  });
}

/// 页面区槽位：复刻 `portrait_shell.dart` 中
/// `NotificationListener > shellPageStack > applyShellChromeInset` 这一段。
class _SlotHarness extends StatefulWidget {
  const _SlotHarness({super.key, required this.bottom});

  final double bottom;

  @override
  State<_SlotHarness> createState() => _SlotHarnessState();
}

class _SlotHarnessState extends State<_SlotHarness> {
  final List<String> _pages = <String>['a'];
  final Map<String, double> _bottoms = <String, double>{};
  BmPageTransitionKind _kind = BmPageTransitionKind.tab;
  int _direction = 1;

  @override
  void initState() {
    super.initState();
    _bottoms['a'] = widget.bottom;
  }

  void push(String name, {required double bottom}) {
    setState(() {
      _pages.add(name);
      _bottoms[name] = bottom;
      _kind = BmPageTransitionKind.push;
      _direction = 1;
    });
  }

  void pop({required double bottom}) {
    setState(() {
      if (_pages.length > 1) _pages.removeLast();
      _bottoms[_pages.last] = bottom;
      _kind = BmPageTransitionKind.pop;
      _direction = -1;
    });
  }

  void changeInset(double bottom) {
    setState(() => _bottoms[_pages.last] = bottom);
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Colors.black),
        NotificationListener<ScrollNotification>(
          onNotification: (_) => false,
          child: BmPageStack(
            pages: <BmPageStackEntry>[
              for (final name in _pages)
                BmPageStackEntry(
                  pageKey: ValueKey(name),
                  child: applyShellChromeInset(
                    context,
                    bottom: _bottoms[name] ?? 0,
                    child: _ProbePage(
                      key: ValueKey('page-state-$name'),
                      name: name,
                    ),
                  ),
                ),
            ],
            kind: _kind,
            direction: _direction,
          ),
        ),
      ],
    );
  }
}

/// 横屏内容区槽位：`LandscapeContentStage` + `BmPageStack`。
class _LandscapeHarness extends StatefulWidget {
  const _LandscapeHarness({super.key});

  @override
  State<_LandscapeHarness> createState() => _LandscapeHarnessState();
}

class _LandscapeHarnessState extends State<_LandscapeHarness> {
  final List<String> _pages = <String>['a'];
  BmPageTransitionKind _kind = BmPageTransitionKind.tab;
  int _direction = 1;

  void push(String name) {
    setState(() {
      _pages.add(name);
      _kind = BmPageTransitionKind.push;
      _direction = 1;
    });
  }

  @override
  Widget build(BuildContext context) {
    return LandscapeContentStage(
      libraryOpen: false,
      queueOpen: false,
      onCloseDrawers: () {},
      page: BmPageStack(
        pages: <BmPageStackEntry>[
          for (final name in _pages)
            BmPageStackEntry(
              pageKey: ValueKey(name),
              child: _ProbePage(key: ValueKey('page-state-$name'), name: name),
            ),
        ],
        kind: _kind,
        direction: _direction,
      ),
      libraryDrawer: const SizedBox.shrink(),
      queuePanel: const SizedBox.shrink(),
    );
  }
}

/// 带实例号的探针页面：`instanceId` 变化即证明 State 被销毁重建。
class _ProbePage extends StatefulWidget {
  const _ProbePage({required this.name, super.key});

  final String name;

  @override
  State<_ProbePage> createState() => _ProbePageState();
}

class _ProbePageState extends State<_ProbePage> {
  static int _created = 0;

  late final int instanceId = ++_created;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.surface;
    return SizedBox.expand(
      key: ValueKey('probe-${widget.name}'),
      child: ListView.builder(
        key: ValueKey('scroll-${widget.name}'),
        itemCount: 60,
        itemBuilder: (context, index) =>
            SizedBox(height: 48, child: ColoredBox(color: color)),
      ),
    );
  }
}

Future<_SlotHarnessState> _pumpSlot(
  WidgetTester tester, {
  required double bottom,
}) async {
  final key = GlobalKey<_SlotHarnessState>();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeRegistry.defaultTheme.light(),
      home: Scaffold(
        body: _SlotHarness(key: key, bottom: bottom),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return key.currentState!;
}

Finder _page(String name, {bool skipOffstage = true}) =>
    find.byKey(ValueKey('probe-$name'), skipOffstage: skipOffstage);

Finder _stateFinder(String name) =>
    find.byKey(ValueKey('page-state-$name'), skipOffstage: false);

Offset _translation(WidgetTester tester, String name) => tester
    .widget<FractionalTranslation>(
      find
          .ancestor(
            of: _page(name),
            matching: find.byType(FractionalTranslation),
          )
          .first,
    )
    .translation;
