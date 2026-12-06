/// 音频分段缓冲的总开关。
///
/// 在线播放（含短音频）统一走 `AudioStreamManager`；关闭后回退旧的
/// `getAudioUrl` 整份下载。OHOS 等验证不了 loopback `HttpServer` 的平台也
/// 走这条回退。需要整体回退时用：
///
/// ```text
/// flutter run --dart-define=BILIMUSIC_AUDIO_STREAM=false
/// ```
const bool kAudioStreamPlaybackEnabled = bool.fromEnvironment(
  'BILIMUSIC_AUDIO_STREAM',
  defaultValue: true,
);
