import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/theme.dart';
import 'glass_surface.dart';

enum ShelfSummaryState { loading, failed, ready }

sealed class _UpdateTimelineSlot {
  const _UpdateTimelineSlot();
}

final class _UpdateDayHeaderSlot extends _UpdateTimelineSlot {
  const _UpdateDayHeaderSlot({required this.label, required this.count});

  final String label;
  final int count;
}

final class _UpdateItemSlot extends _UpdateTimelineSlot {
  const _UpdateItemSlot({required this.entry, required this.update});

  final ShelfEntry entry;
  final LibraryUpdate update;
}

/// 与书架共用滚动视口。切换筛选时保留检查任务和分源失败项，首次查看才读本机记录。
class ShelfUpdates extends StatefulWidget {
  const ShelfUpdates({
    super.key,
    required this.library,
    required this.active,
    required this.shelf,
    required this.summaryState,
    required this.disabledSources,
    required this.keyword,
    required this.onRefresh,
    required this.onOpenUpdate,
    this.api,
    this.settings,
    this.onDownloadsChanged,
    this.nowProvider,
  });

  final LibraryApi library;
  final bool active;
  final List<ShelfEntry> shelf;
  final ShelfSummaryState summaryState;
  final Map<String, bool> disabledSources;
  final String keyword;
  final Future<void> Function() onRefresh;
  final void Function(ShelfEntry entry, String chapterKey)? onOpenUpdate;
  final CoreApi? api;
  final AppSettings? settings;
  final VoidCallback? onDownloadsChanged;
  final DateTime Function()? nowProvider;

  @override
  State<ShelfUpdates> createState() => _ShelfUpdatesState();
}

class _ShelfUpdatesState extends State<ShelfUpdates> {
  List<LibraryUpdate>? _updates;
  final _failures = <String, String>{};
  final Set<String> _selectedKeys = <String>{};
  int _loadTicket = 0;
  int _ackedThroughMs = 0;
  int _pendingAckTargetMs = 0;
  bool _loading = false;
  bool _loadFailed = false;
  bool _checking = false;
  bool _batchDownloading = false;
  bool _showForceCheck = false;
  bool _selecting = false;
  // 'all' | 'unread' | 'undownloaded'
  String _statusFilter = 'all';
  String? _result;

  bool get _smartRefreshEnabled {
    final s = widget.settings;
    return widget.api?.smartShelf != null &&
        s != null &&
        (s.smartUpdateSkipUnread || s.smartUpdateCooldownHours > 0);
  }

  String _selectionKeyOf(LibraryUpdate u) =>
      '${u.bookKey}::${u.chapterKey.isNotEmpty ? u.chapterKey : u.chapterId}';

  @override
  void initState() {
    super.initState();
    if (widget.active) unawaited(_load());
  }

