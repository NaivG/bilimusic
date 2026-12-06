import 'dart:typed_data';

import '../core/audio_buffer.dart';
import '../core/wav.dart';
import 'decoded_audio.dart';

/// 读一个 RIFF/WAVE 文件成 [DecodedAudio]（Float32 平面）。
///
/// 只是把内部的 [readWav]（Float64 交织）包一层，方便解码器那边直接拿到
/// 公开类型；不做重采样——需要 22.05 kHz 单声道就在解码阶段让 libmpv 输出。
DecodedAudio readDecodedWav(String path) {
  final wav = readWav(path);
  final channels = wav.channels;
  final frames = wav.frames;
  if (channels <= 0 || frames <= 0) {
    return DecodedAudio(wav.sampleRate, const []);
  }
  final planar = List<Float32List>.generate(
    channels,
    (_) => Float32List(frames),
  );
  final interleaved = wav.interleaved;
  for (var i = 0; i < frames; i++) {
    final base = i * channels;
    for (var c = 0; c < channels; c++) {
      // 不要裁到 ±1：libmpv 的 `ao=pcm` 写的是**未限幅**的 float，母带
      // 响度大的曲子（综合 LUFS > -6）峰值经常超过 1.0。裁掉会把鼓点瞬态
      // 削平，起音包络随之变形——实测会让节拍网格整体错位半个拍，
      // 进而把出口选点从 94% 拉到 70%（KiLLKiSS 案例）。
      planar[c][i] = interleaved[base + c];
    }
  }
  return DecodedAudio(wav.sampleRate, planar);
}

/// 把 [DecodedAudio] 写回 WAV（32 位 float，**不做 ±1 裁剪**）。
///
/// 32 位 float 保留 libmpv 解码出的原始电平；片段流水线在 worker isolate
/// 里用它把 EQ 过渡片段落盘，测试 / 调试也复用它。
void writeDecodedWav(String path, DecodedAudio audio, {int bits = 32}) {
  final frames = audio.frames;
  final channels = audio.channelCount;
  final interleaved = Float64List(frames * channels);
  for (var i = 0; i < frames; i++) {
    for (var c = 0; c < channels; c++) {
      interleaved[i * channels + c] = audio.channels[c][i];
    }
  }
  writeWav(
    path,
    // 必须按「交织 → 多声道」还原：直接把交织数组当成单声道会让立体声片段
    // 的帧数翻倍、声道数塌成 1（播放出来是两倍速的单声道）。
    AudioBuffer.fromInterleaved(interleaved, audio.sampleRate, channels),
    bitsPerSample: bits,
  );
}
