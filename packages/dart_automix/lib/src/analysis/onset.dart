import 'dart:math' as math;
import 'dart:typed_data';

import '../core/dsp_math.dart';
import '../core/fft.dart';
import 'mathx.dart';

const int hopAnalysis = 512;
const int nFftAnalysis = 2048;
const int nMelsAnalysis = 128;

/// Slaney mel scale, matching `librosa.hz_to_mel(htk=False)`.
double hzToMel(double hz) {
  const fSp = 200.0 / 3.0;
  const minLogHz = 1000.0;
  const minLogMel = minLogHz / fSp;
  const logStep = 0.06875177742094912; // ln(6.4) / 27
  if (hz < minLogHz) return hz / fSp;
  return minLogMel + math.log(hz / minLogHz) / logStep;
}

/// Inverse of [hzToMel].
double melToHz(double mel) {
  const fSp = 200.0 / 3.0;
  const minLogHz = 1000.0;
  const minLogMel = minLogHz / fSp;
  const logStep = 0.06875177742094912;
  if (mel < minLogMel) return fSp * mel;
  return minLogHz * math.exp(logStep * (mel - minLogMel));
}

/// Sparse triangular mel filterbank, built exactly like
/// `librosa.filters.mel(norm='slaney', htk=False)`.
class MelBank {
  final int nMels;
  final int nBins;
  final List<Int32List> bins;
  final List<Float64List> weights;

  MelBank._(this.nMels, this.nBins, this.bins, this.weights);

  factory MelBank(int sampleRate, int nFft, int nMels, {double? fmax}) {
    final nyquist = sampleRate / 2.0;
    final top = math.min(fmax ?? nyquist, nyquist);
    final nBins = 1 + nFft ~/ 2;
    final binHz = sampleRate / nFft;
    final melLo = hzToMel(0.0);
    final melHi = hzToMel(top);
    final melF = Float64List(nMels + 2);
    for (var i = 0; i < nMels + 2; i++) {
      melF[i] = melToHz(melLo + (melHi - melLo) * i / (nMels + 1));
    }
    final fdiff = Float64List(nMels + 1);
    for (var i = 0; i < nMels + 1; i++) {
      fdiff[i] = melF[i + 1] - melF[i];
    }
    final bins = <Int32List>[];
    final weights = <Float64List>[];
    for (var m = 0; m < nMels; m++) {
      final idx = <int>[];
      final wts = <double>[];
      final lo = math.min(melF[m], melF[m + 2]);
      final hi = math.max(melF[m], melF[m + 2]);
      final k0 = math.max(0, (lo / binHz).floor() - 1);
      final k1 = math.min(nBins, (hi / binHz).ceil() + 2);
      for (var k = k0; k < k1; k++) {
        final f = k * binHz;
        final lower = (f - melF[m]) / fdiff[m];
        final upper = (melF[m + 2] - f) / fdiff[m + 1];
        var w = lower < upper ? lower : upper;
        if (w < 0) w = 0;
        if (w > 0) {
          idx.add(k);
          wts.add(w);
        }
      }
      final enorm = 2.0 / (melF[m + 2] - melF[m]);
      bins.add(Int32List.fromList(idx));
      weights.add(Float64List.fromList([for (final w in wts) w * enorm]));
    }
    return MelBank._(nMels, nBins, bins, weights);
  }
}

/// Result of the analysis front end: onset envelope plus the linear-power
/// band energy envelopes the downbeat / structure stages need.
class OnsetFeatures {
  /// Median-normalised onset strength, one value per STFT frame.
  final Float64List env;

  /// `low` (30-150 Hz), `mid` (150-3500), `high` (3500-Nyq), `full`.
  final Map<String, Float64List> bands;

  /// Number of STFT frames (`1 + samples ~/ hop`).
  final int frames;

  const OnsetFeatures({
    required this.env,
    required this.bands,
    required this.frames,
  });
}

