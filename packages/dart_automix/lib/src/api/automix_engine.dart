import 'dart:math' as math;
import 'dart:typed_data';

import '../analysis/analyze.dart';
import '../analysis/foreground.dart';
import '../chroma/chroma.dart';
import '../core/audio_buffer.dart';
import '../core/resample.dart';
import '../planner/planner.dart';
import 'automix_plan.dart';
import 'decoded_audio.dart';
import 'track_analysis.dart';

/// 引擎的特征提取采样率。解码端应直接输出这个采样率，避免二次重采样。
const int kAnalysisSampleRate = 22050;

/// AutoMix 引擎的库入口：只有「分析」和「规划」两件事。
///
/// 设计约束：
///   * 不做解码 —— PCM 由调用方给（移动端用 libmpv 的 `ao=pcm`，见 App 侧
///     `AutomixDecoder`），所以这里没有任何 `dart:io` / ffmpeg 依赖；
///   * 核心入口只负责分析与规划；片段渲染由 [renderEqTransitionSegment] 单独
///     提供；
///   * 不写 stdout、不落盘、不读环境变量 —— 纯函数式，可以在任意 isolate 里跑。
///
/// 典型用法：
///
/// ```dart
/// const engine = AutomixEngine();
/// final a = engine.analyze(decodedA, id: 'track-a');
/// final b = engine.analyze(decodedB, id: 'track-b');
/// final plan = engine.plan(a, b);
/// ```
class AutomixEngine {
  /// [wantChroma] 为 false 时跳过 CQT/CENS 色度计算（省一半时间），
  /// 调性判定退化为「未知」，planner 的 Camelot 规则相应失效。
  const AutomixEngine({this.wantChroma = true});

  /// 是否计算色度（调性）。关掉能显著加速，但失去调性匹配。
  final bool wantChroma;

  /// 分析一段已解码的音频。
  ///
  /// 采样率不是 [kAnalysisSampleRate] 时会先重采样（整数比走多相滤波，
  /// 其它走线性插值）——精度会略降，所以解码端最好直接输出 22.05 kHz。
  /// 多声道会先混成单声道做特征提取；立体声输入还会额外提取前景 / 人声特征。
  ///
  /// [lufs] 传入时跳过内部 BS.1770 测量（例如播放器已经测好了综合响度），
  /// 传 null 则用 [audio] 自己测（单声道下的近似值）。
  TrackAnalysis analyze(DecodedAudio audio, {String id = '', double? lufs}) {
    final buffer = _analysisBuffer(audio);
    ForegroundResult? foreground;
    if (audio.channelCount >= 2 && audio.frames > 0) {
      final stereo = _foregroundBuffer(audio);
      if (stereo != null) {
        foreground = extractForeground(
          stereo[0],
          stereo[1],
          kAnalysisSampleRate,
        );
      }
    }
    final raw = analyzePcm(
      buffer,
      lufs: lufs,
      path: '',
      sha1: '',
      chromaFn: wantChroma ? null : _silentChroma,
      foreground: foreground,
    );
    if (!wantChroma) {
      // 跳过色度时 chroma 全零，而 estimateKeyFields 仍然会在全零 profile 上
      // 选出一套模板（corr=0 但 key="C major"）——那是假的。这里显式抹成
      // 「未知」，planner 的 camelotDistance 会把未知按中等冲突（3）处理，
      // 比让它误判成「调性完全一致（距离 0）」安全得多。
      raw['key'] = '';
      raw['camelot'] = '';
      raw['key_top2'] = const <Object>[];
      raw['key_relative_pair_top2'] = false;
    }
    return TrackAnalysis(id: id.isEmpty ? '${audio.frames}' : id, raw: raw);
  }

  /// 规划两首曲子之间的过渡。
  ///
  /// [params] 为 null 时用引擎默认参数（`mode=auto`，由规则自动选
  /// beatmatch/filter/crossfade）。要强制某种模式用 [modeOverride]。
  ///
  /// 自动选小节数时还会做一件 `buildPlan` 本身不做的事：**出口明显早于
  /// `min_exit_frac`（默认 80%）时，先缩短过渡再重算**。`buildPlan` 的语义是
  /// 「照算法原样算」，它遇到「出口后留不出 overlap」时会把窗口整体放宽到
  /// 0.60x_dur；但对播放器来说，"把 A 砍掉 30%" 比"过渡从 6 小节缩到 4 小节"
  /// 糟得多，所以产品策略放在这一层，`buildPlan` 保持纯算法语义。
  ///
  /// 显式给了 [barsOverride]（或 `params['bars']`）时不做这件事——调用方说了算。
  AutomixPlan plan(
    TrackAnalysis a,
    TrackAnalysis b, {
    Map<String, dynamic>? params,
    String? modeOverride,
    int? barsOverride,
  }) {
    final p = params ?? resolveParams();
    var out = buildPlan(
      a.raw,
      b.raw,
      params: p,
      modeOverride: modeOverride,
      barsOverride: barsOverride,
    );
    // 显式指定了大节数就尊重调用方，不擅自改。
    if (barsOverride != null || p['bars'] != null) {
      return AutomixPlan(out);
    }
    final floor = _minExitFrac(p) * a.durationSeconds;
    for (var i = 0; i < 3; i++) {
      final current = AutomixPlan(out);
      // 出口已经够靠后（网格量化误差留 1 s 余量）就不再折腾：
      // 短曲子上 80% 的窗口本来就可能是空集，此时放宽是唯一可行解。
      if (current.aExitSeconds >= floor - 1.0) break;
      if (current.mode == AutomixMode.crossfade) break;
      final next = <int>[
        8,
        4,
        2,
        1,
      ].firstWhere((candidate) => candidate < current.bars, orElse: () => -1);
      if (next < 1) break;
      final retry = buildPlan(
        a.raw,
        b.raw,
        params: p,
        modeOverride: modeOverride,
        barsOverride: next,
      );
      final retryPlan = AutomixPlan(retry);
      // 缩短之后反而不可用、掉到交叉淡化、或出口更早：保留原计划。
      if (!retryPlan.isUsable) break;
      if (retryPlan.mode == AutomixMode.crossfade) break;
      if (retryPlan.aExitSeconds <= current.aExitSeconds) break;
      out = retry;
    }
    return AutomixPlan(out);
  }