  @override
  void didUpdateWidget(ShelfUpdates oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_failures.isNotEmpty && oldWidget.shelf != widget.shelf) {
      final followed = widget.shelf
          .where((e) => e.following)
          .map((e) => e.bookKey)
          .toSet();
      _failures.removeWhere((key, _) => !followed.contains(key));
    }
    if (!widget.active && _selecting) {
      _selecting = false;
      _selectedKeys.clear();
    }
    if (oldWidget.library != widget.library ||
        oldWidget.api != widget.api ||
        (oldWidget.shelf != widget.shelf && _eventsChanged(oldWidget.shelf))) {
      // 本机更新只投影在架作品。移出再入架时即使角标没变也不能复用旧列表。
      _loadTicket++;
      _loading = false;
      _loadFailed = false;
      _updates = null;
      _ackedThroughMs = 0;
      _pendingAckTargetMs = 0;
    }
    if (widget.active &&
        _updates == null &&
        !_checking &&
        !_batchDownloading &&
        !_loadFailed) {
      unawaited(_load());
    } else if (!oldWidget.active && widget.active && _updates != null) {
      _scheduleAckIfNeeded();
    }
  }

  bool _eventsChanged(List<ShelfEntry> previous) {
    if (previous.length != widget.shelf.length) return true;
    final prevByKey = <String, ShelfEntry>{
      for (final e in previous) e.bookKey: e,
    };
    for (final entry in widget.shelf) {
      final prev = prevByKey[entry.bookKey];
      if (prev == null) return true;
      if (prev.newlyAddedCount != entry.newlyAddedCount) return true;
      // 仅在未查看数增加时重读；ack 清零使未查看数归零时保留当前列表与读标胶囊。
      if (entry.unviewedAddedCount > prev.unviewedAddedCount) return true;
      if (prev.unreadCount != entry.unreadCount) return true;
      if (prev.downloadedChapters != entry.downloadedChapters) return true;
      if (prev.anchor?.updatedAtMs != entry.anchor?.updatedAtMs) return true;
    }
    return false;
  }

  Future<List<LibraryUpdate>> _fetchUpdates() async {
    final smart = widget.api?.smartShelf;
    if (smart != null) {
      final inbox = await smart.listUpdatesInbox();
      if (inbox.items.isNotEmpty || widget.api is LoopbackCoreApi) {
        return inbox.items;
      }
      try {
        return await widget.library.updates();
      } on UnimplementedError {
        return inbox.items;
      }
    }
    return widget.library.updates();
  }

  Future<void> _load() async {
    if (_loading) return;
    final ticket = ++_loadTicket;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final updates = await _fetchUpdates();
      if (mounted && ticket == _loadTicket) {
        _updates = updates;
        if (_selectedKeys.isNotEmpty) {
          final valid = updates.map(_selectionKeyOf).toSet();
          _selectedKeys.retainAll(valid);
        }
        if (widget.active) _scheduleAckIfNeeded();
      }
    } catch (_) {
      if (mounted && ticket == _loadTicket) _loadFailed = true;
    } finally {
      if (mounted && ticket == _loadTicket) setState(() => _loading = false);
    }
  }

  void _scheduleAckIfNeeded() {
    final smart = widget.api?.smartShelf;
    final current = _updates;
    if (!widget.active || smart == null || current == null) return;
    var maxAddedAtMs = 0;
    var hasUnviewed = false;
    for (final u in current) {
      if (u.unviewed) {
        hasUnviewed = true;
        if (u.addedAtMs > maxAddedAtMs) {
          maxAddedAtMs = u.addedAtMs;
        }
      }
    }
    if (!hasUnviewed) return;
    final targetMs = maxAddedAtMs > 0
        ? maxAddedAtMs
        : (widget.nowProvider ?? DateTime.now)().millisecondsSinceEpoch;
    if (targetMs <= _ackedThroughMs || targetMs <= _pendingAckTargetMs) return;
    _pendingAckTargetMs = targetMs;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || !widget.active) {
        if (_pendingAckTargetMs == targetMs) {
          _pendingAckTargetMs = 0;
        }
        return;
      }
      try {
        final acked = await smart.ackUpdates(seenThroughMs: targetMs);
        final effectiveMs = acked > targetMs ? acked : targetMs;
        if (_ackedThroughMs < effectiveMs) {
          _ackedThroughMs = effectiveMs;
        }
        if (_pendingAckTargetMs == targetMs) {
          _pendingAckTargetMs = 0;
        }
        if (!mounted) return;
        final existing = _updates;
        if (existing != null) {
          setState(() {
            _updates = <LibraryUpdate>[
              for (final u in existing)
                u.unviewed && u.addedAtMs <= effectiveMs
                    ? LibraryUpdate(
                        bookKey: u.bookKey,
                        chapterKey: u.chapterKey,
                        chapterId: u.chapterId,
                        title: u.title,
                        addedAtMs: u.addedAtMs,
                        editionKey: u.editionKey,
                        readState: u.readState,
                        downloaded: u.downloaded,
                        unviewed: false,
                      )
                    : u,
            ];
          });
        }
        await widget.onRefresh();
      } catch (_) {
        if (_pendingAckTargetMs == targetMs) {
          _pendingAckTargetMs = 0;
        }
      }
    });
  }

  bool _eligible(ShelfEntry entry) =>
      entry.following && widget.disabledSources[entry.sourceId] != true;

  Future<void> _check({String? retrySource, bool forceAll = false}) async {
    if (_checking ||
        _loading ||
        _batchDownloading ||
        widget.summaryState != ShelfSummaryState.ready) {
      return;
    }
    // 不受分类或搜索词限制。重试前重新核对在架、开关和来源，不能重查成功的书。
    final targets = {
      for (final entry in widget.shelf)
        if (_eligible(entry) &&
            (retrySource == null ||
                (entry.sourceId == retrySource &&
                    _failures.containsKey(entry.bookKey))))
          entry.bookKey,
    };
    if (targets.isEmpty) return;
    final smart = widget.api?.smartShelf;
    final runSmart =
        smart != null &&
        retrySource == null &&
        (forceAll || _smartRefreshEnabled);

    setState(() {
      _checking = true;
      _result = null;
      if (forceAll) _showForceCheck = false;
    });
    try {
      final RefreshReport report;
      if (runSmart) {
        report = await smart.smartRefresh(
          targets.toList(),
          smart: !forceAll,
          force: forceAll,
        );
      } else {
        report = await widget.library.refresh(targets.toList());
      }
      if (!mounted) return;
      setState(() {
        _failures.removeWhere((key, _) => targets.contains(key));
        _failures.addEntries(
          report.failures.entries.where((e) => targets.contains(e.key)),
        );
        if (runSmart && !forceAll) {
          _showForceCheck = true;
          _result =
              '本次检查 ${report.checked} 本，新增 ${report.added} 话（智能跳过 ${report.skipped.length} 本）';
        } else {
          _showForceCheck = false;
          _result = '本次检查 ${report.checked} 本，新增 ${report.added} 话';
        }
      });
      if (report.autoEnqueued > 0) {
        widget.onDownloadsChanged?.call();
      }
      await widget.onRefresh();
      if (!mounted) return;
      // 父级更新书架可能使旧读取失效。等本帧应用新书架后再取更新列表。
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) await _load();
    } catch (_) {
      if (mounted) _result = '未能完成检查，请重试';
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  void _toggleSelectMode() {
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() {
      _selecting = !_selecting;
      if (!_selecting) _selectedKeys.clear();
    });
  }

  void _toggleRowSelection(LibraryUpdate update) {
    JoveHaptics.play(context, JoveHapticCue.selection);
    final key = _selectionKeyOf(update);
    setState(() {
      _selecting = true;
      if (!_selectedKeys.remove(key)) {
        _selectedKeys.add(key);
      }
    });
  }

  void _toggleSelectAllVisible(List<(ShelfEntry, LibraryUpdate)> visibleRows) {
    if (visibleRows.isEmpty) return;
    JoveHaptics.play(context, JoveHapticCue.selection);
    final visibleKeys = visibleRows.map((r) => _selectionKeyOf(r.$2)).toSet();
    final allSelected = visibleKeys.every(_selectedKeys.contains);
    setState(() {
      if (allSelected) {
        _selectedKeys.removeAll(visibleKeys);
      } else {
        _selectedKeys.addAll(visibleKeys);
      }
    });
  }

  Future<void> _batchDownloadSelected(
    List<(ShelfEntry, LibraryUpdate)> allRows,
  ) async {
    final api = widget.api;
    if (api == null || _batchDownloading || _selectedKeys.isEmpty) return;
    final picked = allRows
        .where((r) => _selectedKeys.contains(_selectionKeyOf(r.$2)))
        .toList();
    if (picked.isEmpty) return;

    final grouped = <String, (ShelfEntry, List<LibraryUpdate>)>{};
    for (final (entry, update) in picked) {
      final bucket = grouped.putIfAbsent(
        entry.bookKey,
        () => (entry, <LibraryUpdate>[]),
      );
      bucket.$2.add(update);
    }

    JoveHaptics.play(context, JoveHapticCue.action);
    setState(() => _batchDownloading = true);
    var enqueuedTotal = 0;
    try {
      for (final (entry, updates) in grouped.values) {
        if (widget.disabledSources[entry.sourceId] == true) continue;
        MangaDetail? detail;
        try {
          detail = await widget.library.cachedDetail(
            entry.sourceId,
            entry.bookId,
          );
        } on UnimplementedError {
          detail = null;
        } catch (_) {
          detail = null;
        }
        detail ??= await api.getDetail(entry.sourceId, entry.bookId);

        final chapters = <ChapterSummary>[];
        final seenChapterIds = <String>{};
        for (final u in updates) {
          ChapterSummary? matched;
          if (u.chapterKey.isNotEmpty) {
            matched = detail.chapters
                .where((c) => c.chapterKey == u.chapterKey)
                .firstOrNull;
          }
          if (matched == null && u.chapterId.isNotEmpty) {
            matched = detail.chapters
                .where((c) => c.id == u.chapterId)
                .firstOrNull;
          }
          if (matched != null) {
            if (matched.missing || (matched.downloaded && !matched.damaged)) {
              continue;
            }
            if (seenChapterIds.add(matched.id)) {
              chapters.add(matched);
            }
          } else if (!u.downloaded && u.chapterId.isNotEmpty) {
            if (seenChapterIds.add(u.chapterId)) {
              chapters.add(
                ChapterSummary(
                  id: u.chapterId,
                  index: detail.chapters.length + chapters.length,
                  title: u.title.isEmpty ? u.chapterId : u.title,
                  chapterKey: u.chapterKey,
                  editionKey: u.editionKey,
                ),
              );
            }
          }
        }
        if (chapters.isNotEmpty) {
          await api.enqueueDownload(detail: detail, chapters: chapters);
          enqueuedTotal += chapters.length;
        }
      }

      if (!mounted) return;
      setState(() {
        _selectedKeys.clear();
        _selecting = false;
        _result = enqueuedTotal > 0
            ? '已入队 $enqueuedTotal 话下载任务'
            : '所选章节已下载或暂不可用';
      });
      if (enqueuedTotal > 0) {
        widget.onDownloadsChanged?.call();
      }
      await widget.onRefresh();
      if (!mounted) return;
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) await _load();
    } catch (_) {
      if (mounted) {
        setState(() => _result = '批量下载未能入队，请重试');
      }
    } finally {
      if (mounted) setState(() => _batchDownloading = false);
    }
  }

  String _formatDayLabel(DateTime dt, DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = DateTime(now.year, now.month, now.day - 1);
    final day = DateTime(dt.year, dt.month, dt.day);
    if (day == today) return '今天';
    if (day == yesterday) return '昨天';
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    if (dt.year == now.year) return '$mm月$dd日';
    return '${dt.year}年$mm月$dd日';
  }

  List<_UpdateTimelineSlot> _buildTimeline(
    List<(ShelfEntry, LibraryUpdate)> rows,
  ) {
    if (rows.isEmpty) return const <_UpdateTimelineSlot>[];
    final now = (widget.nowProvider ?? DateTime.now)();
    final sorted = rows.indexed.toList()
      ..sort((a, b) {
        final cmp = b.$2.$2.addedAtMs.compareTo(a.$2.$2.addedAtMs);
        return cmp != 0 ? cmp : a.$1.compareTo(b.$1);
      });
    final groups = <(String, List<(ShelfEntry, LibraryUpdate)>)>[];
    for (final (_, pair) in sorted) {
      final ms = pair.$2.addedAtMs;
      final label = ms > 0
          ? _formatDayLabel(DateTime.fromMillisecondsSinceEpoch(ms), now)
          : '更早';
      if (groups.isEmpty || groups.last.$1 != label) {
        groups.add((label, <(ShelfEntry, LibraryUpdate)>[pair]));
      } else {
        groups.last.$2.add(pair);
      }
    }
    final slots = <_UpdateTimelineSlot>[];
    for (final (label, items) in groups) {
      slots.add(_UpdateDayHeaderSlot(label: label, count: items.length));
      for (final (entry, update) in items) {
        slots.add(_UpdateItemSlot(entry: entry, update: update));
      }
    }
    return slots;
  }

  bool _matchesStatusFilter(LibraryUpdate u) => switch (_statusFilter) {
    'unread' => u.readState != 'read',
    'undownloaded' => !u.downloaded,
    _ => true,
  };

  @override
  Widget build(BuildContext context) {
    if (!widget.active) return const SliverToBoxAdapter();
    final colors = JoveColors.of(context);
    final byKey = <String, ShelfEntry>{};
    final failedSources = <String, List<ShelfEntry>>{};
    var following = 0;
    var disabled = 0;
    for (final entry in widget.shelf) {
      byKey[entry.bookKey] = entry;
      if (!entry.following) continue;
      following++;
      if (!_eligible(entry)) {
        disabled++;
      } else if (_failures.containsKey(entry.bookKey)) {
        (failedSources[entry.sourceId] ??= []).add(entry);
      }
    }
    // 不再在架的书不可从迟到的检查结果重新打开。关闭追更不抹去过去的更新。
    final baseRows = <(ShelfEntry, LibraryUpdate)>[];
    for (final update in _updates ?? const <LibraryUpdate>[]) {
      final entry = byKey[update.bookKey];
      if (entry == null) continue;
      final keyword = widget.keyword;
      if (keyword.isNotEmpty &&
          !entry.title.toLowerCase().contains(keyword) &&
          !entry.sourceId.toLowerCase().contains(keyword) &&
          !update.title.toLowerCase().contains(keyword)) {
        continue;
      }
      baseRows.add((entry, update));
    }
    final filteredRows = baseRows
        .where((pair) => _matchesStatusFilter(pair.$2))
        .toList();
    final slots = _buildTimeline(filteredRows);
    final ready = widget.summaryState == ShelfSummaryState.ready;
    final busy = _checking || _loading || _batchDownloading;
    final unreadCount = baseRows
        .where((pair) => pair.$2.readState != 'read')
        .length;
    final undownloadedCount = baseRows
        .where((pair) => !pair.$2.downloaded)
        .length;

    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.notifications_active_outlined,
                          size: 17,
                          color: colors.accent,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            switch (widget.summaryState) {
                              ShelfSummaryState.loading => '正在加载完整书架',
                              ShelfSummaryState.failed => '完整书架加载失败',
                              ShelfSummaryState.ready => '已追更 $following 本',
                            },
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.2,
                              color: colors.ink,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (widget.summaryState == ShelfSummaryState.failed)
                      FilledButton.icon(
                        key: const Key('shelf-reload-summary'),
                        onPressed: widget.onRefresh,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 9,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(11),
                          ),
                        ),
                        icon: const Icon(Icons.refresh_rounded, size: 17),
                        label: const Text('重新加载书架'),
                      )
                    else
                      FilledButton.icon(
                        key: const Key('shelf-check-updates'),
                        onPressed: !ready || busy || following == disabled
                            ? null
                            : _check,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 9,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(11),
                          ),
                        ),
                        icon: const Icon(Icons.refresh_rounded, size: 17),
                        label: Text(_checking ? '正在检查' : '检查更新'),
                      ),
                  ],
                ),
                if (busy) ...[
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: const LinearProgressIndicator(minHeight: 3),
                  ),
                ],
                if (ready && following == 0 && baseRows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 18),
                    child: JoveSurfaceCard(
                      color: colors.surfaceContainerLow,
                      radius: 16,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 28,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 48,
                            height: 48,
                            decoration: BoxDecoration(
                              color: colors.accentContainer.withValues(
                                alpha: colors.isDark ? 0.55 : 0.75,
                              ),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Icon(
                              Icons.notifications_none_rounded,
                              size: 24,
                              color: colors.accent,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            '还没有开启追更的漫画',
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.15,
                              color: colors.ink,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '长按书架中的漫画，选择「开启追更」。',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: colors.muted,
                              height: 1.42,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (ready && disabled > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '已跳过 $disabled 本，来源已停用。',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: colors.muted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                if (_result case final result?)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: JoveSurfaceCard(
                      color: colors.surfaceContainerLow,
                      radius: 11,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 6,
                      ),
                      child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              result,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: colors.muted,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                          if (_showForceCheck)
                            TextButton.icon(
                              key: const Key('shelf-force-check-updates'),
                              onPressed: busy || following == disabled
                                  ? null
                                  : () => unawaited(_check(forceAll: true)),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 36),
                                tapTargetSize: MaterialTapTargetSize.padded,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                              ),
                              icon: const Icon(Icons.bolt_rounded, size: 16),
                              label: const Text('强制全查'),
                            ),
                        ],
                      ),
                    ),
                  ),
                for (final group in failedSources.entries)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: JoveSurfaceCard(
                      color: colors.surfaceContainerLow,
                      borderColor: colors.danger.withValues(alpha: 0.28),
                      radius: 12,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: JoveSectionHeader(
                        title: '${group.key} · ${group.value.length} 本检查失败',
                        subtitle: group.value
                            .map((e) => _failures[e.bookKey]!)
                            .toSet()
                            .join('、'),
                        trailing: TextButton(
                          key: Key('shelf-retry-${group.key}'),
                          onPressed: busy
                              ? null
                              : () => _check(retrySource: group.key),
                          child: const Text('重试'),
                        ),
                      ),
                    ),
                  ),
                if (_loadFailed)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: JoveSectionHeader(
                      title: '未能读取本机更新记录',
                      trailing: TextButton(
                        key: const Key('shelf-reload-updates'),
                        onPressed: busy ? null : _load,
                        child: const Text('重试'),
                      ),
                    ),
                  ),
                if (baseRows.isNotEmpty || _selecting) ...[
                  const SizedBox(height: 8),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _UpdatesFilterPill(
                          pillKey: const Key('updates-filter-all'),
                          label: '全部',
                          count: baseRows.length,
                          selected: _statusFilter == 'all',
                          onTap: () => setState(() => _statusFilter = 'all'),
                        ),
                        const SizedBox(width: 6),
                        _UpdatesFilterPill(
                          pillKey: const Key('updates-filter-unread'),
                          label: '未读',
                          count: unreadCount,
                          selected: _statusFilter == 'unread',
                          onTap: () => setState(() => _statusFilter = 'unread'),
                        ),
                        const SizedBox(width: 6),
                        _UpdatesFilterPill(
                          pillKey: const Key('updates-filter-undownloaded'),
                          label: '未下载',
                          count: undownloadedCount,
                          selected: _statusFilter == 'undownloaded',
                          onTap: () =>
                              setState(() => _statusFilter = 'undownloaded'),
                        ),
                        if (widget.api != null) ...[
                          const SizedBox(width: 6),
                          TextButton.icon(
                            key: const Key('updates-toggle-select'),
                            onPressed: busy ? null : _toggleSelectMode,
                            style: TextButton.styleFrom(
                              minimumSize: const Size(48, 44),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              foregroundColor: _selecting
                                  ? colors.accent
                                  : colors.muted,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            icon: Icon(
                              _selecting
                                  ? Icons.close_rounded
                                  : Icons.checklist_rounded,
                              size: 17.5,
                            ),
                            label: Text(_selecting ? '完成' : '多选'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (_selecting) ...[
                  const SizedBox(height: 8),
                  JoveSurfaceCard(
                    color: colors.accentContainer.withValues(
                      alpha: colors.isDark ? 0.28 : 0.42,
                    ),
                    borderColor: colors.accent.withValues(
                      alpha: colors.isDark ? 0.42 : 0.30,
                    ),
                    radius: 12,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Text(
                          '已选 ${_selectedKeys.length} 话',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: colors.ink,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            TextButton(
                              key: const Key('updates-select-all'),
                              onPressed: filteredRows.isEmpty || busy
                                  ? null
                                  : () => _toggleSelectAllVisible(filteredRows),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 44),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                              ),
                              child: Text(
                                filteredRows.isNotEmpty &&
                                        filteredRows.every(
                                          (r) => _selectedKeys.contains(
                                            _selectionKeyOf(r.$2),
                                          ),
                                        )
                                    ? '清空'
                                    : '全选',
                              ),
                            ),
                            FilledButton.tonalIcon(
                              key: const Key('updates-batch-download'),
                              onPressed:
                                  _selectedKeys.isEmpty ||
                                      busy ||
                                      widget.api == null
                                  ? null
                                  : () => unawaited(
                                      _batchDownloadSelected(baseRows),
                                    ),
                              style: FilledButton.styleFrom(
                                minimumSize: const Size(64, 44),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                              ),
                              icon: const Icon(
                                Icons.download_rounded,
                                size: 18,
                              ),
                              label: const Text('一键下载'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
                if (ready &&
                    filteredRows.isEmpty &&
                    !_loadFailed &&
                    !busy &&
                    (following > 0 ||
                        widget.keyword.isNotEmpty ||
                        baseRows.isNotEmpty))
                  Padding(
                    padding: const EdgeInsets.only(top: 24),
                    child: Text(
                      baseRows.isNotEmpty
                          ? '当前筛选条件下没有更新记录'
                          : widget.keyword.isNotEmpty
                          ? '没有匹配的更新'
                          : '暂无更新记录。首次检查只记录现有章节，下次检查才会列出新增话。',
                      style: TextStyle(color: colors.muted),
                    ),
                  ),
                if (slots.isNotEmpty) const SizedBox(height: 4),
              ],
            ),
          ),
          SliverList.builder(
            itemCount: slots.length,
            itemBuilder: (context, index) {
              final slot = slots[index];
              return switch (slot) {
                _UpdateDayHeaderSlot(:final label, :final count) => Padding(
                  padding: EdgeInsets.only(top: index == 0 ? 4 : 14, bottom: 5),
                  child: Row(
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: colors.accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.1,
                            color: colors.ink,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      Text(
                        '$count 话',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: colors.subtle,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                _UpdateItemSlot(:final entry, :final update) => _UpdateTile(
                  entry: entry,
                  update: update,
                  selecting: _selecting,
                  selected: _selectedKeys.contains(_selectionKeyOf(update)),
                  canSelect: widget.api != null,
                  onOpenUpdate: widget.onOpenUpdate,
                  onToggleSelect: () => _toggleRowSelection(update),
                ),
              };
            },
          ),
        ],
      ),
    );
  }
}

class _UpdatesFilterPill extends StatelessWidget {
  const _UpdatesFilterPill({
    required this.pillKey,
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
  });

  final Key pillKey;
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bg = selected ? colors.accentContainer : colors.surfaceContainerLow;
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.36)
        : colors.hairline.withValues(alpha: 0.85);
    final fg = selected ? colors.onAccentContainer : colors.muted;
    return Semantics(
      button: true,
      selected: selected,
      label: '$label $count',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: pillKey,
          borderRadius: BorderRadius.circular(999),
          onTap: () {
            JoveHaptics.play(context, JoveHapticCue.selection);
            onTap();
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 52, minHeight: 44),
            child: Center(
              widthFactor: 1,
              child: AnimatedContainer(
                duration: JoveMotion.duration(
                  context,
                  const Duration(milliseconds: 160),
                ),
                curve: Curves.easeOutCubic,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12.5,
                  vertical: 6.5,
                ),
                decoration: ShapeDecoration(
                  color: bg,
                  shape: StadiumBorder(
                    side: BorderSide(color: border, width: 0.9),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: fg,
                        height: 1.15,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      '$count',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: selected ? colors.accent : colors.subtle,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        height: 1.1,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UpdateTile extends StatelessWidget {
  const _UpdateTile({
    required this.entry,
    required this.update,
    required this.selecting,
    required this.selected,
    required this.canSelect,
    required this.onOpenUpdate,
    required this.onToggleSelect,
  });

  final ShelfEntry entry;
  final LibraryUpdate update;
  final bool selecting;
  final bool selected;
  final bool canSelect;
  final void Function(ShelfEntry entry, String chapterKey)? onOpenUpdate;
  final VoidCallback onToggleSelect;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final open = onOpenUpdate;
    final date = DateTime.fromMillisecondsSinceEpoch(update.addedAtMs);
    final hh = date.hour.toString().padLeft(2, '0');
    final mm = date.minute.toString().padLeft(2, '0');
    final isRead = update.readState == 'read';
    final isInProgress = update.readState == 'inProgress';
    final readLabel = switch (update.readState) {
      'read' => '已读',
      'inProgress' => '在读',
      'unread' => '未读',
      _ => '',
    };
    final canTap = selecting || (open != null && update.chapterKey.isNotEmpty);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected
            ? colors.accentContainer.withValues(
                alpha: colors.isDark ? 0.32 : 0.48,
              )
            : Colors.transparent,
        borderRadius: selected ? BorderRadius.circular(10) : null,
        border: Border(
          bottom: BorderSide(
            color: colors.hairline.withValues(alpha: 0.72),
            width: 0.7,
          ),
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          key: Key('shelf-update-${entry.bookKey}-${update.chapterKey}'),
          contentPadding: EdgeInsets.symmetric(horizontal: selected ? 8 : 2),
          minVerticalPadding: 6,
          leading: selecting
              ? Icon(
                  selected
                      ? Icons.check_circle_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: selected ? colors.accent : colors.muted,
                  size: 21,
                )
              : null,
          title: Row(
            children: [
              if (update.unviewed) ...[
                Container(
                  width: 11,
                  height: 11,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: colors.accent.withValues(alpha: 0.22),
                    shape: BoxShape.circle,
                  ),
                  child: Container(
                    width: 6.5,
                    height: 6.5,
                    decoration: BoxDecoration(
                      color: colors.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 7),
              ],
              Expanded(
                child: Text(
                  entry.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: isRead ? FontWeight.w500 : FontWeight.w700,
                    letterSpacing: -0.1,
                    color: isRead ? colors.muted : colors.ink,
                  ),
                ),
              ),
            ],
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  update.title.isEmpty ? '未命名章节' : update.title,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: isRead
                        ? colors.subtle
                        : (isInProgress ? colors.active : colors.accent),
                    fontWeight: isRead ? FontWeight.w500 : FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '${entry.sourceId} · $hh:$mm',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontSize: 11.5,
                        color: colors.subtle,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (readLabel.isNotEmpty)
                      _UpdateStatusBadge(
                        label: readLabel,
                        backgroundColor: isRead
                            ? colors.surfaceContainerLow
                            : isInProgress
                            ? colors.accent.withValues(
                                alpha: colors.isDark ? 0.16 : 0.11,
                              )
                            : colors.accentContainer,
                        foregroundColor: isRead
                            ? colors.subtle
                            : isInProgress
                            ? colors.accent
                            : colors.onAccentContainer,
                        borderColor: isRead
                            ? colors.hairline
                            : colors.accent.withValues(
                                alpha: isInProgress ? 0.45 : 0.32,
                              ),
                      ),
                    if (update.downloaded)
                      _UpdateStatusBadge(
                        label: '已下载',
                        backgroundColor: colors.okContainer,
                        foregroundColor: colors.ok,
                        borderColor: colors.ok.withValues(alpha: 0.32),
                      ),
                  ],
                ),
              ],
            ),
          ),
          trailing: selecting
              ? null
              : Icon(
                  Icons.chevron_right_rounded,
                  size: 19,
                  color: colors.subtle,
                ),
          enabled: canTap,
          onLongPress: canSelect ? onToggleSelect : null,
          onTap: selecting
              ? onToggleSelect
              : (open == null || update.chapterKey.isEmpty
                    ? null
                    : () => open(entry, update.chapterKey)),
        ),
      ),
    );
  }
}

class _UpdateStatusBadge extends StatelessWidget {
  const _UpdateStatusBadge({
    required this.label,
    required this.backgroundColor,
    required this.foregroundColor,
    this.borderColor,
  });

  final String label;
  final Color backgroundColor;
  final Color foregroundColor;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: ShapeDecoration(
        color: backgroundColor,
        shape: StadiumBorder(
          side: borderColor != null
              ? BorderSide(color: borderColor!, width: 0.75)
              : BorderSide.none,
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: foregroundColor,
          height: 1.2,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}
