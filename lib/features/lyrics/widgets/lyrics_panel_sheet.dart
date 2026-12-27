import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:bilimusic/app/app_providers.dart';
import 'package:bilimusic/domain/music.dart';
import 'package:bilimusic/features/lyrics/lyric_source.dart';
import 'package:bilimusic/features/lyrics/lyrics_providers.dart';
import 'package:bilimusic/features/lyrics/lyrics_service.dart';
import 'package:bilimusic/features/playlist/playlist_providers.dart'
    show currentMusicProvider;
import 'package:bilimusic/shared/ui/controls/bm_field.dart';
import 'package:bilimusic/shared/ui/overlay/bm_sheet.dart';
import 'package:bilimusic/shared/ui/overlay/bm_toast.dart';
import 'package:bilimusic/shared/ui/tokens/bm_colors.dart';
import 'package:bilimusic/shared/ui/tokens/bm_tokens.dart';
import 'package:bilimusic/shared/ui/tokens/bm_typography.dart';
import 'package:bilimusic/shared/utils/platform_helper.dart';

/// 详情页歌词按钮对应的歌词浮层。
Future<void> showLyricsPanelSheet(BuildContext context) {
  return showBmSheet<void>(
    context: context,
    maxHeightFactor: 0.92,
    builder: (sheetContext) => const BmSheet(child: _LyricsPanelSheet()),
  );
}

class _LyricsPanelSheet extends ConsumerStatefulWidget {
  const _LyricsPanelSheet();

  @override
  ConsumerState<_LyricsPanelSheet> createState() => _LyricsPanelSheetState();
}

class _LyricsPanelSheetState extends ConsumerState<_LyricsPanelSheet> {
  late final TextEditingController _searchController;
  bool _searching = false;
  bool _importing = false;
  bool _adjusting = false;
  bool _clearing = false;
  String? _lastSearchKeyword;
  int? _lastSearchCount;

