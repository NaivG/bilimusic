import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/dart_automix.dart';
import 'package:dart_automix/src/analysis/analyze.dart';
import 'package:dart_automix/src/analysis/foreground.dart';
import 'package:dart_automix/src/chroma/chroma.dart';
import 'package:dart_automix/src/core/audio_buffer.dart';
import 'package:test/test.dart';

const int _sr = 22050;

Float32List _tone(int frames, double hz, {double amp = 0.4}) {
  final out = Float32List(frames);
  for (var i = 0; i < frames; i++) {
    out[i] = amp * math.sin(2 * math.pi * hz * i / _sr);
  }
  return out;
}

void main() {
  group('extractForeground', () {
    test('identical stereo channels: finite likelihood, width ~0', () {
      final n = _sr * 3;
      final l = _tone(n, 440);
      final fg = extractForeground(l, Float32List.fromList(l), _sr);
      expect(fg, isNotNull);
      expect(fg!.frames, greaterThan(10));
      expect(fg.centers.length, fg.frames);
      for (var i = 0; i < fg.frames; i++) {
        expect(fg.likelihood[i], inInclusiveRange(0.0, 1.0));
        expect(fg.wideLikelihood[i], inInclusiveRange(0.0, 1.0));
        expect(fg.width[i], inInclusiveRange(0.0, 1.0));
      }
      // 纯中心信号：侧向能量接近 0。
      final medianWidth = (List<double>.from(fg.width)..sort())[fg.frames ~/ 2];
      expect(medianWidth, lessThan(0.02));
      // 中心占优时屏蔽宽场分支。
      var wideSum = 0.0;
      for (final v in fg.wideLikelihood) {
        wideSum += v;
      }
      expect(wideSum, closeTo(0.0, 1e-9));
    });

    test('anti-phase stereo: side fraction approaches 1', () {
      final n = _sr * 3;
      final l = _tone(n, 1000);
      final r = Float32List.fromList(l);
      for (var i = 0; i < n; i++) {
        r[i] = -r[i];
      }
      final fg = extractForeground(l, r, _sr);
      expect(fg, isNotNull);
      final medianWidth = (List<double>.from(fg!.width)
        ..sort())[fg.frames ~/ 2];
      expect(medianWidth, greaterThan(0.9));
    });

    test('short or silent input returns null / valid result', () {
      expect(
        extractForeground(Float32List(100), Float32List(100), _sr),
        isNull,
      );
      final zeros = Float32List(_sr * 2);
      final fg = extractForeground(zeros, Float32List.fromList(zeros), _sr);
      expect(fg, isNotNull);
      // 静音帧数值有限，无 NaN / Inf。
      for (final v in fg!.likelihood) {
        expect(v.isFinite, isTrue);
      }
    });
  });

  group('analyzePcm stereo features', () {
    test('bar_chroma + foreground bars are populated and in range', () {
      const dur = 8.0;
      final n = (_sr * dur).round();
      final mono = Float64List(n);
      final period = _sr ~/ 2; // 120 BPM
      for (var k = 0; k * period < n; k++) {
        final off = k * period;
        for (var i = 0; i < 500 && off + i < n; i++) {
          mono[off + i] +=
              0.5 * math.exp(-i / 150.0) * math.sin(2 * math.pi * 80 * i / _sr);
        }
      }
      ChromaFeatures fakeChroma(Float64List y, int rate, {required int hop}) {
        final t = 1 + y.length ~/ hop;
        final chroma = List<Float64List>.generate(
          12,
          (c) => Float64List(t)..fillRange(0, t, c == 9 ? 1.0 : 0.0),
        );
        return ChromaFeatures(
          chroma: chroma,
          novelty: Float64List(t),
          hop: hop,
        );
      }

      final fg = ForegroundResult(
        centers: Float64List.fromList([0.0, 0.25, 0.5, 0.75, 1.0, dur]),
        likelihood: Float64List.fromList([0.2, 0.8, 0.8, 0.8, 0.8, 0.2]),
        wideLikelihood: Float64List.fromList([0.0, 0.1, 0.1, 0.1, 0.1, 0.0]),
        width: Float64List.fromList([0.1, 0.2, 0.2, 0.2, 0.2, 0.1]),
      );
      final out = analyzePcm(
        AudioBuffer.mono(mono, _sr),
        chromaFn: fakeChroma,
        foreground: fg,
      );
      final energy = out['energy'] as Map<String, dynamic>;
      final chromaRows = energy['bar_chroma'] as List;
      expect(chromaRows, isNotEmpty);
      expect(chromaRows.length, (out['downbeats_s'] as List).length);
      for (final row in chromaRows) {
        final r = (row as List).cast<num>();
        expect(r.length, 12);
        expect(r[9], closeTo(1.0, 1e-6)); // A pitch class
        for (var c = 0; c < 12; c++) {
          if (c != 9) expect(r[c], 0.0);
        }
      }
      final barVocal = (energy['bar_vocal'] as List).cast<num>();
      final barVocalMax = (energy['bar_vocal_max'] as List).cast<num>();
      final barWidth = (energy['bar_width'] as List).cast<num>();
      expect(barVocal, isNotEmpty);
      expect(barVocal.length, chromaRows.length);
      expect(barVocalMax.length, chromaRows.length);
      expect(barWidth.length, chromaRows.length);
      for (final v in barVocal) {
        expect(v, inInclusiveRange(0.0, 1.0));
      }
      for (final v in barVocalMax) {
        expect(v, inInclusiveRange(0.0, 1.0));
      }
      for (final v in barWidth) {
        expect(v, inInclusiveRange(0.0, 1.0));
      }
      expect((out['meta'] as Map)['foreground'], isTrue);
    });

    test('mono analysis omits foreground bars', () {
      final n = (_sr * 4).round();
      final mono = Float64List(n);
      for (var i = 0; i < n; i++) {
        mono[i] = 0.2 * math.sin(2 * math.pi * 220 * i / _sr);
      }
      ChromaFeatures fakeChroma(Float64List y, int rate, {required int hop}) {
        final t = 1 + y.length ~/ hop;
        return ChromaFeatures(
          chroma: List<Float64List>.generate(
            12,
            (_) => Float64List(t)..fillRange(0, t, 1.0 / 12.0),
          ),
          novelty: Float64List(t),
          hop: hop,
        );
      }

      final out = analyzePcm(AudioBuffer.mono(mono, _sr), chromaFn: fakeChroma);
      final energy = out['energy'] as Map<String, dynamic>;
      expect(energy.containsKey('bar_vocal'), isFalse);
      expect(energy.containsKey('bar_vocal_max'), isFalse);
      expect((out['meta'] as Map)['foreground'], isFalse);
      // bar_chroma is always present (all zeros when chroma is unavailable).
      expect(energy.containsKey('bar_chroma'), isTrue);
    });
  });

  group('AutomixEngine stereo path', () {
    test('stereo input produces bar_vocal; mono input still works', () {
      const engine = AutomixEngine(wantChroma: false);
      final n = _sr * 6;
      final l = _tone(n, 440);
      final r = _tone(n, 660);
      final stereo = engine.analyze(DecodedAudio(_sr, [l, r]), id: 'stereo');
      final e = stereo.raw['energy'] as Map<String, dynamic>;
      expect(e.containsKey('bar_vocal'), isTrue);
      expect(e['bar_vocal'], isNotEmpty);
      expect((stereo.raw['meta'] as Map)['foreground'], isTrue);

      final mono = engine.analyze(
        DecodedAudio.mono(Float32List.fromList(l), _sr),
        id: 'mono',
      );
      final em = mono.raw['energy'] as Map<String, dynamic>;
      expect(em.containsKey('bar_vocal'), isFalse);
      expect((mono.raw['meta'] as Map)['foreground'], isFalse);
    });
  });
}
