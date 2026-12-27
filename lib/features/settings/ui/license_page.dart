import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:bilimusic/features/settings/logic/about_info.dart';
import 'package:bilimusic/shared/ui/surfaces/bm_card.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/widgets/auto_appbar.dart';

/// 许可证页（关于 → 开源 → 许可证）：展示 AGPL-3.0 全文。
class AppLicensePage extends StatefulWidget {
  const AppLicensePage({super.key});

  @override
  State<AppLicensePage> createState() => _AppLicensePageState();
}

class _AppLicensePageState extends State<AppLicensePage> {
  late final Future<String> _licenseText = rootBundle.loadString(
    AboutInfo.licenseAsset,
  );

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Scaffold(
      appBar: AutoAppBar.generateAppBar(context: context, title: '许可证'),
      backgroundColor: Colors.transparent,
      body: SingleChildScrollView(
        padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: BmTokens.s4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: BmTokens.s4),
                  child: BmCard(
                    padding: const EdgeInsets.all(BmTokens.s4),
                    child: Row(
                      children: [
                        Container(
                          width: BmTokens.controlLg,
                          height: BmTokens.controlLg,
                          decoration: BoxDecoration(
                            color: colors.accentSoft,
                            borderRadius: BmTokens.iconTileRadius,
                          ),
                          alignment: Alignment.center,
                          child: Icon(
                            Icons.balance_outlined,
                            size: BmTokens.icon,
                            color: colors.accentDeep,
                          ),
                        ),
                        const SizedBox(width: BmTokens.s3),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                AboutInfo.licenseName,
                                style: type.bodyStrong.copyWith(
                                  color: colors.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                'Copyright (C) 2025-2027 NaivG and contributors.',
                                style: type.caption.copyWith(
                                  color: colors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    BmTokens.s4,
                    BmTokens.s3,
                    BmTokens.s4,
                    0,
                  ),
                  child: Text(
                    '本应用以 AGPL-3.0 协议开源；应用图标采用 CC BY-NC 4.0 协议，'
                    '第三方开源库的许可证可在「开源库」中查看。',
                    style: type.caption.copyWith(color: colors.textTertiary),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    BmTokens.s4,
                    BmTokens.s5,
                    BmTokens.s4,
                    BmTokens.s2 / 2,
                  ),
                  child: Text(
                    '许可证全文',
                    style: type.label.copyWith(
                      color: colors.textSecondary,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.2,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: BmTokens.s4),
                  child: BmCard(
                    padding: const EdgeInsets.all(BmTokens.s4),
                    child: FutureBuilder<String>(
                      future: _licenseText,
                      builder: (context, snapshot) {
                        if (snapshot.connectionState != ConnectionState.done) {
                          return const Padding(
                            padding: EdgeInsets.symmetric(
                              vertical: BmTokens.s6,
                            ),
                            child: Center(child: CircularProgressIndicator()),
                          );
                        }
                        if (snapshot.hasError) {
                          return Text(
                            '许可证加载失败：${snapshot.error}',
                            style: type.body.copyWith(color: colors.danger),
                          );
                        }
                        return SelectionArea(
                          child: Text(
                            snapshot.data ?? '',
                            style: type.body.copyWith(
                              color: colors.textSecondary,
                              height: 1.55,
                            ),
                          ),
                        );
                      },
                    ),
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
}
