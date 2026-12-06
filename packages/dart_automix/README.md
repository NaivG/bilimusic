# dart_automix — AutoMix v2 纯 Dart 引擎

AutoMix v2 的纯 Dart 实现。

**分析**一首曲子的 PCM、为一对曲目**规划**过渡点、把「A 尾 + B 头」**渲染**成一段 EQ 交叉片段。

解码、播放、文件缓存都不在本包内：宿主用 libmpv 的 `ao=pcm` 解码，过渡由
播放器播放渲染好的片段完成。本包无 Flutter 依赖，可在任意 isolate 里跑。

## 模式

`mode` 只有 `beatmatch_blend` / `filter_swap` / `crossfade`（外加输入用的
`auto`）。`echo_out` 与 `hard_cut` 两个模式已移除：原来会落它们的兜底情形
一律改为 `crossfade`（固定 `crossfade_s`，默认 3 s 的等功率交叉），并在
`fallback.warnings` 里记 `echo_out_removed:*`。

## 用法

```dart
import 'package:dart_automix/dart_automix.dart';

const engine = AutomixEngine();               // wantChroma: false 可跳过调性分析

// 1) 分析：解码后的 PCM（推荐 22.05 kHz 单声道 Float32）
final a = engine.analyze(DecodedAudio.mono(samplesA, 22050), id: 'track-a');
final b = engine.analyze(DecodedAudio.mono(samplesB, 22050), id: 'track-b');

// 2) 规划：mode=auto，由规则在 beatmatch / filter_swap / crossfade 之间选
final plan = engine.plan(a, b);

print('A 退出 ${plan.aExitSeconds}s → B 进入 ${plan.bEntrySeconds}s，'
      '过渡 ${plan.overlapSeconds}s（${plan.mode.json}）');
```

- `TrackAnalysis.toJson()` / `AutomixPlan.toJson()` 都是纯 JSON，可直接当缓存值。
- `plan.isUsable` 用来判断时间点是否自洽；播放器侧再用 `playerOverlapSeconds`
  （已夹在 1.5–12 s）兜底。
- `crossfade` 的窗口由 `crossfade_s`（默认 3 s，夹在 1.5–12 s）决定，**不按小节
  对齐**，并会被 A 尾 / B 头的可用余量夹短；`overlap.bars` 恒为 0。
- 想强制模式/小节数：`engine.plan(a, b, modeOverride: 'filter_swap', barsOverride: 4)`
  （`hard_cut` 已移除，传它会抛 `ArgumentError`）。

## 模块

| 路径 | 职责 |
|---|---|
| `lib/src/api/` | 公开面：`DecodedAudio`、`TrackAnalysis`、`AutomixPlan`、`AutomixEngine`、EQ 片段渲染、WAV 读写 |
| `lib/src/core/` | AudioBuffer、FFT（fftea 封装）、scipy 兼容 Butterworth/SOS、重采样、WAV 读写、BS.1770 响度/真峰 |
| `lib/src/analysis/` | mel onset、tempogram tempo、DP beat tracking、常量拍网格、downbeat、energy/structure、sections、LUFS |
| `lib/src/align/` | 单曲 onset 吸附、拍网格周期（AC/comb）、phase-lock/漂移报告 |
| `lib/src/chroma/` | librosa 兼容 CQT → chroma_cens、Krumhansl-Kessler 调性 + Camelot |
| `lib/src/planner/` | preset/参数合并、出口/入口打分、overlap 夹取、fallback |
| `lib/src/render/` | LR4 分频、filter_swap 扫频、等功率交叉、响度归一、true-peak limiter |

## 边界

本包只处理**已经解码好的 PCM**，不做整曲渲染，也不碰播放编排：

- 不提供 `analyzeFile()` / `planFiles()` 这类需要自己拿文件路径的入口；
- 不调用 ffmpeg 或任何外部进程；
- 不做整曲混音（4 分钟 48 kHz 立体声单份 `AudioBuffer` 就要 184 MB，
  峰值同时存活十余份，移动端不划算）。过渡只渲染 1.5–12 s 的片段。

## 测试

```powershell
cd packages/dart_automix
dart analyze
dart test                 # analysis / chroma / planner / core / api
dart test test/api_test.dart
```

`test/api_test.dart` 用合成拍点音频跑通 analyze → plan。
