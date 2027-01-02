import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/dart_automix.dart';
import 'package:dart_automix/src/core/audio_buffer.dart';
import 'package:dart_automix/src/render/time_stretch.dart';
import 'package:test/test.dart';

const int _sr = 48000;

DecodedAudio _sine(double seconds, double hz, {int channels = 2}) {
  final n = (seconds * _sr).round();
  final buf = Float32List(n);
  for (var i = 0; i < n; i++) {
    buf[i] = 0.4 * math.sin(2 * math.pi * hz * i / _sr);
  }
  return DecodedAudio(_sr, [
    for (var c = 0; c < channels; c++) Float32List.fromList(buf),
  ]);
}

double _zeroCrossFreq(Float64List x, int start, int count) {
  var crossings = 0;
  for (var i = start + 1; i < start + count; i++) {
    if ((x[i - 1] <= 0 && x[i] > 0) || (x[i - 1] >= 0 && x[i] < 0)) {
      crossings++;
    }
  }
  return crossings * _sr / (2.0 * count);
}

void main() {
  group('stretchWsola', () {
    test('length is exact and pitch is preserved for +5% ratio', () {
      final input = _sine(1.05, 440);
      final buf = AudioBuffer(_sr, [
        for (final ch in input.channels) Float64List.fromList(ch),
      ]);
      final target = _sr; // 1.0 s
      final out = stretchWsola(buf, target);
      expect(out.length, target);
      expect(out.nChannels, 2);
      // Middle section: no edge effects; frequency must stay 440 Hz.
      final freq = _zeroCrossFreq(out.channels[0], _sr ~/ 4, _sr ~/ 2);
      expect(freq, closeTo(440.0, 10.0));
      // Not silent and no non-finite values.
      var rms = 0.0;
      for (var i = _sr ~/ 4; i < _sr * 3 ~/ 4; i++) {
        final v = out.channels[0][i];
        expect(v.isFinite, isTrue);
        rms += v * v;
      }
      rms = math.sqrt(rms / (_sr ~/ 2));
      expect(rms, greaterThan(0.2));
    });

    test('deterministic for same input', () {
      final input = _sine(0.6, 330);
      final buf = AudioBuffer(_sr, [
        for (final ch in input.channels) Float64List.fromList(ch),
      ]);
      final a = stretchWsola(buf, (_sr * 0.575).round());
      final b = stretchWsola(buf, (_sr * 0.575).round());
      expect(a.length, b.length);
      for (var c = 0; c < 2; c++) {
        for (var i = 0; i < a.length; i++) {
          expect(a.channels[c][i], b.channels[c][i]);
        }
      }
    });
  });

  group('TempoCurve', () {
    test('native endpoints, shared beat timeline, monotone ramp', () {
      for (final (a, b) in <(double, double)>[(0.5, 0.6), (0.6, 0.5)]) {
        final curve = TempoCurve.propose(
          aPeriodSeconds: a,
          bPeriodSeconds: b,
          beats: 16,
        );
        final lengths = curve.beatPeriodsSeconds;
        expect(lengths.length, 16);
        expect(lengths.first, closeTo(a, 1e-9));
        expect(lengths.last, closeTo(b, 1e-9));
        expect(curve.stretchA.first, closeTo(1.0, 1e-9));
        expect(curve.stretchB.last, closeTo(1.0, 1e-9));
        for (var i = 0; i < 16; i++) {
          // 两条轨道共享相同的输出拍时长。
          expect(curve.stretchA[i] * a, closeTo(curve.stretchB[i] * b, 1e-9));
          if (i > 0) {
            if (a < b) {
              expect(lengths[i], greaterThanOrEqualTo(lengths[i - 1] - 1e-9));
            } else {
              expect(lengths[i], lessThanOrEqualTo(lengths[i - 1] + 1e-9));
            }
          }
        }
        expect(
          curve.durationSeconds,
          closeTo(lengths.reduce((x, y) => x + y), 1e-9),
        );
        expect(curve.aSourceSeconds, closeTo(a * 16, 1e-9));
        expect(curve.bSourceSeconds, closeTo(b * 16, 1e-9));
      }
    });

    test('low flexibility in vocal/accent beats moves tempo less', () {
      // 前半段灵活性低、后半段高：首末拍保持原生速度，且前半段的
      // 累计变速小于后半段。
      final curve = TempoCurve.propose(
        aPeriodSeconds: 60 / 100,
        bPeriodSeconds: 60 / 110,
        beats: 12,
        flexibility: <double>[
          ...List<double>.filled(6, 0.15),
          ...List<double>.filled(6, 1.0),
        ],
      );
      final steps = curve.beatPeriodsSeconds;
      expect(steps.first, closeTo(60 / 100, 1e-9));
      expect(steps.last, closeTo(60 / 110, 1e-9));
      expect(
        (steps[5] - steps[0]).abs(),
        lessThan((steps[11] - steps[6]).abs()),
      );
      for (var i = 1; i < steps.length; i++) {
        expect((steps[i] - steps[i - 1]) * (60 / 100 - 60 / 110), lessThan(0));
      }
    });

    test('mapping endpoints, per-beat interpolation, JSON roundtrip', () {
      final curve = TempoCurve.propose(
        aPeriodSeconds: 0.5,
        bPeriodSeconds: 0.6,
        beats: 8,
        flexibility: <double>[0.2, 0.3, 0.4, 1, 1, 0.5, 1, 1],
      );
      expect(curve.aSourceSecondsAt(0), 0.0);
      expect(curve.aSourceSecondsAt(curve.durationSeconds), closeTo(4.0, 1e-9));
      expect(curve.bSourceSecondsAt(0), 0.0);
      expect(curve.bSourceSecondsAt(curve.durationSeconds), closeTo(4.8, 1e-9));
      for (var k = 0; k <= curve.beats; k++) {
        final t = curve.boundariesSeconds[k];
        expect(curve.aSourceSecondsAt(t), closeTo(k * 0.5, 1e-9));
        expect(curve.bSourceSecondsAt(t), closeTo(k * 0.6, 1e-9));
      }
      // 拍内按该拍的拉伸率线性映射。
      final tMid =
          0.5 * (curve.boundariesSeconds[3] + curve.boundariesSeconds[4]);
      expect(curve.aSourceSecondsAt(tMid), closeTo(3.5 * 0.5, 1e-9));
      final round = TempoCurve.fromJson(curve.toJson());
      expect(round.beats, curve.beats);
      expect(round.durationSeconds, closeTo(curve.durationSeconds, 1e-6));
      expect(round.boundariesSeconds, hasLength(curve.beats + 1));
      expect(round.flexibility[0], closeTo(0.2, 1e-4));
      expect(round.cacheTag, curve.cacheTag);
    });

    test('invalid weights and JSON are rejected', () {
      expect(
        () => TempoCurve.propose(
          aPeriodSeconds: 0.5,
          bPeriodSeconds: 0.6,
          beats: 8,
          flexibility: <double>[0.0, ...List<double>.filled(7, 1.0)],
        ),
        throwsArgumentError,
      );
      expect(
        () => TempoCurve.propose(
          aPeriodSeconds: 0.5,
          bPeriodSeconds: 0.6,
          beats: 8,
          flexibility: List<double>.filled(4, 1.0),
        ),
        throwsArgumentError,
      );
      expect(
        () => TempoCurve.fromJson(<String, dynamic>{
          'beats': 4,
          'a_period_s': 0.5,
          'b_period_s': 0.6,
          'boundaries_s': <double>[0, 0.5, 0.4, 1.0, 1.5],
        }),
        throwsArgumentError,
      );
    });
  });

  group('mapped WSOLA', () {
    test('variable per-beat map preserves pitch and exact length', () {
      final curve = TempoCurve.propose(
        aPeriodSeconds: 0.5,
        bPeriodSeconds: 0.6,
        beats: 8,
      );
      final target = (curve.durationSeconds * _sr).round();
      final input = _sine(curve.aSourceSeconds, 440);
      final buf = AudioBuffer(_sr, [
        for (final ch in input.channels) Float64List.fromList(ch),
      ]);
      final out = stretchWsolaMapped(
        buf,
        target,
        (outFrame) => curve.aSourceSecondsAt(outFrame / _sr) * _sr,
      );
      expect(out.length, target);
      final freq = _zeroCrossFreq(out.channels[0], target ~/ 4, target ~/ 2);
      expect(freq, closeTo(440.0, 12.0));
      // Deterministic for identical inputs.
      final out2 = stretchWsolaMapped(
        buf,
        target,
        (outFrame) => curve.aSourceSecondsAt(outFrame / _sr) * _sr,
      );
      for (var i = 0; i < target; i += 97) {
        expect(out2.channels[0][i], out.channels[0][i]);
      }
    });
  });

  group('renderEqTransitionSegment stretch', () {
    test('shared tempo curve warps both A and B to the curve timeline', () {
      final curve = TempoCurve.propose(
        aPeriodSeconds: 0.5,
        bPeriodSeconds: 0.6,
        beats: 8,
      );
      final a = _sine(curve.aSourceSeconds, 440);
      final b = _sine(curve.bSourceSeconds, 880);
      final res = renderEqTransitionSegment(
        aTail: a,
        bHead: b,
        mode: AutomixMode.beatmatchBlend,
        tempoCurve: curve,
        applyLimiter: false,
      );
      final expectedFrames = (curve.durationSeconds * _sr).round();
      expect(res.audio.frames, expectedFrames);
      expect(res.audio.frames, isNot(a.frames));
      expect(res.audio.frames, isNot(b.frames));
      expect(res.report['stretched'], isTrue);
      expect(res.report['tempo_curve'], isTrue);
      expect(res.report['tempo_curve_beats'], curve.beats);
      expect(
        res.report['tempo_curve_duration_s'] as num,
        closeTo(curve.durationSeconds, 1e-3),
      );
      expect(res.report['warnings'], contains('shared_tempo_curve'));
      expect(res.report['warnings'], contains('a_time_stretched'));
      expect(res.report['warnings'], contains('b_time_stretched'));
      var rms = 0.0;
      for (final v in res.audio.channels[0]) {
        expect(v.isFinite, isTrue);
        rms += v * v;
      }
      expect(math.sqrt(rms / expectedFrames), greaterThan(0.05));
      // Deterministic.
      final again = renderEqTransitionSegment(
        aTail: a,
        bHead: b,
        mode: AutomixMode.beatmatchBlend,
        tempoCurve: curve,
        applyLimiter: false,
      );
      for (var i = 0; i < expectedFrames; i += 113) {
        expect(again.audio.channels[0][i], res.audio.channels[0][i]);
      }
    });

    test('beatmatch blend stretches A to B overlap length', () {
      final a = _sine(1.05, 440);
      final b = _sine(1.0, 880);
      final res = renderEqTransitionSegment(
        aTail: a,
        bHead: b,
        mode: AutomixMode.beatmatchBlend,
        aStretchRatio: 1.05,
        applyLimiter: false,
      );
      expect(res.audio.frames, b.frames);
      expect(res.report['stretched'], isTrue);
      expect(res.report['warnings'], contains('a_time_stretched'));
      final mono = res.audio.mono;
      expect(mono.length, b.frames);
      var rms = 0.0;
      for (var i = _sr ~/ 4; i < _sr * 3 ~/ 4; i++) {
        rms += mono[i] * mono[i];
      }
      expect(math.sqrt(rms / (_sr ~/ 2)), greaterThan(0.05));
    });

    test('non-unit ratio is ignored for crossfade; invalid ratio throws', () {
      final a = _sine(0.5, 440);
      final b = _sine(0.5, 880);
      final res = renderEqTransitionSegment(
        aTail: a,
        bHead: b,
        mode: AutomixMode.crossfade,
        aStretchRatio: 1.05,
        applyLimiter: false,
      );
      expect(res.audio.frames, a.frames);
      expect(res.report['stretched'], isFalse);
      expect(
        () => renderEqTransitionSegment(
          aTail: a,
          bHead: b,
          mode: AutomixMode.beatmatchBlend,
          aStretchRatio: 0,
        ),
        throwsArgumentError,
      );
    });
  });
}
