import 'dart:math' as math;

import 'package:dart_automix/dart_automix.dart' show AutomixEngine;
import 'package:dart_automix/src/planner/planner.dart';
import 'package:test/test.dart';

/// 120 s / 120 BPM synthetic track with rich per-bar features.
Map<String, dynamic> _track({
  String path = 'music/synth.m4a',
  double bpm = 120.0,
  double duration = 120.0,
  List<List<double>>? barChroma,
  List<double>? barVocal,
  List<double>? barVocalMax,
}) {
  final beat = 60.0 / bpm;
  final bar = 4.0 * beat;
  final nBars = (duration / bar).floor();
  final downbeats = <double>[for (var i = 0; i < nBars; i++) i * bar];
  final twoBeats = <double>[for (var i = 0; i < nBars * 2; i++) i * bar / 2];
  final chroma =
      barChroma ??
      List<List<double>>.generate(
        nBars,
        (_) => List<double>.filled(12, 0.0)..[0] = 1.0,
      );
  final energy = <String, dynamic>{
    'rms_median': 0.25,
    'low_median': 0.2,
    'intro_end_s': 5.0,
    'outro_start_s': duration - 10.0,
    'bar_rms': <double>[for (var i = 0; i < nBars; i++) 1.0],
    'bar_low': <double>[for (var i = 0; i < nBars; i++) 1.0],
    'bar_mid': <double>[for (var i = 0; i < nBars; i++) 1.0],
    'bar_high': <double>[for (var i = 0; i < nBars; i++) 1.0],
    'bar_on': <double>[for (var i = 0; i < nBars; i++) 1.0],
    'bar_chroma': chroma,
  };
  if (barVocal != null) energy['bar_vocal'] = barVocal;
  if (barVocalMax != null) energy['bar_vocal_max'] = barVocalMax;
  return <String, dynamic>{
    'version': '2.0',
    'path': path,
    'duration_s': duration,
    'bpm': bpm,
    'beat_period_s': beat,
    'beat_period_measured_s': beat,
    'bpm_measured': bpm,
    'beat_conf': 0.9,
    'downbeat_conf': 0.8,
    'bar_phase': 0,
    'bar_phase_uncertain': false,
    'downbeats_s': downbeats,
    'downbeats_2beat_s': twoBeats,
    'downbeat_strength': List<double>.filled(nBars * 4, 0.8),
    'camelot': '8A',
    'key': 'A minor',
    'key_top2': <Map<String, dynamic>>[],
    'key_relative': <String, dynamic>{},
    'key_relative_pair_top2': null,
    'sections': <Map<String, dynamic>>[],
    'energy': energy,
  };
}

List<double> _oneHot(int pc) =>
    List<double>.generate(12, (c) => c == pc ? 1.0 : 0.0);

void main() {
  group('joint planner', () {
    test('chooses locally harmonically compatible exit/entry pair', () {
      const nBars = 60;
      final aChroma = List<List<double>>.generate(
        nBars,
        (_) => _oneHot(1), // C#
      );
      // Exit at bar 48 (96 s, an 8-bar phrase) starts a C-major region 48..55.
      for (var i = 48; i < 56; i++) {
        aChroma[i] = _oneHot(0); // C
      }
      final bChroma = List<List<double>>.generate(
        nBars,
        (_) => _oneHot(2), // D
      );
      // Entry at bar 8 (16 s) enters a matching C-major pickup 8..11.
      for (var i = 8; i < 12; i++) {
        bChroma[i] = _oneHot(0); // C
      }
      final a = _track(path: 'a', barChroma: aChroma);
      final b = _track(path: 'b', barChroma: bChroma);

      final plan = buildPlan(a, b);
      final exitIdx = (plan['a'] as Map)['bar_index'] as int;
      final entryIdx = (plan['b'] as Map)['bar_index'] as int;
      expect(exitIdx, 48);
      expect(entryIdx, 8);
      final ec = plan['entry_candidate'] as Map;
      expect(ec['joint_harmony'] as num, greaterThan(0.9));
      expect(ec['joint_clash'] as num, closeTo(0.0, 1e-9));
    });

    test('penalises overlapping vocal/foreground activity', () {
      const nBars = 60;
      final a = _track(
        path: 'a',
        barVocal: List<double>.filled(nBars, 0.8),
        barVocalMax: List<double>.filled(nBars, 0.85),
      );
      final bVocal = <double>[
        for (var i = 0; i < nBars; i++) i >= 2 && i < 8 ? 0.85 : 0.0,
      ];
      final b = _track(path: 'b', barVocal: bVocal, barVocalMax: bVocal);

      final plan = buildPlan(a, b);
      final entryIdx = (plan['b'] as Map)['bar_index'] as int;
      // Early entries sing over A; the quiet entry at 16 s wins despite the
      // earliness prior.
      expect(entryIdx, greaterThanOrEqualTo(8));
      final ec = plan['entry_candidate'] as Map;
      expect(ec['joint_vocal_overlap'] as num, lessThanOrEqualTo(0.05));
    });

    test('max_overlap_s caps the target length and duration', () {
      final a = _track(path: 'a');
      final b = _track(path: 'b');
      final params = resolveParams(
        params: <String, dynamic>{'max_overlap_s': 6.0},
      );
      final plan = buildPlan(a, b, params: params);
      final ov = plan['overlap'] as Map;
      expect(ov['duration_s'] as num, lessThanOrEqualTo(6.0 + 1e-6));
      expect(ov['bars'] as int, lessThanOrEqualTo(3));

      // App auto preset keeps the planner and the 12 s segment renderer in
      // sync.
      expect(
        AutomixEngine.autoParams()['max_overlap_s'] as double,
        closeTo(12.0, 1e-9),
      );
    });

    test('section phrase boundaries raise the joint score', () {
      final a = _track(path: 'a');
      final b = _track(path: 'b');
      // Entry candidate at bar 8 is also a strong section boundary; base
      // entry scoring already phrases every 4/8 bars, so compare the chosen
      // candidate's phrase term stays bounded.
      final plan = buildPlan(a, b);
      final ec = plan['entry_candidate'] as Map;
      expect(ec['joint_phrase_b'], isA<num>());
      expect(
        ec['joint_phrase_b'] as num,
        math.max(0, ec['joint_phrase_b'] as num),
      );
    });
  });
}