/// The engine front end (`engine/analysis.py::onset_envelope` +
/// `linear_band_energies`), computed in a single STFT pass.
///
/// * mel power (n_fft=2048, hop=512, n_mels=128, Slaney norm) ->
///   `power_to_db(ref=max, top_db=80)`
/// * librosa `onset_strength(S=S_db, aggregate=median, detrend=False)`:
///   `median_m max(0, S[m, t-2] - S[m, t-3])` (lag=1 plus the
///   `n_fft//(2*hop)=2` frame centring offset, zero padded at the front)
/// * 1 s median-filter normalisation:
///   `env / (median_filter(env, win) + 1e-3*max(env) + 1e-9)`,
///   `win = max(3, round(sr/hop) | 1)`
/// * linear band RMS envelopes: `sqrt(sum_bins |STFT|^2)` per band.
OnsetFeatures computeOnsetFeatures(
  Float64List samples,
  int sampleRate, {
  int nFft = nFftAnalysis,
  int hop = hopAnalysis,
  int nMels = nMelsAnalysis,
}) {
  final frames = 1 + samples.length ~/ hop;
  final half = nFft ~/ 2;
  final window = hannPeriodic(nFft);
  final bank = MelBank(sampleRate, nFft, nMels);
  final nBins = 1 + nFft ~/ 2;
  final plan = FftPlan(nFft);
  final buf = Float64x2List(nFft);
  final power = Float64List(nBins);

  // mel power laid out frame-major: t*nMels + m
  final melPower = Float32List(frames * nMels);
  final low = Float64List(frames);
  final mid = Float64List(frames);
  final high = Float64List(frames);
  final full = Float64List(frames);

  // band masks from librosa.fft_frequencies(sr, n_fft)
  final binHz = sampleRate / nFft;
  final lowLo = (30.0 / binHz).ceil(); // first bin with f >= 30
  var lowHi = 0; // last bin with f < 150
  for (var k = 0; k < nBins; k++) {
    if (k * binHz < 150.0) {
      lowHi = k;
    } else {
      break;
    }
  }
  var midLo = 0;
  for (var k = 0; k < nBins; k++) {
    if (k * binHz >= 150.0) {
      midLo = k;
      break;
    }
  }
  var midHi = 0;
  for (var k = 0; k < nBins; k++) {
    if (k * binHz < 3500.0) {
      midHi = k;
    } else {
      break;
    }
  }
  final highLo = midHi + 1;
  final highHi = nBins - 1; // f <= sr/2 always holds for the last bin

  const powerFloor = 1e-10;
  var maxMel = 0.0;

  for (var t = 0; t < frames; t++) {
    final start = t * hop - half;
    for (var i = 0; i < nFft; i++) {
      final s = start + i;
      final v = (s >= 0 && s < samples.length) ? samples[s] : 0.0;
      buf[i] = Float64x2(v * window[i], 0.0);
    }
    plan.forwardInPlace(buf);
    for (var k = 0; k < nBins; k++) {
      final c = buf[k];
      power[k] = c.x * c.x + c.y * c.y;
    }

    final row = t * nMels;
    for (var m = 0; m < nMels; m++) {
      final idx = bank.bins[m];
      final wts = bank.weights[m];
      var p = 0.0;
      for (var j = 0; j < idx.length; j++) {
        p += wts[j] * power[idx[j]];
      }
      melPower[row + m] = p;
      if (p > maxMel) maxMel = p;
    }

    var accLow = 0.0, accMid = 0.0, accHigh = 0.0, accFull = 0.0;
    for (var k = 0; k < nBins; k++) {
      final p = power[k];
      accFull += p;
      if (k >= lowLo && k <= lowHi) accLow += p;
      if (k >= midLo && k <= midHi) accMid += p;
      if (k >= highLo && k <= highHi) accHigh += p;
    }
    low[t] = math.sqrt(accLow);
    mid[t] = math.sqrt(accMid);
    high[t] = math.sqrt(accHigh);
    full[t] = math.sqrt(accFull);
  }

  // power_to_db(S, ref=max, amin=1e-10, top_db=80)
  final refDb = 10.0 * math.log(math.max(maxMel, powerFloor)) / math.ln10;
  var maxDb = double.negativeInfinity;
  for (var t = 0; t < frames; t++) {
    final row = t * nMels;
    for (var m = 0; m < nMels; m++) {
      final p = melPower[row + m];
      final v = 10.0 * math.log(p > powerFloor ? p : powerFloor) / math.ln10;
      melPower[row + m] = v - refDb;
      if (melPower[row + m] > maxDb) maxDb = melPower[row + m];
    }
  }
  final floorDb = maxDb - 80.0;
  for (var i = 0; i < melPower.length; i++) {
    if (melPower[i] < floorDb) melPower[i] = floorDb;
  }

  // onset_strength(S=S_db, lag=1, center=True, aggregate=median)
  final env = Float64List(frames);
  final diffs = Float64List(nMels);
  for (var t = 3; t < frames; t++) {
    final cur = (t - 2) * nMels;
    final prev = (t - 3) * nMels;
    for (var m = 0; m < nMels; m++) {
      final d = melPower[cur + m] - melPower[prev + m];
      diffs[m] = d > 0 ? d : 0.0;
    }
    env[t] = medianOf(diffs);
  }

  // ~1 s median-filter normalisation
  var envMax = 0.0;
  for (final v in env) {
    if (v > envMax) envMax = v;
  }
  final win = math.max(3, rintHalfEven(sampleRate / hop) | 1);
  final base = medianFilter1d(env, win);
  final denomFloor = 1e-3 * envMax + 1e-9;
  for (var i = 0; i < frames; i++) {
    env[i] = env[i] / (base[i] + denomFloor);
  }

  return OnsetFeatures(
    env: env,
    bands: {'low': low, 'mid': mid, 'high': high, 'full': full},
    frames: frames,
  );
}
