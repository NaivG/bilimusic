import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/features/settings/settings_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('详情页背景样式默认动态流体', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final manager = SettingsManager();
    await manager.init();

    expect(
      SettingsManager.KEY_DETAIL_BACKGROUND_STYLE,
      'detail_background_style',
    );
    expect(manager.detailBackgroundStyle, 'fluid');
  });

  test('旧 fluid_background 开启迁移为高斯模糊', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'fluid_background': true,
    });
    final manager = SettingsManager();
    await manager.init();

    expect(manager.detailBackgroundStyle, 'blur');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('detail_background_style'), 'blur');
    expect(prefs.containsKey('fluid_background'), isFalse);
  });

  test('旧 fluid_background 关闭迁移为纯色', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'fluid_background': false,
    });
    final manager = SettingsManager();
    await manager.init();

    expect(manager.detailBackgroundStyle, 'solid');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('detail_background_style'), 'solid');
    expect(prefs.containsKey('fluid_background'), isFalse);
  });

  test('设置详情页背景样式落盘并归一化未知值', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final manager = SettingsManager();
    await manager.init();
    final prefs = await SharedPreferences.getInstance();

    await manager.setDetailBackgroundStyle('blur');
    expect(manager.detailBackgroundStyle, 'blur');
    expect(prefs.getString('detail_background_style'), 'blur');

    await manager.setDetailBackgroundStyle('unknown');
    expect(manager.detailBackgroundStyle, 'fluid');
    expect(prefs.getString('detail_background_style'), 'fluid');
  });
}
