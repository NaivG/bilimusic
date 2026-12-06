import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/features/player/long_audio_providers.dart';
import 'package:bilimusic/shared/motion/bm_pressable.dart';
import 'package:bilimusic/shared/motion/motion_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/formatters.dart';

/// 续听 chip。
///
/// 只在「上次听到 ≠ 开头 ≠ 结尾」时出现一行。
///
/// 出现 / 消失用 [AnimatedSize] 收展，不让下面的时间轴跳位。
class LongAudioResumeChip extends ConsumerWidget {
  const LongAudioResumeChip({super.key, required this.onSeek});

  final ValueChanged<Duration> onSeek;

  static const double height = 32;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final offer = ref.watch(
      longAudioProvider.select((state) => state.resumeOffer),
    );
    return AnimatedSize(
      duration: BmMotion.medium,
      curve: BmMotion.standard,
      alignment: Alignment.topCenter,
      child: offer == null
          ? const SizedBox(width: double.infinity, height: 0)
          : SizedBox(
              height: height,
              child: _Chip(
                position: offer.position,
                onContinue: () {
                  ref.read(longAudioProvider.notifier).dismissResumeOffer();
                  onSeek(offer.position);
                },
                onRestart: () {
                  ref.read(longAudioProvider.notifier).restartFromBeginning();
                  onSeek(Duration.zero);
                },
              ),
            ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({
    required this.position,
    required this.onContinue,
    required this.onRestart,
  });

  final Duration position;
  final VoidCallback onContinue;
  final VoidCallback onRestart;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Container(
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.07),
        borderRadius: BmTokens.r16All,
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Row(
        children: [
          Expanded(
            child: BmPressable(
              onTap: onContinue,
              borderRadius: BmTokens.r16All,
              overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
              semanticLabel: '从 ${formatDuration(position)} 继续播放',
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: BmTokens.s3,
                  vertical: BmTokens.s1 + 2,
                ),
                child: Row(
                  children: [
                    Icon(Icons.history_rounded, size: 15, color: colors.marker),
                    const SizedBox(width: BmTokens.s2),
                    Flexible(
                      child: Text(
                        '从 ${formatDuration(position)} 继续',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BmTypography.numeric(
                          type.caption.copyWith(
                            fontSize: 12,
                            color: Colors.white.withValues(alpha: 0.88),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          BmPressable(
            onTap: onRestart,
            borderRadius: BmTokens.r16All,
            overlayColor: Colors.white.withValues(alpha: BmAlpha.pressed),
            semanticLabel: '从头开始',
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: BmTokens.s3,
                vertical: BmTokens.s1 + 2,
              ),
              child: Text(
                '从头开始',
                style: type.micro.copyWith(
                  fontSize: 11.5,
                  color: Colors.white.withValues(alpha: 0.56),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
