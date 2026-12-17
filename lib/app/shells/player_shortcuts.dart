import 'dart:async';
import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/playback_providers.dart';

/// 桌面端全局播放快捷键响应壳。
///
/// Space 播放 / 暂停，← / → 后退 / 前进 5 秒。
///
/// 壳层始终保留一个焦点节点来接收按键。路由空闲时把焦点收回这里；输入框、
/// 焦点按钮、弹出菜单各自持有焦点时让给它们。这样 [Shortcuts] 的默认行为
/// （方向键滚动、输入框移动光标）也能正常获得按键。
class PlayerShortcuts extends ConsumerStatefulWidget {
  const PlayerShortcuts({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<PlayerShortcuts> createState() => _PlayerShortcutsState();
}

class _PlayerShortcutsState extends ConsumerState<PlayerShortcuts>
    with WidgetsBindingObserver {
  static const Duration _seekStep = Duration(seconds: 5);

  final FocusNode _focusNode = FocusNode(
    debugLabel: 'PlayerShortcuts',
    skipTraversal: true,
  );

  /// 当前路由的焦点作用域；只有它空闲时才把焦点收回到壳层。
  FocusScopeNode? _enclosingScope;

  /// 本壳层所在 FlutterView 的 id，以及原生窗口当前是否持有焦点。
  ///
  /// 原生窗口失焦时（例如托盘菜单的宿主窗口成为前台），框架会把焦点停到
  /// rootScope；禁止引擎抢焦点的守卫。
  int? _viewId;
  bool _viewHasFocus = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_ensureIdleFocus);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _viewId = View.of(context).viewId;
    _enclosingScope = FocusScope.of(context);
    // 首帧后补一次：初始的 autofocus 可能被引导层等抢占。
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureIdleFocus());
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (event.viewId != _viewId) return;
    _viewHasFocus = event.state == ViewFocusState.focused;
    if (_viewHasFocus) _ensureIdleFocus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeListener(_ensureIdleFocus);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: widget.child,
    );
  }

  /// 路由里没有具体控件持有焦点时，把焦点收回壳层。
  ///
  /// 输入框 / 焦点的按钮 / 菜单都是普通 [FocusNode]，此时让按键留在原地；
  /// 只有焦点落回路由作用域（或根作用域）时才由壳层接管。
  void _ensureIdleFocus() {
    if (!mounted || !_viewHasFocus) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;

    final primary = FocusManager.instance.primaryFocus;
    final idle =
        primary == null ||
        identical(primary, _enclosingScope) ||
        identical(primary, FocusManager.instance.rootScope);
    if (!idle || _focusNode.hasPrimaryFocus || !_focusNode.canRequestFocus) {
      return;
    }
    _focusNode.requestFocus();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.space &&
        key != LogicalKeyboardKey.arrowLeft &&
        key != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }

    // 输入框里方向键要移动光标、空格要输入，不能抢。
    if (_isEditingText) return KeyEventResult.ignored;

    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }

    final handled = key == LogicalKeyboardKey.space
        ? _togglePlayPause()
        : _seekBy(key == LogicalKeyboardKey.arrowLeft ? -_seekStep : _seekStep);
    return handled ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  bool get _isEditingText {
    final context = FocusManager.instance.primaryFocus?.context;
    return context?.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _togglePlayPause() {
    final commands = ref.read(playbackCommandsProvider.notifier);
    final state = ref.read(playerStateProvider);
    if (state is PlayerPlaying) {
      unawaited(commands.pause());
      return true;
    }
    if (state is PlayerPaused || state is PlayerCompleted) {
      unawaited(commands.resume());
      return true;
    }
    return false;
  }

  bool _seekBy(Duration delta) {
    final commands = ref.read(playbackCommandsProvider.notifier);
    final duration = commands.currentDuration;
    // 还没取到时长，说明没有可跳转的曲目。
    if (duration <= Duration.zero) return false;

    final position = commands.currentPosition;
    final target = position + delta;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (target > duration ? duration : target);
    unawaited(commands.seek(clamped));
    return true;
  }
}
