import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/features/settings/logic/about_info.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/ui/controls/bm_icon_button.dart';
import 'package:bilimusic/shared/ui/gallery/bm_gallery_page.dart';
import 'package:bilimusic/shared/ui/settings/bm_settings_group.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/app_version.dart';
import 'package:bilimusic/shared/widgets/auto_appbar.dart';

/// 关于页（设置 → 关于 → 关于 BiliMusic）。
///
/// 应用图标、版本信息、开源入口、维护者与协作贡献者。
/// 长按顶部应用图标会进入 Lucent Gallery 组件预览页。
/// 
/// 布局参考了 Liliya2727/AZenith 的关于页设计。
class AboutPage extends StatelessWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Scaffold(
      appBar: AutoAppBar.generateAppBar(context: context, title: '关于'),
      backgroundColor: Colors.transparent,
      body: SingleChildScrollView(
        padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const _AboutHero(),
                _buildOpenSourceGroup(context),
                _buildPeopleGroup(title: '维护者', people: AboutInfo.maintainers),
                _buildPeopleGroup(
                  title: '协作贡献者',
                  people: AboutInfo.contributors,
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    BmTokens.s4,
                    BmTokens.s6,
                    BmTokens.s4,
                    0,
                  ),
                  child: Text(
                    AboutInfo.copyright,
                    textAlign: TextAlign.center,
                    style: type.micro.copyWith(color: colors.textTertiary),
                  ),
                ),
                const SizedBox(height: BmTokens.s6),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOpenSourceGroup(BuildContext context) {
    final colors = context.bmColors;
    return BmSettingsGroup(
      title: '开源',
      children: [
        BmSettingsValueRow(
          title: '许可证',
          subtitle: AboutInfo.licenseName,
          icon: Icons.balance_outlined,
          onTap: () => ShellPageManager.instance.push(ShellPage.license),
        ),
        BmSettingsValueRow(
          title: '开源库',
          subtitle: '本应用使用的所有第三方库',
          icon: Icons.library_books_outlined,
          onTap: () =>
              ShellPageManager.instance.push(ShellPage.openSourceLibraries),
        ),
        BmSettingsRow(
          title: '源代码',
          subtitle: '在 GitHub 查看源代码',
          icon: Icons.code_outlined,
          onTap: () => _openExternal(context, AboutInfo.repositoryUrl),
          trailing: Icon(
            Icons.open_in_new_rounded,
            size: BmTokens.iconMenu,
            color: colors.textTertiary,
          ),
        ),
      ],
    );
  }

  Widget _buildPeopleGroup({
    required String title,
    required List<AboutPerson> people,
  }) {
    return BmSettingsGroup(
      title: title,
      children: [for (final person in people) _PersonRow(person: person)],
    );
  }

  static Future<void> _openExternal(BuildContext context, String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!launched && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('无法打开链接：$url')));
    }
  }
}

/// 顶部：应用图标（长按进 Gallery）+ 名称 / 版本 / 简介 + 两个行动按钮。
class _AboutHero extends StatelessWidget {
  const _AboutHero();

  Future<void> _openGallery(BuildContext context) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const BmGalleryPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        BmTokens.s4,
        BmTokens.s5,
        BmTokens.s4,
        0,
      ),
      child: Column(
        children: [
          BmPressable(
            key: const Key('about-app-icon'),
            onLongPress: () => _openGallery(context),
            borderRadius: BmTokens.r26All,
            pressScale: 0.96,
            semanticLabel: 'BiliMusic 应用图标',
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BmTokens.r26All,
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: colors.shadow,
                    blurRadius: BmTokens.s6,
                    offset: const Offset(0, BmTokens.s2),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BmTokens.r26All,
                child: Image.asset(
                  'assets/ic_launcher.png',
                  width: 108,
                  height: 108,
                  fit: BoxFit.cover,
                ),
              ),
            ),
          ),
          const SizedBox(height: BmTokens.s4),
          Text(
            'BiliMusic',
            style: type.title.copyWith(color: colors.textPrimary),
          ),
          const SizedBox(height: BmTokens.s1 / 2),
          Text(
            '版本 $appVersion',
            style: type.body.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: BmTokens.s2),
          Text(
            AboutInfo.description,
            textAlign: TextAlign.center,
            style: type.caption.copyWith(color: colors.textTertiary),
          ),
          const SizedBox(height: BmTokens.s5),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _AboutActionButton(
                    key: const Key('about-github-repo'),
                    label: 'GitHub 仓库',
                    icon: Icons.code_rounded,
                    filled: true,
                    onTap: () => AboutPage._openExternal(
                      context,
                      AboutInfo.repositoryUrl,
                    ),
                  ),
                  const SizedBox(height: BmTokens.s3),
                  _AboutActionButton(
                    key: const Key('about-issues'),
                    label: '问题反馈',
                    icon: Icons.bug_report_outlined,
                    onTap: () =>
                        AboutPage._openExternal(context, AboutInfo.issuesUrl),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 胶囊行动按钮：主操作走 accent 实底，次操作走卡片底 + 描边。
class _AboutActionButton extends StatelessWidget {
  const _AboutActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onTap,
    this.filled = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final foreground = filled ? colors.onAccent : colors.textPrimary;
    return BmPressable(
      onTap: onTap,
      borderRadius: BmTokens.rPillAll,
      semanticLabel: label,
      child: Container(
        height: BmTokens.row,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: filled ? colors.accent : colors.surfaceRaised,
          borderRadius: BmTokens.rPillAll,
          border: filled
              ? null
              : Border.all(
                  color: colors.hairline,
                  width: BmTokens.hairlineWidth,
                ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: BmTokens.icon, color: foreground),
            const SizedBox(width: BmTokens.s2),
            Text(label, style: type.bodyStrong.copyWith(color: foreground)),
          ],
        ),
      ),
    );
  }
}

/// 人员行：圆形头像 + 名称 / 身份 + GitHub 个人主页按钮。
class _PersonRow extends StatelessWidget {
  const _PersonRow({required this.person});

  final AboutPerson person;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: BmTokens.s4,
        vertical: BmTokens.s2,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: BmTokens.settingRow),
        child: Row(
          children: [
            ClipOval(
              child: Image.asset(
                person.avatarAsset,
                width: 44,
                height: 44,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(width: BmTokens.s3),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    person.name,
                    style: type.bodyStrong.copyWith(color: colors.textPrimary),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    person.role,
                    style: type.caption.copyWith(color: colors.textSecondary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: BmTokens.s2),
            BmIconButton(
              key: ValueKey<String>('about-github-${person.githubUser}'),
              icon: Icons.person_rounded,
              tooltip: '在 GitHub 查看 ${person.name}',
              soft: true,
              onPressed: () =>
                  AboutPage._openExternal(context, person.githubUrl),
            ),
          ],
        ),
      ),
    );
  }
}
