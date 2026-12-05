/// 长音频分段缓冲的灰度开关。
///
/// M3 只对长音频（15 分钟及以上）启用；短音频仍走原有的
/// 整份下载路径。需要整体回退时用：
///
/// ```text
/// flutter run --dart-define=BILIMUSIC_AUDIO_STREAM=false
/// ```
const bool kAudioStreamPlaybackEnabled = bool.fromEnvironment(
  'BILIMUSIC_AUDIO_STREAM',
  defaultValue: true,
);