  @override
  void initState() {
    super.initState();
    final music = ref.read(currentMusicProvider);
    final svc = ref.read(lyricsServiceProvider);
    _searchController = TextEditingController(
      text: music == null ? '' : svc.defaultSearchKeyword(music),
    );
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<LyricsPayload?> _resolveActivePayload(Music music) async {
    final selected = ref.read(currentMusicSelectedLyricSourceProvider);
    final svc = ref.read(lyricsServiceProvider);
    final songKey = LyricsService.songKeyOf(music);
    var payload = ref.read(currentMusicLyricsProvider).value;
    if (payload != null && payload.songKey != songKey) payload = null;

    if (selected == localLyricSourceId) return null;
    if (selected != null) {
      if (selected == customLyricSourceId) {
        return svc.customPayloadFor(music) ?? payload;
      }
      if (payload == null || payload.sourceId != selected) {
        final fetched = await svc.fetchBySourceId(selected, music);
        if (fetched != null) return fetched;
      }
    }
    return payload ?? svc.customPayloadFor(music);
  }

  Future<void> _search(Music music) async {
    final keyword = _searchController.text.trim();
    if (keyword.isEmpty) {
      showBmToast(context, '请输入搜索名称', status: BmToastStatus.error);
      return;
    }
    setState(() {
      _searching = true;
      _lastSearchKeyword = keyword;
      _lastSearchCount = null;
    });
    try {
      final results = await ref
          .read(lyricsServiceProvider)
          .searchCandidates(music, keyword);
      if (!mounted) return;
      setState(() {
        _lastSearchCount = results.length;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _lastSearchCount = 0);
      showBmToast(context, '搜索歌词失败：$e', status: BmToastStatus.error);
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _adjustOffset(Music music, int deltaMs) async {
    if (_adjusting) return;
    setState(() => _adjusting = true);
    try {
      final payload = await _resolveActivePayload(music);
      if (payload == null) {
        if (mounted) {
          showBmToast(context, '当前没有可调整的歌词', status: BmToastStatus.error);
        }
        return;
      }
      final updated = await ref
          .read(lyricsServiceProvider)
          .adjustOffset(music, deltaMs, payload: payload);
      if (updated == null) return;
      ref
          .read(selectedLyricSourceProvider.notifier)
          .select(music, customLyricSourceId);
    } catch (e) {
      if (mounted) {
        showBmToast(context, '调整歌词偏移失败：$e', status: BmToastStatus.error);
      }
    } finally {
      if (mounted) setState(() => _adjusting = false);
    }
  }

  Future<void> _pickAndImportLrc(Music music) async {
    if (_importing) return;
    setState(() => _importing = true);
    try {
      final result = await FilePicker.platform.pickFiles(
        dialogTitle: '选择本地歌词 (.lrc)',
        type: FileType.custom,
        allowedExtensions: const ['lrc'],
        withData: PlatformHelper.isMobile,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      var bytes = file.bytes;
      if (bytes == null || bytes.isEmpty) {
        final path = file.path;
        if (path == null) {
          throw const FormatException('无法读取所选歌词文件');
        }
        bytes = await File(path).readAsBytes();
      }
      var content = utf8.decode(bytes, allowMalformed: true);
      if (content.startsWith('\uFEFF')) content = content.substring(1);
      final payload = await ref
          .read(lyricsServiceProvider)
          .importLocalLyrics(music, lrc: content, fileName: file.name);
      ref
          .read(selectedLyricSourceProvider.notifier)
          .select(music, customLyricSourceId);
      if (mounted) {
        showBmToast(
          context,
          '已上传 ${payload.name}',
          status: BmToastStatus.success,
        );
      }
    } catch (e) {
      if (mounted) {
        showBmToast(context, '上传歌词失败：$e', status: BmToastStatus.error);
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _clearAutoLyrics(Music music) async {
    if (_clearing) return;
    setState(() => _clearing = true);
    try {
      final svc = ref.read(lyricsServiceProvider);
      await svc.clearAutoLyrics(music);
      final selection = ref.read(selectedLyricSourceProvider.notifier);
      if (svc.customPayloadFor(music) != null) {
        selection.select(music, customLyricSourceId);
      } else {
        selection.clear();
      }
      if (mounted) {
        showBmToast(
          context,
          svc.customPayloadFor(music) != null ? '已清除自动歌词，保留自定义歌词' : '已清除自动歌词',
          status: BmToastStatus.success,
        );
      }
    } catch (e) {
      if (mounted) {
        showBmToast(context, '清除歌词失败：$e', status: BmToastStatus.error);
      }
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final music = ref.watch(currentMusicProvider);
    if (music == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: BmTokens.s6),
        child: Center(
          child: Text(
            '当前没有正在播放的歌曲',
            style: type.body.copyWith(color: colors.textSecondary),
          ),
        ),
      );
    }

    final lyricsAsync = ref.watch(currentMusicLyricsProvider);
    final sources = ref.watch(currentMusicLyricSourcesProvider);
    final selected = ref.watch(currentMusicSelectedLyricSourceProvider);
    final svc = ref.read(lyricsServiceProvider);
    final custom = svc.customPayloadFor(music);
    final songKey = LyricsService.songKeyOf(music);
    final asyncPayload = lyricsAsync.value;
    final payload = asyncPayload != null && asyncPayload.songKey == songKey
        ? asyncPayload
        : null;

    LyricSource? selectedCandidate;
    for (final source in sources) {
      if (source.id == selected) {
        selectedCandidate = source;
        break;
      }
    }

    String currentName;
    LyricKind? currentKind;
    int currentOffsetMs = 0;
    if (selected == localLyricSourceId) {
      currentName = '无歌词';
    } else if (selected == customLyricSourceId) {
      final customPayload =
          custom ?? (payload?.isCustom == true ? payload : null);
      currentName = customPayload?.name ?? '自定义歌词';
      currentKind = LyricKind.custom;
      currentOffsetMs = customPayload?.offsetMs ?? 0;
    } else if (selected != null && selectedCandidate != null) {
      currentName = selectedCandidate.name;
      currentKind = selectedCandidate.kind;
      currentOffsetMs = payload?.sourceId == selectedCandidate.id
          ? payload!.offsetMs
          : 0;
    } else if (custom != null) {
      currentName = custom.name;
      currentKind = LyricKind.custom;
      currentOffsetMs = custom.offsetMs;
    } else if (payload != null) {
      currentName = payload.name;
      currentKind = payload.kind;
      currentOffsetMs = payload.offsetMs;
    } else if (asyncPayload != null && asyncPayload.songKey == songKey) {
      currentName = asyncPayload.name;
      currentKind = asyncPayload.kind;
      currentOffsetMs = asyncPayload.offsetMs;
    } else {
      currentName = '暂无歌词';
    }

    final candidates = sources
        .where((source) => source.id != localLyricSourceId)
        .take(50)
        .toList(growable: false);
    final hasActiveLyrics =
        selected != localLyricSourceId &&
        (payload != null || custom != null || selectedCandidate != null);

    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '歌词',
                      style: type.title.copyWith(
                        fontSize: 20,
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      music.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: type.caption.copyWith(color: colors.textTertiary),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.of(context).pop(),
                icon: Icon(Icons.close, color: colors.textSecondary),
              ),
            ],
          ),
          const SizedBox(height: BmTokens.s2),
          Container(
            padding: const EdgeInsets.all(BmTokens.s3),
            decoration: BoxDecoration(
              color: colors.surfaceSunken,
              borderRadius: BmTokens.r12All,
            ),
            child: Row(
              children: [
                Icon(
                  Icons.lyrics_outlined,
                  size: BmTokens.icon,
                  color: colors.textSecondary,
                ),
                const SizedBox(width: BmTokens.s2 + 2),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        currentName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: type.bodyStrong.copyWith(
                          color: colors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        currentKind == null
                            ? '未选择歌词'
                            : '${currentKind.name} · 偏移 ${_formatOffset(currentOffsetMs)}',
                        style: BmTypography.numeric(
                          type.caption.copyWith(color: colors.textSecondary),
                        ),
                      ),
                    ],
                  ),
                ),
                if (currentKind != null) _KindBadge(kind: currentKind),
                if (lyricsAsync.isLoading)
                  const Padding(
                    padding: EdgeInsets.only(left: BmTokens.s2),
                    child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: BmTokens.s3),
          Row(
            children: [
              Text(
                '偏移调整',
                style: type.label.copyWith(color: colors.textSecondary),
              ),
              const Spacer(),
              if (currentOffsetMs != 0 && hasActiveLyrics)
                TextButton(
                  onPressed: _adjusting
                      ? null
                      : () => _adjustOffset(music, -currentOffsetMs),
                  child: const Text('归零'),
                ),
            ],
          ),
          const SizedBox(height: BmTokens.s1),
          Row(
            children: [
              _OffsetButton(
                label: '-1s',
                enabled: hasActiveLyrics && !_adjusting,
                onTap: () => _adjustOffset(music, -1000),
              ),
              const SizedBox(width: BmTokens.s1),
              _OffsetButton(
                label: '-100',
                enabled: hasActiveLyrics && !_adjusting,
                onTap: () => _adjustOffset(music, -100),
              ),
              Expanded(
                child: Center(
                  child: Text(
                    _formatOffset(currentOffsetMs),
                    style: BmTypography.numeric(
                      type.bodyStrong.copyWith(color: colors.textPrimary),
                    ),
                  ),
                ),
              ),
              _OffsetButton(
                label: '+100',
                enabled: hasActiveLyrics && !_adjusting,
                onTap: () => _adjustOffset(music, 100),
              ),
              const SizedBox(width: BmTokens.s1),
              _OffsetButton(
                label: '+1s',
                enabled: hasActiveLyrics && !_adjusting,
                onTap: () => _adjustOffset(music, 1000),
              ),
            ],
          ),
          const SizedBox(height: BmTokens.s2),
          Text(
            '正数让歌词提前，负数让歌词延后；调整后歌词会保存为自定义。',
            style: type.caption.copyWith(color: colors.textTertiary),
          ),
          const SizedBox(height: BmTokens.s4),
          Divider(height: 1, color: colors.hairline),
          const SizedBox(height: BmTokens.s4),
          Text('后端搜索', style: type.label.copyWith(color: colors.textSecondary)),
          const SizedBox(height: BmTokens.s2),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: BmField(
                  controller: _searchController,
                  label: '搜索名称',
                  hintText: '输入歌名 / 歌手后搜索',
                  leading: const Icon(Icons.search),
                  enabled: !_searching,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(music),
                ),
              ),
              const SizedBox(width: BmTokens.s2),
              SizedBox(
                height: BmTokens.controlLg,
                child: FilledButton(
                  onPressed: _searching ? null : () => _search(music),
                  child: _searching
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('搜索'),
                ),
              ),
            ],
          ),
          if (_lastSearchKeyword != null) ...[
            const SizedBox(height: BmTokens.s1),
            Text(
              _lastSearchCount == null
                  ? '正在按「$_lastSearchKeyword」搜索…'
                  : _lastSearchCount == 0
                  ? '按「$_lastSearchKeyword」没有找到候选'
                  : '按「$_lastSearchKeyword」找到 $_lastSearchCount 个候选',
              style: type.caption.copyWith(color: colors.textTertiary),
            ),
          ],
          const SizedBox(height: BmTokens.s4),
          Row(
            children: [
              Text(
                '预选歌词',
                style: type.label.copyWith(color: colors.textSecondary),
              ),
              const SizedBox(width: BmTokens.s2),
              Text(
                '共 ${candidates.length} 个',
                style: type.caption.copyWith(color: colors.textTertiary),
              ),
            ],
          ),
          const SizedBox(height: BmTokens.s2),
          if (candidates.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: BmTokens.s3),
              child: Text(
                '暂无候选歌词，可修改搜索名称后重新搜索',
                style: type.caption.copyWith(color: colors.textTertiary),
              ),
            )
          else
            for (final source in candidates)
              _CandidateTile(
                source: source,
                selected:
                    selected == source.id ||
                    (selected == null && payload?.sourceId == source.id) ||
                    (selected == null &&
                        source.isCustom &&
                        payload == null &&
                        custom != null),
                onTap: () {
                  ref
                      .read(selectedLyricSourceProvider.notifier)
                      .select(music, source.id);
                },
              ),
          const SizedBox(height: BmTokens.s4),
          Divider(height: 1, color: colors.hairline),
          const SizedBox(height: BmTokens.s4),
          _ActionTile(
            icon: Icons.upload_file_outlined,
            title: '上传本地歌词 (.lrc)',
            subtitle: '从本地选择 .lrc 文件，保存为「自定义 - 文件名」',
            busy: _importing,
            onTap: _importing ? null : () => _pickAndImportLrc(music),
          ),
          const SizedBox(height: BmTokens.s2),
          _ActionTile(
            icon: Icons.cleaning_services_outlined,
            title: '清除自动歌词',
            subtitle: '只清除当前歌曲的 auto 歌词，上传或调过偏移的自定义歌词会保留',
            busy: _clearing,
            onTap: _clearing ? null : () => _clearAutoLyrics(music),
          ),
          const SizedBox(height: BmTokens.s2),
        ],
      ),
    );
  }
}

