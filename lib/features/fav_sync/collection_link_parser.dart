/// 收藏夹 / 视频列表链接类型。
enum CollectionLinkKind {
  /// `/list/ml<id>`：B 站收藏夹。
  favorite,

  /// `/playlist/pl<id>` 或 `/list/pl<id>`：视频列表 / 播放列表。
  playlist,
}

/// 解析后的合集类链接。
class CollectionLink {
  final CollectionLinkKind kind;
  final int id;
  final Uri uri;

  /// 视频列表页面的 `page_type`（普通列表 / UGC 合集等），缺省为 3。
  final int pageType;

  const CollectionLink({
    required this.kind,
    required this.id,
    required this.uri,
    this.pageType = 3,
  });

  String get idText => '$id';
}

/// 链接解析失败（非 B 站链接、不支持的页面、缺少 id 等）。
class CollectionLinkParseException implements Exception {
  final String message;

  const CollectionLinkParseException(this.message);

  @override
  String toString() => message;
}

/// 解析 B 站收藏夹 / 视频列表链接。
///
/// 支持：
///   * `https://www.bilibili.com/list/ml1248143569`
///   * `https://m.bilibili.com/playlist/pl1248143569`
///   * `https://www.bilibili.com/list/pl1248143569`
///   * `b23.tv` / `bili2233.cn` 短链（通过重定向解析）
///   * 分享文案里夹带的链接（自动提取第一个 URL）
Future<CollectionLink> parseCollectionLink(
  String raw, {
  Future<String> Function(String url)? resolveShortLink,
}) async {
  var text = raw.trim();
  if (text.isEmpty) {
    throw const CollectionLinkParseException('请输入收藏夹或视频列表链接');
  }

  final embedded = RegExp(r'https?://[^\s]+').firstMatch(text);
  if (embedded != null) text = embedded.group(0)!;

  var uri = Uri.tryParse(text);
  if (uri == null || !uri.hasScheme) {
    if (text.startsWith('b23.tv/') || text.startsWith('bili2233.cn/')) {
      uri = Uri.tryParse('https://$text');
    }
  }
  if (uri == null || !uri.hasAuthority) {
    throw const CollectionLinkParseException('这是一个无效的链接');
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    throw const CollectionLinkParseException('仅支持 http/https 链接');
  }

  if (_isShortHost(uri.host)) {
    if (resolveShortLink == null) {
      throw const CollectionLinkParseException('解析短链需要网络能力，请通过导入服务重试');
    }
    final resolved = await resolveShortLink(uri.toString());
    final target = Uri.tryParse(resolved);
    if (target == null) {
      throw const CollectionLinkParseException('短链解析失败');
    }
    uri = target;
  }

  if (!_isBiliHost(uri.host)) {
    throw const CollectionLinkParseException('仅支持 bilibili.com 的收藏夹或视频列表链接');
  }

  final path = uri.path;
  final favMatch = RegExp(r'^/(?:list|medialist/detail)/ml(\d+)(?:/.*)?$')
      .firstMatch(path);
  if (favMatch != null) {
    return _build(favMatch.group(1)!, CollectionLinkKind.favorite, uri);
  }

  final playlistMatch = RegExp(r'^/(?:playlist|list)/pl(\d+)(?:/.*)?$')
      .firstMatch(path);
  if (playlistMatch != null) {
    return _build(playlistMatch.group(1)!, CollectionLinkKind.playlist, uri);
  }

  // 空间收藏夹页：space.bilibili.com/<mid>/favlist?fid=<id>
  if (uri.host == 'space.bilibili.com' && path.endsWith('/favlist')) {
    final fid = uri.queryParameters['fid'];
    if (fid != null) {
      final parsed = int.tryParse(fid);
      if (parsed != null && parsed > 0) {
        return CollectionLink(
          kind: CollectionLinkKind.favorite,
          id: parsed,
          uri: uri,
          pageType: _parsePageType(uri),
        );
      }
    }
  }

  throw const CollectionLinkParseException(
    '暂只支持收藏夹（/list/ml...）和视频列表（/playlist/pl...）链接',
  );
}

CollectionLink _build(String digits, CollectionLinkKind kind, Uri uri) {
  final id = int.tryParse(digits);
  if (id == null || id <= 0) {
    throw const CollectionLinkParseException('链接里的收藏夹/列表 id 无效');
  }
  return CollectionLink(
    kind: kind,
    id: id,
    uri: uri,
    pageType: _parsePageType(uri),
  );
}

int _parsePageType(Uri uri) {
  final raw =
      uri.queryParameters['page_type'] ?? uri.queryParameters['pageType'];
  final parsed = int.tryParse(raw ?? '');
  return parsed != null && parsed > 0 ? parsed : 3;
}

bool _isShortHost(String host) =>
    host == 'b23.tv' || host == 'bili2233.cn' || host.endsWith('.b23.tv');

bool _isBiliHost(String host) =>
    host == 'bilibili.com' ||
    host.endsWith('.bilibili.com') ||
    host == 'bilibili.tv' ||
    host.endsWith('.bilibili.tv');
