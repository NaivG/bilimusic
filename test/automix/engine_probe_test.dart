// 合成音频探针：不依赖 libmpv / 音频文件 / 网络，纯 Dart 生成 PCM，
// 验证 AutomixEngine 的「分析 → 规划」在可复现输入上的行为与耗时。
//
// 运行：
//   flutter test test/automix/engine_probe_test.dart
//
// 设计说明：
//   * 两首曲子都是「每拍一个 80 Hz 衰减冲击 + 持续正弦」——这是 onset/tempo
//     最容易收敛的形态，也和「120 BPM 点击 + 440 Hz 正弦」的基线一致；
//     更复杂的鼓组（反拍 hi-hat + 军鼓噪声）会被 tempogram 判成附点节奏
//     （实测 120 BPM 会被读成 80.75），不适合当验证基线；
//   * 120 BPM × 20 s 与 128 BPM × 20 s 速度差 6.7%，planner 会走
//     `beatmatch_blend`（4 小节 aggressive）而不是 `crossfade`（原 hard_cut
//     的兜底位置），因此 `mode == beatmatch_blend` + `overlapSeconds > 0`
//     是对 planner 规则的有效断言；
//   * 合成音没有真正的调性，主用例用 `wantChroma: false` 省时间；另一个
//     用例单独跑 `wantChroma: true`，只确认色度链路不崩。
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/dart_automix.dart';
import 'package:flutter_test/flutter_test.dart';

const int _sampleRate = 22050;

/// 生成一段可被 onset/tempo 检测的合成节拍音轨（22.05 kHz 单声道）。
///
/// 每拍放一个 80 Hz、800 样本的指数衰减冲击，铺一层 [toneHz] 的持续正弦。
/// 拍周期按采样点取整（与引擎内部 hop 无关），保证节拍网格严格等距。
Float32List _synthTrack({
  required double bpm,
  required double seconds,
  required double toneHz,
  double toneAmp = 0.05,
  double clickAmp = 0.6,
}) {
  final frames = (seconds * _sampleRate).round();
  final out = Float32List(frames);
  final period = (_sampleRate * 60.0 / bpm).round();

  for (var i = 0; i < frames; i++) {
    out[i] = toneAmp * math.sin(2 * math.pi * toneHz * i / _sampleRate);
  }
  for (var k = 0; k * period < frames; k++) {
    final off = k * period;
    for (var i = 0; i < 800 && off + i < frames; i++) {
      out[off + i] +=
          clickAmp *
          math.exp(-i / 200.0) *
          math.sin(2 * math.pi * 80.0 * i / _sampleRate);
    }
  }
  return out;
}

String _f(double v, [int digits = 3]) => v.toStringAsFixed(digits);

