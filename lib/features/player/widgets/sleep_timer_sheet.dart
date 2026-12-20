import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/features/player/logic/sleep_timer_service.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/motion/motion_scope.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/controls/bm_icon_button.dart';
import 'package:bilimusic/shared/ui/overlay/bm_dialog.dart';
import 'package:bilimusic/shared/ui/overlay/bm_sheet.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';

/// 详情页「更多」菜单 / 小窗 → 定时关闭底部单。
void showSleepTimerSheet(BuildContext context) {
  showBmSheet<void>(
    context: context,
    builder: (sheetContext) => const BmSheet(
      padding: EdgeInsets.fromLTRB(
        BmTokens.s5,
        BmTokens.s2,
        BmTokens.s5,
        BmTokens.s4,
      ),
      child: SleepTimerSheet(),
    ),
  );
}

/// 横屏详情页「更多」菜单 → 定时关闭弹窗。
void showSleepTimerDialog(BuildContext context) {
  showBmDialog<void>(
    context: context,
    builder: (dialogContext) => BmDialog(
      title: '定时关闭',
      content: const _SleepTimerPanel(showHeader: false),
      actions: [
        BmDialogAction(
          label: '关闭',
          onPressed: () => Navigator.of(dialogContext).pop(),
        ),
      ],
    ),
  );
}

/// 定时关闭底部单内容。直接订阅 [SleepTimerService.state] 渲染。
class SleepTimerSheet extends StatelessWidget {
  const SleepTimerSheet({super.key});

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: const _SleepTimerPanel(showHeader: true),
        ),
      ),
    );
  }
}

/// 定时关闭内容面板：底部单带标题栏，弹窗由 [BmDialog] 提供标题栏。
class _SleepTimerPanel extends ConsumerStatefulWidget {
  const _SleepTimerPanel({required this.showHeader});

  final bool showHeader;

  @override
  ConsumerState<_SleepTimerPanel> createState() => _SleepTimerPanelState();
}

class _SleepTimerPanelState extends ConsumerState<_SleepTimerPanel> {
  /// 自定义时长（分钟）。
  int _customMinutes = 25;

  static const int _customMin = 5;
  static const int _customMax = 240;
  static const int _customStep = 5;

  static const List<int> _presetMinutes = [15, 30, 45, 60, 90, 120];

