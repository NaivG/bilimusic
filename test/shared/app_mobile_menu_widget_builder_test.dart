import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';
import 'package:bilimusic/shared/ui/menu/app_mobile_menu_widget_builder.dart';
import 'package:bilimusic/shared/ui/menu/bm_menu_row.dart';
import 'package:super_context_menu/super_context_menu.dart';

// super_context_menu 没有从 barrel 导出 MobileMenuInfo。
// ignore: implementation_imports
import 'package:super_context_menu/src/scaffold/mobile/menu_widget_builder.dart';

/// 移动端菜单浮层挂在根 Overlay 上，没有 Material 祖先；行文字不能继承
/// MaterialApp 的红色 / 黄色双下划线 fallback。
void main() {
  testWidgets('菜单行文字在无 Material 祖先时不带下划线', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeRegistry.defaultTheme.dark(),
        // 故意不用 Scaffold / Material：模拟根 Overlay 里的菜单浮层。
        home: Builder(
          builder: (context) {
            return Center(
              child: AppMobileMenuWidgetBuilder.instance
                  .buildMenuContainerInner(
                    context,
                    MobileMenuInfo(
                      menu: Menu(children: const []),
                      parentMenu: null,
                      resolvedChildren: () => null,
                      depth: 0,
                      isCollapsed: false,
                      transitionDuration: Duration.zero,
                      iconTheme: const IconThemeData(),
                    ),
                    const BmMenuRow(title: '播放'),
                  ),
            );
          },
        ),
      ),
    );

    final rich = tester.widget<RichText>(
      find.descendant(
        of: find.byType(BmMenuRow),
        matching: find.byType(RichText),
      ),
    );
    final style = (rich.text as TextSpan).style;
    expect(style?.decoration, TextDecoration.none);
    expect(style?.decorationColor, isNot(const Color(0xFFFFFF00)));

    debugDefaultTargetPlatformOverride = null;
  });
}
