/// 公开 API（`AutomixEngine` / `DecodedAudio` / `TrackAnalysis` / `AutomixPlan`）
/// 的冒烟测试：不依赖 ffmpeg、不落盘，纯合成音频。
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/dart_automix.dart';
import 'package:test/test.dart';

/// 合成一段「有拍」的单声道音频：每拍一个衰减的 80 Hz 冲击 + 持续的
/// 220 Hz 底噪，足够让 onset / 拍网格 / 段落分析跑出稳定结果。
Float32List _clickTrack({
  required double bpm,
  required double seconds,
  int sampleRate = 22050,
  double tone = 220.0,
}) {
  final n = (seconds * sampleRate).round();
  final out = Float32List(n);
  final period = (sampleRate * 60.0 / bpm).round();
  for (var i = 0; i < n; i++) {
    out[i] = 0.05 * math.sin(2 * math.pi * tone * i / sampleRate);
  }
  for (var k = 0; k * period < n; k++) {
    final off = k * period;
    for (var i = 0; i < 800 && off + i < n; i++) {
      out[off + i] +=
          0.6 *
          math.exp(-i / 200.0) *
          math.sin(2 * math.pi * 80 * i / sampleRate);
    }
  }
  return out;
}

void main() {
  const engine = AutomixEngine(wantChroma: false);

  test('analyze 产出可 JSON 往返的 TrackAnalysis', () {
    final samples = _clickTrack(bpm: 120, seconds: 24);
    final analysis = engine.analyze(
      DecodedAudio.mono(samples, 22050),
      id: 'synth-a',
    );

    expect(analysis.id, 'synth-a');
    expect(analysis.durationSeconds, closeTo(24.0, 0.05));
    expect(analysis.bpm, greaterThan(60.0));
    expect(analysis.bpm, lessThan(200.0));
    expect(analysis.barCount, greaterThan(0));
    expect(analysis.lufs.isFinite, isTrue);

    // 缓存层会直接把这个 JSON 塞进 kv，必须能原样读回来。
    final round = TrackAnalysis.fromJson(analysis.toJson());
    expect(round.id, analysis.id);
    expect(round.bpm, analysis.bpm);
    expect(round.durationSeconds, analysis.durationSeconds);
  });

  test('plan 给出可用的过渡点（mode=auto）', () {
    final a = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 120, seconds: 60), 22050),
      id: 'a',
    );
    final b = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 122, seconds: 60, tone: 261.6), 22050),
      id: 'b',
    );
    final plan = engine.plan(a, b);

    expect(plan.isUsable, isTrue);
    expect(plan.aExitSeconds, greaterThan(0));
    expect(plan.aExitSeconds, lessThan(a.durationSeconds));
    expect(plan.bEntrySeconds, greaterThanOrEqualTo(0));
    expect(plan.bEntrySeconds, lessThan(b.durationSeconds));
    expect(plan.overlapSeconds, greaterThan(0));
    expect(plan.playerOverlapSeconds, inInclusiveRange(1.5, 12.0));
    expect(plan.stretchRatio.isFinite, isTrue);
    // 60 秒的曲子只该有几十小节，不该出现离谱的出口点
    expect(plan.aExitSeconds, greaterThan(a.durationSeconds * 0.5));
  });

  test('autoParams 把 mode/bars 交给规则', () {
    final p = AutomixEngine.autoParams();
    expect(p['mode'], 'auto');
    expect(p['bars'], isNull);
    expect(p['preset'], isA<String>());
  });

  test('fallbackLevel 解析 planner 的 "Lx" 字符串', () {
    // planner 写的是 'L0'/'L1'/'L2'/'L4'；getter 必须能解析而不是崩。
    for (final (raw, expected) in <(Object?, int)>[
      ('L0', 0),
      ('L2', 2),
      ('L4', 4),
      (3, 3),
      (null, 0),
    ]) {
      final plan = AutomixPlan(<String, dynamic>{
        'fallback': <String, dynamic>{'level': raw},
      });
      expect(plan.fallbackLevel, expected, reason: 'raw=$raw');
    }
    // 真实 plan 也要能读
    final a = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 120, seconds: 20), 22050),
      id: 'a',
    );
    final b = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 120, seconds: 20), 22050),
      id: 'b',
    );
    expect(engine.plan(a, b).fallbackLevel, isA<int>());
  });

  test('wantChroma=false 时调性显式为「未知」，planner 按中等冲突处理', () {
    final analysis = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 100, seconds: 12), 22050),
      id: 'c',
    );
    // 关键：跳过色度时绝不能报出假的 "C major"（全零 chroma 会误选模板）
    expect(analysis.key, isEmpty);
    expect(analysis.camelot, isEmpty);
    expect(analysis.raw['sections'], isA<List>());

    // 未知调性在 planner 里按距离 3 处理，而不是「完全一致」
    final a = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 120, seconds: 20), 22050),
      id: 'a',
    );
    final b = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 120, seconds: 20), 22050),
      id: 'b',
    );
    final plan = engine.plan(a, b);
    expect((plan.raw['key'] as Map)['camelot_distance'], 3);
  });

  test('非 22.05k 输入会被重采样，时长与 BPM 仍然合理', () {
    // 44.1k 立体声（走整数比多相滤波）与 48k 单声道（走线性插值）各来一发
    final left = _clickTrack(bpm: 128, seconds: 16, sampleRate: 44100);
    final right = Float32List.fromList(left);
    final stereo = engine.analyze(
      DecodedAudio(44100, [left, right]),
      id: 'stereo44k',
    );
    expect(stereo.durationSeconds, closeTo(16.0, 0.2));
    expect(stereo.bpm, inInclusiveRange(100.0, 160.0));

    final mono48k = engine.analyze(
      DecodedAudio.mono(
        _clickTrack(bpm: 128, seconds: 16, sampleRate: 48000),
        48000,
      ),
      id: 'mono48k',
    );
    expect(mono48k.durationSeconds, closeTo(16.0, 0.2));
    expect(mono48k.bpm, inInclusiveRange(100.0, 160.0));
    expect(kAnalysisSampleRate, 22050);
  });

  // 回归：readDecodedWav 曾经把样本 clamp 到 ±1。libmpv 的 `ao=pcm` 写的是
  // **未限幅**浮点，母带响度大的曲子峰值常年 +2～+4 dBFS；裁掉会把鼓点削平，
  // 起音包络变形 → 节拍网格整体错位半个拍 → 出口选点从 94% 掉到 70%。
  test('readDecodedWav 不裁幅：|x|>1 的浮点样本原样保留', () {
    final dir = Directory.systemTemp.createTempSync('automix_wav_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final path = '${dir.path}${Platform.pathSeparator}over.wav';
    final samples = <double>[0.0, 1.0, -1.0, 1.5, -1.5789, 2.0, 0.25];
    writeDecodedWav(
      path,
      DecodedAudio.mono(Float32List.fromList(samples), 22050),
    );

    final back = readDecodedWav(path);
    expect(back.sampleRate, 22050);
    expect(back.channelCount, 1);
    expect(back.frames, samples.length);
    for (var i = 0; i < samples.length; i++) {
      expect(
        back.channels[0][i],
        closeTo(samples[i], 1e-6),
        reason: '第 $i 个样本被改动了（裁幅回归）',
      );
    }
  });

  // 回归：过渡尾巴塞不进 min_exit_frac 的窗口时，旧行为是把窗口放宽到
  // 0.60x_dur（"砍掉 40% 的 A"），而不是缩短过渡。KiLLKiSS 实测就是这样
  // 从 94.5% 掉到 69.6% 的。
  test('尾巴塞不进 93% 时缩短过渡，而不是把出口放宽到 60%', () {
    // 200 s、120 BPM：0.93*dur = 186 s，8 小节过渡要 16 s，
    // 186 + 16 = 202 > 200，必然塞不下。
    final long = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 120, seconds: 200), 22050),
      id: 'long',
    );
    expect(long.durationSeconds, closeTo(200.0, 0.5));

    final plan = engine.plan(long, long);
    expect(plan.isUsable, isTrue);
    expect(
      plan.warnings.where((w) => w.startsWith('exit_relaxed_to:')),
      isEmpty,
      reason: '不应在还能缩短过渡的时候就放宽出口',
    );
    expect(
      plan.aExitSeconds,
      greaterThanOrEqualTo(long.durationSeconds * 0.93 - 1.0),
      reason: '出口被砍到了 ${plan.aExitSeconds}s',
    );
    expect(plan.bars, lessThan(8), reason: '过渡小节数应当被缩短');
    expect(plan.overlapSeconds, lessThanOrEqualTo(16.0));
  });

  test('显式指定 bars 时不被自动缩短覆盖', () {
    final long = engine.analyze(
      DecodedAudio.mono(_clickTrack(bpm: 120, seconds: 200), 22050),
      id: 'long',
    );
    final plan = engine.plan(long, long, barsOverride: 8);
    // 调用方强制 8 小节 → 出口只能放宽，但警告必须如实上报。
    // （bars 可能被 clampOverlap 依 A 的剩余长度收一点，7 是正常结果。）
    expect(plan.bars, greaterThanOrEqualTo(7));
    expect(
      plan.warnings.where((w) => w.startsWith('exit_relaxed_to:')),
      isNotEmpty,
    );
  });
}
