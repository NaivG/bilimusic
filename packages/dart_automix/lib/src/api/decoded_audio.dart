import 'dart:typed_data';

import '../core/audio_buffer.dart';

/// 解码后的 PCM：**平面（planar）** Float32，`channels[c][i]`，样本范围
/// `[-1, 1]`，采样率由 [sampleRate] 给出。
///
/// 与内部 [AudioBuffer]（Float64）的区别只在精度：对外一律 Float32，避免
/// 一整首歌在公开 API 上多占一倍内存（4 分钟 22.05 kHz 单声道：
/// Float32 21 MB，Float64 42 MB）。
///
/// 引擎内部会一次性转成 Float64 计算，调用方不需要关心。
class DecodedAudio {
  /// 采样率（Hz）。
  final int sampleRate;

  /// 平面声道数据，`channels[c]` 长度一致。
  final List<Float32List> channels;

  const DecodedAudio(this.sampleRate, this.channels);

  /// 单声道构造。
  factory DecodedAudio.mono(Float32List samples, int sampleRate) =>
      DecodedAudio(sampleRate, [samples]);

  /// 帧数（每声道样本数）。
  int get frames => channels.isEmpty ? 0 : channels.first.length;

  /// 声道数。
  int get channelCount => channels.length;

  /// 时长（秒）。
  double get durationSeconds =>
      sampleRate == 0 ? 0.0 : frames / sampleRate.toDouble();

  /// 单声道混音；本来就是单声道时直接返回原数组（不拷贝）。
  Float32List get mono {
    if (channels.length == 1) return channels.first;
    final n = frames;
    final out = Float32List(n);
    final inv = 1.0 / channels.length;
    for (final ch in channels) {
      for (var i = 0; i < n; i++) {
        out[i] += ch[i];
      }
    }
    for (var i = 0; i < n; i++) {
      out[i] *= inv;
    }
    return out;
  }

  /// 转为内部 Float64 [AudioBuffer]（深拷贝）。
  AudioBuffer toAudioBuffer() => AudioBuffer(sampleRate, [
    for (final ch in channels) Float64List.fromList(ch),
  ]);

  /// 由内部 [AudioBuffer] 构造（深拷贝到 Float32）。
  factory DecodedAudio.fromAudioBuffer(AudioBuffer buffer) => DecodedAudio(
    buffer.sampleRate,
    [for (final ch in buffer.channels) Float32List.fromList(ch)],
  );
}
