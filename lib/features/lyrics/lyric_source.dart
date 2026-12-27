/// 本地歌词来源的固定 id。
///
/// 列表首项恒为它（名字取曲名）。B 站流没有本地歌词可读，选中它等于
/// 「不要网络歌词」，因此 [LyricsService.fetchBySourceId] 对它直接返回 null。
const String localLyricSourceId = 'local';

/// 用户上传 / 调整过偏移的自定义歌词来源固定 id。
const String customLyricSourceId = 'custom';

/// 自动搜索、预选并缓存的歌词显示名称。
const String autoLyricCachedName = '本地缓存';

/// 自定义歌词显示名称前缀。
const String customLyricNamePrefix = '自定义 - ';

/// 歌词归属：自动搜索 / 预选（auto）还是用户上传 / 调偏移（custom）。
enum LyricKind {
  auto,
  custom;

  static LyricKind parse(Object? raw) {
    return raw?.toString() == custom.name ? custom : auto;
  }
}

/// 把基础名称格式化为自定义歌词名称。
///
/// 已经带前缀时原样返回，避免重复叠加 `自定义 - 自定义 - ...`。
String customLyricDisplayName(String name) {
  final trimmed = name.trim();
  if (trimmed.startsWith(customLyricNamePrefix)) return trimmed;
  return '$customLyricNamePrefix$trimmed';
}

/// 歌词来源数据类
class LyricSource {
  final String id;
  final String name;

  /// 来源归属（auto / custom）。
  final LyricKind kind;

  const LyricSource({
    required this.id,
    required this.name,
    this.kind = LyricKind.auto,
  });

  bool get isAuto => kind == LyricKind.auto;
  bool get isCustom => kind == LyricKind.custom;

  @override
  String toString() => name;
}
