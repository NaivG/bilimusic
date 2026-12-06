import 'dart:math' as math;
import 'dart:typed_data';

import 'package:test/test.dart';

import 'package:dart_automix/src/analysis/analyze.dart';
import 'package:dart_automix/src/analysis/features.dart';
import 'package:dart_automix/src/analysis/mathx.dart';
import 'package:dart_automix/src/analysis/onset.dart';
import 'package:dart_automix/src/analysis/tempo.dart';
import 'package:dart_automix/src/align/period.dart';
import 'package:dart_automix/src/chroma/chroma.dart';
import 'package:dart_automix/src/core/audio_buffer.dart';
import 'package:dart_automix/src/core/dsp_math.dart';

Float64List _f64(List<double> xs) => Float64List.fromList(xs);

void main() {
  group('refineBeats (parabolic sub-frame interpolation)', () {
    test('recovers the parabola vertex inside +-0.5 frame', () {
      final env = Float64List(21);
      env[10] = 1.0;
      env[11] = 3.0;
      env[12] = 2.0;
      // denom = 1 - 6 + 2 = -3; offs = 0.5*(1-2)/(-3) = 1/6
      final out = refineBeats(env, [11], 1000, hop: 100);
      expect(out[0], closeTo((11 + 1.0 / 6.0) * 0.1, 1e-12));
    });

    test('clips the offset to +-0.5 frame and zeroes edge frames', () {
      final env = Float64List(8);
      env[2] = 100.0;
      env[3] = 1.0;
      env[4] = 0.0;
      final out = refineBeats(env, [3, 0, 7], 1000, hop: 1);
      // denom = 100 - 2 + 0 = 98; 0.5*(100-0)/98 = 0.51 -> clamped to +0.5
      expect(out[0], closeTo(3.5 * 1.0 / 1000.0, 1e-12));
      // edge frames keep zero offset
      expect(out[1], 0.0);
      expect(out[2], closeTo(7.0 / 1000.0, 1e-12));
    });
  });

  group('regularizeBeats', () {
    test('fits a jittered constant grid and reports the period', () {
      final rng = math.Random(7);
      final beats = Float64List(80);
      const t0 = 0.123;
      const p = 0.5;
      for (var i = 0; i < beats.length; i++) {
        beats[i] = t0 + p * i + (rng.nextDouble() - 0.5) * 0.004;
      }
      final r = regularizeBeats(beats, 0.49);
      expect(r['regularized'], isTrue);
      expect(r['period_s'] as double, closeTo(p, 1e-4));
      expect(r['t0'] as double, closeTo(t0, 1e-3));
      expect(r['reason'], isNull);
    });

    test('bails out with too_few_beats', () {
      final r = regularizeBeats(_f64([0.0, 0.5, 1.0]), 0.5);
      expect(r['regularized'], isFalse);
      expect(r['reason'], 'too_few_beats');
      expect(r['period_s'], 0.5);
    });

    test('rejects grids whose period deviates too much', () {
      final beats = Float64List(40);
      for (var i = 0; i < beats.length; i++) {
        beats[i] = 0.7 * i; // 40% longer than the hint
      }
      final r = regularizeBeats(beats, 0.5);
      expect(r['regularized'], isFalse);
      expect(r['reason'], 'residual_too_large');
    });
  });

  group('median filters', () {
    test('medianFilter1d matches scipy mode=nearest', () {
      final out = medianFilter1d(_f64([1, 5, 2, 8, 3]), 3);
      expect(out, _f64([1, 2, 5, 3, 3]));
    });

    test(
      'smoothSeries forces an odd kernel and passes short input through',
      () {
        final x = _f64([0, 0, 0, 10, 0, 0, 0]);
        expect(smoothSeries(x, 3), _f64([0, 0, 0, 0, 0, 0, 0]));
        final short = _f64([1, 2]);
        expect(smoothSeries(short, 9), _f64([1, 2]));
      },
    );
  });

  group('sectionsFromBars', () {
    test('finds novelty cuts at bar energy steps', () {
      final bars = <double>[for (var i = 0; i < 24; i++) i * 2.0];
      final barFull = Float64List(24);
      for (var i = 0; i < 24; i++) {
        // two loud blocks separated by quiet ones so log-RMS has clear steps
        barFull[i] = (i >= 6 && i < 12) || (i >= 18) ? 10.0 : 1.0;
      }
      final sections = sectionsFromBars(bars, barFull);
      expect(sections, isNotEmpty);
      for (final s in sections) {
        expect(s['time_s'], isA<double>());
        expect(s['strength'], isA<double>());
        expect(s['strength'] as double, inInclusiveRange(0.0, 1.0));
      }
      // strictly increasing times
      for (var i = 1; i < sections.length; i++) {
        expect(
          sections[i]['time_s'] as double,
          greaterThan(sections[i - 1]['time_s'] as double),
        );
      }
    });

    test('returns nothing for a short or flat bar series', () {
      expect(sectionsFromBars([0, 1, 2], _f64([1, 1, 1])), isEmpty);
      expect(
        sectionsFromBars([
          for (var i = 0; i < 20; i++) i.toDouble(),
        ], Float64List(20)..fillRange(0, 20, 5.0)),
        isEmpty,
      );
    });
  });

  group('downbeatPhase', () {
    test('picks the phase with the largest mean strength', () {
      final strength = Float64List(16);
      for (var p = 0; p < 16; p++) {
        strength[p] = p % 4 == 2 ? 1.0 : 0.1;
      }
      final r = downbeatPhase(strength);
      expect(r['bar_phase'], 2);
      expect(r['downbeat_conf'] as double, closeTo(1.0, 1e-9));
      expect((r['scores'] as List).cast<double>()[2], greaterThan(0.9));
    });

    test('uniform strength gives a low confidence', () {
      final strength = Float64List(16)..fillRange(0, 16, 0.5);
      final r = downbeatPhase(strength);
      expect(r['downbeat_conf'] as double, closeTo(0.0, 1e-9));
    });
  });

  group('normalize01', () {
    test('percentile 5/95 clip', () {
      final out = normalize01(_f64([0, 1, 2, 3, 4]));
      final lo = percentileOf(_f64([0, 1, 2, 3, 4]), 5);
      final hi = percentileOf(_f64([0, 1, 2, 3, 4]), 95);
      expect(lo, closeTo(0.2, 1e-12));
      expect(hi, closeTo(3.8, 1e-12));
      expect(out[0], 0.0);
      expect(out[4], 1.0);
      expect(out[2], closeTo(0.5, 1e-12));
    });
  });

  group('beatFeatures', () {
    test('interval means and +-radius peaks', () {
      final env = _f64([for (var i = 1; i <= 10; i++) i.toDouble()]);
      final feats = beatFeatures(
        {'env': env},
        _f64([0.0, 5.0]),
        1,
        hop: 1,
        period: 5.0,
      );
      // last interval is clamped to n-1 = 9 -> mean(env[5:9]) = 7.5
      expect((feats['env'] as Float64List), _f64([3.0, 7.5]));
      expect((feats['env_peak'] as Float64List), _f64([3.0, 8.0]));
      expect((feats['frame_idx'] as Int32List), _f64([0, 5]));
      expect((feats['frame_idx_next'] as Int32List), _f64([5, 9]));
    });
  });

  group('intro / outro', () {
    test('intro_end needs 8 consecutive active low beats', () {
      final beats = _f64([for (var i = 0; i < 12; i++) i * 0.5]);
      final low = _f64([10, 10, 10, 10, 10, 10, 10, 10, 10, 1, 1, 1]);
      expect(estimateIntroEnd(beats, low, 10.0), 0.0);
      final low2 = _f64([1, 1, 10, 10, 10, 10, 10, 10, 10, 10, 1, 1]);
      expect(estimateIntroEnd(beats, low2, 10.0), 1.0);
      expect(estimateIntroEnd(Float64List(0), low2, 10.0), 0.0);
    });

    test('outro_start handles short beat lists and trailing decay', () {
      expect(
        estimateOutroStart(_f64([0.0, 1.0]), Float64List(4), 100.0, 1.0),
        closeTo(85.0, 1e-9),
      );
      final beats = _f64([for (var i = 0; i < 20; i++) i.toDouble()]);
      final full = Float64List(20)..fillRange(0, 20, 10.0);
      for (var i = 15; i < 20; i++) {
        full[i] = 0.1;
      }
      // last index not below 0.72*median is index 14 -> start = beat[15]
      expect(estimateOutroStart(beats, full, 25.0, 10.0), 15.0);
    });
  });

  group('beat grid helpers', () {
    test('beatPeriod uses the median of plausible intervals', () {
      expect(beatPeriod(_f64([0.0, 0.5, 1.0, 1.5])), closeTo(0.5, 1e-12));
      expect(beatPeriod(_f64([0.0])), 0.5);
    });

    test('extrapolateBeats extends both ends to [0, duration]', () {
      final out = extrapolateBeats(_f64([1.0, 1.5, 2.0]), 3.0, 0.5);
      expect(out, _f64([0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0]));
      expect(extrapolateBeats(Float64List(0), 3.0, 0.5), isEmpty);
    });

    test('periodByAc finds a synthetic period to sub-percent accuracy', () {
      const dt = 512 / 22050.0;
      const periodFrames = 43;
      final env = Float64List(2000);
      for (var i = periodFrames; i < env.length; i += periodFrames) {
        env[i] = 1.0;
        if (i + 1 < env.length) env[i + 1] = 0.4;
      }
      final r = periodByAc(env, dt, periodFrames * dt, span: 0.15);
      expect(r['ok'], isTrue);
      expect(
        r['period_s'] as double,
        closeTo(periodFrames * dt, periodFrames * dt * 0.005),
      );
      expect(r['ac'] as double, greaterThan(0.5));
    });

    test('robustPeriod aggregates windows and flags consistency', () {
      const dt = 512 / 22050.0;
      const periodFrames = 43;
      final env = Float64List(4000);
      for (var i = periodFrames; i < env.length; i += periodFrames) {
        env[i] = 1.0;
      }
      final r = robustPeriod(env, 22050, 512, periodFrames * dt);
      expect(r['ok'], isTrue);
      expect(r['period_s'] as double, closeTo(periodFrames * dt, 0.002));
      expect(r['n_windows'] as int, greaterThan(1));
      expect(r['spread'] as double, lessThan(0.03));
    });

    test('measureLocalPeriod runs on stereo 48k and returns the comb', () {
      const sr = 48000;
      const p = 0.5; // 120 BPM
      const n = sr * 6;
      final left = Float64List(n);
      final right = Float64List(n);
      // 60 Hz bursts every beat so the 30-120 Hz band has energy
      final burst = Float64List((0.05 * sr).round());
      for (var i = 0; i < burst.length; i++) {
        burst[i] =
            math.sin(2 * math.pi * 60 * i / sr) * math.exp(-i / (0.01 * sr));
      }
      for (var b = 0; b * p * sr < n - burst.length; b++) {
        final off = (b * p * sr).round();
        for (var i = 0; i < burst.length; i++) {
          left[off + i] += burst[i];
          right[off + i] += burst[i];
        }
      }
      final r = measureLocalPeriod(
        [left, right],
        sr,
        3.0,
        halfWindowS: 3.0,
        pHint: 0.5,
        pSpan: 0.10,
      );
      expect(r['period_s'] as double, closeTo(p, 0.02));
      expect(r['bpm'] as double, closeTo(120.0, 5.0));
      expect(r['n_beats'] as int, greaterThan(3));
    });
  });

  group('onset features', () {
    test('mel dB / band energies on a pure tone', () {
      const sr = 22050;
      final y = Float64List(sr);
      for (var i = 0; i < y.length; i++) {
        y[i] = 0.5 * math.sin(2 * math.pi * 100 * i / sr); // 100 Hz -> low band
      }
      final f = computeOnsetFeatures(y, sr);
      expect(f.env.length, 1 + y.length ~/ 512);
      expect(f.bands['low']!.length, f.env.length);
      // rising edge at the signal start then a steady tail
      final lowMean = meanOfList([
        for (var i = 10; i < f.bands['low']!.length ~/ 2; i++)
          f.bands['low']![i],
      ]);
      final highMean = meanOfList([
        for (var i = 10; i < f.bands['high']!.length ~/ 2; i++)
          f.bands['high']![i],
      ]);
      expect(lowMean, greaterThan(100 * highMean));
      expect(f.bands['full']![10], greaterThan(0.0));
    });
  });

  group('analyzePcm (no ffmpeg)', () {
    test('runs the full pipeline with an injected chroma stub', () {
      const sr = 22050;
      const dur = 5.0;
      final n = (sr * dur).round();
      final mono = Float64List(n);
      // 120 BPM kick-ish clicks
      final period = (sr * 0.5).round();
      for (var k = 0; k * period < n; k++) {
        final off = k * period;
        for (var i = 0; i < 400 && off + i < n; i++) {
          mono[off + i] +=
              0.6 * math.exp(-i / 120.0) * math.sin(2 * math.pi * 80 * i / sr);
        }
      }
      final stereo = AudioBuffer.stereo(
        Float64List.fromList(mono),
        Float64List.fromList(mono),
        sr,
      );
      expect(stereo.sampleRate, sr); // 立体声路径已裁掉，仅保留构造自检

      ChromaFeatures fakeChroma(Float64List y, int rate, {required int hop}) {
        final t = 1 + y.length ~/ hop;
        final chroma = List<Float64List>.generate(
          12,
          (_) => Float64List(t)..fillRange(0, t, 1.0 / 12.0),
        );
        return ChromaFeatures(
          chroma: chroma,
          novelty: Float64List(t),
          hop: hop,
        );
      }

      final out = analyzePcm(
        AudioBuffer.mono(mono, sr),
        chromaFn: fakeChroma,
        path: 'synthetic.wav',
        sha1: 'deadbeef',
      );

      expect(out['version'], '2.0');
      expect(out['engine_version'], '2.1.0-dart2');
      expect(out['duration_s'] as double, closeTo(dur, 1e-3));
      expect(out['bpm'] as double, greaterThan(60.0));
      expect(out['beat_period_s'] as double, greaterThan(0.2));
      expect(out['bar_phase'], inInclusiveRange(0, 3));
      expect((out['beats_s'] as List), isNotEmpty);
      expect((out['downbeats_s'] as List), isNotEmpty);
      expect((out['downbeats_2beat_s'] as List), isNotEmpty);
      expect(out['key'], isA<String>());
      expect(out['camelot'], isA<String>());
      expect((out['lufs'] as double).isFinite, isTrue);
      final grid = out['beat_grid'] as Map<String, dynamic>;
      expect(grid['type'], 'constant');
      expect(grid['ac_ok'], isA<bool>());
      final energy = out['energy'] as Map<String, dynamic>;
      for (final k in const [
        'rms_median',
        'low_median',
        'mid_median',
        'high_median',
        'full_median',
        'beat_hit_ratio',
        'intro_end_s',
        'outro_start_s',
        'bar_low',
        'bar_rms',
        'bar_mid',
        'bar_high',
        'bar_on',
      ]) {
        expect(energy.containsKey(k), isTrue, reason: 'energy.$k');
      }
      final meta = out['meta'] as Map<String, dynamic>;
      expect(meta['sample_rate_analysis'], sr);
      expect(meta['hop_length'], 512);
      expect(meta['n_fft'], 2048);
      expect(meta['n_beats'], (out['beats_s'] as List).length);
      expect(meta['cache_hit'], isFalse);
      expect(out['sections'], isA<List>());
      expect(out['path'], 'synthetic.wav');
      expect(out['sha1'], 'deadbeef');
    });
  });

  group('float32 helpers', () {
    test('rintHalfEven matches np.rint', () {
      expect(rintHalfEven(0.5), 0);
      expect(rintHalfEven(1.5), 2);
      expect(rintHalfEven(2.5), 2);
      expect(rintHalfEven(-0.5), 0);
      expect(rintHalfEven(19.4), 19);
    });
  });
}
