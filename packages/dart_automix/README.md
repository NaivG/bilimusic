# dart_automix — AutoMix v2 纯 Dart 引擎

AutoMix v2 的纯 Dart 实现。

**分析**一首曲子的 PCM、为一对曲目**规划**过渡点、把「A 尾 + B 头」**渲染**成一段 EQ 交叉片段。

解码、播放、文件缓存都不在本包内：宿主用 libmpv 的 `ao=pcm` 解码，过渡由
播放器播放渲染好的片段完成。本包无 Flutter 依赖，可在任意 isolate 里跑。

## 算法要点

- **联合选点**：在多个出口 × 入口 × 小节数候选上联合打分。除能量、能量趋势
  与时间偏好外，还比较重叠段的局部和声一致性（逐小节色度）、单音/和弦冲突、
  交接前后两小节的音色/能量/立体声宽度连续性、节拍重音型（groove）以及
  前景/人声重叠。
- **立体声前景/人声保护**：分析 22.05 kHz 立体声 PCM 时，运行中心/侧向
  前景检测（2048 点 STFT 在 22.05 kHz 下与 4096 点 @44.1 kHz 的频点和窗长
  一致），产出每小节 `bar_vocal` / `bar_vocal_max` / `bar_width`。
  单声道输入自动跳过这些特征。
- **乐句/段落**：每小节色度（`bar_chroma`）参与段落新颖度与局部和声判断；
  小节级切点在全曲能量、频段、色度与前景变化处获得加分。
- **共享逐拍 tempo curve**：`beatmatch_blend` 的重叠双方共享一条时间线：
  首拍保持 A 的原生速度，末拍到达 B 的原生速度，中间逐拍按灵活性权重过渡；
  唱句与人声重叠、共同强重音处的权重更低，变速更多落在空隙里。计划里
  `stretch.curve` 记录 `beats`、`boundaries_s`、逐拍 `stretch_a` /
  `stretch_b` 与 `flexibility`；A 尾与 B 头的原生消费时长分别为
  `a_source_s` / `b_source_s`，片段输出时长是曲线总长（`overlap.duration_s`）。
- **分段 / 逐拍时间映射渲染**：`renderEqTransitionSegment(..., tempoCurve: ...)`
  用确定性 WSOLA（保持音高）按逐拍映射同时拉伸 A、B 到共享输出时间线；
  未传曲线时按 `aStretchRatio` 做常数变速。`autoParams()` 把
  `max_overlap_s` 设为 12 s，与播放器 12 s 片段上限一致。

## 模式

`mode` 只有 `beatmatch_blend` / `filter_swap` / `crossfade`（外加输入用的
`auto`）。`echo_out` 与 `hard_cut` 不再是独立模式，相应兜底情形统一使用
`crossfade`（固定 `crossfade_s`，默认 3 s 的等功率交叉），并在
`fallback.warnings` 里记 `echo_out_removed:*`。

## 用法

```dart
import 'package:dart_automix/dart_automix.dart';

const engine = AutomixEngine();               // wantChroma: false 可跳过调性分析

// 1) 分析：解码后的 PCM（推荐 22.05 kHz；立体声可启用前景/人声估计）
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
  （不支持 `echo_out` / `hard_cut`，传入会抛 `ArgumentError`）。
- `beatmatchBlend` 下共享曲线放在 `stretch.curve`，可用 `plan.tempoCurve`
  直接取 `TempoCurve`；渲染时把 A 尾按 `a_source_s`、B 头按
  `b_source_s` 解码后传 `tempoCurve:`，输出长度由曲线的 `duration_s`
  决定。播放器侧 B 的接续点是 `entry + b_source_s`。
- `renderEqTransitionSegment(..., aStretchRatio: ratio)` 支持常数变速：
  没有 `tempoCurve` 时在 `beatmatchBlend` 下只对 A 执行保调 WSOLA，
  输出长度以 B 片段为准。

## 模块

| 路径 | 职责 |
|---|---|
| `lib/src/api/` | 公开面：`DecodedAudio`、`TrackAnalysis`、`AutomixPlan`、`AutomixEngine`、EQ 片段渲染、WAV 读写 |
| `lib/src/core/` | AudioBuffer、FFT（fftea 封装）、scipy 兼容 Butterworth/SOS、重采样、WAV 读写、BS.1770 响度/真峰、共享逐拍 TempoCurve |
| `lib/src/analysis/` | mel onset、tempogram tempo、DP beat tracking、常量拍网格、downbeat、energy/structure、sections、立体声前景/人声概率、LUFS |
| `lib/src/align/` | 单曲 onset 吸附、拍网格周期（AC/comb）、phase-lock/漂移报告 |
| `lib/src/chroma/` | librosa 兼容 CQT → chroma_cens、Krumhansl-Kessler 调性 + Camelot |
| `lib/src/planner/` | preset/参数合并、出口/入口打分、overlap 夹取、fallback |
| `lib/src/render/` | LR4 分频、filter_swap 扫频、等功率交叉、WSOLA 保调变速（常数 / 逐拍映射）、响度归一、true-peak limiter |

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

## 致谢

原型引擎与算法实现参考了以下项目与资料：

- [Motto-Mix](https://github.com/xenith198/Motto-Mix)：前景/人声检测、乐句分段与共享逐拍 tempo curve。
- Apple Music AutoMix
- [pyCrossfade](https://github.com/oguzhan-yilmaz/pyCrossfade)
- [Mixxx AutoDJ](https://github.com/mixxxdj/mixxx)
- [MZehren/Automix](https://github.com/MZehren/Automix)
- [DJtransGAN](https://github.com/ChenPaulYu/DJtransGAN)
- [veloura-audio](https://github.com/VelouraAudio/veloura-audio)
