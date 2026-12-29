import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/theme.dart';

/// 0.9.0+10 读后离线章节清理预览与确认抽屉：
/// 默认先走 `dryRun: true` 预览待清理范围、释放体积与多重保护计数，确认后才执行删除。
class ReadCleanupSheet extends StatefulWidget {
  const ReadCleanupSheet({
    super.key,
    required this.api,
    this.bookKeys = const <String>[],
    this.initialKeepRecent = 0,
    this.initialProtectBookmarked = true,
    this.onCleaned,
  });

  final CoreApi api;
  final List<String> bookKeys;
  final int initialKeepRecent;
  final bool initialProtectBookmarked;
  final FutureOr<void> Function()? onCleaned;

  static Future<ReadCleanupResult?> show(
    BuildContext context, {
    required CoreApi api,
    List<String> bookKeys = const <String>[],
    FutureOr<void> Function()? onCleaned,
  }) {
    return showModalBottomSheet<ReadCleanupResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) =>
          ReadCleanupSheet(api: api, bookKeys: bookKeys, onCleaned: onCleaned),
    );
  }

  @override
  State<ReadCleanupSheet> createState() => _ReadCleanupSheetState();
}

class _ReadCleanupSheetState extends State<ReadCleanupSheet> {
  static const List<(int, String)> _keepOptions = <(int, String)>[
    (0, '不保留'),
    (1, '保留 1 话'),
    (3, '保留 3 话'),
    (5, '保留 5 话'),
  ];

