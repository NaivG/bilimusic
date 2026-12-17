import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/features/settings/app_background_provider.dart';
import 'package:bilimusic/features/settings/logic/app_background_store.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/ui/overlay/bm_toast.dart';
import 'package:bilimusic/shared/ui/settings/bm_settings_group.dart';
import 'package:bilimusic/shared/ui/theme/bm_app_backdrop.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/platform_helper.dart';

/// 设置页的「背景」卡：选择 / 更换 / 移除应用级背景图。
///
/// 这里只负责选图、预览并显示当前亮度与推导出的遮罩强度。
class AppBackgroundSettingsSection extends ConsumerStatefulWidget {
  const AppBackgroundSettingsSection({super.key});

  /// 「选择图片 / 更换图片」按钮。
  static const Key pickKey = ValueKey<String>('settings-background-pick');

  /// 「移除背景」按钮。
  static const Key clearKey = ValueKey<String>('settings-background-clear');

  /// 16:9 预览框。
  static const Key previewKey = ValueKey<String>('settings-background-preview');

  @override
  ConsumerState<AppBackgroundSettingsSection> createState() =>
      _AppBackgroundSettingsSectionState();
}

class _AppBackgroundSettingsSectionState
    extends ConsumerState<AppBackgroundSettingsSection> {
  bool _picking = false;

  Future<void> _pick() async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final bytes = await _pickImageBytes();
      if (bytes == null || !mounted) return;
      await ref.read(appBackgroundProvider.notifier).setBackground(bytes);
      if (!mounted) return;
      showBmToast(context, '背景已更新', status: BmToastStatus.success);
    } on Object catch (error) {
      if (!mounted) return;
      showBmToast(
        context,
        '无法保存背景：$error',
        status: BmToastStatus.error,
        duration: const Duration(seconds: 4),
      );
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<Uint8List?> _pickImageBytes() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.image,
      dialogTitle: '选择背景图片',
      withData: PlatformHelper.isMobile,
    );
    if (result == null || result.files.isEmpty) return null;
    final file = result.files.single;
    final bytes = file.bytes;
    if (bytes != null && bytes.isNotEmpty) return bytes;
    final path = file.path;
    if (path == null) return null;
    return File(path).readAsBytes();
  }

  Future<void> _clear() async {
    try {
      await ref.read(appBackgroundProvider.notifier).clear();
      if (!mounted) return;
      showBmToast(context, '背景已移除', status: BmToastStatus.success);
    } on Object catch (error) {
      if (!mounted) return;
      showBmToast(
        context,
        '无法移除背景：$error',
        status: BmToastStatus.error,
        duration: const Duration(seconds: 4),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.bmColors;
    final type = context.bmType;
    final state = ref.watch(appBackgroundProvider);
    final image = state.image;
    final disabled = state.busy || _picking;
    final luminance = image == null ? null : (image.luminance * 100).round();
    final tone = image == null
        ? null
        : image.luminance < 0.35
        ? '偏暗'
        : image.luminance < 0.65
        ? '适中'
        : '偏亮';
    final scrim = image == null
        ? null
        : (bmAppBackdropScrimAlpha(
                    brightness: theme.brightness,
                    luminance: theme.brightness == Brightness.dark
                        ? image.highLuminance
                        : image.lowLuminance,
                  ) *
                  100)
              .round();
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          image == null ? '跟随主题' : '自定义背景',
          style: type.bodyStrong.copyWith(color: colors.textPrimary),
        ),
        const SizedBox(height: BmTokens.s1),
        Text(
          image == null
              ? '窗口使用当前主题的底色。选择一张图片后会立即生效。'
              : '平均亮度 $luminance%（$tone）· 自动遮罩 $scrim%',
          style: type.caption.copyWith(
            color: colors.textSecondary,
            height: 1.4,
          ),
        ),
        const SizedBox(height: BmTokens.s3),
        Wrap(
          spacing: BmTokens.s2,
          runSpacing: BmTokens.s2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _SettingsActionButton(
              key: AppBackgroundSettingsSection.pickKey,
              label: state.busy
                  ? '处理中…'
                  : _picking
                  ? '选择中…'
                  : image == null
                  ? '选择图片'
                  : '更换图片',
              icon: image == null
                  ? Icons.image_outlined
                  : Icons.add_photo_alternate_outlined,
              prominent: true,
              onPressed: disabled ? null : () => unawaited(_pick()),
            ),
            if (image != null)
              _SettingsActionButton(
                key: AppBackgroundSettingsSection.clearKey,
                label: '移除背景',
                icon: Icons.hide_image_outlined,
                onPressed: disabled ? null : () => unawaited(_clear()),
              ),
          ],
        ),
      ],
    );

    return BmSettingsGroup(
      title: '背景',
      footer:
          '一张图片铺满整个窗口，标题栏、侧边栏和页面共用同一块背景，并按图片亮度自动压暗或提亮。'
          '图片会缩放到最长边不超过 ${AppBackgroundStore.maxSide} 像素后保存为本机文件。',
      children: [
        Padding(
          padding: const EdgeInsets.all(BmTokens.s4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LayoutBuilder(
                builder: (context, constraints) {
                  // 手机宽度下把预览放到文字上方，别把说明挤在剩余像素里。
                  if (constraints.maxWidth < 420) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _Preview(image: image),
                        const SizedBox(height: BmTokens.s3),
                        details,
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _Preview(image: image),
                      const SizedBox(width: BmTokens.s4),
                      Expanded(child: details),
                    ],
                  );
                },
              ),
              if (state.error != null) ...[
                const SizedBox(height: BmTokens.s2),
                Text(
                  '上次操作失败：${state.error}',
                  style: type.caption.copyWith(color: colors.danger),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 16:9 的小预览。
class _Preview extends StatelessWidget {
  const _Preview({required this.image});

  /// 预览尺寸（宽 168、高 94，接近 16:9）。
  static const double _width = 168;
  static const double _height = 94;

  final AppBackgroundImage? image;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final picture = image;
    return Container(
      key: AppBackgroundSettingsSection.previewKey,
      width: _width,
      height: _height,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: colors.surfaceSunken,
        borderRadius: BmTokens.r10All,
        border: Border.all(
          color: colors.hairline,
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: picture == null
          ? Icon(
              Icons.image_outlined,
              size: BmTokens.iconLarge,
              color: colors.textTertiary,
            )
          : Image.memory(
              picture.bytes,
              fit: BoxFit.cover,
              alignment: Alignment.center,
              gaplessPlayback: true,
              excludeFromSemantics: true,
            ),
    );
  }
}

/// 设置卡里的小操作按钮：40 高、10 圆角、BmPressable 状态层。
class _SettingsActionButton extends StatelessWidget {
  const _SettingsActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.prominent = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;

  /// 主操作（accent 实底）或次要操作（中性填充）。
  final bool prominent;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final foreground = prominent ? colors.onAccent : colors.textPrimary;
    return BmPressable(
      onTap: onPressed,
      enabled: onPressed != null,
      borderRadius: BmTokens.r10All,
      child: Container(
        height: BmTokens.controlLg,
        padding: const EdgeInsets.symmetric(horizontal: BmTokens.s3),
        decoration: BoxDecoration(
          color: prominent ? colors.accent : colors.fillMuted,
          borderRadius: BmTokens.r10All,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: BmTokens.iconMenu, color: foreground),
            const SizedBox(width: BmTokens.s1),
            Text(
              label,
              style: context.bmType.label.copyWith(color: foreground),
            ),
          ],
        ),
      ),
    );
  }
}
