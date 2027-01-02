/// 规划器单测：Camelot、半/倍拍、clamp_overlap、resolveParams（深合并 / @file）、
/// echo_out / hard_cut 拒绝与 crossfade 兜底映射。
library;

import 'dart:convert';

import 'package:dart_automix/dart_automix.dart' show AutomixMode, AutomixPlan;
import 'package:dart_automix/src/planner/planner.dart';
import 'package:test/test.dart';

// --------------------------------------------------------------------------- #
// 合成 Analysis（只填 planner 用到的字段）
// --------------------------------------------------------------------------- #
Map<String, dynamic> synthAnalysis({
  String path = 'music/synth.m4a',
  double bpm = 120.0,
  double duration = 120.0,
  String camelot = '8A',
  String key = 'A minor',
  double beatConf = 0.9,
  double downbeatConf = 0.8,
  bool barPhaseUncertain = false,
  double rmsMedian = 0.25,
  List<Map<String, dynamic>>? keyTop2,
  Map<String, dynamic>? keyRelativePairTop2,
  double barRms = 1.0,
  double barLow = 1.0,
  double barOn = 1.0,
}) {
  final beat = 60.0 / bpm;
  final bar = 4.0 * beat;
  final nBars = (duration / bar).floor();
  final downbeats = <double>[for (var i = 0; i < nBars; i++) i * bar];
  final twoBeats = <double>[for (var i = 0; i < nBars * 2; i++) i * bar / 2.0];
  return <String, dynamic>{
    'version': '2.0',
    'path': path,
    'duration_s': duration,
    'bpm': bpm,
    'beat_period_s': beat,
    'beat_period_measured_s': beat,
    'bpm_measured': bpm,
    'beat_conf': beatConf,
    'downbeat_conf': downbeatConf,
    'bar_phase_uncertain': barPhaseUncertain,
    'downbeats_s': downbeats,
    'downbeats_2beat_s': twoBeats,
    'camelot': camelot,
    'key': key,
    'key_top2': keyTop2 ?? <Map<String, dynamic>>[],
    'key_relative': <String, dynamic>{},
    'key_relative_pair_top2': keyRelativePairTop2,
    'energy': <String, dynamic>{
      'rms_median': rmsMedian,
      'low_median': 0.2,
      'intro_end_s': 5.0,
      'outro_start_s': duration - 10.0,
      'bar_rms': <double>[for (var i = 0; i < nBars; i++) barRms],
      'bar_low': <double>[for (var i = 0; i < nBars; i++) barLow],
      'bar_mid': <double>[for (var i = 0; i < nBars; i++) barRms],
      'bar_high': <double>[for (var i = 0; i < nBars; i++) barRms],
      'bar_on': <double>[for (var i = 0; i < nBars; i++) barOn],
    },
  };
}

Map<String, dynamic> synthB({double bpm = 120.0, String camelot = '8A'}) =>
    synthAnalysis(path: 'music/synth_b.m4a', bpm: bpm, camelot: camelot);

