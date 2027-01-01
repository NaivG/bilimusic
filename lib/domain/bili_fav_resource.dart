import 'package:bilimusic/domain/artist.dart';
import 'package:bilimusic/shared/utils/title_meta_filter.dart';

/// 收藏夹资源分页结果。
class FavResourcePage {
  final List<FavResource> resources;
  final bool hasMore;
  final String title;
  final String cover;
  final int mediaCount;

  const FavResourcePage({
    required this.resources,
    required this.hasMore,
    this.title = '',
    this.cover = '',
    this.mediaCount = 0,
  });

  const FavResourcePage.empty()
    : resources = const [],
      hasMore = false,
      title = '',
      cover = '',
      mediaCount = 0;
}

/// 收藏夹资源引用（批量查询 `id:type` 用）。
class FavResourceRef {
  final int id;
  final int type;

  const FavResourceRef({required this.id, required this.type});
}

/// 收藏夹资源条目（对应 `/x/v3/fav/resource/list` 中 `medias[]` 的单条）。
///
/// 类型对照：
///   2  = 视频稿件（可用 bvid 播放）
///   12 = 音频稿件（部分有 bvid，可用 bvid 播放）
///   21 = 视频合集（跳过）
class FavResource {
  final int id;
  final int type;
  final String title;
  final String cover;
  final String intro;
  final int page;
  final int duration;
  final String bvid;
  final String upperName;
  final int upperMid;
  final String upperFace;
  final int attr; // 0=正常, 1/9=失效

  const FavResource({
    required this.id,
    required this.type,
    required this.title,
    this.cover = '',
    this.intro = '',
    this.page = 1,
    this.duration = 0,
    this.bvid = '',
    this.upperName = '',
    this.upperMid = 0,
    this.upperFace = '',
    this.attr = 0,
  });

  /// 是否可用于播放（视频稿件或音频稿件，且未失效）。
  bool get isPlayable =>
      (type == 2 || type == 12) && (attr == 0) && bvid.isNotEmpty;

  /// 是否为多P视频（收藏夹接口的 `page` 为分P总数）。
  bool get isMultiPart => page > 1;

  factory FavResource.fromJson(Map<String, dynamic> json) {
    final upper = json['upper'];
    return FavResource(
      id: json['id'] is int ? json['id'] as int : 0,
      type: json['type'] is int ? json['type'] as int : 0,
      // 标题过滤规则（正则）：设置开启时清掉【MV】【中字】这类元信息与
      // 用户自定义片段，关闭时原样返回（收藏夹列表展示与 fav_sync 导入共用）。
      title: TitleMetaFilter.maybeClean(json['title']?.toString() ?? ''),
      cover: json['cover']?.toString() ?? '',
      intro: json['intro']?.toString() ?? '',
      page: json['page'] is int ? json['page'] as int : 1,
      duration: json['duration'] is int ? json['duration'] as int : 0,
      bvid: json['bvid']?.toString() ?? json['bv_id']?.toString() ?? '',
      upperName: upper is Map ? (upper['name']?.toString() ?? '') : '',
      upperMid: upper is Map
          ? int.tryParse(upper['mid']?.toString() ?? '') ?? 0
          : 0,
      upperFace: upper is Map ? normalizeFaceUrl(upper['face']) : '',
      attr: json['attr'] is int ? json['attr'] as int : 0,
    );
  }

  /// 从视频合集接口 `/x/polymer/web-space/seasons_archives_list` 的
  /// `archives[]` 条目构造。
  ///
  /// 合集条目没有 `upper` 字段，UP 主 mid 由合集元数据传入，昵称由调用方
  /// 用合集/收藏夹元数据兜底。
  factory FavResource.fromSeasonArchive(
    Map<String, dynamic> json, {
    int upperMid = 0,
  }) {
    return FavResource(
      id: json['aid'] is int ? json['aid'] as int : 0,
      type: 2,
      title: TitleMetaFilter.maybeClean(json['title']?.toString() ?? ''),
      cover: json['pic']?.toString() ?? '',
      duration: json['duration'] is int ? json['duration'] as int : 0,
      bvid: json['bvid']?.toString() ?? '',
      upperMid: upperMid,
      attr: json['state'] is int ? json['state'] as int : 0,
    );
  }
}