void main() {
  test('engine: 合成 120/128 BPM 两首曲子产出可用过渡计划', () {
    final rssBefore = ProcessInfo.currentRss;

    final samplesA = _synthTrack(bpm: 120, seconds: 20, toneHz: 440);
    final samplesB = _synthTrack(bpm: 128, seconds: 20, toneHz: 220);
    final audioA = DecodedAudio.mono(samplesA, _sampleRate);
    final audioB = DecodedAudio.mono(samplesB, _sampleRate);

    // 合成音没有真实调性：关掉 CQT/CENS，省一半以上分析时间。
    const engine = AutomixEngine(wantChroma: false);

    final swA = Stopwatch()..start();
    final a = engine.analyze(audioA, id: 'synth-120');
    swA.stop();

    final swB = Stopwatch()..start();
    final b = engine.analyze(audioB, id: 'synth-128');
    swB.stop();

    final swPlan = Stopwatch()..start();
    final plan = engine.plan(a, b);
    swPlan.stop();

    print('--- synthetic engine probe ---');
    print(
      '[A] ${a.id}: duration=${_f(a.durationSeconds)}s '
      'bpm=${_f(a.bpm, 2)} '
      'measured=${_f((a.raw['bpm_measured'] as num?)?.toDouble() ?? 0, 2)} '
      'key="${a.key}" camelot="${a.camelot}" '
      'lufs=${_f(a.lufs, 2)} analyze=${swA.elapsedMilliseconds}ms',
    );
    print(
      '[B] ${b.id}: duration=${_f(b.durationSeconds)}s '
      'bpm=${_f(b.bpm, 2)} '
      'measured=${_f((b.raw['bpm_measured'] as num?)?.toDouble() ?? 0, 2)} '
      'key="${b.key}" camelot="${b.camelot}" '
      'lufs=${_f(b.lufs, 2)} analyze=${swB.elapsedMilliseconds}ms',
    );
    print(
      '[plan] exit=${_f(plan.aExitSeconds)}s '
      'entry=${_f(plan.bEntrySeconds)}s '
      'overlap=${_f(plan.overlapSeconds)}s bars=${plan.bars} '
      'mode=${plan.mode.json} ratio=${_f(plan.stretchRatio)} '
      'usable=${plan.isUsable} plan=${swPlan.elapsedMilliseconds}ms',
    );
    print(
      '[plan] playerOverlap=${_f(plan.playerOverlapSeconds)}s '
      'warnings=${plan.warnings}',
    );
    print(
      '[mem] rss before=${rssBefore ~/ (1024 * 1024)}MB '
      'after=${ProcessInfo.currentRss ~/ (1024 * 1024)}MB',
    );

    // planner 的硬约束：时间点必须落在各自曲目内、重叠非负。
    expect(
      plan.isUsable,
      isTrue,
      reason: 'plan.isUsable=false, raw=${plan.toJson()}',
    );
    expect(plan.aExitSeconds, lessThan(a.durationSeconds));
    expect(plan.bEntrySeconds, lessThan(b.durationSeconds));
    expect(
      plan.mode,
      AutomixMode.beatmatchBlend,
      reason:
          '120→128 BPM 差 6.7%，应该是 beatmatch_blend，不应落到 crossfade；'
          'mode=${plan.mode.json} reasons=${plan.modeReason}',
    );
    expect(
      plan.overlapSeconds,
      greaterThan(0),
      reason: '过渡时长必须为正；mode=${plan.mode.json}',
    );

    // 合成输入的节拍是精确的，检测不应出现半/倍拍错误。
    expect(
      a.bpm,
      closeTo(120, 120 * 0.03),
      reason: 'A 的 BPM 偏差超过 3%: ${a.bpm}',
    );
    expect(
      b.bpm,
      closeTo(128, 128 * 0.03),
      reason: 'B 的 BPM 偏差超过 3%: ${b.bpm}',
    );

    // 时长来自样本数，精确到采样点。
    expect(a.durationSeconds, closeTo(20.0, 1e-6));
    expect(b.durationSeconds, closeTo(20.0, 1e-6));
  }, timeout: const Timeout(Duration(seconds: 55)));

  test('engine: wantChroma=true 链接通（合成 440 Hz 音轨）', () {
    final samples = _synthTrack(bpm: 120, seconds: 6, toneHz: 440);
    final audio = DecodedAudio.mono(samples, _sampleRate);
    const engine = AutomixEngine(); // wantChroma 默认 true

    final sw = Stopwatch()..start();
    final analysis = engine.analyze(audio, id: 'synth-chroma');
    sw.stop();

    print('--- chroma path probe ---');
    print(
      '[chroma] duration=${_f(analysis.durationSeconds)}s '
      'bpm=${_f(analysis.bpm, 2)} '
      'measured=${_f((analysis.raw['bpm_measured'] as num?)?.toDouble() ?? 0, 2)} '
      'key="${analysis.key}" '
      'camelot="${analysis.camelot}" lufs=${_f(analysis.lufs, 2)} '
      'analyze=${sw.elapsedMilliseconds}ms',
    );

    expect(analysis.durationSeconds, closeTo(6.0, 1e-6));
    expect(analysis.bpm, greaterThan(0));
    // 440 Hz 是 A4：色度链路正常时不应返回空字符串。
    expect(analysis.key, isNotEmpty);
    expect(analysis.camelot, isNotEmpty);
  }, timeout: const Timeout(Duration(seconds: 55)));
}
