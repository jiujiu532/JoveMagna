part of 'detail_page.dart';

// 旧核心只有 id，仍可阅读和下载；写入读标时必须有新目录的稳定键。
String _keyOf(ChapterSummary chapter) =>
    chapter.chapterKey.isEmpty ? chapter.id : chapter.chapterKey;

bool _canRead(ChapterSummary chapter) =>
    chapter.id.isNotEmpty && (!chapter.missing || chapter.downloaded);

/// 核心按阅读顺序返回完整快照。倒序只是列表索引的投影，不改「此前」和阅读器的顺序。
class _Directory {
  _Directory(this.detail) {
    for (final chapter in detail.chapters) {
      (editions[chapter.editionKey] ??= []).add(chapter);
    }
    current = detail.anchor?.resolveChapter(detail);
  }

  final MangaDetail detail;
  final editions = <String, List<ChapterSummary>>{};
  ChapterSummary? current;

  ChapterSummary? updateTarget(String? key) => key == null || key.isEmpty
      ? null
      : detail.chapters.where((c) => c.chapterKey == key).singleOrNull;

  List<ChapterSummary> matching(String edition, Set<String> filters) {
    final chapters = editions[edition] ?? const <ChapterSummary>[];
    if (filters.isEmpty) return chapters;
    return chapters
        .where(
          (chapter) =>
              (!filters.contains('unread') || chapter.readState == 'unread') &&
              (!filters.contains('bookmarked') || chapter.bookmarked) &&
              (!filters.contains('downloaded') || chapter.downloaded),
        )
        .toList();
  }
}

enum _ChapterAction {
  read('标记已读', Icons.done_all_rounded),
  unread('标记未读', Icons.mark_as_unread_outlined),
  bookmark('添加书签', Icons.bookmark_add_outlined),
  unbookmark('移除书签', Icons.bookmark_remove_outlined),
  before('标记此前已读', Icons.playlist_add_check_rounded),
  download('下载', Icons.file_download_outlined);

  const _ChapterAction(this.label, this.icon);
  final String label;
  final IconData icon;

  String get mode => switch (this) {
    before => 'read',
    _ => name,
  };
}

class _ChapterRow extends StatelessWidget {
  const _ChapterRow({
    required this.chapter,
    required this.current,
    this.anchor,
    required this.showState,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onDownload,
  });

  final ChapterSummary chapter;
  final bool current;
  final ReadingAnchor? anchor;
  final bool showState;
  final bool? selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onDownload;

  // 定高列表让长目录也能直接定位到视口外的上次阅读行。行高跟随系统字号。
  static double extent(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    return (scaler.scale(14) * 1.4 + scaler.scale(12) * 1.4 + 24)
        .ceilToDouble();
  }

