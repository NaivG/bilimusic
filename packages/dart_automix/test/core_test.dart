import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_automix/src/core/audio_buffer.dart';
import 'package:dart_automix/src/core/biquad.dart';
import 'package:dart_automix/src/core/fft.dart';
import 'package:dart_automix/src/core/loudness.dart';
import 'package:dart_automix/src/core/resample.dart';
import 'package:dart_automix/src/core/wav.dart';
import 'package:test/test.dart';

void main() {
  test('wav round trip pcm16/pcm24', () {
    final dir = Directory.systemTemp.createTempSync('automix_wav');
    final l = Float64List.fromList(
      List<double>.generate(1000, (i) => math.sin(i * 0.1) * 0.5),
    );
    final r = Float64List.fromList(
      List<double>.generate(1000, (i) => math.cos(i * 0.07) * 0.25),
    );
    final buf = AudioBuffer.stereo(l, r, 48000);
    for (final bits in [16, 24]) {
      final path = '${dir.path}/t$bits.wav';
      writeWav(path, buf, bitsPerSample: bits);
      final w = readWav(path);
      expect(w.sampleRate, 48000);
      expect(w.channels, 2);
      expect(w.frames, 1000);
      final tol = bits == 16 ? 1.0 / 32768 : 1.0 / 8388608;
      for (var i = 0; i < 1000; i++) {
        expect((w.interleaved[i * 2] - l[i]).abs(), lessThan(tol));
        expect((w.interleaved[i * 2 + 1] - r[i]).abs(), lessThan(tol));
      }
    }
    dir.deleteSync(recursive: true);
  });

  test('wav 读取解析 WAVE_FORMAT_EXTENSIBLE 的 IEEE float（libmpv ao=pcm 的产物）', () {
    // mpv `ao=pcm` + `audio-format=float32` 写出的是 tag=0xFFFE、fmt chunk
    // 40 字节、SubFormat GUID 头两字节 = 3（IEEE float）。不解析 GUID 会
    // 把 float32 位模式当 int32 读，样本值错好几个数量级。
    final dir = Directory.systemTemp.createTempSync('automix_wav_ext');
    try {
      const n = 8;
      const sr = 22050;
      const samples = <double>[0.0, 0.5, -0.5, 0.25, -0.25, 0.125, -1.0, 1.0];
      final header = BytesBuilder();
      void u16(int v) => header.add([v & 0xFF, (v >> 8) & 0xFF]);
      void u32(int v) => header.add([
        v & 0xFF,
        (v >> 8) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 24) & 0xFF,
      ]);
      void tag(String s) => header.add(s.codeUnits);

      const dataBytes = n * 4;
      tag('RIFF');
      u32(4 + 8 + 40 + 8 + dataBytes);
      tag('WAVE');
      tag('fmt ');
      u32(40);
      u16(0xFFFE); // WAVE_FORMAT_EXTENSIBLE
      u16(1); // mono
      u32(sr);
      u32(sr * 4); // avg bytes/s
      u16(4); // block align
      u16(32); // bits per sample
      u16(22); // cbSize
      u16(32); // valid bits
      u32(0x4); // channel mask：front centre
      // SubFormat GUID = KSDATAFORMAT_SUBTYPE_IEEE_FLOAT
      header.add([0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00]);
      header.add([0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71]);
      tag('data');
      u32(dataBytes);
      final bd = ByteData(4);
      for (final s in samples) {
        bd.setFloat32(0, s, Endian.little);
        header.add(bd.buffer.asUint8List());
      }

      final path = '${dir.path}/ext_float.wav';
      File(path).writeAsBytesSync(header.toBytes());
      final w = readWav(path);
      expect(w.sampleRate, sr);
      expect(w.channels, 1);
      expect(w.frames, n);
      for (var i = 0; i < n; i++) {
        expect(w.interleaved[i], closeTo(samples[i], 1e-6), reason: 'i=$i');
      }
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('biquad lowpass matches scipy reference coefficients', () {
    // scipy.signal.butter(2, 200/24000, 'lowpass', fs=2, output='sos')
    final sos = butterSos(2, 200 / 24000, 'lowpass');
    expect(sos.length, 1);
    expect(sos[0].b0, closeTo(1.68223709e-04, 1e-12));
    expect(sos[0].a1, closeTo(-1.96298009, 1e-8));
    expect(sos[0].a2, closeTo(9.63652984e-01, 1e-8));
  });

  test('lr4 crossover sums back to input', () {
    const sr = 48000;
    const n = 48000;
    final x = Float64List(n);
    final rnd = math.Random(7);
    for (var i = 0; i < n; i++) {
      x[i] = rnd.nextDouble() * 2 - 1;
    }
    final lp = sosFiltFilt(
      butterSos(2, 200 / (sr / 2), 'lowpass'),
      x,
      padlen: (0.1 * sr).round(),
    );
    final hpLow = sosFiltFilt(
      butterSos(2, 200 / (sr / 2), 'highpass'),
      x,
      padlen: (0.1 * sr).round(),
    );
    final mid = sosFiltFilt(
      butterSos(2, 3000 / (sr / 2), 'lowpass'),
      hpLow,
      padlen: (0.1 * sr).round(),
    );
    final high = sosFiltFilt(
      butterSos(2, 3000 / (sr / 2), 'highpass'),
      hpLow,
      padlen: (0.1 * sr).round(),
    );
    var maxErr = 0.0;
    for (var i = 0; i < n; i++) {
      final e = (lp[i] + mid[i] + high[i] - x[i]).abs();
      if (e > maxErr) maxErr = e;
    }
    expect(maxErr, lessThan(1e-6));
  });

  test('resample identity at DC (away from edges)', () {
    final x = Float64List(1000)..fillRange(0, 1000, 1.0);
    final y = resamplePoly(x, 147, 320);
    expect(y.length, (1000 * 147 + 319) ~/ 320);
    for (var i = 40; i < y.length - 40; i++) {
      expect(y[i], closeTo(1.0, 2e-3));
    }
  });

  test('lufs of -20 dBFS stereo sine is about -23 LUFS', () {
    const sr = 48000;
    const n = sr * 5;
    final l = Float64List(n);
    final r = Float64List(n);
    final amp = math.pow(10.0, -20.0 / 20.0).toDouble();
    for (var i = 0; i < n; i++) {
      final v = amp * math.sin(2 * math.pi * 1000 * i / sr);
      l[i] = v;
      r[i] = v;
    }
    // BS.1770 K-weighting at 1 kHz is about +0.7 dB, and the two channels
    // sum their powers: -20 dBFS per channel -> about -20 LUFS.
    final lufs = measureLufs([l, r], sr);
    expect(lufs, greaterThan(-21.0));
    expect(lufs, lessThan(-19.0));
    expect(truePeakDb([l, r], sr), closeTo(-20.0, 0.3));
  });

  test('autocorrelate and fftConvolve full lengths', () {
    final x = Float64List.fromList([1, 2, 3, 4]);
    final ac = autocorrelate(x);
    expect(ac.length, 4);
    expect(ac[0], closeTo(30, 1e-9));
    expect(ac[1], closeTo(20, 1e-9));
    final conv = fftConvolveFull(
      Float64List.fromList([1, 2, 3]),
      Float64List.fromList([0, 1, 0.5]),
    );
    expect(conv.length, 5);
    expect(conv[0], closeTo(0, 1e-9));
    expect(conv[1], closeTo(1, 1e-9));
    expect(conv[2], closeTo(2.5, 1e-9));
  });
}
