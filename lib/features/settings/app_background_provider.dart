import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/features/settings/logic/app_background_store.dart';

/// 应用级背景存储。
///
/// 组合根（[main]）用真实的应用数据目录覆盖它；默认是 inert 实例。
final appBackgroundStoreProvider = Provider<AppBackgroundStore>(
  (ref) => const AppBackgroundStore.inert(),
);

/// 整个应用共享的自定义背景。
///
/// 图片存在即生效：数据库/设置里刻意没有开关，移除背景就是删除
/// `background.png`，下次设置覆盖同一个路径。
final appBackgroundProvider =
    NotifierProvider<AppBackgroundNotifier, AppBackgroundState>(
      AppBackgroundNotifier.new,
    );

@immutable
final class AppBackgroundState {
  const AppBackgroundState({this.image, this.error, this.busy = false});

  /// 已保存的图片及其亮度，没有背景时为 `null`。
  final AppBackgroundImage? image;

  /// 最近一次加载 / 保存失败的信息，不致命。
  final String? error;

  /// 正在保存 / 移除；设置卡据此禁用按钮。
  final bool busy;

  bool get hasBackground => image != null;

  /// 给 Flutter 图片组件用的图片源。
  ///
  /// 必须是按字节缓冲做 key 的 [MemoryImage]。
  MemoryImage? get picture {
    final background = image;
    return background == null ? null : MemoryImage(background.bytes);
  }
}

/// 加载、替换与移除自定义背景。
///
/// 组合根在第一帧前调用一次 [initialize]；测试保持 inert store，
/// 因此构建状态本身不会碰磁盘。
final class AppBackgroundNotifier extends Notifier<AppBackgroundState> {
  @override
  AppBackgroundState build() => const AppBackgroundState();

  Future<void> initialize() async {
    final store = ref.read(appBackgroundStoreProvider);
    if (!store.isReady) return;
    try {
      final image = await store.load();
      if (image == null) return;
      state = AppBackgroundState(image: image);
    } on Object catch (error) {
      state = AppBackgroundState(error: '$error');
    }
  }

  /// 缩放并保存 [bytes]，然后作为当前背景发布。
  ///
  /// 存储 / 格式错误会向上抛出，让调用方弹 toast；失败时保留上一张背景。
  Future<void> setBackground(Uint8List bytes) async {
    if (state.busy) return;
    final previous = state.image;
    state = AppBackgroundState(image: previous, busy: true);
    try {
      final image = await ref.read(appBackgroundStoreProvider).save(bytes);
      state = AppBackgroundState(image: image);
    } on Object catch (error) {
      state = AppBackgroundState(image: previous, error: '$error');
      rethrow;
    }
  }

  /// 删除 `background.png`，窗口退回主题底色。
  Future<void> clear() async {
    if (state.busy) return;
    final previous = state.image;
    state = AppBackgroundState(image: previous, busy: true);
    try {
      await ref.read(appBackgroundStoreProvider).clear();
      state = const AppBackgroundState();
    } on Object catch (error) {
      state = AppBackgroundState(image: previous, error: '$error');
      rethrow;
    }
  }
}