  SleepTimerService get _service => ref.read(sleepTimerServiceProvider);

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SleepTimerUiState>(
      valueListenable: _service.state,
      builder: (context, timer, _) {
        final waiting = timer.phase == SleepTimerPhase.waitingTrackEnd;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.showHeader) ...[
              _buildHeader(),
              const SizedBox(height: BmTokens.s2),
            ],
            _StatusCard(
              timer: timer,
              onExtend: () => _service.extend(const Duration(minutes: 5)),
              onCancel: _service.cancel,
              onPauseNow: () => _service.setFinishCurrentTrack(false),
            ),
            const SizedBox(height: BmTokens.s5),
            const _SectionLabel(title: '快捷定时', trailing: '点按即开始'),
            const SizedBox(height: BmTokens.s2),
            _buildPresets(timer),
            const SizedBox(height: BmTokens.s3),
            _buildCustomCard(timer),
            // 等待本曲结束时已经到点，不再提供停止时机切换。
            if (!waiting) ...[
              const SizedBox(height: BmTokens.s5),
              const _SectionLabel(title: '停止时机'),
              const SizedBox(height: BmTokens.s2),
              _buildModeSelector(timer),
            ],
          ],
        );
      },
    );
  }

  Widget _buildHeader() {
    final colors = context.bmColors;
    final type = context.bmType;
    return SizedBox(
      height: BmTokens.touchScreen,
      child: Row(
        children: [
          Expanded(
            child: Text(
              '定时关闭',
              style: type.section.copyWith(color: colors.textPrimary),
            ),
          ),
          BmIconButton(
            icon: Icons.close_rounded,
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  /// 预设时长 —— 3 列网格，点按即以当前停止时机启动 / 重启。
  Widget _buildPresets(SleepTimerUiState timer) {
    final rows = <Widget>[];
    for (var i = 0; i < _presetMinutes.length; i += 3) {
      final slice = _presetMinutes.skip(i).take(3).toList();
      rows.add(
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var j = 0; j < slice.length; j++) ...[
                if (j > 0) const SizedBox(width: BmTokens.s2),
                Expanded(
                  child: _PresetTile(
                    minutes: slice[j],
                    active:
                        timer.isActive && timer.totalMs == slice[j] * 60 * 1000,
                    onTap: () => _service.start(
                      Duration(minutes: slice[j]),
                      finishCurrentTrack: timer.finishCurrentTrack,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
      if (i + 3 < _presetMinutes.length) {
        rows.add(const SizedBox(height: BmTokens.s2));
      }
    }
    return Column(mainAxisSize: MainAxisSize.min, children: rows);
  }

  /// 自定义分钟数步进 + 开始按钮。
  Widget _buildCustomCard(SleepTimerUiState timer) {
    final colors = context.bmColors;
    final type = context.bmType;
    final canDecrease = _customMinutes > _customMin;
    final canIncrease = _customMinutes < _customMax;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: BmTokens.s3,
        vertical: BmTokens.s2,
      ),
      decoration: BoxDecoration(
        color: colors.surfaceRaised,
        borderRadius: BmTokens.r14All,
        border: Border.all(
          color: colors.hairline,
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: Row(
        children: [
          _StepButton(
            icon: Icons.remove_rounded,
            semanticLabel: '减少 $_customStep 分钟',
            onTap: canDecrease
                ? () => setState(() {
                    _customMinutes = (_customMinutes - _customStep).clamp(
                      _customMin,
                      _customMax,
                    );
                  })
                : null,
          ),
          const SizedBox(width: BmTokens.s2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '自定义时长',
                  style: type.caption.copyWith(color: colors.textSecondary),
                ),
                const SizedBox(height: 1),
                Text(
                  '$_customMinutes 分钟',
                  style: BmTypography.numeric(
                    type.bodyStrong.copyWith(color: colors.textPrimary),
                  ),
                ),
              ],
            ),
          ),
          _StepButton(
            icon: Icons.add_rounded,
            semanticLabel: '增加 $_customStep 分钟',
            onTap: canIncrease
                ? () => setState(() {
                    _customMinutes = (_customMinutes + _customStep).clamp(
                      _customMin,
                      _customMax,
                    );
                  })
                : null,
          ),
          const SizedBox(width: BmTokens.s3),
          _SheetButton(
            label: '开始',
            primary: true,
            onTap: () => _service.start(
              Duration(minutes: _customMinutes),
              finishCurrentTrack: timer.finishCurrentTrack,
            ),
          ),
        ],
      ),
    );
  }

  /// 「停止时机」二选一：到点立即暂停 / 播完本曲再停。
  Widget _buildModeSelector(SleepTimerUiState timer) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: _ModeCard(
              icon: Icons.pause_circle_outline_rounded,
              title: '到点立即暂停',
              description: '时间一到马上停止播放',
              selected: !timer.finishCurrentTrack,
              onTap: () => _service.setFinishCurrentTrack(false),
            ),
          ),
          const SizedBox(width: BmTokens.s2),
          Expanded(
            child: _ModeCard(
              icon: Icons.music_note_rounded,
              title: '播完本曲再停',
              description: '到点后等当前歌曲播完',
              selected: timer.finishCurrentTrack,
              onTap: () => _service.setFinishCurrentTrack(true),
            ),
          ),
        ],
      ),
    );
  }
}

/// 顶部状态卡：未开启 / 倒计时 / 等待本曲结束。
class _StatusCard extends StatelessWidget {
  const _StatusCard({
    required this.timer,
    required this.onExtend,
    required this.onCancel,
    required this.onPauseNow,
  });

  final SleepTimerUiState timer;
  final VoidCallback onExtend;
  final VoidCallback onCancel;
  final VoidCallback onPauseNow;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final active = timer.isActive;
    final duration = motionDuration(context, BmMotion.medium);
    return AnimatedContainer(
      duration: duration,
      curve: motionCurve(context, BmMotion.emphasized),
      padding: const EdgeInsets.all(BmTokens.s4),
      decoration: BoxDecoration(
        color: active ? colors.accentSoft : colors.surfaceRaised,
        borderRadius: BmTokens.r16All,
        border: Border.all(
          color: active ? colors.accentBorder : colors.hairline,
          width: active ? 1 : BmTokens.hairlineWidth,
        ),
      ),
      child: AnimatedSize(
        duration: duration,
        curve: motionCurve(context, BmMotion.emphasized),
        alignment: Alignment.topCenter,
        child: switch (timer.phase) {
          SleepTimerPhase.idle => _IdleStatus(
            finishCurrentTrack: timer.finishCurrentTrack,
          ),
          SleepTimerPhase.counting => _CountingStatus(
            remainingMs: timer.remainingMs,
            totalMs: timer.totalMs,
            finishCurrentTrack: timer.finishCurrentTrack,
            onExtend: onExtend,
            onCancel: onCancel,
          ),
          SleepTimerPhase.waitingTrackEnd => _WaitingStatus(
            onPauseNow: onPauseNow,
            onCancel: onCancel,
          ),
        },
      ),
    );
  }
}

