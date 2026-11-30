import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/dart_automix.dart';
import 'package:dart_automix/src/core/loudness.dart';
import 'package:test/test.dart';

const int _sr = 48000;

/// 生成一段平面正弦（默认双声道同相），作为可预测的测试信号。
DecodedAudio _sine(
  double seconds,
  double hz, {
  double amp = 0.5,
  int channels = 2,
  int sampleRate = _sr,
}) {
  final n = (seconds * sampleRate).round();
  final data = List<Float32List>.generate(channels, (_) => Float32List(n));
  final w = 2.0 * math.pi * hz / sampleRate;
  for (var i = 0; i < n; i++) {
    final v = amp * math.sin(w * i);
    for (var c = 0; c < channels; c++) {
      data[c][i] = v;
    }
  }
  return DecodedAudio(sampleRate, data);
}

/// 归一化互相关（Pearson 口径），用于判断输出更像 A 还是更像 B。
double _correlation(Float32List x, Float32List y, int start, int count) {
  var xy = 0.0;
  var xx = 0.0;
  var yy = 0.0;
  for (var i = start; i < start + count; i++) {
    xy += x[i] * y[i];
    xx += x[i] * x[i];
    yy += y[i] * y[i];
  }
  final den = math.sqrt(xx * yy);
  return den == 0.0 ? 0.0 : xy / den;
}

