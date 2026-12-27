import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:bilimusic/app/shells/shell_page_manager.dart';
import 'package:bilimusic/features/settings/logic/open_source_libraries.dart';
import 'package:bilimusic/shared/ui/settings/bm_settings_group.dart';
import 'package:bilimusic/shared/ui/surfaces/bm_card.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/widgets/auto_appbar.dart';

/// 开源库页（关于 → 开源 → 开源库）：列出应用内注册的所有第三方库。
class OpenSourceLibrariesPage extends StatefulWidget {
  const OpenSourceLibrariesPage({super.key});

  @override
  State<OpenSourceLibrariesPage> createState() =>
      _OpenSourceLibrariesPageState();
}

class _OpenSourceLibrariesPageState extends State<OpenSourceLibrariesPage> {
  late Future<List<OpenSourceLibrary>> _libraries = _load();

  Future<List<OpenSourceLibrary>> _load() {
    return collectOpenSourceLibraries(licenses: LicenseRegistry.licenses);
  }

  void _retry() {
    setState(() => _libraries = _load());
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Scaffold(
      appBar: AutoAppBar.generateAppBar(context: context, title: '开源库'),
      backgroundColor: Colors.transparent,
      body: FutureBuilder<List<OpenSourceLibrary>>(
        future: _libraries,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(BmTokens.s6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '开源库信息加载失败',
                      style: type.bodyStrong.copyWith(
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: BmTokens.s2),
                    Text(
                      '${snapshot.error}',
                      textAlign: TextAlign.center,
                      style: type.caption.copyWith(color: colors.textSecondary),
                    ),
                    const SizedBox(height: BmTokens.s4),
                    OutlinedButton(onPressed: _retry, child: const Text('重试')),
                  ],
                ),
              ),
            );
          }
          final libraries = snapshot.data ?? const <OpenSourceLibrary>[];
          if (libraries.isEmpty) {
            return Center(
              child: Text(
                '暂无开源库信息',
                style: type.body.copyWith(color: colors.textSecondary),
              ),
            );
          }
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView.builder(
                padding: EdgeInsets.fromLTRB(
                  BmTokens.s4,
                  BmTokens.s4,
                  BmTokens.s4,
                  MediaQuery.paddingOf(context).bottom + BmTokens.s6,
                ),
                itemCount: libraries.length + 1,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(
                        BmTokens.s1,
                        0,
                        BmTokens.s1,
                        BmTokens.s3,
                      ),
                      child: Text(
                        '本应用使用了以下第三方开源库（共 ${libraries.length} 个），'
                        '点击可查看许可证全文。',
                        style: type.caption.copyWith(
                          color: colors.textTertiary,
                        ),
                      ),
                    );
                  }
                  final library = libraries[index - 1];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: BmTokens.s2),
                    child: BmCard(
                      child: BmSettingsValueRow(
                        title: library.name,
                        icon: Icons.extension_outlined,
                        onTap: () => ShellPageManager.instance.push(
                          ShellPage.openSourceLicense,
                          args: <String, dynamic>{'library': library},
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}
