/// 充电专属视频的权益状态。
///
/// 数据来自 `/x/player/v2`：`is_upower_exclusive` 表示视频本身是充电专属，
/// `is_upower_play` 表示**当前登录账号**是否已解锁；两者都为真才代表能拿到
/// 完整 DASH 音频。`elec_high_level` 只用于文案与跳转，不参与判定。
class ChargeInfo {
  const ChargeInfo({
    required this.isUpowerExclusive,
    required this.isUpowerPlay,
    this.title = '',
    this.subtitle = '',
    this.jumpUrl = '',
  });

  /// 是否为充电专属视频。
  final bool isUpowerExclusive;

  /// 当前账号是否已解锁该视频。
  final bool isUpowerPlay;

  /// 档位提示标题，例如「该视频为「长篇故事专享」专属视频」。
  final String title;

  /// 档位提示副标题，例如「试看中・开通「18元档包月充电」即可观看」。
  final String subtitle;

  /// 开通/充电页地址；无按钮时为空串。
  final String jumpUrl;

  /// 充电专属但当前账号没解锁：只能拿试看流。
  bool get isLocked => isUpowerExclusive && !isUpowerPlay;

  factory ChargeInfo.fromPlayerV2(Map<String, dynamic> data) {
    final elec = data['elec_high_level'];
    final elecMap = elec is Map ? elec : const {};
    return ChargeInfo(
      isUpowerExclusive: data['is_upower_exclusive'] == true,
      isUpowerPlay: data['is_upower_play'] == true,
      title: elecMap['title']?.toString() ?? '',
      subtitle: elecMap['sub_title']?.toString() ?? '',
      jumpUrl: elecMap['jump_url']?.toString() ?? '',
    );
  }
}
