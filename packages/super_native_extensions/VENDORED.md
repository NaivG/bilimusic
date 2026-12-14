# `super_native_extensions`（vendored）

这是 [super_native_extensions](https://pub.dev/packages/super_native_extensions) **0.9.1**
的整包副本（裁掉 `test/`、`.vscode/` 与 `.metadata`）。

## 为什么要 vendored

OHOS 真正缺 Dart 侧的平台分支：`MenuContext.instance()` 与
`DragContext.instance()` 未添加 `TargetPlatform.ohos`，会去初始化不存在的原生实现。
因此本副本不引入 OHOS 原生插件，只把这两个单例在 OHOS 上切到 Flutter 实现。

## 相对上游 0.9.1 的改动

1. 新增 `lib/src/platform.dart`：`isOhos`，用
   `defaultTargetPlatform.name == 'ohos'` 判断。不要改成 `TargetPlatform.ohos`：
   这个枚举值只有 OHOS Flutter SDK 才有，官方 Flutter SDK（Windows / Linux /
   Android / iOS 构建）会直接编译失败。
2. `lib/src/menu.dart`：`MenuContext.instance()` 在 OHOS 上使用
   `FlutterMenuContext`，与 Android / Windows 一致；菜单内容、图标、子菜单全部由
   `super_context_menu` 的 Flutter widget 渲染。
3. `lib/src/drag.dart`：`DragContext.instance()` 在 OHOS 上使用新增的
   `FlutterDragContext`。它只提供 `DragContext` 需要的最小接口；没有 `DragTarget`
   时不会创建原生拖拽会话。若将来在 OHOS 上真正发起拖拽，会抛出
   `UnsupportedError`（而不是静默无响应）。
4. `lib/src/gesture/pointer_device_kind.dart`：OHOS 的默认指针类型是触摸，避免
   首帧误走桌面右键菜单分支。
5. `lib/src/drag_interaction/long_press_handler.dart`：`device_info_plus` 只在
   Android 上查询。它原本只用于 Android SDK <= 30 的拖拽占位图 workaround，
   OHOS 没有 `device_info_plus` 实现，不能因为一个可选查询让整条长按流程失败。

非 OHOS 平台仍然使用原生的拖拽 / 剪贴板 / 菜单实现。

## 为什么没有采用社区 OHOS 原生移植

OpenHarmony SIG 的 `fluttertpc_super_native_extensions` 有完整 OHOS 原生实现
（Rust + NAPI + ArkTS），但它面向的是**拖拽 / 剪贴板**能力，且需要额外的 Rust
OHOS target、DevEco SDK 与 cargokit 定制构建；菜单没用到。

## 跟随上游

上游发新版时，用新版本的 `lib/`、`android/`、`ios/`、`linux/`、`macos/`、
`windows/`、`rust/`、`cargokit/` 覆盖本目录，然后重做上面的 5 处改动。