String _formatOffset(int ms) {
  if (ms == 0) return '0 ms';
  final sign = ms > 0 ? '+' : '-';
  return '$sign${ms.abs()} ms';
}

class _KindBadge extends StatelessWidget {
  const _KindBadge({required this.kind});

  final LyricKind kind;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final isCustom = kind == LyricKind.custom;
    final color = isCustom ? colors.marker : colors.accent;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: BmTokens.s2, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BmTokens.rPillAll,
        border: Border.all(color: color.withValues(alpha: 0.36)),
      ),
      child: Text(
        kind.name,
        style: type.micro.copyWith(color: color, fontWeight: FontWeight.w600),
      ),
    );
  }
}

class _OffsetButton extends StatelessWidget {
  const _OffsetButton({
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Material(
      color: colors.surfaceSunken,
      borderRadius: BmTokens.r10All,
      child: InkWell(
        borderRadius: BmTokens.r10All,
        onTap: enabled ? onTap : null,
        child: SizedBox(
          height: BmTokens.controlMd,
          width: 46,
          child: Center(
            child: Text(
              label,
              style: BmTypography.numeric(
                type.label.copyWith(
                  fontSize: 12,
                  color: enabled
                      ? colors.textPrimary
                      : colors.textTertiary.withValues(alpha: 0.5),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CandidateTile extends StatelessWidget {
  const _CandidateTile({
    required this.source,
    required this.selected,
    required this.onTap,
  });

  final LyricSource source;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    return Padding(
      padding: const EdgeInsets.only(bottom: BmTokens.s1),
      child: Material(
        color: selected ? colors.accentSoft : Colors.transparent,
        borderRadius: BmTokens.r10All,
        child: InkWell(
          borderRadius: BmTokens.r10All,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: BmTokens.s2,
              vertical: BmTokens.s2 + 2,
            ),
            child: Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: BmTokens.icon,
                  color: selected ? colors.accent : colors.textTertiary,
                ),
                const SizedBox(width: BmTokens.s2),
                Expanded(
                  child: Text(
                    source.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: type.body.copyWith(
                      color: colors.textPrimary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
                const SizedBox(width: BmTokens.s2),
                Text(
                  source.kind.name,
                  style: type.micro.copyWith(color: colors.textTertiary),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.busy,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool busy;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.bmColors;
    final type = context.bmType;
    final enabled = onTap != null;
    return Material(
      color: colors.surfaceSunken,
      borderRadius: BmTokens.r12All,
      child: InkWell(
        borderRadius: BmTokens.r12All,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: BmTokens.s3,
            vertical: BmTokens.s3,
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: BmTokens.icon,
                color: enabled ? colors.textSecondary : colors.textTertiary,
              ),
              const SizedBox(width: BmTokens.s3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: type.bodyStrong.copyWith(
                        color: enabled
                            ? colors.textPrimary
                            : colors.textTertiary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: type.caption.copyWith(color: colors.textTertiary),
                    ),
                  ],
                ),
              ),
              if (busy)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  Icons.chevron_right,
                  size: BmTokens.icon,
                  color: colors.textTertiary,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
