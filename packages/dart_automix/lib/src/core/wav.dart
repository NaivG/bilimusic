import 'dart:io';
import 'dart:typed_data';

import 'audio_buffer.dart';

/// Decoded WAV contents (interleaved, float in [-1, 1]).
class WavData {
  final int sampleRate;
  final int channels;
  final Float64List interleaved;

  const WavData(this.sampleRate, this.channels, this.interleaved);

  int get frames => channels == 0 ? 0 : interleaved.length ~/ channels;
}

/// Read RIFF/WAVE: PCM 8/16/24/32-bit and IEEE float 32/64-bit.
WavData readWav(String path) {
  final bytes = File(path).readAsBytesSync();
  if (bytes.length < 44) throw FormatException('WAV too short: $path');
  if (!_tagAt(bytes, 0, 'RIFF') || !_tagAt(bytes, 8, 'WAVE')) {
    throw FormatException('not a RIFF/WAVE file: $path');
  }
  var pos = 12;
  int? fmtTag;
  int? nChannels;
  int? sampleRate;
  int? bitsPerSample;
  int? blockAlign;
  int? dataOffset;
  int? dataLength;
  while (pos + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes.sublist(pos, pos + 4));
    final size =
        bytes[pos + 4] |
        (bytes[pos + 5] << 8) |
        (bytes[pos + 6] << 16) |
        (bytes[pos + 7] << 24);
    final body = pos + 8;
    if (id == 'fmt ' && body + 16 <= bytes.length) {
      var tag = bytes[body] | (bytes[body + 1] << 8);
      nChannels = bytes[body + 2] | (bytes[body + 3] << 8);
      sampleRate =
          bytes[body + 4] |
          (bytes[body + 5] << 8) |
          (bytes[body + 6] << 16) |
          (bytes[body + 7] << 24);
      blockAlign = bytes[body + 12] | (bytes[body + 13] << 8);
      bitsPerSample = bytes[body + 14] | (bytes[body + 15] << 8);
      if (tag == 0xFFFE && body + 26 <= bytes.length) {
        // WAVE_FORMAT_EXTENSIBLE：真正的格式码在 SubFormat GUID 的头 2 字节
        // （1 = PCM、3 = IEEE float）。libmpv 的 `ao=pcm` 在
        // `audio-format=float32` 下写的就是这个格式——不解析 GUID 就会把
        // float32 位模式当 int32 读，样本值完全错乱。
        final sub = bytes[body + 24] | (bytes[body + 25] << 8);
        if (sub == 1 || sub == 3) tag = sub;
      }
      fmtTag = tag;
    } else if (id == 'data') {
      dataOffset = body;
      dataLength = size;
    }
    pos = body + size + (size & 1);
  }
  if (fmtTag == null ||
      nChannels == null ||
      sampleRate == null ||
      bitsPerSample == null ||
      dataOffset == null ||
      dataLength == null) {
    throw FormatException('WAV missing fmt/data chunk: $path');
  }
  final bps = bitsPerSample ~/ 8;
  final align = blockAlign ?? (bps * nChannels);
  final maxBytes = bytes.length - dataOffset;
  final nBytes = dataLength > maxBytes ? maxBytes : dataLength;
  final frames = nBytes ~/ align;
  final out = Float64List(frames * nChannels);
  final bd = ByteData.sublistView(bytes);
  for (var f = 0; f < frames; f++) {
    for (var c = 0; c < nChannels; c++) {
      final off = dataOffset + f * align + c * bps;
      double v;
      if (fmtTag == 3) {
        if (bitsPerSample == 32) {
          v = bd.getFloat32(off, Endian.little);
        } else if (bitsPerSample == 64) {
          v = bd.getFloat64(off, Endian.little);
        } else {
          throw FormatException('unsupported float WAV bits $bitsPerSample');
        }
      } else if (fmtTag == 1 || fmtTag == 0xFFFE) {
        switch (bitsPerSample) {
          case 8:
            v = (bytes[off] - 128) / 128.0;
            break;
          case 16:
            v = bd.getInt16(off, Endian.little) / 32768.0;
            break;
          case 24:
            var raw =
                bytes[off] | (bytes[off + 1] << 8) | (bytes[off + 2] << 16);
            if (raw >= 0x800000) raw -= 0x1000000;
            v = raw / 8388608.0;
            break;
          case 32:
            v = bd.getInt32(off, Endian.little) / 2147483648.0;
            break;
          default:
            throw FormatException('unsupported PCM bits $bitsPerSample');
        }
      } else {
        throw FormatException('unsupported WAV format tag $fmtTag');
      }
      out[f * nChannels + c] = v;
    }
  }
  return WavData(sampleRate, nChannels, out);
}

