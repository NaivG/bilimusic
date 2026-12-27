/// BiliMusic 的「关于」页静态信息：链接、许可证与维护人员。
class AboutPerson {
  const AboutPerson({
    required this.name,
    required this.role,
    required this.githubUser,
    required this.avatarAsset,
  });

  /// 展示名（GitHub 用户名）。
  final String name;

  /// 身份说明。
  final String role;

  /// GitHub 用户名，用于拼接个人主页链接。
  final String githubUser;

  /// 本地圆形头像资源路径。
  final String avatarAsset;

  String get githubUrl => 'https://github.com/$githubUser';
}

/// 「关于」页使用的项目信息。
abstract final class AboutInfo {
  static const String repositoryUrl = 'https://github.com/NaivG/bilimusic';
  static const String issuesUrl = 'https://github.com/NaivG/bilimusic/issues';

  static const String licenseName = 'GNU Affero General Public License v3.0';

  /// AGPL-3.0 全文（与 `LICENSE` 保持一致）。
  static const String licenseAsset = 'assets/licenses/agpl-3.0.txt';

  static const String description = '跨平台的哔哩哔哩音乐播放器';

  static const String copyright = '© 2025-2027 NaivG and contributors.';

  /// 维护者列表。
  static const List<AboutPerson> maintainers = <AboutPerson>[
    AboutPerson(
      name: 'NaivG',
      role: '创建与维护者',
      githubUser: 'NaivG',
      avatarAsset: 'assets/contributors/naivg.webp',
    ),
  ];

  /// 协作贡献者列表。
  static const List<AboutPerson> contributors = <AboutPerson>[
    AboutPerson(
      name: 'Kfira01',
      role: '参与贡献部分算法',
      githubUser: 'Kfira01',
      avatarAsset: 'assets/contributors/kfira01.webp',
    ),
  ];
}
