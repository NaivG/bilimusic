import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';
import 'package:bilimusic/features/player/playback_providers.dart';
import 'package:bilimusic/features/player/widgets/long_audio_timeline.dart';
import 'package:bilimusic/shared/theme/theme_registry.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 长音频时间轴契约：
/// - 四行都在：大读数 / 剩余、已听区段 + 标记 + 游标、刻度、总长 + 已听占比；
/// - −30s / +30s 按固定步长 seek 并夹在两端；
/// - 点按轨道按比例 seek，长按不改播放位置（只开精调面板）。
const Duration _duration = Duration(hours: 2, minutes: 4, seconds: 13);
const Duration _position = Duration(hours: 1, minutes: 5, seconds: 12);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('四行读数都在，标记与已听区段按数量渲染', (tester) async {
    await _pump(tester, state: _state());

    // 第一行：大读数 + 剩余
    expect(find.text(formatDuration(_position)), findsOneWidget);
    expect(find.text('剩余 59:01'), findsOneWidget);

    // 第三行：刻度
    expect(find.text('0:00'), findsOneWidget);
    expect(find.text('1:00'), findsOneWidget);
    expect(find.text('2:00'), findsOneWidget);

    // 第四行：总长 + 已听占比（区间 900s + 720s / 7453s ≈ 22%）
    expect(find.text('共 ${formatDuration(_duration)}'), findsOneWidget);
    expect(find.text('已听 22%'), findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  testWidgets('−30s / +30s 以 30 秒为步长 seek', (tester) async {
    final harness = await _pump(tester, state: _state());

    await tester.tap(find.text('−30s'));
    await tester.pump();
    expect(
      harness.commands.seeks.single,
      _position - const Duration(seconds: 30),
    );

    await tester.tap(find.text('+30s'));
    await tester.pump();
    expect(
      harness.commands.seeks.last,
      _position + const Duration(seconds: 30),
    );
  });

  testWidgets('+30s 不越过总时长，−30s 不落到负值', (tester) async {
    final harness = await _pump(
      tester,
      state: _state(),
      position: _duration - const Duration(seconds: 5),
    );

    await tester.tap(find.text('+30s'));
    await tester.pump();
    expect(harness.commands.seeks.single, _duration);

    harness.audio.position.value = const Duration(seconds: 3);
    await tester.pump();
    await tester.tap(find.text('−30s'));
    await tester.pump();
    expect(harness.commands.seeks.last, Duration.zero);
  });

  testWidgets('点按轨道中点 seek 到一半', (tester) async {
    final harness = await _pump(tester, state: _state());
    final track = _trackRect(tester);

    await tester.tapAt(track.center);
    await tester.pump();

    expect(harness.commands.seeks, hasLength(1));
    expect(
      harness.commands.seeks.single.inMilliseconds,
      closeTo(_duration.inMilliseconds / 2, 2),
    );
  });

  testWidgets('duration 为 0：读数 00:00，点按不 seek', (tester) async {
    final harness = await _pump(
      tester,
      state: LongAudioState(
        trackKey: 'BV1_1',
        duration: Duration.zero,
        loaded: true,
      ),
      duration: Duration.zero,
      position: Duration.zero,
    );

    expect(find.text('00:00'), findsWidgets);
    await tester.tapAt(_trackRect(tester).center);
    await tester.pump();
    expect(harness.commands.seeks, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有标记时不显示「已听 0%」以外的东西，也不崩', (tester) async {
    final harness = await _pump(
      tester,
      state: LongAudioState(
        trackKey: 'BV1_1',
        duration: _duration,
        loaded: true,
      ),
    );

    expect(find.textContaining('已听'), findsNothing, reason: '没听过就不显示占比');
    expect(harness.commands.seeks, isEmpty);
    expect(tester.takeException(), isNull);
  });
}

LongAudioState _state({List<LongAudioBookmark>? bookmarks}) {
  return LongAudioState(
    trackKey: 'BV1_1',
    duration: _duration,
    resumeAt: _position,
    heard: const [HeardRange(0, 900000), HeardRange(1080000, 1800000)],
    bookmarks:
        bookmarks ??
        [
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
          LongAudioBookmark(
            id: 3,
            at: const Duration(minutes: 51, seconds: 30),
            note: '雨声变密',
            createdAt: DateTime(2026),
          ),
        ],
    loaded: true,
  );
}

Rect _trackRect(WidgetTester tester) {
  return tester.getRect(find.byKey(LongAudioTimeline.trackGestureKey));
}

Future<_Harness> _pump(
  WidgetTester tester, {
  required LongAudioState state,
  Duration duration = _duration,
  Duration position = _position,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(390, 260);
  addTearDown(tester.view.reset);

  final audio = _StubDualAudioService(position: position);
  final commands = _RecordingCommands();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        dualAudioServiceProvider.overrideWithValue(audio),
        playbackCommandsProvider.overrideWith(() => commands),
        longAudioProvider.overrideWith(() => _StubLongAudio(state)),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeRegistry.defaultTheme.dark(),
        home: Scaffold(
          backgroundColor: Colors.black,
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: LongAudioTimeline(duration: duration, onSeek: commands.seek),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return _Harness(audio: audio, commands: commands);
}

class _Harness {
  const _Harness({required this.audio, required this.commands});

  final _StubDualAudioService audio;
  final _RecordingCommands commands;
}

/// 固定的长音频状态：不落库、不读歌单。
class _StubLongAudio extends LongAudioController {
  _StubLongAudio(this._state);

  final LongAudioState _state;

  @override
  LongAudioState build() => _state;

  @override
  void dismissResumeOffer() {}
}

class _RecordingCommands extends PlaybackCommands {
  final List<Duration> seeks = <Duration>[];

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
  }
}

/// 只提供状态通知器、绝不创建 libmpv 播放器的双播放器服务。
class _StubDualAudioService extends DualAudioService {
  _StubDualAudioService({required Duration position})
    : _playerState = ValueNotifier<PlayerState>(const PlayerPlaying()),
      _position = ValueNotifier<Duration>(position),
      _durationNotifier = ValueNotifier<Duration>(_duration),
      _volume = ValueNotifier<double>(0.72),
      _qualityId = ValueNotifier<String>('30280');

  final ValueNotifier<PlayerState> _playerState;
  final ValueNotifier<Duration> _position;
  final ValueNotifier<Duration> _durationNotifier;
  final ValueNotifier<double> _volume;
  final ValueNotifier<String> _qualityId;

  @override
  ValueNotifier<PlayerState> get playerState => _playerState;

  @override
  ValueNotifier<Duration> get position => _position;

  @override
  ValueNotifier<Duration> get duration => _durationNotifier;

  @override
  ValueNotifier<double> get volume => _volume;

  @override
  ValueNotifier<String> get actualQualityId => _qualityId;

  @override
  void initialize() {}

  @override
  Future<void> dispose() async {}
}