  late int _keepRecent = widget.initialKeepRecent;
  late bool _protectBookmarked = widget.initialProtectBookmarked;
  ReadCleanupResult? _preview;
  bool _loadingPreview = true;
  bool _executing = false;
  String? _errorMessage;
  int _previewTicket = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadPreview());
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 KB';
    if (bytes < 1024 * 1024) {
      final kb = bytes / 1024;
      return '${kb < 0.1 ? '0.1' : kb.toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _loadPreview() async {
    final smart = widget.api.smartShelf;
    if (smart == null) {
      if (mounted) {
        setState(() {
          _loadingPreview = false;
          _errorMessage = '当前核心版本暂不支持读后清理';
        });
      }
      return;
    }
    final ticket = ++_previewTicket;
    setState(() {
      _loadingPreview = true;
      _errorMessage = null;
    });
    try {
      final res = await smart.cleanupReadChapters(
        dryRun: true,
        keepRecentPerBook: _keepRecent,
        protectBookmarked: _protectBookmarked,
        bookKeys: widget.bookKeys,
      );
      if (!mounted || ticket != _previewTicket) return;
      setState(() {
        _preview = res;
        _loadingPreview = false;
      });
    } catch (_) {
      if (!mounted || ticket != _previewTicket) return;
      setState(() {
        _loadingPreview = false;
        _errorMessage = '无法获取清理预览，请稍后重试';
      });
    }
  }

  void _selectKeepRecent(int value) {
    if (_executing || _keepRecent == value) return;
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() => _keepRecent = value);
    unawaited(_loadPreview());
  }

  void _toggleProtectBookmarks(bool value) {
    if (_executing || _protectBookmarked == value) return;
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() => _protectBookmarked = value);
    unawaited(_loadPreview());
  }

  Future<void> _confirmCleanup() async {
    final smart = widget.api.smartShelf;
    final current = _preview;
    if (smart == null ||
        _executing ||
        _loadingPreview ||
        current == null ||
        current.candidateChapters <= 0) {
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() {
      _executing = true;
      _errorMessage = null;
    });
    try {
      final result = await smart.cleanupReadChapters(
        dryRun: false,
        keepRecentPerBook: _keepRecent,
        protectBookmarked: _protectBookmarked,
        bookKeys: widget.bookKeys,
      );
      if (widget.onCleaned != null) {
        await widget.onCleaned!();
      }
      if (mounted) {
        Navigator.of(context).maybePop(result);
      }
      final freedText = _formatBytes(result.freedBytes);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              '已清理 ${result.affectedBooks} 本 · ${result.candidateChapters} 话，释放空间 $freedText',
            ),
          ),
        );
    } catch (_) {
      if (mounted) {
        setState(() {
          _executing = false;
          _errorMessage = '清理执行未能完成，请重试';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.90;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    final preview = _preview;
    final canConfirm =
        !_executing &&
        !_loadingPreview &&
        preview != null &&
        preview.candidateChapters > 0;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Material(
        key: const Key('read-cleanup-sheet'),
        color: sheetBg,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          side: BorderSide(color: colors.hairline, width: 0.9),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    width: 34,
                    height: 4,
                    decoration: BoxDecoration(
                      color: colors.subtle.withValues(alpha: 0.42),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                color: colors.accentContainer,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Icon(
                                Icons.auto_delete_outlined,
                                size: 18,
                                color: colors.onAccentContainer,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '清理已读离线章节',
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.2,
                                  color: colors.ink,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '仅移除已读完的本地图片缓存，书架藏书、阅读锚点与读标记录完整保留',
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.38,
                            color: colors.muted,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          '每本保留最近已读话数',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: colors.ink,
                          ),
                        ),
                        const SizedBox(height: 8),
                        _KeepRecentSelector(
                          options: _keepOptions,
                          selected: _keepRecent,
                          enabled: !_executing,
                          colors: colors,
                          onSelect: _selectKeepRecent,
                        ),
                        const SizedBox(height: 10),
                        _BookmarkProtectTile(
                          colors: colors,
                          value: _protectBookmarked,
                          enabled: !_executing,
                          onChanged: _toggleProtectBookmarks,
                        ),
                        const SizedBox(height: 12),
                        if (_loadingPreview && preview == null)
                          _PreviewSkeletonCard(colors: colors)
                        else if (preview != null) ...[
                          _PreviewSummaryCard(
                            colors: colors,
                            preview: preview,
                            freedBytesText: _formatBytes(preview.freedBytes),
                            refreshing: _loadingPreview,
                          ),
                          const SizedBox(height: 12),
                          if (preview.candidateChapters <= 0 ||
                              preview.items.isEmpty)
                            _EmptyCandidateCard(colors: colors)
                          else ...[
                            Text(
                              '待清理作品明细（${preview.items.length} 本）',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: colors.ink,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            const SizedBox(height: 8),
                            JoveSurfaceCard(
                              color: colors.surfaceContainerLow,
                              padding: EdgeInsets.zero,
                              radius: 12,
                              child: Column(
                                children: [
                                  for (
                                    var i = 0;
                                    i < preview.items.length;
                                    i++
                                  ) ...[
                                    if (i > 0)
                                      Divider(
                                        height: 1,
                                        thickness: 0.7,
                                        indent: 12,
                                        endIndent: 12,
                                        color: colors.hairline,
                                      ),
                                    _CleanupBookRow(
                                      colors: colors,
                                      item: preview.items[i],
                                      bytesText: _formatBytes(
                                        preview.items[i].bytes,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ],
                        if (_errorMessage != null) ...[
                          const SizedBox(height: 10),
                          JoveSurfaceCard(
                            color: colors.danger.withValues(alpha: 0.10),
                            borderColor: colors.danger.withValues(alpha: 0.34),
                            radius: 10,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 9,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.error_outline_rounded,
                                  size: 16,
                                  color: colors.danger,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _errorMessage!,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: colors.ink,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 0.7, color: colors.hairline),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        TextButton(
                          key: const Key('read-cleanup-cancel'),
                          onPressed: _executing
                              ? null
                              : () => Navigator.of(context).maybePop(),
                          style: TextButton.styleFrom(
                            minimumSize: const Size(76, 44),
                            foregroundColor: colors.muted,
                          ),
                          child: const Text('取消'),
                        ),
                        FilledButton.icon(
                          key: const Key('read-cleanup-confirm'),
                          onPressed: canConfirm
                              ? () => unawaited(_confirmCleanup())
                              : null,
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(116, 44),
                          ),
                          icon: _executing
                              ? SizedBox(
                                  width: 15,
                                  height: 15,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: colors.onAccent,
                                  ),
                                )
                              : const Icon(
                                  Icons.cleaning_services_rounded,
                                  size: 18,
                                ),
                          label: Text(_executing ? '正在清理…' : '确认清理'),
                        ),
                      ],
                    ),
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

class _KeepRecentSelector extends StatelessWidget {
  const _KeepRecentSelector({
    required this.options,
    required this.selected,
    required this.enabled,
    required this.colors,
    required this.onSelect,
  });

  final List<(int, String)> options;
  final int selected;
  final bool enabled;
  final JoveColors colors;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(12.5);
    return LayoutBuilder(
      builder: (context, constraints) {
        final fourCols = constraints.maxWidth >= 320 && scaled <= 16.5;
        final itemWidth = fourCols
            ? (constraints.maxWidth - 24) / 4
            : (constraints.maxWidth - 8) / 2;

        return Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final opt in options)
              SizedBox(
                width: itemWidth,
                child: _KeepOptionChip(
                  chipKey: Key('cleanup-keep-${opt.$1}'),
                  label: opt.$2,
                  active: selected == opt.$1,
                  enabled: enabled,
                  colors: colors,
                  onTap: () => onSelect(opt.$1),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _KeepOptionChip extends StatelessWidget {
  const _KeepOptionChip({
    required this.chipKey,
    required this.label,
    required this.active,
    required this.enabled,
    required this.colors,
    required this.onTap,
  });

  final Key chipKey;
  final String label;
  final bool active;
  final bool enabled;
  final JoveColors colors;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bg = active ? colors.accentContainer : colors.surfaceContainerLow;
    final fg = active ? colors.onAccentContainer : colors.ink;
    final border = active
        ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.38)
        : colors.hairline;

    return Semantics(
      button: true,
      selected: active,
      enabled: enabled,
      label: label,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: border, width: active ? 1.1 : 0.85),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: chipKey,
          onTap: enabled ? onTap : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 56, minHeight: 44),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Center(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                    color: enabled ? fg : colors.subtle,
                    fontFeatures: const [FontFeature.tabularFigures()],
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

class _BookmarkProtectTile extends StatelessWidget {
  const _BookmarkProtectTile({
    required this.colors,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  final JoveColors colors;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.hairline, width: 0.85),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? () => onChanged(!value) : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Icons.bookmark_added_outlined,
                  size: 18,
                  color: colors.accent,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '保护带有书签的已读章节',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: colors.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '自动跳过已添加书签的话数，保留重点章节离线副本',
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.3,
                          color: colors.muted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Switch(
                  key: const Key('cleanup-protect-bookmarks'),
                  value: value,
                  onChanged: enabled ? onChanged : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PreviewSkeletonCard extends StatelessWidget {
  const _PreviewSkeletonCard({required this.colors});

  final JoveColors colors;

  @override
  Widget build(BuildContext context) {
    return JoveSurfaceCard(
      color: colors.surfaceContainerLow,
      radius: 12,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 140,
            height: 14,
            decoration: BoxDecoration(
              color: colors.containerHigh,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          const SizedBox(height: 10),
          Container(
            width: 220,
            height: 12,
            decoration: BoxDecoration(
              color: colors.containerHigh,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
        ],
      ),
    );
  }
}

class _PreviewSummaryCard extends StatelessWidget {
  const _PreviewSummaryCard({
    required this.colors,
    required this.preview,
    required this.freedBytesText,
    required this.refreshing,
  });

  final JoveColors colors;
  final ReadCleanupResult preview;
  final String freedBytesText;
  final bool refreshing;

  @override
  Widget build(BuildContext context) {
    final protectionSummary =
        '已保护未读/在读 ${preview.protectedUnread} 话 · 书签 ${preview.protectedBookmarked} 话 · 最近已读 ${preview.protectedRecent} 话';

    return JoveSurfaceCard(
      key: const Key('read-cleanup-summary-card'),
      color: colors.surfaceContainerLow,
      radius: 12,
      padding: const EdgeInsets.all(13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '预计清理',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: colors.muted,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${preview.affectedBooks} 本 · ${preview.candidateChapters} 话',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: colors.ink,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: ShapeDecoration(
                  color: colors.accentContainer,
                  shape: StadiumBorder(
                    side: BorderSide(
                      color: colors.accent.withValues(alpha: 0.3),
                      width: 0.8,
                    ),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.storage_rounded,
                      size: 14,
                      color: colors.onAccentContainer,
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        '释放空间 $freedBytesText',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: colors.onAccentContainer,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Divider(height: 1, thickness: 0.7, color: colors.hairline),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1.5),
                child: Icon(
                  Icons.shield_outlined,
                  size: 15,
                  color: colors.tertiary,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      protectionSummary,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: colors.muted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (preview.protectedActiveSession > 0) ...[
                      const SizedBox(height: 3),
                      Text(
                        '阅读中/下载中保护 ${preview.protectedActiveSession} 话',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: colors.ink,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (refreshing) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                minHeight: 3,
                backgroundColor: colors.surfaceContainerHighest,
                color: colors.active,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _EmptyCandidateCard extends StatelessWidget {
  const _EmptyCandidateCard({required this.colors});

  final JoveColors colors;

  @override
  Widget build(BuildContext context) {
    return JoveSurfaceCard(
      key: const Key('read-cleanup-empty'),
      color: colors.surfaceContainerLow,
      radius: 12,
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.check_circle_outline_rounded, size: 20, color: colors.ok),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '当前没有可清理的已读离线章节',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: colors.ink,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '未读与在读章节、受保护书签或保留话数内的内容均已安全跳过',
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.35,
                    color: colors.muted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CleanupBookRow extends StatelessWidget {
  const _CleanupBookRow({
    required this.colors,
    required this.item,
    required this.bytesText,
  });

  final JoveColors colors;
  final ReadCleanupBookItem item;
  final String bytesText;

  @override
  Widget build(BuildContext context) {
    final scaled = MediaQuery.textScalerOf(context).scale(13);
    final titleText = Text(
      item.bookTitle.isNotEmpty ? item.bookTitle : item.bookKey,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: colors.ink,
      ),
    );
    final metaText = Text(
      '${item.chapterCount} 话 · $bytesText',
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: colors.muted,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );

    return Padding(
      key: Key('read-cleanup-item-${item.bookKey}'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 260 || scaled > 17) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [titleText, const SizedBox(height: 4), metaText],
            );
          }
          return Row(
            children: [
              Expanded(child: titleText),
              const SizedBox(width: 10),
              metaText,
            ],
          );
        },
      ),
    );
  }
}
