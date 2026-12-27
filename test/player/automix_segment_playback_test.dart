// AutoMix 片段播放链路的集成测试：真实 libmpv、真实第三播放器、真实时间轴。
// 覆盖的内容（`DualAudioService` 内部）：
//   1. 第三播放器惰性创建 + 片段 WAV 装载（isSegmentReady）；
//   2. executeAutomixSegment：片段静音预卷/对齐 → A 淡出 → 片段播放 →
//      B 静音预卷/对齐 → 交接（不出现「三路都没声」的窗口）；
//   3. 交接后的角色交换 / active URL / position / duration / 播放态；
//   4. 片段与 standby 的清理状态。
//
// 不覆盖：Coordinator 的 cue 触发与 UI（那是纯编排，靠单元/日志核对）。
//
// 运行（Windows）：
//   flutter test test/player/automix_segment_playback_test.dart
//
// 依赖 libmpv 动态库：位置由 `test/automix/automix_test_env.dart` 解析
// （环境变量 BILIMUSIC_LIBMPV，否则查 `flutter build windows` 的产出目录）。
// 非 Windows / 找不到动态库时整组 skip。测试把音量 mock 成 0，不会出声。
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/dart_automix.dart' as automix;
import 'package:flutter_test/flutter_test.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/features/player/logic/dual_audio_service.dart';
import 'package:bilimusic/features/player/models/player_state.dart';

import '../automix/automix_test_env.dart';

final String _libmpv = automixLibmpv!;

/// 生成一段 float32 / 48 kHz / 立体声正弦 WAV。
String _writeToneWav(
  String dir,
  String name,
  double seconds,
  double freq, {
  double amplitude = 0.25,
}) {
  const sr = 48000;
  final frames = (seconds * sr).round();
  final left = Float32List(frames);
  final right = Float32List(frames);
  for (var i = 0; i < frames; i++) {
    final v = amplitude * math.sin(2 * math.pi * freq * i / sr);
    left[i] = v;
    right[i] = v;
  }
  final path = '$dir${Platform.pathSeparator}$name.wav';
  automix.writeDecodedWav(path, automix.DecodedAudio(sr, [left, right]));
  return path;
}

Future<bool> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 20),
  Duration step = const Duration(milliseconds: 100),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return true;
    await Future<void>.delayed(step);
  }
  return predicate();
}

/// 测试环境没有真实音频设备：把 AO 换成 null，mpv 的播放时钟才会真实
/// 前进。交接的「等新声源真的在走」门在真机上认 `playing`/位置前进，这里
/// 用 null AO 提供同样的可观测信号，才能覆盖预卷/对齐路径。
Future<void> _useNullAudioOutput(PlayerStateInfo info) async {
  await info.player.setRawProperty('ao', 'null');
}