  /// `min_exit_frac`（「A 至少保留到 80%」）。
  static double _minExitFrac(Map<String, dynamic> p) {
    final v = p['min_exit_frac'];
    if (v is num && v > 0 && v < 1) return v.toDouble();
    return 0.80;
  }

  /// 「全自动」参数集：模式、小节数都交给规则决定。
  ///
  /// 这是库对外唯一预设——不暴露任何调参入口。
  static Map<String, dynamic> autoParams() {
    final p = resolveParams();
    p['mode'] = 'auto';
    p['bars'] = null;
    // 播放器片段路径最多渲染 / 播放 12 s，planner 选点必须与之一致。
    p['max_overlap_s'] = 12.0;
    return p;
  }
}

/// 把任意采样率/声道数的输入整理成引擎要的 22.05 kHz 单声道 Float64。
///
/// 整数倍关系（44.1k、88.2k、11.025k…）走 [resamplePoly]；其它比率
/// （48k→22.05k 是 147/320，多相滤波的窗长会让它在整曲上慢到不可接受）
/// 退回线性插值——分析特征对这点混叠不敏感，解码端本来也应该直接给 22.05k。
AudioBuffer _analysisBuffer(DecodedAudio audio) {
  final mono = audio.mono;
  final sr = audio.sampleRate;
  var x = Float64List.fromList(mono);
  if (sr != kAnalysisSampleRate && x.isNotEmpty) {
    final g = _gcd(sr, kAnalysisSampleRate);
    final up = kAnalysisSampleRate ~/ g;
    final down = sr ~/ g;
    if (math.max(up, down) <= 16) {
      x = resamplePoly(x, up, down);
    } else {
      x = _linearResample(x, sr, kAnalysisSampleRate);
    }
  }
  return AudioBuffer.mono(x, kAnalysisSampleRate);
}

/// 把前两个声道重采样到 22.05 kHz 供前景分析使用；解码器直接输出 22.05 kHz
/// 立体声时零拷贝。
List<Float32List>? _foregroundBuffer(DecodedAudio audio) {
  if (audio.channelCount < 2 || audio.frames <= 0) return null;
  final sr = audio.sampleRate;
  final l = audio.channels[0];
  final r = audio.channels[1];
  if (sr == kAnalysisSampleRate) return [l, r];
  Float32List convert(Float32List x) {
    var f = Float64List.fromList(x);
    if (x.isEmpty) return Float32List(0);
    if (sr != kAnalysisSampleRate) {
      final g = _gcd(sr, kAnalysisSampleRate);
      final up = kAnalysisSampleRate ~/ g;
      final down = sr ~/ g;
      if (math.max(up, down) <= 16) {
        f = resamplePoly(f, up, down);
      } else {
        f = _linearResample(f, sr, kAnalysisSampleRate);
      }
    }
    final out = Float32List(f.length);
    for (var i = 0; i < f.length; i++) {
      out[i] = f[i];
    }
    return out;
  }

  return [convert(l), convert(r)];
}

int _gcd(int a, int b) {
  var x = a.abs();
  var y = b.abs();
  while (y != 0) {
    final t = x % y;
    x = y;
    y = t;
  }
  return x == 0 ? 1 : x;
}

Float64List _linearResample(Float64List x, int from, int to) {
  final outLen = (x.length * to / from).round();
  final out = Float64List(outLen);
  final step = from / to;
  for (var i = 0; i < outLen; i++) {
    final pos = i * step;
    final i0 = pos.floor();
    final frac = pos - i0;
    final a = x[i0 < 0 ? 0 : (i0 >= x.length ? x.length - 1 : i0)];
    final i1 = i0 + 1 < x.length ? i0 + 1 : x.length - 1;
    out[i] = a + (x[i1] - a) * frac;
  }
  return out;
}

/// 跳过色度分析的占位实现：返回全零色度，使调性判定落到「未知」，
/// planner 的调性规则不生效。比真实 CQT 快约 2 倍。
ChromaFeatures _silentChroma(Float64List y, int sr, {required int hop}) {
  final frames = y.isEmpty ? 0 : (y.length ~/ hop) + 1;
  return ChromaFeatures(
    chroma: List<Float64List>.generate(12, (_) => Float64List(frames)),
    novelty: Float64List(frames),
    hop: hop,
  );
}