void main() {
  group('camelot', () {
    test('number / letter parsing', () {
      expect(camelotNumber('12B'), 12);
      expect(camelotNumber('5A'), 5);
      expect(camelotNumber('8a'), 8);
      expect(camelotNumber(' 12B '), 12);
      expect(camelotNumber(''), 0);
      expect(camelotNumber('XX'), 0);
      expect(camelotNumber(null), 0);
      expect(camelotLetter('12B'), 'B');
      expect(camelotLetter('5A'), 'A');
      expect(camelotLetter('5'), '');
      expect(camelotLetter(''), '');
    });

    test('ring distance', () {
      expect(camelotDistance('12B', '3B'), 3);
      expect(camelotDistance('8A', '8B'), 0); // 同数字 = relative = 0
      expect(camelotDistance('12B', '1B'), 1);
      expect(camelotDistance('1A', '8B'), 5); // |1-8|=7 → min(7,5)=5
      expect(camelotDistance('2B', '10B'), 4); // |2-10|=8 → min(8,4)=4
      expect(camelotDistance('', '5B'), 3); // 未知调性 → 中等冲突
    });

    test('key_top2 relative ambiguity can collapse distance to 0', () {
      // P3: A=2B top2 [2B, 3A]，B=3B → 用 3A/3B 得 0
      final a = synthAnalysis(
        camelot: '2B',
        keyTop2: <Map<String, dynamic>>[
          <String, dynamic>{'key': 'F# major', 'camelot': '2B'},
          <String, dynamic>{'key': 'A# minor', 'camelot': '3A'},
        ],
      );
      final b = synthB(camelot: '3B');
      final info = keyDistanceInfo(a, b);
      expect(info['camelot_distance'], 0);
      expect(info['camelot_a_used'], '3A');
      expect(info['camelot_b_used'], '3B');
      expect(info['relative_ambiguous'], false);

      final aRel = synthAnalysis(
        camelot: '3B',
        keyRelativePairTop2: <String, dynamic>{'a': '3A', 'b': '3B'},
      );
      expect(keyDistanceInfo(aRel, b)['relative_ambiguous'], true);
    });
  });

  group('resolveParams', () {
    test('defaults: no echo params, preset key', () {
      final p = resolveParams();
      expect(p['preset'], 'default');
      expect(p.containsKey('echo'), isFalse);
      expect(p['bars'], isNull);
      expect(p['mode'], isNull);
      expect(p['min_exit_frac'], 0.80);
      expect(p['min_exit_rms_rel'], 0.12);
      expect(p['max_entry_frac'], 0.20);
      expect(p['half_double'], true);
      expect(p['filter_swap'], isA<Map>());
      expect((p['bass_swap'] as Map)['b_in_end'], 0.70);
    });

    test('presets', () {
      final safe4 = resolveParams(preset: 'safe4');
      expect(safe4['preset'], 'safe4');
      expect(safe4['bars'], 4);

      final long8 = resolveParams(preset: 'long8');
      expect(long8['bars'], 8);
      expect(long8['mid_dip_db'], -6.0);
      expect((long8['mid_window'] as Map)['a_out_start'], 0.06);
      expect((long8['mid_window'] as Map)['b_in_end'], 0.94);
      // 深合并：未被 preset 覆盖的键保留默认值
      expect((long8['high_window'] as Map)['a_out_end'], 0.55);
      expect((long8['bass_swap'] as Map)['b_in_end'], 0.70);

      final punchy2 = resolveParams(preset: 'punchy2');
      expect(punchy2['bars'], 2);
      expect(punchy2['mid_dip_db'], 0.0);
      expect(punchy2['high_air_db'], 2.0);
      expect(punchy2['curve_sharpness'], 1.8);
      expect((punchy2['bass_swap'] as Map)['a_out_end'], 0.22);

      final filter4 = resolveParams(preset: 'filter4');
      expect(filter4['mode'], 'filter_swap');
      expect(filter4['stretch_source'], 'none');

      final late = resolveParams(preset: 'late_entry');
      expect(late['entry_shift_bars'], 8);

      expect(presetTable().keys.toSet(), <String>{
        'default',
        'safe4',
        'long8',
        'punchy2',
        'filter4',
        'late_entry',
      });
      expect(presetTable().containsKey('echo1'), isFalse);
      // 返回的是深拷贝
      final t = presetTable();
      (t['safe4'] as Map)['bars'] = 99;
      expect(resolveParams(preset: 'safe4')['bars'], 4);

      expect(
        () => resolveParams(preset: 'nope'),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => resolveParams(preset: 'echo1'),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('--params JSON deep merge', () {
      final p = resolveParams(
        preset: 'safe4',
        params: '{"bars": 2, "bass_swap": {"a_out_end": 0.5}}',
      );
      expect(p['preset'], 'safe4+custom');
      expect(p['bars'], 2);
      expect((p['bass_swap'] as Map)['a_out_end'], 0.5);
      expect((p['bass_swap'] as Map)['b_in_end'], 0.70); // 未覆盖的保留
      expect(p['mid_hz'], 3000.0); // preset 之外保留默认

      // Map 形式
      final q = resolveParams(params: <String, dynamic>{'mode': 'crossfade'});
      expect(q['mode'], 'crossfade');
      expect(q['crossfade_s'], 3.0);
      expect(q['preset'], 'default+custom');

      // overrides：null 被忽略
      final r = resolveParams(
        preset: 'long8',
        overrides: <String, dynamic>{'bars': 4, 'mode': null},
      );
      expect(r['bars'], 4);
      expect(r['preset'], 'long8'); // overrides 不加 +custom
    });

    test('params 只接受内联 JSON 或 Map（@file 分支已裁）', () {
      final p = resolveParams(
        preset: 'default',
        params: '{"bars": 3, "min_exit_frac": 0.9}',
      );
      expect(p['bars'], 3);
      expect(p['min_exit_frac'], 0.9);
      expect(p['preset'], 'default+custom');
      expect(p['mid_dip_db'], -4.0);
    });

    test('echo_out / hard_cut are rejected everywhere', () {
      Matcher err() => throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('echo_out has been removed'),
        ),
      );
      Matcher hardErr() => throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('hard_cut has been removed'),
        ),
      );

      expect(() => resolveParams(params: '{"mode": "echo_out"}'), err());
      expect(
        () => resolveParams(overrides: <String, dynamic>{'mode': 'echo_out'}),
        err(),
      );
      expect(
        () => resolveParams(
          params: <String, dynamic>{
            'nested': <String, dynamic>{'mode': 'echo_out'},
          },
        ),
        err(),
      );
      expect(
        () => buildPlan(synthAnalysis(), synthB(), modeOverride: 'echo_out'),
        err(),
      );
      expect(
        () => buildPlan(
          synthAnalysis(),
          synthB(),
          params: <String, dynamic>{'mode': 'echo_out'},
        ),
        err(),
      );
      // hard_cut（硬切）已被 crossfade 取代，同样拒绝。
      expect(() => resolveParams(params: '{"mode": "hard_cut"}'), hardErr());
      expect(
        () => resolveParams(overrides: <String, dynamic>{'mode': 'hard_cut'}),
        hardErr(),
      );
      expect(
        () => buildPlan(synthAnalysis(), synthB(), modeOverride: 'hard_cut'),
        hardErr(),
      );
      // 未知 mode 也要拒绝
      expect(
        () => resolveParams(params: <String, dynamic>{'mode': 'wobble'}),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('mode tiers / half-double', () {
    test('|r-1| <= 0.06 → beatmatch 8 bars', () {
      final plan = buildPlan(synthAnalysis(bpm: 120), synthB(bpm: 120));
      expect(plan['mode'], 'beatmatch_blend');
      expect((plan['overlap'] as Map)['bars'], 8);
      expect((plan['fallback'] as Map)['level'], 'L0');
      expect((plan['stretch'] as Map)['half_double'], false);
    });

    test('0.06 < |r-1| <= 0.10 → beatmatch 4 bars aggressive', () {
      final plan = buildPlan(synthAnalysis(bpm: 120), synthB(bpm: 111));
      expect(plan['mode'], 'beatmatch_blend');
      expect((plan['overlap'] as Map)['bars'], 4);
      expect((plan['fallback'] as Map)['level'], 'L1');
      expect((plan['fallback'] as Map)['aggressive_stretch'], true);
    });

    test('0.10 < |r-1| <= 0.20 → filter_swap', () {
      final plan = buildPlan(synthAnalysis(bpm: 120), synthB(bpm: 105));
      expect(plan['mode'], 'filter_swap');
      expect((plan['fallback'] as Map)['level'], 'L2');
      expect((plan['curve'] as Map)['type'], 'filter_sweep');
      expect((plan['stretch'] as Map)['source'], 'none');
      expect((plan['stretch'] as Map)['ratio'], 1.0);
    });

    test('AutomixMode.parse：crossfade 的 JSON 名与旧 hard_cut 别名', () {
      expect(AutomixMode.parse('crossfade'), AutomixMode.crossfade);
      expect(AutomixMode.crossfade.json, 'crossfade');
      // hard_cut 兼容解析为交叉淡化。
      expect(AutomixMode.parse('hard_cut'), AutomixMode.crossfade);
      // 未知值按最保守的交叉淡化处理。
      expect(AutomixMode.parse('nope'), AutomixMode.crossfade);
      expect(AutomixMode.parse(null), AutomixMode.crossfade);
      expect(AutomixMode.parse('beatmatch_blend'), AutomixMode.beatmatchBlend);
      expect(AutomixMode.parse('filter_swap'), AutomixMode.filterSwap);
    });

    test('|r-1| > 0.20 → crossfade (echo_out removed)', () {
      final plan = buildPlan(synthAnalysis(bpm: 120), synthB(bpm: 90));
      expect(plan['mode'], 'crossfade');
      // 交叉淡化不按小节对齐：bars=0，时长取固定的 crossfade_s。
      expect((plan['overlap'] as Map)['bars'], 0);
      expect((plan['overlap'] as Map)['duration_s'], 3.0);
      expect((plan['fallback'] as Map)['level'], 'L4');
      expect((plan['curve'] as Map)['type'], 'crossfade');
      expect((plan['stretch'] as Map)['source'], 'none');
      expect((plan['stretch'] as Map)['ratio'], 1.0);
      expect((plan['stretch'] as Map)['skip'], true);
      final warnings = (plan['warnings'] as List).cast<String>();
      expect(warnings, contains('echo_out_removed:speed_diff>0.20'));
      final reasons = (plan['mode_reason'] as List).cast<String>();
      expect(
        reasons.first,
        contains('crossfade (echo_out removed: speed_diff>0.20)'),
      );
      // cue 仍在曲内，且 A 的出口后面留足了完整窗口。
      final exitS = (plan['a'] as Map)['exit_s'] as double;
      expect(exitS, lessThan(120.0));
      expect(exitS + 3.0, lessThanOrEqualTo(120.0 - 0.3 + 1e-6));
      expect((plan['b'] as Map)['entry_s'], lessThan(120.0));
    });

    test('half candidate resolves (A twice as fast as B)', () {
      final plan = buildPlan(synthAnalysis(bpm: 140), synthB(bpm: 70));
      expect(plan['mode'], 'beatmatch_blend');
      expect((plan['stretch'] as Map)['half_double'], true);
      expect((plan['overlap'] as Map)['bars'], 4);
      expect((plan['tempo'] as Map)['ratio_a'], 1.0);
      expect(
        (plan['mode_reason'] as List).cast<String>().join('|'),
        contains('半/倍拍候选 half'),
      );
    });

    test('double candidate resolves (A half as fast as B)', () {
      final plan = buildPlan(synthAnalysis(bpm: 70), synthB(bpm: 140));
      expect(plan['mode'], 'beatmatch_blend');
      expect((plan['stretch'] as Map)['half_double'], true);
      expect(
        (plan['mode_reason'] as List).cast<String>().join('|'),
        contains('半/倍拍候选 double'),
      );
    });

    test('half_double can be disabled via params', () {
      final p = resolveParams(params: <String, dynamic>{'half_double': false});
      final plan = buildPlan(
        synthAnalysis(bpm: 140),
        synthB(bpm: 70),
        params: p,
      );
      expect(plan['mode'], 'crossfade'); // 140/70 = 2 → >0.20 → crossfade
      expect((plan['stretch'] as Map)['half_double'], false);
    });

    test('mode / bars explicit override', () {
      final p = resolveParams();
      final crossed = buildPlan(
        synthAnalysis(bpm: 120),
        synthB(bpm: 120),
        params: p,
        modeOverride: 'crossfade',
      );
      expect(crossed['mode'], 'crossfade');
      expect((crossed['overlap'] as Map)['bars'], 0);
      expect((crossed['overlap'] as Map)['duration_s'], 3.0);
      expect((crossed['fallback'] as Map)['level'], 'L4');
      expect(
        (crossed['mode_reason'] as List).cast<String>().join('|'),
        contains('mode 被显式覆盖为 crossfade'),
      );

      final two = buildPlan(
        synthAnalysis(bpm: 120),
        synthB(bpm: 120),
        params: p,
        barsOverride: 2,
      );
      expect((two['overlap'] as Map)['bars'], 2);
      expect((two['overlap'] as Map)['beats'], 8);
      expect(
        (two['mode_reason'] as List).cast<String>().join('|'),
        contains('bars 被显式覆盖为 2'),
      );

      final auto = buildPlan(
        synthAnalysis(bpm: 120),
        synthB(bpm: 120),
        params: p,
        modeOverride: 'auto',
      );
      expect(auto['mode'], 'beatmatch_blend'); // auto = 不覆盖
    });

    test('key distance caps overlap and sets key.action', () {
      // kd=3 → overlap 上限 4 小节
      final kd3 = buildPlan(
        synthAnalysis(camelot: '12B'),
        synthB(camelot: '3B'),
      );
      expect((kd3['overlap'] as Map)['bars'], 4);
      expect((kd3['key'] as Map)['camelot_distance'], 3);
      expect((kd3['key'] as Map)['action'], 'shorten_overlap');

      // kd=4 且 d_gen<0.02 且能量高 → filter_swap
      final kd4 = buildPlan(
        synthAnalysis(camelot: '1A'),
        synthB(camelot: '5A'),
      );
      expect((kd4['key'] as Map)['camelot_distance'], 4);
      expect(kd4['mode'], 'filter_swap');
      expect((kd4['key'] as Map)['action'], 'shorten_overlap');

      // kd=4 能量低 → crossfade
      final loA = synthAnalysis(camelot: '1A', rmsMedian: 0.01);
      final loB = synthB(camelot: '5A');
      (loB['energy'] as Map)['rms_median'] = 0.01;
      final kd4Lo = buildPlan(loA, loB);
      expect(kd4Lo['mode'], 'crossfade');
      expect((kd4Lo['overlap'] as Map)['duration_s'], 3.0);
      expect(
        (kd4Lo['warnings'] as List).cast<String>(),
        contains('echo_out_removed:camelot=4'),
      );

      // kd>=5 → crossfade
      final kd6 = buildPlan(
        synthAnalysis(camelot: '1A'),
        synthB(camelot: '7A'),
      );
      expect((kd6['key'] as Map)['camelot_distance'], 6);
      expect(kd6['mode'], 'crossfade');
      expect((kd6['curve'] as Map)['type'], 'crossfade');
      expect(
        (kd6['warnings'] as List).cast<String>(),
        contains('echo_out_removed:camelot>=5'),
      );
      expect((kd6['key'] as Map)['action'], 'shorten_overlap');
    });

    test('beat_conf < 0.6 penalty and bar_phase_uncertain cap', () {
      final lowConf = buildPlan(
        synthAnalysis(bpm: 120, beatConf: 0.5),
        synthB(bpm: 120),
      );
      expect((lowConf['fallback'] as Map)['level'], 'L1');
      expect((lowConf['fallback'] as Map)['aggressive_stretch'], true);
      expect((lowConf['overlap'] as Map)['bars'], 4);
      expect(
        (lowConf['warnings'] as List).cast<String>().join('|'),
        contains('beat_conf=0.50<0.6'),
      );

      final uncertain = buildPlan(
        synthAnalysis(bpm: 120, barPhaseUncertain: true),
        synthB(bpm: 120),
      );
      expect((uncertain['overlap'] as Map)['bars'], 4);
      expect(
        (uncertain['warnings'] as List).cast<String>().join('|'),
        contains('bar_phase_uncertain'),
      );
    });
  });

  group('clampOverlap', () {
    Map<String, dynamic> track(double dur, double bpm) => <String, dynamic>{
      'duration_s': dur,
      'bpm': bpm,
      'beat_period_s': 60.0 / bpm,
    };

    test('normal whole-bar clamp', () {
      final r = clampOverlap(
        4,
        track(200, 120),
        track(200, 120),
        180.0,
        5.0,
        1.0,
      );
      expect(r['ok'], true);
      expect(r['bars'], 4);
      expect(r['beats'], 16);
      expect(r['duration_s'], 8.0); // 4 bars × 2.0 s
      expect(r['bar_b'], 2.0);
      expect(r['beat_period_s'], 0.5);
      expect((r['limits'] as Map)['16s'], 16.0);
    });

    test('16 s hard cap', () {
      // 10 bars × 2 s = 20 s → floor(16/2) = 8 小节
      final r = clampOverlap(
        10,
        track(300, 120),
        track(300, 120),
        280.0,
        5.0,
        1.0,
      );
      expect(r['bars'], 8);
      expect(r['duration_s'], 16.0);
    });

    test('0.25 * min(dur) limit', () {
      // min dur 20 → limit 5 s → floor(5/2) = 2 小节
      final r = clampOverlap(4, track(20, 120), track(20, 120), 15.0, 1.0, 1.0);
      expect(r['bars'], 2);
      expect(r['duration_s'], 4.0);
      expect(r['ok'], true);
    });

    test('durA_exit limit can force bars < 1', () {
      // exit 太晚：只剩 1 s 给 overlap → floor(1/2)=0 → ok=false
      final r = clampOverlap(
        4,
        track(100, 120),
        track(100, 120),
        99.2,
        1.0,
        1.0,
      );
      expect(r['ok'], false);
      expect(r['bars'], 0);
      expect(r['duration_s'], 0.0);
    });

    test('durB_entry limit', () {
      // entry 太晚：第 2 条只剩 3 s（还要扣 1 小节）→ floor(3/2)=1 → <2 小节
      final r = clampOverlap(
        4,
        track(100, 120),
        track(100, 120),
        50.0,
        95.0,
        1.0,
      );
      expect(r['bars'], 1);
      expect(r['ok'], false);
    });

    test('4 s floor grows to whole bars', () {
      // bar_b=1 s，1 小节 < 4 s → 涨到 4 小节
      final r = clampOverlap(
        1,
        track(200, 240),
        track(200, 240),
        150.0,
        5.0,
        1.0,
      );
      expect(r['bars'], 4);
      expect(r['duration_s'], 4.0);
      expect(r['ok'], true);
      // beats = bars*4，beat_period = 60/240 = 0.25
      expect(r['beats'], 16);
      expect(r['beat_period_s'], 0.25);
    });

    test('4 s floor gives up when limits are too small', () {
      // bar_b=1 s，cap=1.5 s → bars=1 <2 且无法涨到 4 s → ok=false
      final r = clampOverlap(
        2,
        track(100, 240),
        track(100, 240),
        98.2,
        1.0,
        1.0,
      );
      expect(r['ok'], false);
      expect(r['bars'], 1);
      expect(r['duration_s'], closeTo(1.0, 1e-9));
    });

    test('ratio_a scales durA_exit available time', () {
      final slow = clampOverlap(
        8,
        track(100, 120),
        track(100, 120),
        90.0,
        5.0,
        1.0,
      );
      final fast = clampOverlap(
        8,
        track(100, 120),
        track(100, 120),
        90.0,
        5.0,
        0.5,
      );
      // durA_exit = (100-0.3-90)/ratio = 9.7 / 1 = 9.7 → 4 小节；/0.5 = 19.4 → 8 小节
      expect(slow['bars'], 4);
      expect(fast['bars'], 8);
      expect((fast['limits'] as Map)['durA_exit'], closeTo(19.4, 1e-9));
    });
  });

  group('fallback ladder / relax', () {
    test('no valid exit/entry → L4 crossfade (L3 dropped)', () {
      final a = synthAnalysis();
      a['downbeats_s'] = <double>[];
      a['downbeats_2beat_s'] = <double>[];
      final b = synthB();
      b['downbeats_s'] = <double>[];
      b['downbeats_2beat_s'] = <double>[];
      final plan = buildPlan(a, b);
      expect(plan['mode'], 'crossfade');
      expect((plan['fallback'] as Map)['level'], 'L4');
      expect((plan['overlap'] as Map)['bars'], 0);
      expect((plan['overlap'] as Map)['duration_s'], 3.0);
      expect((plan['curve'] as Map)['type'], 'crossfade');
      final warnings = (plan['warnings'] as List).cast<String>();
      expect(warnings, contains('fallback_reason:no_valid_exit_entry_L4'));
      expect(warnings, contains('echo_out_removed:fallback_L3'));
      // engine 的 L4 出口：max(0.6*dur, min(dur-0.5, 0.75*dur))，无网格时直接用
      expect((plan['a'] as Map)['exit_s'], 90.0);
      expect((plan['b'] as Map)['entry_s'], 0.0);
      expect((plan['a'] as Map)['bar_index'], 0);
    });

    test('crossfade_s 可调；短曲自动缩到可用尾巴', () {
      // 长曲：参数原样生效。
      final p = resolveParams(params: <String, dynamic>{'crossfade_s': 5.0});
      final long = buildPlan(synthAnalysis(), synthB(), params: p);
      expect(long['mode'], 'beatmatch_blend'); // 速度、调性都兼容，不会走 crossfade
      // 强制 crossfade 才看窗口。
      final forced = buildPlan(
        synthAnalysis(),
        synthB(),
        params: p,
        modeOverride: 'crossfade',
      );
      expect((forced['overlap'] as Map)['duration_s'], 5.0);

      // 短曲（12 s）：A 的尾巴只有 0.25*12 - 0.3 ≈ 2.7 s，窗口跟着缩。
      final short = buildPlan(
        synthAnalysis(duration: 12),
        synthB(),
        params: p,
        modeOverride: 'crossfade',
      );
      final dur = (short['overlap'] as Map)['duration_s'] as double;
      expect(dur, greaterThan(0));
      expect(dur, lessThan(5.0));
      expect((short['a'] as Map)['exit_s'] as double, lessThan(12.0));
    });

    test('entry relaxes to 0.30x_dur with warning', () {
      final p = resolveParams(
        params: <String, dynamic>{'max_entry_frac': 0.005},
      );
      final plan = buildPlan(synthAnalysis(), synthB(), params: p);
      final warnings = (plan['warnings'] as List).cast<String>();
      expect(warnings.join('|'), contains('entry_relaxed_to:0.30x_dur'));
      // lo_t = 2.4 s；4 s 候选（i=2）分数 0.7182，但 8 s 的 i=4 有 +0.04 乐句加成 → 0.7225
      expect((plan['b'] as Map)['entry_s'], 8.0);
      expect((plan['entry_candidate'] as Map)['phrase_bonus'], 0.04);
    });

    test('preset params.mode / params.bars apply and are documented', () {
      final filter4 = resolveParams(preset: 'filter4');
      final filtered = buildPlan(synthAnalysis(), synthB(), params: filter4);
      expect(filtered['mode'], 'filter_swap');
      expect((filtered['overlap'] as Map)['bars'], 4);
      expect((filtered['stretch'] as Map)['source'], 'none');
      expect(
        (filtered['mode_reason'] as List).cast<String>().join('|'),
        contains('mode 由 preset/params 设为 filter_swap'),
      );
      expect(filtered['preset'], 'filter4');

      final long8 = resolveParams(
        preset: 'long8',
        params: <String, dynamic>{'bars': 2},
      );
      final two = buildPlan(synthAnalysis(), synthB(), params: long8);
      expect((two['overlap'] as Map)['bars'], 2);
      expect(
        (two['mode_reason'] as List).cast<String>().join('|'),
        contains('bars 由 preset/params 设为 2'),
      );
    });
  });

  group('buildPlan output contract', () {
    test('plan is JSON-serializable with the engine key set', () {
      final plan = buildPlan(synthAnalysis(), synthB());
      final encoded = jsonEncode(plan);
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;
      expect(decoded.keys.toSet(), <String>{
        'version',
        'preset',
        'a',
        'b',
        'mode',
        'mode_reason',
        'tempo',
        'fallback',
        'stretch',
        'overlap',
        'key',
        'curve',
        'exit_candidate',
        'entry_candidate',
        'align',
        'params',
        'output',
        'warnings',
      });
      expect(decoded['version'], '2.0');
      expect((decoded['output'] as Map)['sample_rate'], 48000);
      expect((decoded['output'] as Map)['channels'], 2);
      final a = decoded['a'] as Map;
      final b = decoded['b'] as Map;
      expect(a.keys.toSet(), <String>{
        'path',
        'bpm',
        'duration_s',
        'exit_s',
        'downbeat_s',
        'bar_index',
        'beat_period_s',
        'lufs',
        'key',
        'camelot',
        'beat_conf',
        'downbeat_conf',
        'outro_start_s',
      });
      expect(b.keys.toSet(), <String>{
        'path',
        'bpm',
        'duration_s',
        'entry_s',
        'downbeat_s',
        'bar_index',
        'beat_period_s',
        'lufs',
        'key',
        'camelot',
        'beat_conf',
        'downbeat_conf',
        'intro_end_s',
      });
      expect((decoded['align'] as Map)['ratio_correction'], 1.0);
      expect((decoded['tempo'] as Map)['period_ratio_error'], isA<num>());
      expect(decoded['preset'], 'default');
    });

    test('explicit exit_s / entry_s snap to the cue grid', () {
      final p = resolveParams(
        params: <String, dynamic>{'exit_s': 100.4, 'entry_s': 10.4},
      );
      final plan = buildPlan(synthAnalysis(), synthB(), params: p);
      expect((plan['a'] as Map)['exit_s'], 100.0); // 2 s 网格
      expect((plan['b'] as Map)['entry_s'], 10.0);
      expect((plan['exit_candidate'] as Map)['explicit'], true);
      expect((plan['entry_candidate'] as Map)['explicit'], true);
    });

    test('exit_shift_bars / entry_shift_bars move on the grid', () {
      final base = buildPlan(synthAnalysis(), synthB());
      final shiftedP = resolveParams(
        params: <String, dynamic>{'exit_shift_bars': -2, 'entry_shift_bars': 1},
      );
      final shifted = buildPlan(synthAnalysis(), synthB(), params: shiftedP);
      final dExit =
          ((shifted['a'] as Map)['exit_s'] as num) -
          ((base['a'] as Map)['exit_s'] as num);
      final dEntry =
          ((shifted['b'] as Map)['entry_s'] as num) -
          ((base['b'] as Map)['entry_s'] as num);
      expect(dExit, closeTo(-4.0, 1e-6)); // 2 bars × 2 s
      expect(dEntry, closeTo(2.0, 1e-6));
    });
  });

  group('shared tempo curve', () {
    test('plan carries per-beat boundaries from A tempo to B tempo', () {
      final plan = buildPlan(synthAnalysis(bpm: 120), synthB(bpm: 114));
      expect(plan['mode'], 'beatmatch_blend');
      final stretch = plan['stretch'] as Map;
      final curve = stretch['curve'] as Map;
      final overlap = plan['overlap'] as Map;
      final beats = overlap['beats'] as int;
      expect(beats, greaterThan(0));
      expect(curve['beats'], beats);
      final boundaries = (curve['boundaries_s'] as List).cast<num>();
      expect(boundaries.length, beats + 1);
      expect(boundaries.first, 0.0);
      final periods = curve['beat_periods_s'] as List;
      expect(periods.length, beats);
      // 首拍保持 A 的原生速度，末拍到达 B 的原生速度。
      final beatA = 60.0 / 120;
      final beatB = 60.0 / 114;
      expect((periods.first as num).toDouble(), closeTo(beatA, 1e-5));
      expect((periods.last as num).toDouble(), closeTo(beatB, 1e-5));
      final stretchA = (curve['stretch_a'] as List).cast<num>();
      final stretchB = (curve['stretch_b'] as List).cast<num>();
      expect(stretchA.first, closeTo(1.0, 1e-9));
      expect(stretchB.last, closeTo(1.0, 1e-9));
      for (var i = 0; i < beats; i++) {
        expect(
          stretchA[i].toDouble() * beatA,
          closeTo(stretchB[i].toDouble() * beatB, 1e-5),
        );
      }
      // 重叠输出时长是共享曲线总长；A 消耗的原生尾部为 beats × A 拍周期。
      final curveDuration = (curve['duration_s'] as num).toDouble();
      expect(curveDuration, greaterThan(beats * beatA - 1e-3));
      expect(curveDuration, lessThan(beats * beatB + 1e-3));
      expect(
        (overlap['duration_s'] as num).toDouble(),
        closeTo(curveDuration, 1e-3),
      );
      expect(
        (overlap['original_a_s'] as num).toDouble(),
        closeTo(beats * beatA, 1e-3),
      );
      expect(
        (overlap['original_b_s'] as num).toDouble(),
        closeTo(beats * beatB, 1e-3),
      );

      // AutomixPlan 暴露曲线并能经 JSON 往返。
      final wrapper = AutomixPlan.fromJson(
        jsonDecode(jsonEncode(plan)) as Map<String, dynamic>,
      );
      final parsed = wrapper.tempoCurve;
      expect(parsed, isNotNull);
      expect(parsed!.beats, beats);
      expect(parsed.durationSeconds, closeTo(curveDuration, 1e-3));
      expect(parsed.stretchA.first, closeTo(1.0, 1e-6));
      expect(parsed.stretchB.last, closeTo(1.0, 1e-6));
    });

    test('non-beatmatch and no-stretch plans do not carry a curve', () {
      final filter = buildPlan(synthAnalysis(bpm: 120), synthB(bpm: 105));
      expect(filter['mode'], 'filter_swap');
      expect((filter['stretch'] as Map)['curve'], isNull);
      final cross = buildPlan(synthAnalysis(bpm: 120), synthB(bpm: 90));
      expect(cross['mode'], 'crossfade');
      expect((cross['stretch'] as Map)['curve'], isNull);
      final none = buildPlan(
        synthAnalysis(bpm: 120),
        synthB(bpm: 114),
        params: resolveParams(
          params: <String, dynamic>{'stretch_source': 'none'},
        ),
      );
      expect((none['stretch'] as Map)['curve'], isNull);
    });

    test('vocal lines and shared accents get lower tempo flexibility', () {
      final a = synthAnalysis(bpm: 120);
      final b = synthB(bpm: 114);
      final nBars = 60;
      final vocal = List<double>.filled(nBars, 0.0);
      // 选中的出口在 96 s（第 48 小节）；48–49 小节有人声。
      vocal[48] = 0.9;
      vocal[49] = 0.9;
      final energyA = a['energy'] as Map;
      final energyB = b['energy'] as Map;
      energyA['bar_vocal'] = vocal;
      energyA['bar_vocal_max'] = vocal;
      // 排除 bar_on 重音回退对这一断言的影响。
      energyA['bar_on'] = List<double>.filled(nBars, 0.0);
      energyB['bar_on'] = List<double>.filled(nBars, 0.0);
      final p = resolveParams(
        params: <String, dynamic>{'exit_s': 96.0, 'entry_s': 0.0, 'bars': 4},
      );
      final plan = buildPlan(a, b, params: p);
      expect(plan['mode'], 'beatmatch_blend');
      final curve = (plan['stretch'] as Map)['curve'] as Map;
      final flex = (curve['flexibility'] as List).cast<num>();
      expect(flex.length, 16);
      // 前两小节（8 拍）有人声，之后无遮挡。
      for (var i = 0; i < 8; i++) {
        expect(flex[i], lessThan(0.75));
        expect(flex[8 + i], greaterThan(flex[i]));
      }
      // 共同强重音同样会降低灵活性。
      final accentA = List<double>.filled(nBars * 4, 0.0);
      final accentB = List<double>.filled(nBars * 4, 0.0);
      for (var k = 0; k < 4; k++) {
        accentA[48 * 4 + k] = 0.9;
        accentB[k] = 0.9;
      }
      energyA['beat_accent'] = accentA;
      energyB['beat_accent'] = accentB;
      final plan2 = buildPlan(a, b, params: p);
      final flex2 =
          (((plan2['stretch'] as Map)['curve'] as Map)['flexibility'] as List)
              .cast<num>();
      expect(flex2[0], lessThan(flex[0]));
    });
  });
}
