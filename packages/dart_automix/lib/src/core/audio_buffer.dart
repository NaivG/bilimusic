import 'dart:typed_data';

/// 平面音频缓冲：`channels[ch][i]`，统一为 `Float64List`。
///
/// 单声道 `channels.length == 1`，立体声为 2；采样率一并保存。
class AudioBuffer {
  final int sampleRate;
  final List<Float64List> channels;

  AudioBuffer(this.sampleRate, this.channels);

  factory AudioBuffer.mono(Float64List x, int sampleRate) =>
      AudioBuffer(sampleRate, [x]);

  factory AudioBuffer.stereo(Float64List l, Float64List r, int sampleRate) =>
      AudioBuffer(sampleRate, [l, r]);

  static AudioBuffer fromInterleaved(
    Float64List interleaved,
    int sampleRate,
    int nChannels,
  ) {
    final frames = interleaved.length ~/ nChannels;
    final chs = List<Float64List>.generate(
      nChannels,
      (_) => Float64List(frames),
    );
    for (var i = 0; i < frames; i++) {
      final base = i * nChannels;
      for (var c = 0; c < nChannels; c++) {
        chs[c][i] = interleaved[base + c];
      }
    }
    return AudioBuffer(sampleRate, chs);
  }

  int get length => channels.isEmpty ? 0 : channels[0].length;

  int get nChannels => channels.length;

  bool get isMono => channels.length == 1;

  /// 声道均值（分配新数组）。
  Float64List get mono {
    if (channels.length == 1) return channels[0];
    final n = length;
    final out = Float64List(n);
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

  AudioBuffer slice(int start, [int? end]) {
    final n = length;
    var s = start;
    var e = end ?? n;
    if (s < 0) s = 0;
    if (e > n) e = n;
    if (e < s) e = s;
    return AudioBuffer(sampleRate, [
      for (final ch in channels) Float64List.fromList(ch.sublist(s, e)),
    ]);
  }

  AudioBuffer padTo(int n) {
    if (n == length) return this;
    final out = <Float64List>[];
    for (final ch in channels) {
      final dst = Float64List(n);
      final m = n < ch.length ? n : ch.length;
      dst.setRange(0, m, ch);
      out.add(dst);
    }
    return AudioBuffer(sampleRate, out);
  }

  Float64List toInterleaved() {
    final n = length;
    final nch = channels.length;
    final out = Float64List(n * nch);
    for (var i = 0; i < n; i++) {
      final base = i * nch;
      for (var c = 0; c < nch; c++) {
        out[base + c] = channels[c][i];
      }
    }
    return out;
  }

  void scale(double g) {
    for (final ch in channels) {
      for (var i = 0; i < ch.length; i++) {
        ch[i] *= g;
      }
    }
  }

  AudioBuffer copy() => AudioBuffer(sampleRate, [
    for (final ch in channels) Float64List.fromList(ch),
  ]);
}
