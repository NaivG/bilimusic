import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/app/shells/player_shortcuts.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/playback_providers.dart';

/// 播放快捷键契约：
/// - Space 在播放中暂停、暂停 / 播完后继续；
/// - ← / → 以 5 秒为步长 seek，并夹在 0 与总时长之间；
/// - 输入框或带修饰键时，按键留给控件，不触发播放控制。

const Duration _duration = Duration(minutes: 3);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Space 在播放中暂停、暂停中继续', (tester) async {
    final harness = await _pumpShortcuts(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(harness.commands.pauses, 1);
    expect(harness.commands.resumes, 0);

    harness.audio.playerState.value = const PlayerPaused();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(harness.commands.pauses, 1);
    expect(harness.commands.resumes, 1);
  });

  testWidgets('左右方向键按 5 秒步长 seek', (tester) async {
    final harness = await _pumpShortcuts(
      tester,
      position: const Duration(seconds: 30),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(harness.commands.seeks.last, const Duration(seconds: 35));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(harness.commands.seeks.last, const Duration(seconds: 30));
  });

  testWidgets('后退不会低于 0', (tester) async {
    final harness = await _pumpShortcuts(
      tester,
      position: const Duration(seconds: 2),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(harness.commands.seeks.last, Duration.zero);
  });

  testWidgets('前进不会超过总时长', (tester) async {
    final harness = await _pumpShortcuts(
      tester,
      position: _duration - const Duration(seconds: 2),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(harness.commands.seeks.last, _duration);
  });

  testWidgets('输入框持有焦点时不触发播放控制', (tester) async {
    final harness = await _pumpShortcuts(tester);

    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(
      FocusManager.instance.primaryFocus,
      isNot(isA<FocusScopeNode>()),
      reason: '输入框应持有普通焦点节点',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();

    expect(harness.commands.pauses, 0);
    expect(harness.commands.resumes, 0);
    expect(harness.commands.seeks, isEmpty);
  });

  testWidgets('带修饰键的方向键不触发 seek', (tester) async {
    final harness = await _pumpShortcuts(tester);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(harness.commands.seeks, isEmpty);
  });
}

class _Harness {
  const _Harness({required this.audio, required this.commands});

  final _StubDualAudioService audio;
  final _RecordingCommands commands;
}

Future<_Harness> _pumpShortcuts(
  WidgetTester tester, {
  Duration position = const Duration(seconds: 30),
  PlayerState state = const PlayerPlaying(),
}) async {
  final audio = _StubDualAudioService(
    state: state,
    position: position,
    duration: _duration,
  );
  final commands = _RecordingCommands(audio);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        dualAudioServiceProvider.overrideWithValue(audio),
        playbackCommandsProvider.overrideWith(() => commands),
      ],
      child: MaterialApp(
        home: PlayerShortcuts(
          child: Scaffold(
            body: Column(
              children: [
                const TextField(),
                Expanded(child: ColoredBox(color: Colors.black)),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return _Harness(audio: audio, commands: commands);
}

/// 记录播放命令的替身：不改真实状态机，也不落库。
class _RecordingCommands extends PlaybackCommands {
  _RecordingCommands(this.audio);

  final _StubDualAudioService audio;
  final List<Duration> seeks = <Duration>[];
  int pauses = 0;
  int resumes = 0;

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    audio.position.value = position;
  }

  @override
  Future<void> pause() async {
    pauses++;
  }

  @override
  Future<void> resume() async {
    resumes++;
  }
}

/// 只提供状态通知器、绝不创建 libmpv 播放器的双播放器服务。
class _StubDualAudioService extends DualAudioService {
  _StubDualAudioService({
    required PlayerState state,
    required Duration position,
    required Duration duration,
  }) : _playerState = ValueNotifier<PlayerState>(state),
       _position = ValueNotifier<Duration>(position),
       _durationNotifier = ValueNotifier<Duration>(duration);

  final ValueNotifier<PlayerState> _playerState;
  final ValueNotifier<Duration> _position;
  final ValueNotifier<Duration> _durationNotifier;

  @override
  ValueNotifier<PlayerState> get playerState => _playerState;

  @override
  ValueNotifier<Duration> get position => _position;

  @override
  ValueNotifier<Duration> get duration => _durationNotifier;

  @override
  Duration get currentPosition => _position.value;

  @override
  Duration get currentDuration => _durationNotifier.value;
}
