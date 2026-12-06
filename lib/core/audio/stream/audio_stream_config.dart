/// 音频分段缓冲的总开关。
///
/// 在线播放（含短音频）统一走 `AudioStreamManager`；关闭后回退旧的
/// `getAudioUrl` 整份下载。需要整体回退时用：
///
/// ```text
/// flutter run --dart-define=BILIMUSIC_AUDIO_STREAM=false
/// ```
const bool kAudioStreamPlaybackEnabled = bool.fromEnvironment(
  'BILIMUSIC_AUDIO_STREAM',
  defaultValue: true,
);
