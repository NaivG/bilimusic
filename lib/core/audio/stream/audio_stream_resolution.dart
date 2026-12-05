/// 播放源的解析结果：本地文件或待分段的在线流。
///
/// `ApiService.resolveStream` 只负责决定「从哪儿播」，不负责下载；长音频的
/// 在线流交给 `AudioStreamManager`，离线 / 临时缓存与充电试看仍然直接返回
/// 本地文件路径。
library;

/// 一首曲目在某一音质下的可播放源。
final class AudioStreamResolution {
  /// 没有任何可用源（接口失败 / 没有 DASH / 没有 cid）。
  const AudioStreamResolution.empty()
    : path = '',
      url = '',
      qualityId = '',
      cid = '',
      size = 0;

  /// 本地文件：离线缓存、临时缓存或充电试看片段。
  const AudioStreamResolution.local({
    required this.path,
    required this.qualityId,
    this.cid = '',
  }) : url = '',
       size = 0;

  /// 在线 DASH 流。`size` 为 0 表示服务端没有给出长度，由首个 206 学。
  const AudioStreamResolution.remote({
    required this.url,
    required this.qualityId,
    required this.cid,
    required this.size,
  }) : path = '';

  /// 本地文件绝对路径；在线流时为空。
  final String path;

  /// 在线流的 base URL；本地源时为空。
  final String url;

  /// 实际命中的音质代码（30xxx / kPreviewQualityId）。
  final String qualityId;

  /// 解析时使用的分 P cid；用于分片目录 key 与 URL 刷新。
  final String cid;

  /// 在线流的字节长度；未知为 0。
  final int size;

  bool get isEmpty => path.isEmpty && url.isEmpty;

  bool get isLocal => path.isNotEmpty;

  bool get isRemote => url.isNotEmpty;

  @override
  String toString() => isLocal
      ? 'AudioStreamResolution.local($path, q$qualityId)'
      : isRemote
      ? 'AudioStreamResolution.remote(q$qualityId, $size B)'
      : 'AudioStreamResolution.empty()';
}
