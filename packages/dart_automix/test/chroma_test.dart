/// Unit tests for the chroma / CQT / key port.
///
///   cd packages/dart_automix && dart test test/chroma_test.dart
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/src/chroma/chroma.dart';
import 'package:dart_automix/src/chroma/cqt.dart';
import 'package:dart_automix/src/core/dsp_math.dart';
import 'package:test/test.dart';

/// A synthetic mono signal: sum of sine partials.
Float64List _tones(int sr, double seconds, List<(double, double)> partials) {
  final n = (sr * seconds).round();
  final y = Float64List(n);
  for (var i = 0; i < n; i++) {
    final t = i / sr;
    var v = 0.0;
    for (final (freq, amp) in partials) {
      v += amp * math.sin(2 * math.pi * freq * t);
    }
    y[i] = v;
  }
  return y;
}

void main() {
  group('key templates', () {
    test('C major template is the KK major profile', () {
      final p = keyProfileOf(0, 'major');
      expect(p.sublist(0, 12), kkMajor);
      expect(keyProfileOf(0, 'minor').sublist(0, 12), kkMinor);
    });

    test('np.roll semantics: p[i] = base[(i - tonic) mod 12]', () {
      final d = keyProfileOf(2, 'major');
      for (var i = 0; i < 12; i++) {
        expect(d[i], kkMajor[((i - 2) % 12 + 12) % 12], reason: 'i=$i');
      }
      expect(d[0], kkMajor[10]);
      expect(d[2], kkMajor[0]);
      final a = keyProfileOf(9, 'minor');
      expect(a[9], kkMinor[0]);
      expect(a[0], kkMinor[3]);
    });

    test('negative / out-of-range tonics wrap', () {
      expect(keyProfileOf(-10, 'major'), keyProfileOf(2, 'major'));
      expect(keyProfileOf(14, 'minor'), keyProfileOf(2, 'minor'));
    });
  });

  group('camelot / names / relative key', () {
    test('engine camelot table', () {
      expect(camelotOf(2, 'major'), '10B'); // D major
      expect(camelotOf(11, 'minor'), '10A'); // B minor
      expect(camelotOf(0, 'major'), '8B'); // C major
      expect(camelotOf(9, 'minor'), '8A'); // A minor
      expect(camelotOf(4, 'major'), '12B'); // E major
      expect(camelotOf(6, 'major'), '2B'); // F# major
      expect(camelotOf(3, 'major'), '5B'); // D# major
      expect(camelotOf(6, 'minor'), '11A'); // F# minor
    });

    test('key names', () {
      expect(keyName(2, 'major'), 'D major');
      expect(keyName(11, 'minor'), 'B minor');
      expect(keyName(0, 'major'), 'C major');
      expect(keyName(6, 'major'), 'F# major');
      expect(keyName(10, 'minor'), 'A# minor');
    });

    test('relative key follows the engine (-3 / +3 semitones)', () {
      final rel = relativeKey(2, 'major');
      expect(rel['key'], 'B minor');
      expect(rel['camelot'], '10A');
      expect(rel['tonic_pc'], 11);
      expect(rel['mode'], 'minor');
      final rel2 = relativeKey(9, 'minor');
      expect(rel2['key'], 'C major');
      expect(rel2['camelot'], '8B');
      expect(rel2['tonic_pc'], 0);
      expect(rel2['mode'], 'major');
      expect(relativeKey(0, 'major')['tonic_pc'], 9);
    });
  });

  group('analysis hop', () {
    test('22.05 kHz uses Python round() half-to-even => 5512', () {
      expect(chromaHopFor(22050), 5512); // 0.25*22050 = 5512.5 -> 5512
      expect(chromaHopFor(48000), 12000);
      expect(chromaHopFor(8000), 2048); // 2000 < HOP*4
      expect(chromaHopFor(44100), 11025); // 11025 (odd -> no octave halving)
    });
  });

  group('CENS post-processing', () {
    test('L1 -> strict quantization -> L2 (identical columns)', () {
      // Column sums to exactly 1.0, so L1-normalization is the identity.
      // Strict `>` thresholds [0.4, 0.2, 0.1, 0.05]:
      //   0.50 -> 4*0.25 = 1.00
      //   0.25 -> 3*0.25 = 0.75   (not > 0.4)
      //   0.15 -> 2*0.25 = 0.50   (not > 0.2)
      //   0.05 -> 0               (strictly greater than 0.05 required)
      final raw = List<Float64List>.generate(12, (_) => Float64List(3));
      const colVals = [0.5, 0.25, 0.15, 0.05, 0.05];
      for (var c = 0; c < colVals.length; c++) {
        for (var t = 0; t < 3; t++) {
          raw[c][t] = colVals[c];
        }
      }
      final cens = censFromChroma(raw);
      final q = [1.0, 0.75, 0.5, 0.0, 0.0];
      var norm = 0.0;
      for (final v in q) {
        norm += v * v;
      }
      norm = math.sqrt(norm);
      for (var c = 0; c < colVals.length; c++) {
        expect(cens[c][1], closeTo(q[c] / norm, 1e-12), reason: 'c=$c');
      }
      for (var c = colVals.length; c < 12; c++) {
        expect(cens[c][1], 0.0);
      }
      // All frames hold the same column => identical CENS columns.
      for (var t = 1; t < 3; t++) {
        for (var c = 0; c < 12; c++) {
          expect(cens[c][t], closeTo(cens[c][0], 1e-12));
        }
      }
    });

    test('silence stays silent', () {
      final raw = List<Float64List>.generate(12, (_) => Float64List(5));
      final cens = censFromChroma(raw);
      for (var c = 0; c < 12; c++) {
        for (var t = 0; t < 5; t++) {
          expect(cens[c][t], 0.0);
        }
      }
    });

    test('temporal smoothing is a centred symmetric 43-tap Hann', () {
      // Step change at frame 40: pitch class 0 before, pitch class 1 after.
      // A centred 43-tap kernel reaches +/-21 frames, so frames <= 18 must be
      // untouched, frames >= 61 must be fully switched, and the transition
      // must be monotone across exactly that span.
      const frames = 80;
      final raw = List<Float64List>.generate(12, (_) => Float64List(frames));
      for (var t = 0; t < frames; t++) {
        raw[0][t] = t < 40 ? 1.0 : 0.0;
        raw[1][t] = t < 40 ? 0.0 : 1.0;
      }
      final cens = censFromChroma(raw);
      for (var t = 0; t <= 18; t++) {
        expect(cens[0][t], closeTo(1.0, 1e-12), reason: 't=$t');
        expect(cens[1][t], closeTo(0.0, 1e-12), reason: 't=$t');
      }
      for (var t = 61; t < frames; t++) {
        expect(cens[0][t], closeTo(0.0, 1e-12), reason: 't=$t');
        expect(cens[1][t], closeTo(1.0, 1e-12), reason: 't=$t');
      }
      // Centred kernel: at the boundary frame the two half-windows have
      // 11 vs 10 taps of weight, and the reported value is the L2-normalized
      // pc0 component, i.e. 11/sqrt(221) before / 10/sqrt(221) after.
      final w = hannSymmetric(43);
      var left = 0.0; // taps j = 0..20
      var right = 0.0; // taps j = 21..42
      for (var j = 0; j <= 20; j++) {
        left += w[j];
      }
      for (var j = 21; j <= 42; j++) {
        right += w[j];
      }
      expect(
        cens[0][39],
        closeTo(right / math.sqrt(left * left + right * right), 1e-12),
      );
      expect(
        cens[0][40],
        closeTo(left / math.sqrt(left * left + right * right), 1e-12),
      );
      expect(cens[0][39], greaterThan(cens[0][40]));
      expect(cens[1][40], closeTo(cens[0][39], 1e-12));
      // Monotone transition across the 43-frame support.
      for (var t = 19; t < 61; t++) {
        expect(
          cens[0][t],
          lessThanOrEqualTo(cens[0][t - 1] + 1e-12),
          reason: 't=$t',
        );
      }
      // L2 norm is 1 for every non-zero column.
      for (final t in const [0, 18, 39, 40, 61, 79]) {
        var ss = 0.0;
        for (var c = 0; c < 12; c++) {
          ss += cens[c][t] * cens[c][t];
        }
        expect(math.sqrt(ss), closeTo(1.0, 1e-12), reason: 't=$t');
      }
    });

    test('novelty: first frame 0, clipped at 0', () {
      final chroma = List<Float64List>.generate(12, (_) => Float64List(3));
      chroma[0][0] = 1.0;
      chroma[0][1] = 0.5;
      chroma[1][1] = 0.5;
      chroma[0][2] = 1.0;
      final nov = chromaNovelty(chroma);
      expect(nov[0], 0.0);
      expect(nov[1], closeTo(1.0 - 0.5 / math.sqrt(0.5), 1e-12));
      for (final v in nov) {
        expect(v, greaterThanOrEqualTo(0.0));
        expect(v, lessThanOrEqualTo(1.0));
      }
    });
  });

  group('hann / percentile helpers', () {
    test('hannPeriodic(n) is 0.5 - 0.5cos(2*pi*i/n)', () {
      final w = hannPeriodic(8);
      expect(w[0], 0.0);
      for (var i = 0; i < 8; i++) {
        expect(w[i], closeTo(0.5 - 0.5 * math.cos(2 * math.pi * i / 8), 1e-15));
      }
    });

    test('hannSymmetric(43) is symmetric with unit peak and zero ends', () {
      final w = hannSymmetric(43);
      expect(w.length, 43);
      expect(w[0], 0.0);
      expect(w[42], 0.0);
      expect(w[21], closeTo(1.0, 1e-15));
      for (var i = 0; i < 43; i++) {
        expect(w[i], closeTo(w[42 - i], 1e-15), reason: 'i=$i');
      }
      var sum = 0.0;
      for (final v in w) {
        sum += v;
      }
      expect(sum, closeTo(21.0, 1e-12));
    });

    test('percentileOf follows numpy linear interpolation', () {
      final x = Float64List.fromList([4, 1, 9, 2, 7]);
      expect(percentileOf(x, 0), 1.0);
      expect(percentileOf(x, 100), 9.0);
      expect(percentileOf(x, 50), 4.0);
      // sorted: 1 2 4 7 9, pos = 0.25*4 = 1 -> 2
      expect(percentileOf(x, 25), 2.0);
      // pos = 0.1*4 = 0.4 -> 1 + 0.4*(2-1)
      expect(percentileOf(x, 10), closeTo(1.4, 1e-12));
      expect(medianOf(x), 4.0);
    });
  });

  group('CQT', () {
    test('click CQT matches the librosa reference column energies', () {
      // Python: librosa.cqt(impulse at sample 30547, sr=22050, hop=5512,
      // n_bins=252, bins_per_octave=36, tuning=0.1) -> sum of the lowest
      // octave (rows 0..35) per frame (float32 reference CQT).
      const reference = [
        0.000707706535421094,
        0.000749866250780872,
        0.0007559188615524383,
        0.006026044990235569,
        0.10292193032646133,
        0.38986192222856636,
        0.408097979477637,
        0.12206710073108028,
        0.008163002920350135,
        0.0008425838019032211,
        0.0007664140397978804,
        0.0007285167096886237,
      ];
      final y = Float64List(200000);
      y[30547] = 1.0;
      final r = cqtMagnitude(y, 22050, hop: 5512, tuning: 0.1);
      expect(r.frames, 37);
      for (var t = 0; t < reference.length; t++) {
        var s = 0.0;
        for (var b = 0; b < 36; b++) {
          s += r.magnitude[b][t];
        }
        expect(s / reference[t], closeTo(1.0, 1e-3), reason: 't=$t');
      }
      // Frames whose 8192-sample window is entirely before the click are
      // exactly zero, and the frame just past the window is zero too.
      var s12 = 0.0;
      for (var b = 0; b < 36; b++) {
        s12 += r.magnitude[b][12];
      }
      expect(s12, lessThan(1e-12));
    });

    test('a tone lands in its own pitch class (A440 -> chroma A)', () {
      final y = _tones(22050, 3.0, [(440.0, 0.5)]);
      final feats = computeChromaCens(y, 22050, hop: chromaHopFor(22050));
      final mean = List<double>.filled(12, 0.0);
      for (var c = 0; c < 12; c++) {
        for (var t = 0; t < feats.frames; t++) {
          mean[c] += feats.chroma[c][t];
        }
        mean[c] /= feats.frames;
      }
      final best = mean.indexOf(mean.reduce((a, b) => a > b ? a : b));
      expect(best, 9, reason: 'A440 should dominate pitch class A, got $mean');
    });

    test('synthetic C major triad is recognized as C major / 8B', () {
      // C4, E4, G4 with the tonic doubled an octave up.
      final y = _tones(22050, 6.0, [
        (261.63, 0.20),
        (329.63, 0.18),
        (392.00, 0.16),
        (523.25, 0.10),
      ]);
      final feats = computeChromaCens(y, 22050, hop: chromaHopFor(22050));
      final key = estimateKeyFields(feats);
      expect(key['key'], 'C major');
      expect(key['camelot'], '8B');
      expect(key['key_tonic_pc'], 0);
      expect(key['key_mode'], 'major');
      expect((key['key_corr'] as double), greaterThan(0.5));
      expect((key['key_top2'] as List).length, 2);
      expect((key['key_top2'] as List).cast<Map>().first.keys.toSet(), {
        'key',
        'camelot',
        'corr',
        'mode',
      });
    });
  });

  group('estimateKeyFields', () {
    test('a pure KK template gives corr 1.0 and the right key', () {
      final prof = keyProfileOf(2, 'major'); // D major
      final chroma = List<Float64List>.generate(12, (c) {
        final row = Float64List(8);
        for (var t = 0; t < 8; t++) {
          row[t] = prof[c];
        }
        return row;
      });
      final f = ChromaFeatures(
        chroma: chroma,
        novelty: Float64List(8),
        hop: 5512,
      );
      final key = estimateKeyFields(f);
      expect(key['key'], 'D major');
      expect(key['camelot'], '10B');
      expect(key['key_corr'], 1.0);
      expect(key['key_tonic_pc'], 2);
      expect(key['key_mode'], 'major');
      final top2 = (key['key_top2'] as List).cast<Map>();
      expect(top2.first['key'], 'D major');
      expect(top2.first['corr'], 1.0);
      expect(
        top2.first.containsKey('tonic_pc'),
        isFalse,
        reason: 'engine strips tonic_pc from key_top2',
      );
    });

    test('relative pair is reported when the top-2 are relative keys', () {
      // 60% D major template + 40% B minor template: both should be on top.
      final dmaj = keyProfileOf(2, 'major');
      final bmin = keyProfileOf(11, 'minor');
      final chroma = List<Float64List>.generate(12, (c) {
        final row = Float64List(10);
        for (var t = 0; t < 10; t++) {
          row[t] = 0.6 * dmaj[c] + 0.4 * bmin[c];
        }
        return row;
      });
      final f = ChromaFeatures(
        chroma: chroma,
        novelty: Float64List(10),
        hop: 5512,
      );
      final key = estimateKeyFields(f);
      expect(key['key'], 'D major');
      expect(key['key_relative'], {
        'key': 'B minor',
        'camelot': '10A',
        'tonic_pc': 11,
        'mode': 'minor',
      });
      final pair = key['key_relative_pair_top2'] as List?;
      expect(pair, isNotNull);
      expect(pair!, ['D major', 'B minor']);
    });

    test('flat profile has corr 0 everywhere and no relative pair', () {
      // All-zero (or uniform) chroma => zero mean-centred profile => every
      // template correlates 0.  Python's stable sort then picks the first
      // candidate (C major) and its runner-up C minor: |pc diff| = 0, so
      // `key_relative_pair_top2` must be null.
      final chroma = List<Float64List>.generate(12, (_) => Float64List(6));
      for (var c = 0; c < 12; c++) {
        for (var t = 0; t < 6; t++) {
          chroma[c][t] = 0.25;
        }
      }
      final f = ChromaFeatures(
        chroma: chroma,
        novelty: Float64List(6),
        hop: 5512,
      );
      final key = estimateKeyFields(f);
      expect(key['key'], 'C major');
      expect(key['key_tonic_pc'], 0);
      expect(key['key_corr'], 0.0);
      final top2 = (key['key_top2'] as List).cast<Map>();
      expect(top2[0]['key'], 'C major');
      expect(top2[1]['key'], 'C minor');
      expect(key['key_relative_pair_top2'], isNull);
    });

    test('silent chroma still returns a well-formed payload', () {
      final chroma = List<Float64List>.generate(12, (_) => Float64List(4));
      final f = ChromaFeatures(
        chroma: chroma,
        novelty: Float64List(4),
        hop: 5512,
      );
      final key = estimateKeyFields(f);
      expect(key['key'], isA<String>());
      expect(key['camelot'], isA<String>());
      expect(key['key_relative'], isA<Map>());
      // No NaN leak into JSON.
      expect((key['key_corr'] as double).isNaN, isFalse);
    });
  });
}