bool _tagAt(Uint8List b, int off, String s) {
  for (var i = 0; i < s.length; i++) {
    if (b[off + i] != s.codeUnitAt(i)) return false;
  }
  return true;
}

/// Write [audio] as WAV. [bitsPerSample] is 16 / 24 (PCM) or 32 (IEEE float).
///
/// 32 位浮点**不做 ±1 裁剪**：解码器给的本来就是未限幅电平，裁剪会改掉
/// 波形（见 [readWav] 读到的 libmpv 输出）。16/24 位是定点，必须限幅。
void writeWav(String path, AudioBuffer audio, {int bitsPerSample = 24}) {
  if (bitsPerSample != 16 && bitsPerSample != 24 && bitsPerSample != 32) {
    throw ArgumentError('writeWav: bitsPerSample must be 16, 24 or 32');
  }
  final isFloat = bitsPerSample == 32;
  final nch = audio.nChannels;
  final frames = audio.length;
  final bytesPerSample = bitsPerSample ~/ 8;
  final blockAlign = nch * bytesPerSample;
  final dataLen = frames * blockAlign;
  final total = 44 + dataLen;
  final out = ByteData(total);
  final header = Uint8List.view(out.buffer);
  header.setRange(0, 4, 'RIFF'.codeUnits);
  out.setUint32(4, 36 + dataLen, Endian.little);
  header.setRange(8, 12, 'WAVE'.codeUnits);
  header.setRange(12, 16, 'fmt '.codeUnits);
  out.setUint32(16, 16, Endian.little);
  out.setUint16(20, isFloat ? 3 : 1, Endian.little); // PCM / IEEE float
  out.setUint16(22, nch, Endian.little);
  out.setUint32(24, audio.sampleRate, Endian.little);
  out.setUint32(28, audio.sampleRate * blockAlign, Endian.little);
  out.setUint16(32, blockAlign, Endian.little);
  out.setUint16(34, bitsPerSample, Endian.little);
  header.setRange(36, 40, 'data'.codeUnits);
  out.setUint32(40, dataLen, Endian.little);
  var off = 44;
  final maxPos = bitsPerSample == 16 ? 32767.0 : 8388607.0;
  final minNeg = bitsPerSample == 16 ? -32768.0 : -8388608.0;
  for (var i = 0; i < frames; i++) {
    for (var c = 0; c < nch; c++) {
      var v = audio.channels[c][i];
      if (v.isNaN) v = 0.0;
      if (isFloat) {
        out.setFloat32(off, v, Endian.little);
        off += 4;
        continue;
      }
      if (v > 1.0) v = 1.0;
      if (v < -1.0) v = -1.0;
      final scaled = (v * maxPos).roundToDouble();
      final iv = scaled < minNeg ? minNeg.toInt() : scaled.toInt();
      if (bitsPerSample == 16) {
        out.setInt16(off, iv, Endian.little);
        off += 2;
      } else {
        out.setUint16(off, iv & 0xFFFF, Endian.little);
        out.setUint8(off + 2, (iv >> 16) & 0xFF);
        off += 3;
      }
    }
  }
  final f = File(path);
  f.parent.createSync(recursive: true);
  f.writeAsBytesSync(header, flush: true);
}