void main() {
  group('renderEqTransitionSegment', () {
    test('长度 = min(a, b)，采样率与声道数保持', () {
      final a = _sine(0.3, 440, sampleRate: 44100);
      final b = _sine(0.5, 880, sampleRate: 44100);
      expect(a.frames, 13230);

      final r1 = renderEqTransitionSegment(
        aTail: a,
        bHead: b,
        mode: AutomixMode.filterSwap,
      );
      expect(r1.audio.frames, a.frames);
      expect(r1.audio.channelCount, 2);
      expect(r1.audio.sampleRate, 44100);
      expect(r1.report['sample_rate'], 44100);
      expect(r1.report['frames'], a.frames);
      expect((r1.report['duration_s'] as num).toDouble(), closeTo(0.3, 1e-6));

      // 反过来（A 长、B 短）也必须取较小值。
      final r2 = renderEqTransitionSegment(
        aTail: b,
        bHead: a,
        mode: AutomixMode.filterSwap,
      );
      expect(r2.audio.frames, a.frames);
    });

    test('filter_swap：开头 50 ms 贴 A，结尾 50 ms 贴 B', () {
      final a = _sine(2.0, 440, amp: 0.4);
      final b = _sine(2.0, 880, amp: 0.4);
      final res = renderEqTransitionSegment(
        aTail: a,
        bHead: b,
        mode: AutomixMode.filterSwap,
      );
      final out = res.audio.mono;
      final am = a.mono;
      final bm = b.mono;
      const win = 2400; // 50 ms @ 48 kHz
      final n = out.length;

      final startA = _correlation(out, am, 0, win);
      final startB = _correlation(out, bm, 0, win);
      expect(
        startA,
        greaterThan(startB),
        reason: '开头应主要是 A（corrA=$startA, corrB=$startB）',
      );
      expect(startA, greaterThan(0.8), reason: '开头与 A 的相关性 $startA');

      final endA = _correlation(out, am, n - win, win);
      final endB = _correlation(out, bm, n - win, win);
      expect(
        endB,
        greaterThan(endA),
        reason: '结尾应主要是 B（corrA=$endA, corrB=$endB）',
      );
      expect(endB, greaterThan(0.8), reason: '结尾与 B 的相关性 $endB');
    });

    test('输出无 NaN/Inf，真峰不超过 ceiling + 0.1 dB', () {
      final a = _sine(0.6, 440, amp: 0.9);
      final b = _sine(0.6, 880, amp: 0.9);
      final res = renderEqTransitionSegment(
        aTail: a,
        bHead: b,
        mode: AutomixMode.beatmatchBlend,
        ceilingDbtp: -1.0,
      );
      for (final ch in res.audio.channels) {
        for (var i = 0; i < ch.length; i++) {
          expect(ch[i].isFinite, isTrue, reason: '第 $i 个样本非有限值');
        }
      }
      final channels64 = [
        for (final ch in res.audio.channels) Float64List.fromList(ch),
      ];
      final tp = truePeakDb(channels64, _sr);
      expect(tp, lessThanOrEqualTo(-0.9), reason: '实测真峰 $tp dBTP');
      final reported = res.report['true_peak_dbtp'];
      expect(reported, isA<num>());
      expect(
        (reported as num).toDouble(),
        lessThanOrEqualTo(-0.9),
        reason: 'report 里的真峰 $reported dBTP',
      );
    });

    test('同一输入两次渲染逐样本一致（三种 mode）', () {
      final a = _sine(0.4, 330);
      final b = _sine(0.4, 550);
      for (final mode in AutomixMode.values) {
        final r1 = renderEqTransitionSegment(aTail: a, bHead: b, mode: mode);
        final r2 = renderEqTransitionSegment(aTail: a, bHead: b, mode: mode);
        expect(r1.audio.frames, r2.audio.frames);
        expect(r1.audio.channelCount, r2.audio.channelCount);
        for (var c = 0; c < r1.audio.channelCount; c++) {
          final x = r1.audio.channels[c];
          final y = r2.audio.channels[c];
          for (var i = 0; i < x.length; i++) {
            expect(x[i], y[i], reason: 'mode=${mode.json} ch=$c i=$i 两次渲染不一致');
          }
        }
      }
    });

    test('12 s / 48 kHz / 立体声渲染 < 5 s（宽松上限）', () {
      final a = _sine(12.0, 440);
      final b = _sine(12.0, 880);
      for (final mode in AutomixMode.values) {
        final sw = Stopwatch()..start();
        final res = renderEqTransitionSegment(aTail: a, bHead: b, mode: mode);
        sw.stop();
        final ms = sw.elapsedMilliseconds;
        print(
          '[eq_transition] mode=${mode.json} 12.0 s 渲染耗时 ${ms}ms'
          '（frames=${res.audio.frames}）',
        );
        expect(res.audio.frames, 12 * _sr);
        expect(
          ms,
          lessThan(5000),
          reason: 'mode=${mode.json} 12 s 渲染耗时 ${ms}ms，超过 5 s 上限',
        );
      }
    });

    test('writeDecodedWav 往返：长度/声道/采样率不变', () {
      final dir = Directory.systemTemp.createTempSync('automix_eq_wav_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final res = renderEqTransitionSegment(
        aTail: _sine(0.5, 440),
        bHead: _sine(0.5, 880, amp: 0.4),
        mode: AutomixMode.beatmatchBlend,
      );
      final path = '${dir.path}${Platform.pathSeparator}segment.wav';
      writeDecodedWav(path, res.audio);
      final back = readDecodedWav(path);
      expect(back.frames, res.audio.frames);
      expect(back.channelCount, res.audio.channelCount);
      expect(back.sampleRate, res.audio.sampleRate);
      // 32 位浮点不裁幅，往返误差只来自 float32 舍入。
      for (var c = 0; c < back.channelCount; c++) {
        for (var i = 0; i < back.frames; i++) {
          expect(
            back.channels[c][i],
            closeTo(res.audio.channels[c][i], 1e-7),
            reason: 'ch=$c i=$i 往返后波形变化',
          );
        }
      }
    });

    test('非法输入抛 ArgumentError', () {
      final mono = _sine(0.2, 440, channels: 1);
      final stereo = _sine(0.2, 440, channels: 2);
      final sr44 = _sine(0.2, 440, sampleRate: 44100);
      final three = DecodedAudio(48000, [
        Float32List(9600),
        Float32List(9600),
        Float32List(9600),
      ]);
      expect(
        () => renderEqTransitionSegment(
          aTail: const DecodedAudio(48000, []),
          bHead: stereo,
          mode: AutomixMode.crossfade,
        ),
        throwsArgumentError,
      );
      expect(
        () => renderEqTransitionSegment(
          aTail: stereo,
          bHead: sr44,
          mode: AutomixMode.crossfade,
        ),
        throwsArgumentError,
      );
      expect(
        () => renderEqTransitionSegment(
          aTail: mono,
          bHead: stereo,
          mode: AutomixMode.crossfade,
        ),
        throwsArgumentError,
      );
      expect(
        () => renderEqTransitionSegment(
          aTail: three,
          bHead: three,
          mode: AutomixMode.crossfade,
        ),
        throwsArgumentError,
      );
    });
  });
}
