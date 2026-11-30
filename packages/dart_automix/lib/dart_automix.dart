/// AutoMix v2 引擎（Dart 移植）的**库入口**。
///
/// 这一层做三件事：把 PCM 分析成结构化特征，把两首曲子的分析结果规划成
/// 一次过渡，并把「A 尾 + B 头」渲染成一段 EQ 交叉片段。整曲解码、整曲
/// 渲染、文件缓存都不在这里——播放器用 libmpv 的 `ao=pcm` 解码，过渡由
/// 播放器播放这段预渲染片段完成。
///
/// ```dart
/// import 'package:dart_automix/dart_automix.dart';
///
/// final engine = AutomixEngine();
/// final a = engine.analyze(decodedA, id: 'a');
/// final b = engine.analyze(decodedB, id: 'b');
/// final plan = engine.plan(a, b);          // mode=auto 由规则决定
/// print('${plan.aExitSeconds} → ${plan.bEntrySeconds} / ${plan.overlapSeconds}s');
///
/// final segment = renderEqTransitionSegment(
///   aTail: aTail,
///   bHead: bHead,
///   mode: plan.mode,
/// );
/// ```
library;

export 'src/api/automix_engine.dart';
export 'src/api/automix_plan.dart';
export 'src/api/decoded_audio.dart';
export 'src/api/eq_transition.dart';
export 'src/api/track_analysis.dart';
export 'src/api/wav_io.dart';
