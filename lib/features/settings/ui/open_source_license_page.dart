import 'package:flutter/material.dart';

import 'package:bilimusic/features/settings/logic/open_source_libraries.dart';
import 'package:bilimusic/shared/ui/surfaces/bm_card.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/widgets/auto_appbar.dart';

/// 单个第三方开源库的许可证全文页。
class OpenSourceLicensePage extends StatelessWidget {
  const OpenSourceLicensePage({super.key, required this.library});

  final OpenSourceLibrary? library;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final library = this.library;
    final title = library?.name ?? '开源许可';
    return Scaffold(
      appBar: AutoAppBar.generateAppBar(context: context, title: title),
      backgroundColor: Colors.transparent,
      body: SingleChildScrollView(
        padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                BmTokens.s4,
                BmTokens.s4,
                BmTokens.s4,
                BmTokens.s6,
              ),
              child: BmCard(
                padding: const EdgeInsets.all(BmTokens.s4),
                child: library == null || library.licenseText.trim().isEmpty
                    ? Text(
                        '未找到该开源库的许可证信息。',
                        style: type.body.copyWith(color: colors.textSecondary),
                      )
                    : SelectionArea(
                        child: Text(
                          library.licenseText,
                          style: type.body.copyWith(
                            color: colors.textSecondary,
                            height: 1.6,
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