class _IdleStatus extends StatelessWidget {
  const _IdleStatus({required this.finishCurrentTrack});

  final bool finishCurrentTrack;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Row(
      children: [
        const _StatusBadge(icon: Icons.bedtime_outlined),
        const SizedBox(width: BmTokens.s3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '未开启定时关闭',
                style: type.bodyStrong.copyWith(color: colors.textPrimary),
              ),
              const SizedBox(height: 2),
              Text(
                finishCurrentTrack ? '选一个时长，到点后播完本曲再停' : '选一个时长，到点自动暂停播放',
                style: type.caption.copyWith(color: colors.textSecondary),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CountingStatus extends StatelessWidget {
  const _CountingStatus({
    required this.remainingMs,
    required this.totalMs,
    required this.finishCurrentTrack,
    required this.onExtend,
    required this.onCancel,
  });

  final int remainingMs;
  final int totalMs;
  final bool finishCurrentTrack;
  final VoidCallback onExtend;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final progress = totalMs <= 0
        ? 0.0
        : (remainingMs / totalMs).clamp(0.0, 1.0);
    final endClock = _formatEndClock(remainingMs);
    final description = finishCurrentTrack
        ? '约 $endClock 到点，播完当前歌曲后暂停'
        : '约 $endClock 自动暂停播放';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _StatusBadge(icon: Icons.timer_outlined, active: true),
            const SizedBox(width: BmTokens.s3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '剩余时间',
                    style: type.caption.copyWith(color: colors.textSecondary),
                  ),
                  const SizedBox(height: 2),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      formatSleepRemaining(remainingMs),
                      maxLines: 1,
                      style: BmTypography.numeric(
                        type.display.copyWith(color: colors.textPrimary),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: BmTokens.s3),
        Container(
          height: 6,
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: colors.accentBorder,
            borderRadius: BmTokens.rPillAll,
          ),
          child: FractionallySizedBox(
            widthFactor: progress,
            heightFactor: 1,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.accent,
                borderRadius: BmTokens.rPillAll,
              ),
            ),
          ),
        ),
        const SizedBox(height: BmTokens.s2),
        Text(
          description,
          style: type.caption.copyWith(color: colors.textSecondary),
        ),
        const SizedBox(height: BmTokens.s4),
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _SheetButton(
                  label: '延长 5 分钟',
                  primary: true,
                  onTap: onExtend,
                ),
              ),
              const SizedBox(width: BmTokens.s2),
              Expanded(
                child: _SheetButton(label: '取消定时', onTap: onCancel),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _WaitingStatus extends StatelessWidget {
  const _WaitingStatus({required this.onPauseNow, required this.onCancel});

  final VoidCallback onPauseNow;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _StatusBadge(icon: Icons.music_note_rounded, active: true),
            const SizedBox(width: BmTokens.s3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '定时已到',
                    style: type.caption.copyWith(color: colors.textSecondary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '等待本曲播完',
                    style: type.title.copyWith(color: colors.textPrimary),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '当前歌曲播放完毕后将自动暂停',
                    style: type.caption.copyWith(color: colors.textSecondary),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: BmTokens.s4),
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _SheetButton(
                  label: '立即暂停',
                  primary: true,
                  onTap: onPauseNow,
                ),
              ),
              const SizedBox(width: BmTokens.s2),
              Expanded(
                child: _SheetButton(label: '取消定时', onTap: onCancel),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 状态卡左侧圆形图标：未激活走 accentSoft，激活走 accent 实底。
class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.icon, this.active = false});

  final IconData icon;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    return Container(
      width: BmTokens.touchScreen,
      height: BmTokens.touchScreen,
      decoration: BoxDecoration(
        color: active ? colors.accent : colors.accentSoft,
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Icon(
        icon,
        size: BmTokens.icon,
        color: active ? colors.onAccent : colors.accentDeep,
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.title, this.trailing});

  final String title;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final trailingText = trailing;
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: type.label.copyWith(
              color: colors.textSecondary,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
        ),
        if (trailingText != null)
          Text(
            trailingText,
            style: type.caption.copyWith(color: colors.textTertiary),
          ),
      ],
    );
  }
}

/// 快捷时长格：大数字 + 小单位，选中时整格走 accent 实底。
class _PresetTile extends StatelessWidget {
  const _PresetTile({
    required this.minutes,
    required this.active,
    required this.onTap,
  });