void main() {
  final skipReason = automixPrerequisitesReason(needFfmpeg: false);
  if (skipReason != null) {
    test('AutoMix 片段播放链路（需要 libmpv 动态库）', () {}, skip: skipReason);
    return;
  }

  late Directory tempDir;
  late String currentWav;
  late String nextWav;
  late String segmentWav;

  setUpAll(() {
    MpvAudioKit.ensureInitialized(libmpv: _libmpv, hotRestartCleanup: false);
    tempDir = Directory.systemTemp.createTempSync('automix_segment_play_');
    currentWav = _writeToneWav(tempDir.path, 'current', 20, 220);
    nextWav = _writeToneWav(tempDir.path, 'next', 20, 330);
    segmentWav = _writeToneWav(tempDir.path, 'segment', 3, 440);
  });

  tearDownAll(() {
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {
      // 清理失败不影响结论。
    }
  });

  test('片段装载 → A 淡出 → 片段播放 → 交接给下一首', () async {
    SharedPreferences.setMockInitialValues({'player_volume': 0.0});
    final service = DualAudioService();
    service.initialize();
    addTearDown(service.dispose);
    await service.setVolume(0);
    await _useNullAudioOutput(service.activePlayerInfo);
    await _useNullAudioOutput(service.standbyPlayerInfo);

    // A：当前曲。
    await service.playActive(currentWav);
    expect(
      await _waitFor(() => service.currentDuration.inMilliseconds > 0),
      isTrue,
      reason: '当前曲未装载（duration 一直为 0）',
    );
    expect(await _waitFor(() => service.isPlaying), isTrue);

    // B：预载下一首，入口 4 s。
    await service.preloadToStandby(nextWav);
    expect(
      await _waitFor(() => service.isStandbyReady),
      isTrue,
      reason: '待命播放器未就绪',
    );
    service.setStandbyStart(const Duration(seconds: 4));

    // 第三播放器 + 3 s 片段。
    expect(await service.ensureSegmentPlayer(), isTrue);
    await _useNullAudioOutput(service.segmentPlayerInfo!);
    await service.preloadSegment(segmentWav);
    expect(service.isSegmentReady, isTrue, reason: '片段未就绪');
    expect(service.hasSegmentPlayer, isTrue);

    // 把「当前曲的出口」定在触发瞬间：真实链路里 execute 就是在 A 播到
    // cue.exit 时被调用的，这样片段对齐目标≈0，过渡会完整播完 overlap。
    final exitAt = service.currentPosition;
    final sw = Stopwatch()..start();
    final pending = service.executeAutomixSegment(
      overlapMs: 3000,
      exitAt: exitAt,
      continueAt: const Duration(seconds: 7),
    );

    expect(
      service.currentAudioUrl,
      nextWav,
      reason: 'swapPlayer 应立即把 active 切到下一首',
    );
    expect(
      service.currentDuration.inMilliseconds,
      greaterThan(19000),
      reason: '过渡期间时长读数应已是下一首的时长',
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(service.currentAudioUrl, nextWav, reason: '过渡中 active 仍是下一首');
    expect(
      service.currentPosition.inMilliseconds,
      greaterThan(3000),
      reason: '过渡中位置读数落在下一首入口之后的同一时间轴上',
    );
    final ok = await pending;
    sw.stop();
    print(
      '[segment-playback] ok=$ok elapsed=${sw.elapsedMilliseconds}ms '
      'url=${service.currentAudioUrl} pos=${service.currentPosition} '
      'dur=${service.currentDuration} playing=${service.isPlaying}',
    );

    expect(ok, isTrue, reason: '片段过渡未完成（看上方 [DualAudioService] 日志）');
    // 交接是真实时间轴：120 ms 淡出 + 约 2.75 s 片段 + 250 ms 交接。
    expect(
      sw.elapsedMilliseconds,
      greaterThan(2500),
      reason: '过渡耗时应接近片段时长，说明片段是真的在播而不是空转',
    );
    expect(service.currentAudioUrl, nextWav, reason: '角色交换后 active 应是下一首');
    expect(service.isPlaying, isTrue);
    expect(
      service.currentPosition.inMilliseconds,
      greaterThanOrEqualTo(6500),
      reason: 'B 应从 continueAt 附近继续，而不是从 0 开始',
    );
    expect(service.currentDuration.inMilliseconds, greaterThan(19000));
    expect(service.playerState.value, isA<PlayerPlaying>());
    // 片段与 standby 都已收起。
    expect(service.isSegmentReady, isFalse);
    expect(service.isStandbyReady, isFalse);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('未调用 preloadSegment 时不创建第三播放器（契约 §0 惰性创建）', () async {
    SharedPreferences.setMockInitialValues({'player_volume': 0.0});
    final service = DualAudioService();
    service.initialize();
    addTearDown(service.dispose);
    await service.setVolume(0);

    // 只初始化 A/B，不碰片段接口：第三播放器必须不存在。
    expect(service.hasSegmentPlayer, isFalse);
    expect(service.isSegmentReady, isFalse);
    // 主动 discard 也不能顺手创建。
    await service.discardSegment();
    expect(service.hasSegmentPlayer, isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('片段期间暂停：完成交接并停在接续点，恢复后继续下一首', () async {
    SharedPreferences.setMockInitialValues({'player_volume': 0.0});
    final service = DualAudioService();
    service.initialize();
    addTearDown(service.dispose);
    await service.setVolume(0);
    await _useNullAudioOutput(service.activePlayerInfo);
    await _useNullAudioOutput(service.standbyPlayerInfo);

    await service.playActive(currentWav);
    expect(
      await _waitFor(() => service.currentDuration.inMilliseconds > 0),
      isTrue,
    );
    await service.preloadToStandby(nextWav);
    expect(await _waitFor(() => service.isStandbyReady), isTrue);
    service.setStandbyStart(const Duration(seconds: 4));

    expect(await service.ensureSegmentPlayer(), isTrue);
    await _useNullAudioOutput(service.segmentPlayerInfo!);
    await service.preloadSegment(segmentWav);
    expect(service.isSegmentReady, isTrue);

    // 不 await：过渡播放中按暂停。出口取触发瞬间的 A 位置（同真实链路）。
    final exitAt = service.currentPosition;
    final pending = service.executeAutomixSegment(
      overlapMs: 3000,
      exitAt: exitAt,
      continueAt: const Duration(seconds: 7),
    );
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await service.pause();
    expect(service.playerState.value, isA<PlayerPaused>());
    expect(service.currentAudioUrl, nextWav, reason: '暂停应完成交接，active 换成下一首');
    expect(
      service.currentPosition.inMilliseconds,
      greaterThanOrEqualTo(7000),
      reason: '暂停应停在接续点',
    );

    final ok = await pending;
    print(
      '[segment-pause] ok=$ok state=${service.playerState.value} '
      'pos=${service.currentPosition} url=${service.currentAudioUrl}',
    );

    await service.resume();
    expect(service.isPlaying, isTrue);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