  int? _resolveProgressPercent() {
    final a = current ? anchor : null;
    if (a == null) return null;
    if (a.totalInChapter > 1) {
      final ratio =
          (a.imageIndex.clamp(0, a.totalInChapter - 1) +
              a.relativeOffset.clamp(0.0, 1.0)) /
          a.totalInChapter;
      return (ratio * 100).round().clamp(1, 99);
    }
    if (a.relativeOffset > 0) {
      return (a.relativeOffset.clamp(0.0, 1.0) * 100).round().clamp(1, 99);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final isUnread = showState && chapter.readState == 'unread';
    final isInProgress = showState && chapter.readState == 'inProgress';
    final isRead = showState && chapter.readState == 'read';
    final compactRow =
        MediaQuery.sizeOf(context).width < 320 ||
        MediaQuery.textScalerOf(context).scale(12) > 18;
    final progressPct = isInProgress ? _resolveProgressPercent() : null;
    final state = switch (chapter.readState) {
      'read' => '已读',
      'inProgress' => '在读',
      'unread' => '未读',
      _ => '',
    };
    final subtitle = [
      if (current) '上次阅读',
      if (showState && state.isNotEmpty) state,
      if (chapter.missing) '来源已移除',
      if (chapter.downloaded && chapter.offlinePages > 0)
        '已离线 ${chapter.offlinePages} 页',
      if (chapter.date.isNotEmpty) chapter.date,
    ].join(' · ');

    final rowBg = selected == true
        ? colors.accentContainer.withValues(alpha: colors.isDark ? 0.28 : 0.42)
        : (current && selected == null
              ? colors.accentContainer.withValues(
                  alpha: colors.isDark ? 0.14 : 0.24,
                )
              : Colors.transparent);

    return Semantics(
      checked: selected,
      child: InkWell(
        key: Key('detail-chapter-${chapter.id}'),
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        onLongPress: onLongPress,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: rowBg,
            border: Border(
              bottom: BorderSide(
                color: colors.hairline.withValues(alpha: 0.78),
                width: 0.6,
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.only(left: 2),
            child: Row(
              children: [
                if (selected != null)
                  SizedBox(
                    width: 22,
                    child: Icon(
                      selected!
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      size: 20,
                      color: selected! ? colors.accent : colors.subtle,
                    ),
                  )
                else if (current)
                  SizedBox(
                    width: 22,
                    child: Center(
                      child: Container(
                        width: 20,
                        height: 20,
                        decoration: BoxDecoration(
                          color: colors.accentContainer,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.play_arrow_rounded,
                          size: 14,
                          color: colors.accent,
                        ),
                      ),
                    ),
                  )
                else if (isUnread)
                  SizedBox(
                    width: 22,
                    child: Center(
                      child: Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: colors.accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  )
                else if (isInProgress)
                  SizedBox(
                    width: 22,
                    child: Center(
                      child: Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: colors.accent, width: 1.8),
                        ),
                      ),
                    ),
                  )
                else
                  SizedBox(
                    width: 22,
                    child: Center(
                      child: Container(
                        width: 4,
                        height: 4,
                        decoration: BoxDecoration(
                          color: colors.hairline,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              chapter.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                height: 1.38,
                                fontWeight: current
                                    ? FontWeight.w700
                                    : (isUnread
                                          ? FontWeight.w600
                                          : FontWeight.w500),
                                color: current
                                    ? colors.accent
                                    : (isRead ? colors.muted : colors.ink),
                              ),
                            ),
                          ),
                          if (isInProgress && !compactRow) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6.5,
                                vertical: 1.5,
                              ),
                              decoration: ShapeDecoration(
                                color: colors.accentContainer,
                                shape: StadiumBorder(
                                  side: BorderSide(
                                    color: colors.accent.withValues(
                                      alpha: colors.isDark ? 0.40 : 0.28,
                                    ),
                                    width: 0.75,
                                  ),
                                ),
                              ),
                              child: Text(
                                progressPct != null ? '$progressPct%' : '阅读中',
                                maxLines: 1,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  height: 1.15,
                                  fontWeight: FontWeight.w700,
                                  color: colors.onAccentContainer,
                                  fontFeatures: const <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (subtitle.isNotEmpty)
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.38,
                            color: isRead ? colors.subtle : colors.muted,
                            fontFeatures: const <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                if (chapter.bookmarked)
                  Padding(
                    padding: const EdgeInsets.only(right: 2),
                    child: Icon(
                      Icons.bookmark_rounded,
                      size: 18,
                      color: colors.accent,
                      semanticLabel: '已加书签',
                    ),
                  ),
                if (chapter.downloaded)
                  SizedBox(
                    width: 44,
                    height: 48,
                    child: Center(
                      child: Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: colors.okContainer,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: colors.ok.withValues(
                              alpha: colors.isDark ? 0.38 : 0.25,
                            ),
                            width: 0.8,
                          ),
                        ),
                        child: Icon(
                          Icons.offline_pin_rounded,
                          size: 15,
                          color: colors.ok,
                          semanticLabel: '已下载',
                        ),
                      ),
                    ),
                  )
                else if (selected == null &&
                    !chapter.missing &&
                    onDownload != null)
                  IconButton(
                    key: Key('detail-download-${chapter.id}'),
                    tooltip: '下载本话',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 48,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: onDownload,
                    icon: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        shape: BoxShape.circle,
                        border: Border.all(color: colors.hairline, width: 0.85),
                      ),
                      child: Icon(
                        Icons.arrow_downward_rounded,
                        size: 15.5,
                        color: colors.muted,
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

class _SelectionBar extends StatelessWidget {
  const _SelectionBar({
    required this.count,
    required this.allSelected,
    required this.onSelectAll,
    required this.canEnqueue,
    required this.markable,
    required this.onAction,
  });

  final int count;
  final bool allSelected;
  final VoidCallback? onSelectAll;
  final bool canEnqueue;
  final bool markable;
  final ValueChanged<_ChapterAction>? onAction;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final compact =
        MediaQuery.sizeOf(context).width < 360 ||
        MediaQuery.textScalerOf(context).scale(14) > 17;
    return JoveGlassSurface(
      radius: 26,
      tintOverride: colors.glassTint,
      padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 10, vertical: 6),
      child: Row(
        children: [
          TextButton(
            key: const Key('detail-select-all'),
            onPressed: onSelectAll,
            style: TextButton.styleFrom(
              foregroundColor: colors.accent,
              minimumSize: const Size(48, 48),
              padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8),
            ),
            child: Text(allSelected ? '清空' : '全选'),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: compact ? Alignment.centerLeft : Alignment.center,
                child: Text(
                  compact ? '$count' : '已选 $count 话',
                  semanticsLabel: '已选 $count 话',
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: colors.ink,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (markable)
            PopupMenuButton<_ChapterAction>(
              key: const Key('detail-mark-menu'),
              tooltip: '标记与书签',
              enabled: onAction != null,
              onSelected: onAction,
              color: colors.isAmoled
                  ? colors.surfaceContainerHigh
                  : colors.surface,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: BorderSide(color: colors.hairline, width: 0.9),
              ),
              itemBuilder: (_) => [
                for (final action in _ChapterAction.values)
                  if (action != _ChapterAction.download &&
                      (action != _ChapterAction.before || count == 1))
                    PopupMenuItem(
                      key: Key('detail-action-${action.name}'),
                      value: action,
                      child: Row(
                        children: [
                          Icon(action.icon, size: 19, color: colors.accent),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              action.label,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: colors.ink,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
              ],
              child: SizedBox(
                height: 48,
                width: compact ? 48 : 82,
                child: Center(
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: compact ? 10 : 12,
                      vertical: 8,
                    ),
                    decoration: ShapeDecoration(
                      color: colors.surfaceContainerLow,
                      shape: StadiumBorder(
                        side: BorderSide(color: colors.hairline, width: 0.85),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.bookmarks_outlined,
                          size: 18,
                          color: onAction != null ? colors.ink : colors.subtle,
                        ),
                        if (!compact) ...[
                          const SizedBox(width: 4),
                          Text(
                            '标记',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: onAction != null
                                  ? colors.ink
                                  : colors.subtle,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (markable && canEnqueue) SizedBox(width: compact ? 4 : 6),
          if (canEnqueue && compact)
            IconButton.filled(
              key: const Key('detail-enqueue-download'),
              tooltip: '下载所选章节',
              style: IconButton.styleFrom(
                backgroundColor: colors.accent,
                foregroundColor: colors.onAccent,
                minimumSize: const Size(48, 48),
              ),
              onPressed: onAction == null
                  ? null
                  : () => onAction!(_ChapterAction.download),
              icon: const Icon(Icons.download_rounded),
            )
          else if (canEnqueue)
            FilledButton(
              key: const Key('detail-enqueue-download'),
              style: FilledButton.styleFrom(
                backgroundColor: colors.accent,
                foregroundColor: colors.onAccent,
                minimumSize: const Size(76, 44),
                padding: const EdgeInsets.symmetric(horizontal: 16),
                shape: const StadiumBorder(),
              ),
              onPressed: onAction == null
                  ? null
                  : () => onAction!(_ChapterAction.download),
              child: Text(markable ? '下载' : '开始下载'),
            ),
        ],
      ),
    );
  }
}
