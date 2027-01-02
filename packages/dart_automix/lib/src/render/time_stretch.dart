import 'dart:math' as math;
import 'dart:typed_data';

import '../core/audio_buffer.dart';

/// 基于 WSOLA（波形相似重叠相加）的保调时间伸缩，用于在 EQ 交叉前把
/// A 尾伸缩到与 B 匹配的长度。
///
/// 这是常数比例入口，等价于使用线性映射
/// `source = output * src / target` 的 [stretchWsolaMapped]。
///
/// 实现保持小而有确定性：75% 重叠 + Hann 窗，在单声道和上做短程波形相似
/// 搜索，并把选中的偏移应用到所有声道以保持立体声像一致。典型 AutoMix
/// 比例在 ±6% 内，WSOLA 比普通相位声码器更能保住瞬态。
AudioBuffer stretchWsola(AudioBuffer input, int targetFrames) {
  final srcFrames = input.length;
  final channels = input.nChannels;
  if (targetFrames <= 0 || channels == 0) {
    return AudioBuffer(input.sampleRate, [
      for (var c = 0; c < channels; c++) Float64List(0),
    ]);
  }
  if (srcFrames <= 1 || targetFrames == srcFrames) {
    return _copyInto(input, targetFrames);
  }
  final ratio = srcFrames / targetFrames; // source samples per output sample
  return _stretchWsolaCore(input, targetFrames, (outPos) => outPos * ratio);
}

/// 支持任意单调源时间映射的保调 WSOLA。
///
/// [sourceFrameAt] 接收输出帧位置（可为小数），返回对应的 [input] 源帧位置。
/// 片段渲染器会把 [TempoCurve] 拍映射转成这种函数，从而按逐拍 / 分段曲线
/// 渲染，而不是只用单一全局比例。
AudioBuffer stretchWsolaMapped(
  AudioBuffer input,
  int targetFrames,
  double Function(double outputFrame) sourceFrameAt,
) {
  final srcFrames = input.length;
  final channels = input.nChannels;
  if (targetFrames <= 0 || channels == 0) {
    return AudioBuffer(input.sampleRate, [
      for (var c = 0; c < channels; c++) Float64List(0),
    ]);
  }
  if (srcFrames == 0) {
    return AudioBuffer(input.sampleRate, [
      for (var c = 0; c < channels; c++) Float64List(targetFrames),
    ]);
  }
  return _stretchWsolaCore(input, targetFrames, sourceFrameAt);
}

/// 通过截断或补零把 [input] 适配到恰好 [targetFrames] 帧。
AudioBuffer fitFrames(AudioBuffer input, int targetFrames) =>
    _copyInto(input, targetFrames);

AudioBuffer _copyInto(AudioBuffer input, int targetFrames) {
  final srcFrames = input.length;
  final out = <Float64List>[];
  for (final ch in input.channels) {
    final dst = Float64List(targetFrames);
    final n = math.min(srcFrames, targetFrames);
    if (n > 0) dst.setRange(0, n, ch);
    out.add(dst);
  }
  return AudioBuffer(input.sampleRate, out);
}