  final int minutes;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final duration = motionDuration(context, BmMotion.medium);
    return AnimatedContainer(
      duration: duration,
      curve: motionCurve(context, BmMotion.emphasized),
      decoration: BoxDecoration(
        color: active ? colors.accent : colors.surfaceRaised,
        borderRadius: BmTokens.r12All,
        border: Border.all(
          color: active ? colors.accent : colors.hairline,
          width: BmTokens.hairlineWidth,
        ),
      ),
      child: BmPressable(
        onTap: onTap,
        selected: active,
        selectedColor: Colors.transparent,
        borderRadius: BmTokens.r12All,
        semanticLabel: '$minutes 分钟${active ? '，正在使用' : ''}',
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 64),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: BmTokens.s2,
              vertical: BmTokens.s2,
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '$minutes',
                  style: BmTypography.numeric(
                    type.section.copyWith(
                      color: active ? colors.onAccent : colors.textPrimary,
                    ),
                  ),
                ),
                Text(
                  '分钟',
                  style: type.caption.copyWith(
                    color: active ? colors.onAccent : colors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 停止时机选项卡：标题 + 说明 + 选中勾。
class _ModeCard extends StatelessWidget {
  const _ModeCard({
    required this.icon,
    required this.title,
    required this.description,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String description;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final duration = motionDuration(context, BmMotion.medium);
    return AnimatedContainer(
      duration: duration,
      curve: motionCurve(context, BmMotion.emphasized),
      decoration: BoxDecoration(
        color: selected ? colors.accentSoft : colors.surfaceRaised,
        borderRadius: BmTokens.r12All,
        border: Border.all(
          color: selected ? colors.accent : colors.hairline,
          width: selected ? 1 : BmTokens.hairlineWidth,
        ),
      ),
      child: BmPressable(
        onTap: onTap,
        selected: selected,
        selectedColor: Colors.transparent,
        borderRadius: BmTokens.r12All,
        semanticLabel: '$title，$description',
        child: Padding(
          padding: const EdgeInsets.all(BmTokens.s3),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(
                    icon,
                    size: BmTokens.icon,
                    color: selected ? colors.accent : colors.textSecondary,
                  ),
                  const Spacer(),
                  if (selected)
                    Icon(
                      Icons.check_circle_rounded,
                      size: BmTokens.iconMenu,
                      color: colors.accent,
                    ),
                ],
              ),
              const SizedBox(height: BmTokens.s2),
              Text(
                title,
                style: type.bodyStrong.copyWith(color: colors.textPrimary),
              ),
              const SizedBox(height: 2),
              Text(
                description,
                style: type.caption.copyWith(color: colors.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 圆形步进按钮（− / +）。
class _StepButton extends StatelessWidget {
  const _StepButton({
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  final String semanticLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : BmAlpha.disabled,
      child: Container(
        width: BmTokens.touchScreen,
        height: BmTokens.touchScreen,
        decoration: BoxDecoration(
          color: colors.fillMuted,
          shape: BoxShape.circle,
        ),
        child: BmPressable(
          onTap: onTap,
          enabled: enabled,
          borderRadius: BmTokens.rPillAll,
          semanticLabel: semanticLabel,
          child: Center(
            child: Icon(icon, size: BmTokens.icon, color: colors.textPrimary),
          ),
        ),
      ),
    );
  }
}

/// 胶囊按钮：主操作 accent 实底，次操作 fillMuted 底。
class _SheetButton extends StatelessWidget {
  const _SheetButton({
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Container(
      constraints: const BoxConstraints(minHeight: BmTokens.touchScreen),
      decoration: BoxDecoration(
        color: primary ? colors.accent : colors.fillMuted,
        borderRadius: BmTokens.rPillAll,
      ),
      child: BmPressable(
        onTap: onTap,
        borderRadius: BmTokens.rPillAll,
        semanticLabel: label,
        overlayColor: primary
            ? colors.onAccent.withValues(alpha: BmAlpha.pressed)
            : null,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: BmTokens.s3,
              vertical: BmTokens.s2,
            ),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: type.bodyStrong.copyWith(
                color: primary ? colors.onAccent : colors.textPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 剩余时间对应的预计停止钟点（24 小时制，四舍五入到分钟，避免倒计时
/// 每次 tick 让分钟数抖动）。
String _formatEndClock(int remainingMs) {
  final end = DateTime.now()
      .add(Duration(milliseconds: remainingMs))
      .add(const Duration(seconds: 30));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(end.hour)}:${two(end.minute)}';
}