AudioBuffer _stretchWsolaCore(
  AudioBuffer input,
  int targetFrames,
  double Function(double outputFrame) sourceFrameAt,
) {
  final srcFrames = input.length;
  final channels = input.nChannels;
  final sr = input.sampleRate;

  // 约 42.7 ms 帧（48 kHz 下 2048 点），25% 重叠 → 1536 点 hop。
  var frameLen = math.max(128, (2048 * sr / 48000).round());
  if (frameLen > srcFrames) frameLen = srcFrames;
  var overlap = frameLen ~/ 4;
  if (overlap < 16) overlap = math.max(4, frameLen ~/ 2);
  final hop = frameLen - overlap;
  if (hop <= 0) {
    return _mappedFallback(input, targetFrames, sourceFrameAt);
  }

  final window = Float64List(frameLen);
  for (var i = 0; i < frameLen; i++) {
    window[i] = 0.5 - 0.5 * math.cos(2.0 * math.pi * i / frameLen);
  }

  // 仅用于偏移搜索的单声道混合。
  final mono = Float64List(srcFrames);
  if (channels == 1) {
    mono.setRange(0, srcFrames, input.channels[0]);
  } else {
    final inv = 1.0 / channels;
    for (final ch in input.channels) {
      for (var i = 0; i < srcFrames; i++) {
        mono[i] += ch[i] * inv;
      }
    }
  }

  final out = <Float64List>[
    for (var c = 0; c < channels; c++) Float64List(targetFrames),
  ];
  final weight = Float64List(targetFrames);
  final searchRadius = math.max(32, (0.006 * sr).round());

  double sampleMono(int i) => (i >= 0 && i < srcFrames) ? mono[i] : 0.0;

  // 上一帧选中的源起始位置。
  var prevPos = 0;
  var frameIndex = 0;
  const corrStep = 2;
  while (true) {
    final outPos = frameIndex * hop;
    if (outPos >= targetFrames) break;
    final maxPos = math.max(0, srcFrames - math.min(frameLen, srcFrames));
    var pos = 0;
    if (frameIndex == 0) {
      pos = sourceFrameAt(outPos.toDouble()).round().clamp(0, maxPos).toInt();
    } else {
      // 保持源映射不漂移：映射曲线给出该输出帧的名义源位置，相似度搜索
      // 只在附近选一个小的局部偏移。
      final nominal = sourceFrameAt(outPos.toDouble()).round();
      final templateStart = prevPos + hop;
      final lo = math.max(0, nominal - searchRadius);
      final hi = math.min(maxPos, nominal + searchRadius);
      // 模板大部分落在输入之外时跳过搜索。
      final tplLen = math.min(overlap, math.max(0, srcFrames - templateStart));
      var bestPos = nominal.clamp(0, maxPos).toInt();
      if (tplLen >= 8 && lo <= hi) {
        var bestScore = double.negativeInfinity;
        for (var cand = lo; cand <= hi; cand += corrStep) {
          if (cand < 0) continue;
          var dot = 0.0;
          var energy = 1e-9;
          for (var j = 0; j < tplLen; j += corrStep) {
            final cv = sampleMono(cand + j);
            dot += cv * sampleMono(templateStart + j);
            energy += cv * cv;
          }
          final score = dot / math.sqrt(energy);
          if (score > bestScore) {
            bestScore = score;
            bestPos = cand;
          }
        }
      }
      pos = bestPos;
    }
    prevPos = pos;

    // 加窗重叠相加。
    final nAvail = math.min(frameLen, targetFrames - outPos);
    for (var i = 0; i < nAvail; i++) {
      final w = window[i];
      weight[outPos + i] += w;
      final si = pos + i;
      if (si < 0 || si >= srcFrames) continue;
      for (var c = 0; c < channels; c++) {
        out[c][outPos + i] += input.channels[c][si] * w;
      }
    }
    frameIndex++;
  }

  // 按累计窗权重归一化；没有帧覆盖或权重极小时退化为直接按映射读取，
  // 保证边缘无爆音且电平完整。
  for (var i = 0; i < targetFrames; i++) {
    final w = weight[i];
    if (w > 1e-6) {
      final inv = 1.0 / w;
      for (var c = 0; c < channels; c++) {
        out[c][i] *= inv;
      }
    } else {
      final p = sourceFrameAt(i.toDouble());
      final i0 = p.floor();
      final frac = p - i0;
      final a = i0.clamp(0, srcFrames - 1).toInt();
      final b = (i0 + 1).clamp(0, srcFrames - 1).toInt();
      for (var c = 0; c < channels; c++) {
        final ch = input.channels[c];
        out[c][i] = ch[a] * (1.0 - frac) + ch[b] * frac;
      }
    }
  }
  return AudioBuffer(input.sampleRate, out);
}

/// 对极短输入或退化帧长的线性插值兜底。
AudioBuffer _mappedFallback(
  AudioBuffer input,
  int targetFrames,
  double Function(double outputFrame) sourceFrameAt,
) {
  final srcFrames = input.length;
  final out = <Float64List>[];
  for (final ch in input.channels) {
    final dst = Float64List(targetFrames);
    for (var i = 0; i < targetFrames; i++) {
      if (srcFrames == 0) break;
      final p = sourceFrameAt(i.toDouble());
      final i0 = p.floor().clamp(0, math.max(srcFrames - 1, 0)).toInt();
      final i1 = (i0 + 1).clamp(0, math.max(srcFrames - 1, 0)).toInt();
      final f = (p - i0).clamp(0.0, 1.0);
      dst[i] = ch[i0] * (1.0 - f) + ch[i1] * f;
    }
    out.add(dst);
  }
  return AudioBuffer(input.sampleRate, out);
}
