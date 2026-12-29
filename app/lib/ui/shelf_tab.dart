import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/settings_writer.dart';
import '../core/theme.dart';
import 'category_manage_sheet.dart';
import 'cover_image.dart';
import 'glass_surface.dart';
import 'image_favorites_page.dart';
import 'shelf_updates.dart';

/// Tab 1：Mihon 书架（多视图/列数/排序 + 自定义分类 + 长按多选批量操作）+ Wenku8 轻弹交互。
class ShelfTab extends StatefulWidget {
  const ShelfTab({
    super.key,
    required this.api,
    required this.shelf,
    required this.history,
    this.readLater = const <ReadLaterEntry>[],
    required this.settings,
    this.loading = false,
    this.summaryState = ShelfSummaryState.ready,
    this.libraryRevision = '',
    this.enforceLibraryRevision = false,
    required this.onRefresh,
    required this.onOpenDetail,
    this.onOpenOfflineDetail,
    required this.onQuickRead,
    required this.onToggleTheme,
    required this.onGoDiscover,
    required this.writer,
    required this.onBatchMoveCategory,
    required this.onBatchRemove,
    this.onBatchFollow,
    this.onOpenUpdate,
    this.onOpenHistory,
    this.onHistoryUpdated,
    this.onOpenImageFavorites,
    this.onOpenLocalBooks,
    this.onMoveReadLaterToShelf,
    this.onRemoveReadLater,
    this.onDownloadsChanged,
    this.nowProvider,
  });

  final CoreApi api;
  final List<ShelfEntry> shelf;
  final List<HistoryEntry> history;
  final List<ReadLaterEntry> readLater;
  final AppSettings settings;
  final bool loading;
  final ShelfSummaryState summaryState;
  final String libraryRevision;
  final bool enforceLibraryRevision;
  final Future<void> Function() onRefresh;
  final void Function(MangaSummary summary) onOpenDetail;
  final void Function(MangaSummary summary)? onOpenOfflineDetail;
  final void Function(ShelfEntry entry) onQuickRead;
  final VoidCallback onToggleTheme;
  final VoidCallback onGoDiscover;
  final SettingsWriter writer;
  final Future<void> Function(List<ShelfEntry> entries, String category)
  onBatchMoveCategory;
  final Future<void> Function(List<String> bookKeys) onBatchRemove;
  final Future<void> Function(List<String> bookKeys, bool enabled)?
  onBatchFollow;
  final void Function(ShelfEntry entry, String chapterKey)? onOpenUpdate;
  final ValueChanged<HistoryEntry>? onOpenHistory;
  final ValueChanged<List<HistoryEntry>>? onHistoryUpdated;
  final VoidCallback? onOpenImageFavorites;
  final VoidCallback? onOpenLocalBooks;
  final Future<void> Function(ReadLaterEntry entry)? onMoveReadLaterToShelf;
  final Future<void> Function(ReadLaterEntry entry)? onRemoveReadLater;
  final VoidCallback? onDownloadsChanged;
  final DateTime Function()? nowProvider;

  @override
  State<ShelfTab> createState() => _ShelfTabState();
}

class _ShelfTabState extends State<ShelfTab> {
  // 'all' | 'updates' | 'offline' | 'history' | 'cat:<name>'
  String _activeFilter = 'all';
  bool _searching = false;
  bool _saving = false;
  bool _clearingHistory = false;
  bool _quickHubCollapsed = false;
  bool _readLaterBusy = false;
  String? _rangeAnchorBookKey;
  List<String>? _categoriesOverride;
  List<HistoryEntry>? _historyOverride;
  List<ReadLaterEntry>? _readLaterOverride;
  final TextEditingController _queryCtrl = TextEditingController();
  final Set<String> _selectedKeys = <String>{};
  late final ValueNotifier<
    ({String revision, bool enforce, List<ShelfEntry> shelf})
  >
  _sheetContextNotifier = ValueNotifier((
    revision: widget.libraryRevision,
    enforce: widget.enforceLibraryRevision,
    shelf: widget.shelf,
  ));

  bool get _selecting => _selectedKeys.isNotEmpty;
  List<String> get _effectiveCategories =>
      _categoriesOverride ?? widget.settings.shelfCategories;
  List<HistoryEntry> get _effectiveHistory =>
      _historyOverride ?? widget.history;
  List<ReadLaterEntry> get _effectiveReadLater =>
      _readLaterOverride ?? widget.readLater;

  @override
  void initState() {
    super.initState();
    widget.writer.addListener(_onWriterChanged);
  }

  void _onWriterChanged() {
    if (!mounted) return;
    final writerCats = widget.writer.value.shelfCategories;
    if (!AppSettings.sameSetting(writerCats, _effectiveCategories)) {
      setState(() {
        _categoriesOverride = writerCats;
        if (_activeFilter.startsWith('cat:')) {
          final cat = _activeFilter.substring(4);
          if (!writerCats.contains(cat)) {
            _activeFilter = 'all';
          }
        }
      });
    }
  }

  @override
  void didUpdateWidget(ShelfTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.libraryRevision != widget.libraryRevision ||
        oldWidget.enforceLibraryRevision != widget.enforceLibraryRevision ||
        oldWidget.shelf != widget.shelf) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _sheetContextNotifier.value = (
          revision: widget.libraryRevision,
          enforce: widget.enforceLibraryRevision,
          shelf: widget.shelf,
        );
      });
    }
    if (oldWidget.writer != widget.writer) {
      oldWidget.writer.removeListener(_onWriterChanged);
      widget.writer.addListener(_onWriterChanged);
    }
    if (!AppSettings.sameSetting(
      oldWidget.settings.shelfCategories,
      widget.settings.shelfCategories,
    )) {
      _categoriesOverride = null;
    }
    if (_activeFilter.startsWith('cat:')) {
      final cat = _activeFilter.substring(4);
      if (!_effectiveCategories.contains(cat)) {
        _activeFilter = 'all';
      }
    }
    if (oldWidget.history != widget.history || oldWidget.api != widget.api) {
      _historyOverride = null;
    }
    if (oldWidget.readLater != widget.readLater ||
        oldWidget.api != widget.api) {
      _readLaterOverride = null;
    }
    if (widget.api.library == null) {
      if (_activeFilter == 'updates') _activeFilter = 'all';
      _clearSelection();
    } else if (_selecting && oldWidget.shelf != widget.shelf) {
      _selectedKeys.retainAll(widget.shelf.map((entry) => entry.bookKey));
      if (_selectedKeys.isEmpty) {
        _rangeAnchorBookKey = null;
      }
    }
  }

  @override
  void dispose() {
    widget.writer.removeListener(_onWriterChanged);
    _sheetContextNotifier.dispose();
    _queryCtrl.dispose();
    super.dispose();
  }

  void _clearSelection() {
    _selectedKeys.clear();
    _rangeAnchorBookKey = null;
  }

  List<ShelfEntry> _filteredAndSortedShelf() {
    final keyword = _queryCtrl.text.trim().toLowerCase();
    Iterable<ShelfEntry> items = widget.shelf;
    if (_activeFilter == 'offline') {
      items = items.where((e) => e.downloadedChapters > 0);
    } else if (_activeFilter.startsWith('cat:')) {
      final cat = _activeFilter.substring(4);
      items = items.where((e) => e.belongsToCategory(cat));
    } else if (_activeFilter == 'history' || _activeFilter == 'updates') {
      return const <ShelfEntry>[];
    }

    if (keyword.isNotEmpty) {
      items = items.where(
        (e) =>
            e.title.toLowerCase().contains(keyword) ||
            e.sourceId.toLowerCase().contains(keyword),
      );
    }

    final list = items.toList();
    switch (widget.settings.shelfSortBy) {
      case 'title':
        list.sort(
          (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
        );
      case 'added':
        list.sort((a, b) => b.addedAtMs.compareTo(a.addedAtMs));
      case 'offline':
        list.sort(
          (a, b) => b.downloadedChapters.compareTo(a.downloadedChapters),
        );
      default:
        list.sort(
          (a, b) => (b.anchor?.updatedAtMs ?? b.addedAtMs).compareTo(
            a.anchor?.updatedAtMs ?? a.addedAtMs,
          ),
        );
    }
    return list;
  }

  void _notice(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _toggleSelect(String bookKey) {
    if (_saving) return;
    if (widget.api.library == null) {
      _notice('当前内核不支持批量操作，请更新应用');
      return;
    }
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() {
      if (_selectedKeys.contains(bookKey)) {
        _selectedKeys.remove(bookKey);
        if (_selectedKeys.isEmpty) {
          _rangeAnchorBookKey = null;
        }
      } else {
        _selectedKeys.add(bookKey);
        _rangeAnchorBookKey = bookKey;
      }
    });
  }

  void _handleLongPressCard(String bookKey, List<ShelfEntry> visibleShelf) {
    if (_saving) return;
    if (widget.api.library == null) {
      _notice('当前内核不支持批量操作，请更新应用');
      return;
    }
    if (_selecting &&
        _rangeAnchorBookKey != null &&
        _rangeAnchorBookKey != bookKey) {
      final anchorIdx = visibleShelf.indexWhere(
        (e) => e.bookKey == _rangeAnchorBookKey,
      );
      final targetIdx = visibleShelf.indexWhere((e) => e.bookKey == bookKey);
      if (anchorIdx >= 0 && targetIdx >= 0) {
        JoveHaptics.play(context, JoveHapticCue.selection);
        final start = math.min(anchorIdx, targetIdx);
        final end = math.max(anchorIdx, targetIdx);
        setState(() {
          for (var i = start; i <= end; i++) {
            _selectedKeys.add(visibleShelf[i].bookKey);
          }
          _rangeAnchorBookKey = bookKey;
        });
        return;
      }
    }
    _toggleSelect(bookKey);
  }

  void _selectAllVisible(List<ShelfEntry> visibleShelf) {
    if (_saving || visibleShelf.isEmpty) return;
    JoveHaptics.play(context, JoveHapticCue.selection);
    final allSelected = visibleShelf.every(
      (item) => _selectedKeys.contains(item.bookKey),
    );
    setState(() {
      if (allSelected) {
        for (final item in visibleShelf) {
          _selectedKeys.remove(item.bookKey);
        }
        if (_selectedKeys.isEmpty) _rangeAnchorBookKey = null;
      } else {
        for (final item in visibleShelf) {
          _selectedKeys.add(item.bookKey);
        }
        _rangeAnchorBookKey = visibleShelf.last.bookKey;
      }
    });
  }

  void _invertVisibleSelection(List<ShelfEntry> visibleShelf) {
    if (_saving || visibleShelf.isEmpty) return;
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() {
      String? lastAdded;
      for (final item in visibleShelf) {
        if (!_selectedKeys.remove(item.bookKey)) {
          _selectedKeys.add(item.bookKey);
          lastAdded = item.bookKey;
        }
      }
      _rangeAnchorBookKey = _selectedKeys.isEmpty
          ? null
          : (lastAdded ?? _selectedKeys.last);
    });
  }

  Future<void> _runBatch(Future<void> Function() submit) async {
    if (_saving || !_selecting || widget.api.library == null) return;
    setState(() => _saving = true);
    try {
      await submit();
      if (mounted) _clearSelection();
    } on LibraryConflict {
      await widget.onRefresh();
      if (mounted) _notice('书架已变更，已刷新请重试');
    } catch (_) {
      if (mounted) _notice('批量操作未能保存，已保留选择，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _selectionToolbar(JoveColors colors, List<ShelfEntry> visibleShelf) {
    final follow = widget.onBatchFollow;
    final smart = widget.api.smartShelf;
    final keys = _selectedKeys.toList();
    final selectedEntries = widget.shelf
        .where((e) => _selectedKeys.contains(e.bookKey))
        .toList();
    final followed = selectedEntries.where((e) => e.following).length;
    final autoDlCount = selectedEntries.where((e) => e.autoDownload).length;
    final allAutoDl =
        selectedEntries.isNotEmpty && autoDlCount == selectedEntries.length;
    final allVisibleSelected =
        visibleShelf.isNotEmpty &&
        visibleShelf.every((e) => _selectedKeys.contains(e.bookKey));

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.isAmoled ? colors.surfaceContainerLow : colors.surface,
        border: Border(bottom: BorderSide(color: colors.hairline, width: 0.85)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: '取消选择',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: _saving ? null : () => setState(_clearSelection),
                    icon: Icon(Icons.close_rounded, color: colors.ink),
                  ),
                  Expanded(
                    child: Text(
                      '已选 ${keys.length} 本',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                        color: colors.ink,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('shelf-batch-move'),
                    tooltip: '移动分类',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: _saving ? null : _openCategoryPickerForSelection,
                    color: colors.accent,
                    icon: const Icon(Icons.drive_file_move_outlined, size: 21),
                  ),
                  IconButton(
                    key: const Key('shelf-batch-remove'),
                    tooltip: '移出书架',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: _saving
                        ? null
                        : () => _runBatch(() => widget.onBatchRemove(keys)),
                    color: colors.danger,
                    icon: const Icon(Icons.delete_outline_rounded, size: 21),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    TextButton(
                      key: const Key('shelf-select-all'),
                      onPressed: _saving || visibleShelf.isEmpty
                          ? null
                          : () => _selectAllVisible(visibleShelf),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 40),
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      child: Text(allVisibleSelected ? '清空' : '全选'),
                    ),
                    TextButton(
                      key: const Key('shelf-select-invert'),
                      onPressed: _saving || visibleShelf.isEmpty
                          ? null
                          : () => _invertVisibleSelection(visibleShelf),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 40),
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      child: const Text('反选'),
                    ),
                    FilledButton.tonalIcon(
                      key: const Key('shelf-batch-categories'),
                      onPressed: _saving
                          ? null
                          : _openCategoryAssignForSelection,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(52, 40),
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(horizontal: 11),
                        backgroundColor: colors.accentContainer,
                        foregroundColor: colors.onAccentContainer,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      icon: const Icon(Icons.label_outline_rounded, size: 16.5),
                      label: const Text('分类'),
                    ),
                    if (smart != null) ...[
                      FilledButton.tonalIcon(
                        key: const Key('shelf-batch-smart-download'),
                        onPressed: _saving
                            ? null
                            : () => unawaited(
                                _openSmartDownloadForSelection(keys),
                              ),
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(56, 40),
                          tapTargetSize: MaterialTapTargetSize.padded,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          backgroundColor: colors.accentContainer,
                          foregroundColor: colors.onAccentContainer,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        icon: const Icon(
                          Icons.download_for_offline_outlined,
                          size: 16.5,
                        ),
                        label: const Text('智能下载'),
                      ),
                      OutlinedButton.icon(
                        key: const Key('shelf-batch-auto-download'),
                        onPressed: _saving
                            ? null
                            : () => _toggleAutoDownloadForSelection(
                                keys,
                                enabled: !allAutoDl,
                              ),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(56, 40),
                          tapTargetSize: MaterialTapTargetSize.padded,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          backgroundColor: allAutoDl
                              ? colors.accentContainer.withValues(
                                  alpha: colors.isDark ? 0.35 : 0.5,
                                )
                              : Colors.transparent,
                          foregroundColor: allAutoDl
                              ? colors.accent
                              : colors.ink,
                          side: BorderSide(
                            color: allAutoDl ? colors.accent : colors.hairline,
                            width: 0.9,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        icon: Icon(
                          Icons.downloading_rounded,
                          size: 16.5,
                          color: allAutoDl ? colors.accent : colors.ink,
                        ),
                        label: Text(allAutoDl ? '关自动下' : '自动下载'),
                      ),
                    ],
                    if (follow != null) ...[
                      FilledButton.tonal(
                        key: const Key('shelf-batch-follow'),
                        onPressed: _saving || followed == keys.length
                            ? null
                            : () => _runBatch(() => follow(keys, true)),
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(56, 40),
                          tapTargetSize: MaterialTapTargetSize.padded,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          backgroundColor: colors.accentContainer,
                          foregroundColor: colors.onAccentContainer,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        child: const Text('开启追更'),
                      ),
                      TextButton(
                        key: const Key('shelf-batch-unfollow'),
                        onPressed: _saving || followed == 0
                            ? null
                            : () => _runBatch(() => follow(keys, false)),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(56, 40),
                          tapTargetSize: MaterialTapTargetSize.padded,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          foregroundColor: colors.muted,
                        ),
                        child: const Text('关闭追更'),
                      ),
                    ],
                  ],
                ),
              ),
              if (_saving) ...[
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: const LinearProgressIndicator(
                    minHeight: 3,
                    semanticsLabel: '正在保存',
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openDisplaySheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.writer,
        builder: (_, _) => SingleChildScrollView(
          child: _ShelfDisplaySheet(
            settings: widget.writer.value,
            onChanged: (changes) => unawaited(widget.writer.save(changes)),
          ),
        ),
      ),
    );
  }

  Future<void> _openCategoryPickerForSelection() async {
    final selectedEntries = widget.shelf
        .where((e) => _selectedKeys.contains(e.bookKey))
        .toList();
    if (selectedEntries.isEmpty) return;
    final colors = JoveColors.of(context);
    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: colors.raised,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
        side: BorderSide(color: colors.hairline, width: 0.8),
      ),
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
          children: [
            Center(
              child: Container(
                width: 34,
                height: 4,
                decoration: BoxDecoration(
                  color: colors.subtle.withValues(alpha: 0.36),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '移动 ${selectedEntries.length} 本漫画到分类',
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.15,
                color: colors.ink,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 10),
            for (final cat in _effectiveCategories)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: ListTile(
                  dense: true,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(11),
                  ),
                  leading: Icon(
                    Icons.label_outline_rounded,
                    size: 19,
                    color: colors.accent,
                  ),
                  title: Text(
                    cat,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: colors.ink,
                    ),
                  ),
                  trailing: Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: colors.subtle,
                  ),
                  onTap: () => Navigator.of(ctx).pop(cat),
                ),
              ),
          ],
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    if (selectedEntries.any(
      (entry) => !_selectedKeys.contains(entry.bookKey),
    )) {
      _notice('书架已变更，请重新选择');
      return;
    }
    await _runBatch(() => widget.onBatchMoveCategory(selectedEntries, chosen));
  }

  Future<void> _openCategoryAssignForSelection() async {
    final selectedEntries = widget.shelf
        .where((e) => _selectedKeys.contains(e.bookKey))
        .toList();
    if (selectedEntries.isEmpty) return;
    final decision = await showModalBottomSheet<CategoryAssignDecision>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => CategoryAssignSheet(
        categories: _effectiveCategories,
        selectedEntries: selectedEntries,
      ),
    );
    if (decision == null || !decision.hasChanges || !mounted) return;
    if (selectedEntries.any(
      (entry) => !_selectedKeys.contains(entry.bookKey),
    )) {
      _notice('书架已变更，请重新选择');
      return;
    }
    final smart = widget.api.smartShelf;
    if (smart != null) {
      final keys = selectedEntries.map((e) => e.bookKey).toList();
      await _runBatch(() async {
        final revision = await resolveLibraryWriteRevision(
          widget.api,
          libraryRevision: widget.libraryRevision,
          enforceLibraryRevision: widget.enforceLibraryRevision,
        );
        await smart.setCategories(
          revision,
          keys,
          addCategories: decision.addCategories,
          removeCategories: decision.removeCategories,
        );
        if (decision.createdCategories.isNotEmpty) {
          final merged = <String>[
            ..._effectiveCategories,
            for (final c in decision.createdCategories)
              if (!_effectiveCategories.contains(c)) c,
          ];
          await syncShelfCategoriesToWriter(widget.api, widget.writer, merged);
          if (mounted) {
            setState(() => _categoriesOverride = merged);
          }
        }
        await widget.onRefresh();
      });
    } else {
      final chosen = decision.addCategories.firstOrNull ?? '默认';
      if (decision.createdCategories.isNotEmpty) {
        final merged = <String>[
          ..._effectiveCategories,
          for (final c in decision.createdCategories)
            if (!_effectiveCategories.contains(c)) c,
        ];
        await widget.writer.save(<String, Object?>{'shelfCategories': merged});
        if (mounted) {
          setState(() => _categoriesOverride = merged);
        }
      }
      await _runBatch(
        () => widget.onBatchMoveCategory(selectedEntries, chosen),
      );
    }
  }

  void _toggleAutoDownloadForSelection(
    List<String> keys, {
    required bool enabled,
  }) {
    final smart = widget.api.smartShelf;
    if (smart == null || keys.isEmpty) return;
    unawaited(
      _runBatch(() async {
        final revision = await resolveLibraryWriteRevision(
          widget.api,
          libraryRevision: widget.libraryRevision,
          enforceLibraryRevision: widget.enforceLibraryRevision,
        );
        await smart.setBookAutoDownload(revision, keys, enabled: enabled);
        await widget.onRefresh();
      }),
    );
  }

  Future<void> _openSmartDownloadForSelection(List<String> keys) async {
    final smart = widget.api.smartShelf;
    if (smart == null || keys.isEmpty || _saving) return;
    final option = await SmartDownloadSheet.show(
      context,
      scopeLabel: '已选 ${keys.length} 本漫画 · 按每本阅读进度计算',
    );
    if (option == null || !mounted) return;
    if (keys.any((k) => !_selectedKeys.contains(k))) {
      _notice('书架已变更，请重新选择');
      return;
    }
    setState(() => _saving = true);
    try {
      final result = await smart.smartEnqueue(
        bookKeys: keys,
        mode: option.mode,
        limit: option.limit,
      );
      if (!mounted) return;
      setState(_clearSelection);
      if (result.enqueuedChapters > 0) {
        widget.onDownloadsChanged?.call();
      }
      _notice(formatSmartEnqueueFeedback(result));
      await widget.onRefresh();
    } catch (_) {
      if (mounted) _notice('智能下载未能入队，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _openCategoryManageSheet() async {
    _sheetContextNotifier.value = (
      revision: widget.libraryRevision,
      enforce: widget.enforceLibraryRevision,
      shelf: widget.shelf,
    );
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) =>
          ValueListenableBuilder<
            ({String revision, bool enforce, List<ShelfEntry> shelf})
          >(
            valueListenable: _sheetContextNotifier,
            builder: (_, ctxState, _) => CategoryManageSheet(
              api: widget.api,
              initialCategories: _effectiveCategories,
              shelf: ctxState.shelf,
              writer: widget.writer,
              libraryRevision: ctxState.revision,
              enforceLibraryRevision: ctxState.enforce,
              onRefresh: widget.onRefresh,
              onCategoryRenamed: (oldName, newName) {
                if (!mounted) return;
                if (_activeFilter == 'cat:$oldName') {
                  setState(() => _activeFilter = 'cat:$newName');
                }
              },
              onCategoriesChanged: (nextCats) {
                if (!mounted) return;
                setState(() {
                  _categoriesOverride = nextCats;
                  if (_activeFilter.startsWith('cat:')) {
                    final cat = _activeFilter.substring(4);
                    if (!nextCats.contains(cat)) {
                      _activeFilter = 'all';
                    }
                  }
                });
              },
            ),
          ),
    );
  }

  Future<void> _promptAddCategory() async {
    final created = await showDialog<String>(
      context: context,
      builder: (_) => const _AddCategoryDialog(),
    );
    if (created == null || created.isEmpty || !mounted) return;
    if (_effectiveCategories.contains(created)) return;
    final smart = widget.api.smartShelf;
    if (smart != null) {
      try {
        final revision = await resolveLibraryWriteRevision(
          widget.api,
          libraryRevision: widget.libraryRevision,
          enforceLibraryRevision: widget.enforceLibraryRevision,
        );
        final updated = await smart.manageCategory(
          revision,
          mode: 'create',
          name: created,
        );
        final nextCats = updated.isNotEmpty
            ? updated
            : <String>[..._effectiveCategories, created];
        await syncShelfCategoriesToWriter(widget.api, widget.writer, nextCats);
        if (mounted) setState(() => _categoriesOverride = nextCats);
        await widget.onRefresh();
      } on LibraryConflict {
        await widget.onRefresh();
        if (mounted) _notice('书架状态已变更，已刷新请重试');
      } catch (_) {
        if (mounted) _notice('新建分类失败，请重试');
      }
      return;
    }
    final nextCats = <String>[..._effectiveCategories, created];
    if (mounted) setState(() => _categoriesOverride = nextCats);
    unawaited(
      widget.writer.save(<String, Object?>{'shelfCategories': nextCats}),
    );
  }

  Future<void> _removeHistoryItem(HistoryEntry entry) async {
    final rel = widget.api.reliability;
    if (rel == null || _clearingHistory) return;
    setState(() => _clearingHistory = true);
    try {
      final next = await rel.clearHistory(
        eventId: entry.eventId,
        bookKey: entry.eventId.isEmpty ? entry.bookKey : '',
      );
      if (!mounted) return;
      setState(() => _historyOverride = next);
      widget.onHistoryUpdated?.call(next);
    } catch (_) {
      if (mounted) _notice('阅读记录未能移除，请重试');
    } finally {
      if (mounted) setState(() => _clearingHistory = false);
    }
  }

  Future<void> _promptClearAllHistory() async {
    final rel = widget.api.reliability;
    if (rel == null || _clearingHistory) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('清空阅读记录'),
        content: const Text('仅清除阅读历史时间线，不会删除各漫画的精确续读位置、已读状态与书签'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('history-confirm-clear-all'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _clearingHistory = true);
    try {
      final next = await rel.clearHistory(all: true);
      if (!mounted) return;
      setState(() => _historyOverride = next);
      widget.onHistoryUpdated?.call(next);
    } catch (_) {
      if (mounted) _notice('阅读记录未能清空，请重试');
    } finally {
      if (mounted) setState(() => _clearingHistory = false);
    }
  }

  String _formatHistoryDayLabel(DateTime dt, DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = DateTime(now.year, now.month, now.day - 1);
    final day = DateTime(dt.year, dt.month, dt.day);
    if (day == today) return '今天';
    if (day == yesterday) return '昨天';
    if (dt.year == now.year) return '${dt.month}月${dt.day}日';
    return '${dt.year}年${dt.month}月${dt.day}日';
  }

  String _formatHistoryTime(HistoryEntry entry) {
    final ms = entry.effectiveReadAtMs;
    if (ms <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  List<_HistoryTimelineSlot> _buildHistoryTimeline(List<HistoryEntry> entries) {
    if (entries.isEmpty) return const <_HistoryTimelineSlot>[];
    final now = (widget.nowProvider ?? DateTime.now)();
    final sorted = entries.indexed.toList()
      ..sort((a, b) {
        final cmp = b.$2.effectiveReadAtMs.compareTo(a.$2.effectiveReadAtMs);
        return cmp != 0 ? cmp : a.$1.compareTo(b.$1);
      });
    final groups = <(String, List<HistoryEntry>)>[];
    for (final (_, entry) in sorted) {
      final ms = entry.effectiveReadAtMs;
      final label = ms > 0
          ? _formatHistoryDayLabel(DateTime.fromMillisecondsSinceEpoch(ms), now)
          : '更早';
      if (groups.isEmpty || groups.last.$1 != label) {
        groups.add((label, <HistoryEntry>[entry]));
      } else {
        groups.last.$2.add(entry);
      }
    }
    final slots = <_HistoryTimelineSlot>[];
    for (final (label, items) in groups) {
      slots.add(_HistoryDayHeaderSlot(label: label, count: items.length));
      for (final item in items) {
        slots.add(
          _HistoryEntrySlot(entry: item, timeLabel: _formatHistoryTime(item)),
        );
      }
    }
    return slots;
  }

  void _openImageFavorites() {
    if (widget.onOpenImageFavorites != null) {
      widget.onOpenImageFavorites!();
      return;
    }
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => ImageFavoritesPage(api: widget.api),
        ),
      ),
    );
  }

  Future<void> _handleMoveReadLater(ReadLaterEntry entry) async {
    if (_readLaterBusy) return;
    setState(() => _readLaterBusy = true);
    try {
      if (widget.onMoveReadLaterToShelf != null) {
        await widget.onMoveReadLaterToShelf!(entry);
      } else if (widget.api.discoverFav != null) {
        final next = await widget.api.discoverFav!.moveReadLaterToShelf([
          entry.bookKey,
        ]);
        if (mounted) setState(() => _readLaterOverride = next);
        await widget.onRefresh();
      }
    } catch (_) {
      if (mounted) _notice('转入书架失败，请重试');
    } finally {
      if (mounted) setState(() => _readLaterBusy = false);
    }
  }

  Future<void> _handleRemoveReadLater(ReadLaterEntry entry) async {
    if (_readLaterBusy) return;
    setState(() => _readLaterBusy = true);
    try {
      if (widget.onRemoveReadLater != null) {
        await widget.onRemoveReadLater!(entry);
      } else if (widget.api.discoverFav != null) {
        final next = await widget.api.discoverFav!.removeReadLater([
          entry.bookKey,
        ]);
        if (mounted) setState(() => _readLaterOverride = next);
      }
    } catch (_) {
      if (mounted) _notice('移除稍后阅读失败，请重试');
    } finally {
      if (mounted) setState(() => _readLaterBusy = false);
    }
  }

  List<({ShelfEntry target, ReadingAnchor anchor})> _buildContinueReading(
    List<HistoryEntry> entries,
  ) {
    if (entries.isEmpty) return const [];
    final sorted = entries.indexed.toList()
      ..sort((a, b) {
        final cmp = b.$2.effectiveReadAtMs.compareTo(a.$2.effectiveReadAtMs);
        return cmp != 0 ? cmp : a.$1.compareTo(b.$1);
      });
    final shelfByKey = <String, ShelfEntry>{
      for (final s in widget.shelf) s.bookKey: s,
    };
    final seen = <String>{};
    final result = <({ShelfEntry target, ReadingAnchor anchor})>[];
    for (final (_, h) in sorted) {
      if (h.bookKey.isEmpty || !seen.add(h.bookKey)) continue;
      final inShelf = shelfByKey[h.bookKey];
      final effectiveAnchor = inShelf?.anchor ?? h.anchor;
      final target = inShelf != null
          ? (inShelf.anchor != null
                ? inShelf
                : ShelfEntry(
                    bookKey: inShelf.bookKey,
                    sourceId: inShelf.sourceId,
                    bookId: inShelf.bookId,
                    title: inShelf.title,
                    coverUrl: inShelf.coverUrl,
                    altCoverUrl: inShelf.altCoverUrl,
                    authors: inShelf.authors,
                    tags: inShelf.tags,
                    defaultMode: inShelf.defaultMode,
                    category: inShelf.category,
                    addedAtMs: inShelf.addedAtMs,
                    downloadedChapters: inShelf.downloadedChapters,
                    following: inShelf.following,
                    unreadCount: inShelf.unreadCount,
                    newlyAddedCount: inShelf.newlyAddedCount,
                    anchor: effectiveAnchor,
                  ))
          : ShelfEntry(
              bookKey: h.bookKey,
              sourceId: h.sourceId,
              bookId: h.bookId,
              title: h.title,
              coverUrl: h.coverUrl,
              altCoverUrl: h.altCoverUrl,
              defaultMode: h.defaultMode,
              anchor: effectiveAnchor,
            );
      result.add((target: target, anchor: effectiveAnchor));
      if (result.length >= 3) break;
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bottomClearance = MediaQuery.paddingOf(context).bottom + 98;
    final keyword = _queryCtrl.text.trim().toLowerCase();
    final filteredShelf = _filteredAndSortedShelf();
    final allHistory = _effectiveHistory;
    final effectiveReadLater = _effectiveReadLater;
    final continueReading = _buildContinueReading(allHistory);
    final updatedItems = widget.shelf
        .where((e) => e.newlyAddedCount > 0)
        .take(5)
        .toList();
    final showQuickHub =
        !widget.loading &&
        widget.settings.showShelfQuickBar &&
        _activeFilter == 'all' &&
        !_selecting &&
        keyword.isEmpty &&
        (continueReading.isNotEmpty ||
            effectiveReadLater.isNotEmpty ||
            updatedItems.isNotEmpty);
    final filteredHistory = keyword.isEmpty
        ? allHistory
        : allHistory
              .where(
                (h) =>
                    h.title.toLowerCase().contains(keyword) ||
                    h.sourceId.toLowerCase().contains(keyword) ||
                    h.anchor.chapterTitle.toLowerCase().contains(keyword),
              )
              .toList();

    final library = widget.api.library;
    final showUpdates = _activeFilter == 'updates' && !widget.loading;
    final viewMode = widget.settings.shelfViewMode;
    // 给未读和离线标记留足一行；两列也放不下时改用列表，不改写列数偏好。
    final width =
        MediaQuery.sizeOf(context).width -
        MediaQuery.paddingOf(context).horizontal;
    final tileWidth = MediaQuery.textScalerOf(context).scale(10.5) * 8;
    final fit = ((width - 24 + 10) / (tileWidth + 10)).floor();
    final columns = fit.clamp(1, widget.settings.shelfColumns.clamp(2, 4));

    return SafeArea(
      bottom: false,
      child: RefreshIndicator(
        onRefresh: widget.onRefresh,
        color: colors.accent,
        backgroundColor: colors.surface,
        child: CustomScrollView(
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          slivers: [
            if (_selecting)
              PinnedHeaderSliver(
                child: _selectionToolbar(colors, filteredShelf),
              )
            else
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(top: 6, bottom: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LayoutBuilder(
                        builder: (context, bounds) {
                          final brandTitle = Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    'JoveComic',
                                    maxLines: 1,
                                    style: TextStyle(
                                      fontSize: 21.5,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.5,
                                      color: colors.ink,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7.5,
                                      vertical: 2,
                                    ),
                                    decoration: ShapeDecoration(
                                      color: colors.isAmoled
                                          ? colors.surfaceContainerHigh
                                          : colors.surfaceContainer,
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: colors.hairline.withValues(
                                            alpha: 0.85,
                                          ),
                                          width: 0.8,
                                        ),
                                      ),
                                    ),
                                    child: Text(
                                      '${widget.shelf.length}',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: colors.muted,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                          final toolButtons = <Widget>[
                            if (widget.onOpenLocalBooks != null)
                              JoveGlassIconButton(
                                buttonKey: const Key('shelf-open-local-books'),
                                minimal: true,
                                size: 36,
                                minHitSize: 44,
                                iconSize: 19.5,
                                icon: Icons.folder_open_rounded,
                                label: '本地漫画',
                                onPressed: widget.onOpenLocalBooks,
                              ),
                            if (widget.api.readerPro != null)
                              JoveGlassIconButton(
                                buttonKey: const Key(
                                  'shelf-open-image-favorites',
                                ),
                                minimal: true,
                                size: 36,
                                minHitSize: 44,
                                iconSize: 19,
                                icon: Icons.collections_bookmark_outlined,
                                label: '图片收藏夹',
                                onPressed: _openImageFavorites,
                              ),
                            JoveGlassIconButton(
                              minimal: true,
                              size: 36,
                              minHitSize: 44,
                              iconSize: 19.5,
                              icon: Icons.search_rounded,
                              label: '筛选书架',
                              onPressed: () =>
                                  setState(() => _searching = true),
                            ),
                            JoveGlassIconButton(
                              buttonKey: const Key('shelf-display-options'),
                              minimal: true,
                              size: 36,
                              minHitSize: 44,
                              iconSize: 19.5,
                              icon: Icons.tune_rounded,
                              label: '显示与排序',
                              onPressed: () => unawaited(_openDisplaySheet()),
                            ),
                          ];
                          final themeToggleButton = JoveGlassIconButton(
                            buttonKey: const Key('shelf-theme-toggle'),
                            minimal: true,
                            size: 36,
                            minHitSize: 44,
                            iconSize: 19,
                            icon: colors.isDark
                                ? Icons.light_mode_outlined
                                : Icons.dark_mode_outlined,
                            label: colors.isDark ? '切换浅色主题' : '切换深色主题',
                            onPressed: widget.onToggleTheme,
                          );
                          final stackHeader =
                              !_searching &&
                              (toolButtons.length + 1) * 44.0 + 102.0 >
                                  bounds.maxWidth;

                          return Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 6, 0),
                            child: stackHeader
                                ? Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(child: brandTitle),
                                          themeToggleButton,
                                        ],
                                      ),
                                      Align(
                                        alignment: Alignment.centerRight,
                                        child: Wrap(
                                          alignment: WrapAlignment.end,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: toolButtons,
                                        ),
                                      ),
                                    ],
                                  )
                                : Row(
                                    children: [
                                      if (_searching)
                                        Expanded(
                                          child: Container(
                                            constraints: const BoxConstraints(
                                              minHeight: 44,
                                            ),
                                            padding: const EdgeInsets.only(
                                              left: 12,
                                            ),
                                            decoration: ShapeDecoration(
                                              color: colors.surfaceContainerLow,
                                              shape: StadiumBorder(
                                                side: BorderSide(
                                                  color: colors.accent
                                                      .withValues(
                                                        alpha: colors.isDark
                                                            ? 0.48
                                                            : 0.36,
                                                      ),
                                                  width: 1.0,
                                                ),
                                              ),
                                            ),
                                            child: Row(
                                              children: [
                                                Icon(
                                                  Icons.search_rounded,
                                                  size: 18,
                                                  color: colors.accent,
                                                ),
                                                const SizedBox(width: 8),
                                                Expanded(
                                                  child: TextField(
                                                    controller: _queryCtrl,
                                                    autofocus: true,
                                                    onChanged: (_) =>
                                                        setState(() {}),
                                                    style: TextStyle(
                                                      fontSize: 14,
                                                      color: colors.ink,
                                                    ),
                                                    decoration: InputDecoration(
                                                      filled: false,
                                                      border: InputBorder.none,
                                                      enabledBorder:
                                                          InputBorder.none,
                                                      focusedBorder:
                                                          InputBorder.none,
                                                      contentPadding:
                                                          const EdgeInsets.symmetric(
                                                            vertical: 9,
                                                          ),
                                                      isDense: true,
                                                      hintText: showUpdates
                                                          ? '筛选书名、来源或章节…'
                                                          : '筛选书架或历史…',
                                                      hintStyle: TextStyle(
                                                        fontSize: 13.5,
                                                        color: colors.subtle,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                Semantics(
                                                  button: true,
                                                  label: '关闭搜索',
                                                  child: Tooltip(
                                                    message: '关闭搜索',
                                                    excludeFromSemantics: true,
                                                    child: Material(
                                                      type: MaterialType
                                                          .transparency,
                                                      child: InkWell(
                                                        customBorder:
                                                            const CircleBorder(),
                                                        onTap: () {
                                                          _queryCtrl.clear();
                                                          setState(
                                                            () => _searching =
                                                                false,
                                                          );
                                                        },
                                                        child: ConstrainedBox(
                                                          constraints:
                                                              const BoxConstraints(
                                                                minWidth: 44,
                                                                minHeight: 44,
                                                              ),
                                                          child: Icon(
                                                            Icons.close_rounded,
                                                            size: 17.5,
                                                            color: colors.muted,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        )
                                      else ...[
                                        Expanded(child: brandTitle),
                                        ...toolButtons,
                                      ],
                                      themeToggleButton,
                                    ],
                                  ),
                          );
                        },
                      ),
                      const SizedBox(height: 4),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Row(
                          children: [
                            _ShelfFilterChip(
                              key: const Key('shelf-filter-all'),
                              label: '全部书架',
                              count: widget.shelf.length,
                              selected: _activeFilter == 'all',
                              onTap: () =>
                                  setState(() => _activeFilter = 'all'),
                            ),
                            if (library != null) ...[
                              const SizedBox(width: 6),
                              _ShelfFilterChip(
                                key: const Key('shelf-filter-updates'),
                                label: '更新',
                                count: widget.shelf.fold<int>(
                                  0,
                                  (n, e) =>
                                      n +
                                      (widget.api.smartShelf != null
                                          ? e.unviewedAddedCount
                                          : e.newlyAddedCount),
                                ),
                                selected: _activeFilter == 'updates',
                                onTap: () =>
                                    setState(() => _activeFilter = 'updates'),
                              ),
                            ],
                            const SizedBox(width: 6),
                            _ShelfFilterChip(
                              key: const Key('shelf-filter-offline'),
                              label: '离线可读',
                              count: widget.shelf
                                  .where((e) => e.downloadedChapters > 0)
                                  .length,
                              selected: _activeFilter == 'offline',
                              onTap: () =>
                                  setState(() => _activeFilter = 'offline'),
                            ),
                            const SizedBox(width: 6),
                            _ShelfFilterChip(
                              key: const Key('shelf-filter-history'),
                              label: '最近阅读',
                              count: allHistory.length,
                              selected: _activeFilter == 'history',
                              onTap: () =>
                                  setState(() => _activeFilter = 'history'),
                            ),
                            for (final cat in _effectiveCategories.where(
                              (c) => c != '默认',
                            )) ...[
                              const SizedBox(width: 6),
                              _ShelfFilterChip(
                                key: Key('shelf-filter-cat-$cat'),
                                label: cat,
                                count: widget.shelf
                                    .where((e) => e.belongsToCategory(cat))
                                    .length,
                                selected: _activeFilter == 'cat:$cat',
                                onTap: () =>
                                    setState(() => _activeFilter = 'cat:$cat'),
                              ),
                            ],
                            const SizedBox(width: 4),
                            Semantics(
                              button: true,
                              label: '快捷新建分类',
                              child: InkWell(
                                key: const Key('shelf-quick-add-category'),
                                customBorder: const CircleBorder(),
                                onTap: () => unawaited(_promptAddCategory()),
                                child: SizedBox(
                                  width: 44,
                                  height: 44,
                                  child: Center(
                                    child: Container(
                                      width: 31,
                                      height: 31,
                                      decoration: BoxDecoration(
                                        color: colors.surfaceContainerLow,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: colors.hairline.withValues(
                                            alpha: 0.85,
                                          ),
                                          width: 0.85,
                                        ),
                                      ),
                                      child: Icon(
                                        Icons.add_rounded,
                                        size: 16.5,
                                        color: colors.muted,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Semantics(
                              button: true,
                              label: '管理分类',
                              child: InkWell(
                                key: const Key('shelf-manage-categories'),
                                customBorder: const CircleBorder(),
                                onTap: () =>
                                    unawaited(_openCategoryManageSheet()),
                                child: SizedBox(
                                  width: 44,
                                  height: 44,
                                  child: Center(
                                    child: Container(
                                      width: 31,
                                      height: 31,
                                      decoration: BoxDecoration(
                                        color: colors.surfaceContainerLow,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: colors.hairline.withValues(
                                            alpha: 0.85,
                                          ),
                                          width: 0.85,
                                        ),
                                      ),
                                      child: Icon(
                                        Icons.folder_copy_outlined,
                                        size: 15.5,
                                        color: colors.muted,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (library != null)
              ShelfUpdates(
                key: ObjectKey(library),
                library: library,
                api: widget.api,
                settings: widget.settings,
                nowProvider: widget.nowProvider,
                active: showUpdates,
                shelf: widget.shelf,
                summaryState: widget.summaryState,
                disabledSources: widget.settings.disabledSources,
                keyword: keyword,
                onRefresh: widget.onRefresh,
                onOpenUpdate: widget.onOpenUpdate,
                onDownloadsChanged: widget.onDownloadsChanged,
              ),
            if (showQuickHub)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: _ShelfQuickHub(
                    api: widget.api,
                    collapsed: _quickHubCollapsed,
                    busy: _readLaterBusy,
                    continueItems: continueReading,
                    readLaterItems: effectiveReadLater,
                    updatedItems: updatedItems,
                    onToggleCollapsed: () => setState(
                      () => _quickHubCollapsed = !_quickHubCollapsed,
                    ),
                    onQuickRead: widget.onQuickRead,
                    onOpenDetail: widget.onOpenDetail,
                    onOpenUpdatesTab: () =>
                        setState(() => _activeFilter = 'updates'),
                    onMoveReadLaterToShelf: (entry) =>
                        unawaited(_handleMoveReadLater(entry)),
                    onRemoveReadLater: (entry) =>
                        unawaited(_handleRemoveReadLater(entry)),
                  ),
                ),
              ),
            if (widget.loading)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: CircularProgressIndicator()),
              )
            else if (showUpdates)
              SliverToBoxAdapter(child: SizedBox(height: bottomClearance))
            else if (_activeFilter == 'history')
              if (filteredHistory.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: _EmptyShelfPrompt(
                    icon: Icons.history_rounded,
                    title: '暂无阅读记录',
                    subtitle: '打开任意漫画阅读后，会自动记录精确页码与图内位置',
                    actionLabel: '去发现逛逛',
                    onAction: widget.onGoDiscover,
                  ),
                )
              else ...[
                if (widget.api.reliability != null)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          Text(
                            '按本地阅读日期分组 · 共 ${filteredHistory.length} 条',
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.muted,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          TextButton.icon(
                            key: const Key('history-clear-all'),
                            onPressed: _clearingHistory
                                ? null
                                : () => unawaited(_promptClearAllHistory()),
                            icon: Icon(
                              Icons.delete_sweep_outlined,
                              size: 17,
                              color: colors.danger,
                            ),
                            label: Text(
                              '清空记录',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: colors.danger,
                              ),
                            ),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                Builder(
                  builder: (context) {
                    final slots = _buildHistoryTimeline(filteredHistory);
                    final canMutate = widget.api.reliability != null;
                    return SliverPadding(
                      padding: EdgeInsets.fromLTRB(16, 2, 16, bottomClearance),
                      sliver: SliverList.builder(
                        itemCount: slots.length,
                        itemBuilder: (context, index) {
                          final slot = slots[index];
                          return switch (slot) {
                            _HistoryDayHeaderSlot(:final label, :final count) =>
                              Padding(
                                padding: EdgeInsets.only(
                                  top: index == 0 ? 4 : 14,
                                  bottom: 8,
                                ),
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
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '$count 条',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: colors.subtle,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            _HistoryEntrySlot(:final entry, :final timeLabel) =>
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: _HistoryRow(
                                  api: widget.api,
                                  entry: entry,
                                  timeLabel: timeLabel,
                                  onRemove: canMutate
                                      ? () =>
                                            unawaited(_removeHistoryItem(entry))
                                      : null,
                                  onTap: () {
                                    if (widget.onOpenHistory != null) {
                                      widget.onOpenHistory!(entry);
                                      return;
                                    }
                                    widget.onQuickRead(
                                      ShelfEntry(
                                        anchor: entry.anchor,
                                        sourceId: entry.sourceId,
                                        bookId: entry.bookId,
                                        bookKey: entry.bookKey,
                                        title: entry.title,
                                        coverUrl: entry.coverUrl,
                                        altCoverUrl: entry.altCoverUrl,
                                        defaultMode: entry.defaultMode,
                                      ),
                                    );
                                  },
                                ),
                              ),
                          };
                        },
                      ),
                    );
                  },
                ),
              ]
            else if (filteredShelf.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _EmptyShelfPrompt(
                  icon: _activeFilter == 'offline'
                      ? Icons.offline_pin_outlined
                      : Icons.collections_bookmark_outlined,
                  title: _activeFilter == 'offline' ? '还没有已离线漫画' : '当前分类暂无漫画',
                  subtitle: _activeFilter == 'offline'
                      ? '在漫画详情页点击下载按钮缓存章节，断网也能流畅阅读'
                      : '去「发现」浏览六大漫画源与 JM 游客库，收藏后可长按书封分类管理',
                  actionLabel: '前往发现',
                  onAction: widget.onGoDiscover,
                ),
              )
            else if (viewMode == 'list' || columns == 1)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(14, 4, 14, bottomClearance),
                sliver: SliverList.separated(
                  itemCount: filteredShelf.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final item = filteredShelf[index];
                    final selected = _selectedKeys.contains(item.bookKey);
                    return _ShelfListRow(
                      api: widget.api,
                      entry: item,
                      selected: selected,
                      onTap: () => _selecting
                          ? _toggleSelect(item.bookKey)
                          : _openEntry(item),
                      onLongPress: () =>
                          _handleLongPressCard(item.bookKey, filteredShelf),
                      onQuickRead: _selecting
                          ? null
                          : () => widget.onQuickRead(item),
                    );
                  },
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.fromLTRB(12, 4, 12, bottomClearance),
                sliver: SliverGrid(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    childAspectRatio: viewMode == 'comfortable' ? 0.56 : 0.67,
                  ),
                  delegate: SliverChildBuilderDelegate((context, index) {
                    final item = filteredShelf[index];
                    final selected = _selectedKeys.contains(item.bookKey);
                    return _ShelfGridCard(
                      api: widget.api,
                      entry: item,
                      comfortable: viewMode == 'comfortable',
                      selected: selected,
                      onTap: () => _selecting
                          ? _toggleSelect(item.bookKey)
                          : _openEntry(item),
                      onLongPress: () =>
                          _handleLongPressCard(item.bookKey, filteredShelf),
                      onQuickRead: _selecting
                          ? null
                          : () => widget.onQuickRead(item),
                    );
                  }, childCount: filteredShelf.length),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _openEntry(ShelfEntry item) {
    if (_activeFilter == 'offline' && widget.onOpenOfflineDetail != null) {
      widget.onOpenOfflineDetail!(item.summary);
      return;
    }
    widget.onOpenDetail(item.summary);
  }
}

class _ShelfDisplaySheet extends StatelessWidget {
  const _ShelfDisplaySheet({required this.settings, required this.onChanged});

  final AppSettings settings;
  final ValueChanged<Map<String, Object?>> onChanged;

  void _update(AppSettings next) => onChanged(settings.changesTo(next));

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    return Container(
      decoration: BoxDecoration(
        color: sheetBg,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
        border: Border(top: BorderSide(color: colors.hairline, width: 0.85)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 34,
                  height: 4,
                  decoration: BoxDecoration(
                    color: colors.subtle.withValues(alpha: 0.36),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                '书架显示与排序',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                  color: colors.ink,
                ),
              ),
              const SizedBox(height: 14),
              Text(
                '视图样式',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: colors.muted,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final (id, label) in const <(String, String)>[
                    ('compact', '紧凑封面'),
                    ('comfortable', '舒适网格'),
                    ('list', '详细列表'),
                  ])
                    ChoiceChip(
                      showCheckmark: false,
                      shape: const StadiumBorder(),
                      label: Text(label),
                      selected: settings.shelfViewMode == id,
                      onSelected: (_) =>
                          _update(settings.copyWith(shelfViewMode: id)),
                    ),
                ],
              ),
              if (settings.shelfViewMode != 'list') ...[
                const SizedBox(height: 14),
                Text(
                  '每行列数',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: colors.muted,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final n in const <int>[2, 3, 4])
                      ChoiceChip(
                        showCheckmark: false,
                        shape: const StadiumBorder(),
                        label: Text(
                          '$n 列',
                          style: const TextStyle(
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                        selected: settings.shelfColumns == n,
                        onSelected: (_) =>
                            _update(settings.copyWith(shelfColumns: n)),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              Text(
                '排序方式',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: colors.muted,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final (id, label) in const <(String, String)>[
                    ('recent', '最近阅读'),
                    ('added', '加入时间'),
                    ('title', '书名'),
                    ('offline', '离线话数'),
                  ])
                    ChoiceChip(
                      showCheckmark: false,
                      shape: const StadiumBorder(),
                      label: Text(label),
                      selected: settings.shelfSortBy == id,
                      onSelected: (_) =>
                          _update(settings.copyWith(shelfSortBy: id)),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              JoveSurfaceCard(
                color: colors.surfaceContainerLow,
                radius: 12,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '显示书架顶部速览栏',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: colors.ink,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '展示继续阅读与稍后阅读折叠区，隐藏不会删除记录',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: colors.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Switch(
                      key: const Key('shelf-display-quick-bar-switch'),
                      value: settings.showShelfQuickBar,
                      onChanged: (val) =>
                          _update(settings.copyWith(showShelfQuickBar: val)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShelfFilterChip extends StatelessWidget {
  const _ShelfFilterChip({
    super.key,
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.36)
        : colors.hairline.withValues(alpha: 0.85);
    return Semantics(
      button: true,
      selected: selected,
      excludeSemantics: true,
      label: count > 0 ? '$label $count' : label,
      child: JoveSpringTap(
        onTap: onTap,
        pressedScale: 0.96,
        haptic: JoveHapticCue.selection,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          child: Center(
            widthFactor: 1,
            child: AnimatedContainer(
              duration: JoveMotion.duration(context, JoveMotion.contact),
              padding: const EdgeInsets.symmetric(
                horizontal: 11.5,
                vertical: 6,
              ),
              decoration: ShapeDecoration(
                color: selected
                    ? colors.accentContainer
                    : colors.surfaceContainerLow,
                shape: StadiumBorder(
                  side: BorderSide(color: border, width: 0.85),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? colors.onAccentContainer : colors.muted,
                      height: 1.15,
                    ),
                  ),
                  if (count > 0) ...[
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
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 追更是用户选择，未读数只取目录统计；两者都不从分类或更新记录推断。
class _ShelfReadingStatus extends StatelessWidget {
  const _ShelfReadingStatus(this.entry, {this.onPoster = false});

  final ShelfEntry entry;
  final bool onPoster;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final unread = entry.unreadCount;
    final hasPositiveUnread = unread != null && unread > 0;

    if (onPoster) {
      const inkBg = Color(0xC207090E);
      final border = hasPositiveUnread
          ? JovePalette.darkActive.withValues(alpha: 0.29)
          : JovePalette.darkInk.withValues(alpha: 0.16);
      final textFg = hasPositiveUnread
          ? JovePalette.darkActive
          : JovePalette.darkInk.withValues(alpha: 0.84);
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
        decoration: ShapeDecoration(
          color: inkBg,
          shape: StadiumBorder(side: BorderSide(color: border, width: 0.7)),
        ),
        child: Wrap(
          spacing: 3.5,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (entry.following)
              Icon(
                Icons.notifications_active_rounded,
                key: Key('shelf-following-${entry.bookKey}'),
                semanticLabel: '已开启追更',
                size: 11.5,
                color: JovePalette.darkActive,
              ),
            if (entry.autoDownload)
              Icon(
                Icons.downloading_rounded,
                key: Key('shelf-auto-dl-${entry.bookKey}'),
                semanticLabel: '已开启追更自动下载',
                size: 11.5,
                color: JovePalette.darkActive,
              ),
            if (!entry.following && !entry.autoDownload && hasPositiveUnread)
              Container(
                width: 5,
                height: 5,
                decoration: const BoxDecoration(
                  color: JovePalette.darkActive,
                  shape: BoxShape.circle,
                ),
              ),
            if (unread case final count?)
              Text(
                '未读 $count 话',
                style: TextStyle(
                  fontSize: 9.5,
                  height: 1.15,
                  fontWeight: FontWeight.w600,
                  color: textFg,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: ShapeDecoration(
        color: colors.accentContainer.withValues(
          alpha: colors.isDark ? 0.65 : 0.82,
        ),
        shape: StadiumBorder(
          side: BorderSide(
            color: colors.accent.withValues(alpha: colors.isDark ? 0.35 : 0.24),
            width: 0.75,
          ),
        ),
      ),
      child: Wrap(
        spacing: 3.5,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (entry.following)
            Icon(
              Icons.notifications_active_rounded,
              key: Key('shelf-following-${entry.bookKey}'),
              semanticLabel: '已开启追更',
              size: 13,
              color: colors.onAccentContainer,
            ),
          if (entry.autoDownload)
            Icon(
              Icons.downloading_rounded,
              key: Key('shelf-auto-dl-${entry.bookKey}'),
              semanticLabel: '已开启追更自动下载',
              size: 13,
              color: colors.onAccentContainer,
            ),
          if (unread case final count?)
            Text(
              '未读 $count 话',
              style: colors.badgeStyle(color: colors.onAccentContainer),
            ),
        ],
      ),
    );
  }
}

class _ShelfGridCard extends StatelessWidget {
  const _ShelfGridCard({
    required this.api,
    required this.entry,
    required this.comfortable,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onQuickRead,
  });

  final CoreApi api;
  final ShelfEntry entry;
  final bool comfortable;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback? onQuickRead;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    const cardRadius = 12.0;
    final cover = ClipRRect(
      borderRadius: BorderRadius.circular(cardRadius),
      child: Stack(
        fit: StackFit.expand,
        children: [
          JoveCoverImage(
            localOnly: true,
            api: api,
            sourceId: entry.sourceId,
            bookId: entry.bookId,
            coverUrl: entry.coverUrl,
            altCoverUrl: entry.altCoverUrl,
            title: entry.title,
            radius: cardRadius,
            showShadow: false,
            showBorder: !selected,
            heroTag: 'shelf-cover-${entry.bookKey}',
          ),
          if (selected)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0x4D050608),
                    borderRadius: BorderRadius.circular(cardRadius),
                    border: Border.all(color: colors.accent, width: 1.8),
                  ),
                ),
              ),
            ),
          if (selected)
            Positioned(
              right: 6,
              top: 6,
              child: Container(
                width: 21,
                height: 21,
                decoration: BoxDecoration(
                  color: colors.accent,
                  shape: BoxShape.circle,
                  boxShadow: const <BoxShadow>[
                    BoxShadow(
                      color: Color(0x4D000000),
                      blurRadius: 4,
                      offset: Offset(0, 1),
                    ),
                  ],
                ),
                child: Icon(
                  Icons.check_rounded,
                  size: 14,
                  color: colors.onAccent,
                ),
              ),
            ),
          Positioned(
            left: 6,
            top: 6,
            right: selected ? 30 : 6,
            child: Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                if (entry.following ||
                    entry.autoDownload ||
                    entry.unreadCount != null)
                  _ShelfReadingStatus(entry, onPoster: true),
                if (entry.downloadedChapters > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2.5,
                    ),
                    decoration: ShapeDecoration(
                      color: const Color(0xC207090E),
                      shape: StadiumBorder(
                        side: BorderSide(
                          color: JovePalette.darkTertiary.withValues(
                            alpha: 0.24,
                          ),
                          width: 0.7,
                        ),
                      ),
                    ),
                    child: Text(
                      '离线 ${entry.downloadedChapters} 话',
                      style: const TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: JovePalette.darkTertiary,
                        height: 1.15,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5.5,
                    vertical: 2,
                  ),
                  decoration: ShapeDecoration(
                    color: const Color(0xC407090E),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: JovePalette.darkInk.withValues(alpha: 0.14),
                        width: 0.65,
                      ),
                    ),
                  ),
                  child: Text(
                    entry.sourceId,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 8.8,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.1,
                      color: JovePalette.darkInk,
                      height: 1.15,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (!comfortable)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: EdgeInsets.fromLTRB(
                  9,
                  32,
                  onQuickRead != null ? 0 : 9,
                  onQuickRead != null ? 0 : 8,
                ),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: <double>[0.0, 0.52, 1.0],
                    colors: <Color>[
                      Color(0x00000000),
                      Color(0x99050608),
                      Color(0xEB050608),
                    ],
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(
                          bottom: onQuickRead != null ? 8 : 0,
                        ),
                        child: Text(
                          entry.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.15,
                            color: JovePalette.darkInk,
                            height: 1.24,
                            shadows: <Shadow>[
                              Shadow(
                                color: Color(0xB3000000),
                                blurRadius: 5,
                                offset: Offset(0, 1),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (onQuickRead case final read?) ...[
                      const SizedBox(width: 2),
                      _QuickPlayButton(
                        buttonKey: Key('shelf-resume-${entry.bookKey}'),
                        onPoster: true,
                        onTap: read,
                      ),
                    ],
                  ],
                ),
              ),
            )
          else if (onQuickRead case final read?)
            Positioned(
              right: 0,
              bottom: 0,
              child: _QuickPlayButton(
                buttonKey: Key('shelf-resume-${entry.bookKey}'),
                onPoster: true,
                onTap: read,
              ),
            ),
        ],
      ),
    );

    return JoveSpringTap(
      key: Key('shelf-card-${entry.bookKey}'),
      onTap: onTap,
      onLongPress: onLongPress,
      pressedScale: 0.965,
      child: comfortable
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: cover),
                const SizedBox(height: 6),
                Text(
                  entry.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.1,
                    color: colors.ink,
                    height: 1.25,
                  ),
                ),
              ],
            )
          : cover,
    );
  }
}

class _QuickPlayButton extends StatelessWidget {
  const _QuickPlayButton({
    required this.buttonKey,
    required this.onTap,
    this.onPoster = false,
  });

  final Key buttonKey;
  final VoidCallback onTap;
  final bool onPoster;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    const hitDimension = 44.0;
    final visualDimension = onPoster ? 28.0 : 30.0;
    return Semantics(
      button: true,
      label: '继续阅读',
      child: GestureDetector(
        key: buttonKey,
        behavior: HitTestBehavior.opaque,
        onTap: () {
          JoveHaptics.play(context, JoveHapticCue.action);
          onTap();
        },
        child: SizedBox.square(
          dimension: hitDimension,
          child: Center(
            child: Container(
              width: visualDimension,
              height: visualDimension,
              decoration: BoxDecoration(
                color: onPoster
                    ? const Color(0xCC100D08)
                    : colors.accentContainer,
                shape: BoxShape.circle,
                border: Border.all(
                  color: onPoster
                      ? JovePalette.darkPrimary.withValues(alpha: 0.62)
                      : colors.accent.withValues(
                          alpha: colors.isDark ? 0.45 : 0.30,
                        ),
                  width: 0.9,
                ),
              ),
              child: Icon(
                Icons.play_arrow_rounded,
                size: onPoster ? 16.5 : 17.5,
                color: onPoster
                    ? JovePalette.darkActive
                    : colors.onAccentContainer,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShelfListRow extends StatelessWidget {
  const _ShelfListRow({
    required this.api,
    required this.entry,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onQuickRead,
  });

  final CoreApi api;
  final ShelfEntry entry;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback? onQuickRead;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final a = entry.anchor;
    final cardBg = selected
        ? colors.accentContainer.withValues(alpha: colors.isDark ? 0.45 : 0.65)
        : (colors.isAmoled ? colors.surfaceContainerLow : colors.surface);
    final borderColor = selected ? colors.accent : colors.hairline;
    return JoveSpringTap(
      key: Key('shelf-card-${entry.bookKey}'),
      onTap: onTap,
      onLongPress: onLongPress,
      pressedScale: 0.985,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 10, 6, 10),
        decoration: BoxDecoration(
          color: cardBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: borderColor, width: selected ? 1.15 : 0.85),
        ),
        child: Row(
          children: [
            JoveCoverImage(
              localOnly: true,
              api: api,
              sourceId: entry.sourceId,
              bookId: entry.bookId,
              coverUrl: entry.coverUrl,
              altCoverUrl: entry.altCoverUrl,
              // 书名已在右侧；小封面缺图时只画图标，不再挤入重复文字。
              title: '',
              width: 52,
              height: 74,
              radius: 7,
              showShadow: false,
              heroTag: 'shelf-cover-${entry.bookKey}',
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.15,
                      color: colors.ink,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${entry.sourceId == 'local' ? '本地漫画' : entry.sourceId}${entry.downloadedChapters > 0 ? ' · 离线 ${entry.downloadedChapters} 话' : ''}',
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.muted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (entry.following ||
                      entry.autoDownload ||
                      entry.unreadCount != null) ...[
                    const SizedBox(height: 5),
                    _ShelfReadingStatus(entry),
                  ],
                  if (a != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      '${a.chapterTitle.isNotEmpty ? a.chapterTitle : a.chapterId} · 第 ${a.imageIndex + 1} 页',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: colors.accent,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (onQuickRead case final read?)
              _QuickPlayButton(
                buttonKey: Key('shelf-resume-${entry.bookKey}'),
                onTap: read,
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Icon(
                  selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                  color: selected ? colors.accent : colors.muted,
                  semanticLabel: selected ? '已选' : '未选',
                ),
              ),
          ],
        ),
      ),
    );
  }
}

sealed class _HistoryTimelineSlot {
  const _HistoryTimelineSlot();
}

final class _HistoryDayHeaderSlot extends _HistoryTimelineSlot {
  const _HistoryDayHeaderSlot({required this.label, required this.count});

  final String label;
  final int count;
}

final class _HistoryEntrySlot extends _HistoryTimelineSlot {
  const _HistoryEntrySlot({required this.entry, required this.timeLabel});

  final HistoryEntry entry;
  final String timeLabel;
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({
    required this.api,
    required this.entry,
    required this.timeLabel,
    required this.onTap,
    this.onRemove,
  });

  final CoreApi api;
  final HistoryEntry entry;
  final String timeLabel;
  final VoidCallback onTap;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final a = entry.anchor;
    final removeKey = Key(
      'history-remove-${entry.eventId.isNotEmpty ? entry.eventId : entry.bookKey}',
    );
    final progressLabel = a.readingMode == ReadingMode.webtoon
        ? '第 ${a.imageIndex + 1} 张 · 图内 ${(a.relativeOffset * 100).round()}%'
        : (a.totalInChapter > 0
              ? '第 ${a.imageIndex + 1}/${a.totalInChapter} 页 · ${a.direction.label}'
              : '第 ${a.imageIndex + 1} 页 · ${a.direction.label}');

    return JoveSpringTap(
      key: Key(
        'history-row-${entry.eventId.isNotEmpty ? entry.eventId : entry.bookKey}',
      ),
      onTap: onTap,
      pressedScale: 0.985,
      child: JoveSurfaceCard(
        radius: 12,
        padding: const EdgeInsets.fromLTRB(10, 10, 6, 10),
        child: Row(
          children: [
            JoveCoverImage(
              localOnly: true,
              api: api,
              sourceId: entry.sourceId,
              bookId: entry.bookId,
              coverUrl: entry.coverUrl,
              altCoverUrl: entry.altCoverUrl,
              // 书名已在右侧；小封面缺图时只画图标，不再挤入重复文字。
              title: '',
              width: 52,
              height: 74,
              radius: 7,
              showShadow: false,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          entry.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.15,
                            color: colors.ink,
                          ),
                        ),
                      ),
                      if (timeLabel.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          timeLabel,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: colors.subtle,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${entry.sourceId == 'local' ? '本地漫画' : entry.sourceId} · ${a.chapterTitle.isNotEmpty ? a.chapterTitle : a.chapterId}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: colors.muted),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    progressLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: colors.accent,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
            if (onRemove != null)
              IconButton(
                key: removeKey,
                tooltip: '移除记录',
                onPressed: onRemove,
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close_rounded, color: colors.subtle, size: 18),
              )
            else
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Icon(
                  Icons.chevron_right_rounded,
                  color: colors.subtle,
                  size: 20,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ShelfQuickHub extends StatelessWidget {
  const _ShelfQuickHub({
    required this.api,
    required this.collapsed,
    required this.busy,
    required this.continueItems,
    required this.readLaterItems,
    required this.updatedItems,
    required this.onToggleCollapsed,
    required this.onQuickRead,
    required this.onOpenDetail,
    required this.onOpenUpdatesTab,
    required this.onMoveReadLaterToShelf,
    required this.onRemoveReadLater,
  });

  final CoreApi api;
  final bool collapsed;
  final bool busy;
  final List<({ShelfEntry target, ReadingAnchor anchor})> continueItems;
  final List<ReadLaterEntry> readLaterItems;
  final List<ShelfEntry> updatedItems;
  final VoidCallback onToggleCollapsed;
  final ValueChanged<ShelfEntry> onQuickRead;
  final ValueChanged<MangaSummary> onOpenDetail;
  final VoidCallback onOpenUpdatesTab;
  final ValueChanged<ReadLaterEntry> onMoveReadLaterToShelf;
  final ValueChanged<ReadLaterEntry> onRemoveReadLater;

  String _collapsedSummary() {
    final parts = <String>[
      if (continueItems.isNotEmpty) '继续 ${continueItems.length}',
      if (readLaterItems.isNotEmpty) '稍后读 ${readLaterItems.length}',
      if (updatedItems.isNotEmpty) '追更 ${updatedItems.length}',
    ];
    return parts.join(' · ');
  }

  Widget _buildToggleButton(BuildContext context, JoveColors colors) {
    return TextButton.icon(
      key: const Key('shelf-quick-hub-toggle'),
      onPressed: () {
        JoveHaptics.play(context, JoveHapticCue.selection);
        onToggleCollapsed();
      },
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 34),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: Icon(
        collapsed ? Icons.expand_more_rounded : Icons.expand_less_rounded,
        size: 17,
        color: colors.muted,
      ),
      label: Text(
        collapsed ? '展开' : '收起',
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: colors.muted,
        ),
      ),
    );
  }

  Widget _buildOpenUpdatesButton(BuildContext context, JoveColors colors) {
    return TextButton(
      key: const Key('shelf-quick-hub-open-updates'),
      onPressed: () {
        JoveHaptics.play(context, JoveHapticCue.selection);
        onOpenUpdatesTab();
      },
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 32),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(
        '查看全部',
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: colors.accent,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    if (collapsed) {
      return JoveSurfaceCard(
        key: const Key('shelf-quick-hub'),
        color: colors.surfaceContainerLow,
        radius: 12,
        borderWidth: 0.9,
        padding: const EdgeInsets.fromLTRB(11, 3, 4, 3),
        child: Row(
          children: [
            Icon(Icons.auto_stories_outlined, size: 15.5, color: colors.accent),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                '阅读速览 · ${_collapsedSummary()}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: colors.ink,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            _buildToggleButton(context, colors),
          ],
        ),
      );
    }

    final firstSection = continueItems.isNotEmpty
        ? 'continue'
        : (readLaterItems.isNotEmpty ? 'readLater' : 'updates');

    return Column(
      key: const Key('shelf-quick-hub'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (continueItems.isNotEmpty) ...[
          Row(
            children: [
              Icon(Icons.auto_stories_outlined, size: 15, color: colors.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '继续阅读',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.1,
                    color: colors.ink,
                  ),
                ),
              ),
              _buildToggleButton(context, colors),
            ],
          ),
          const SizedBox(height: 4),
          SingleChildScrollView(
            key: const Key('shelf-continue-reading-strip'),
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < continueItems.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  _QuickContinueCard(
                    api: api,
                    entry: continueItems[i].target,
                    anchor: continueItems[i].anchor,
                    onTap: () => onQuickRead(continueItems[i].target),
                  ),
                ],
              ],
            ),
          ),
        ],
        if (readLaterItems.isNotEmpty) ...[
          if (continueItems.isNotEmpty) const SizedBox(height: 8),
          Row(
            children: [
              if (firstSection == 'readLater') ...[
                Icon(
                  Icons.bookmark_added_outlined,
                  size: 15,
                  color: colors.accent,
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  '稍后阅读 · ${readLaterItems.length}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: firstSection == 'readLater' ? 12.5 : 11.5,
                    fontWeight: FontWeight.w700,
                    color: firstSection == 'readLater'
                        ? colors.ink
                        : colors.muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (firstSection == 'readLater')
                _buildToggleButton(context, colors),
            ],
          ),
          const SizedBox(height: 5),
          SingleChildScrollView(
            key: const Key('shelf-read-later-strip'),
            scrollDirection: Axis.horizontal,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < readLaterItems.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  _ReadLaterMiniCard(
                    api: api,
                    entry: readLaterItems[i],
                    busy: busy,
                    onOpenDetail: () => onOpenDetail(readLaterItems[i].summary),
                    onMoveToShelf: () =>
                        onMoveReadLaterToShelf(readLaterItems[i]),
                    onRemove: () => onRemoveReadLater(readLaterItems[i]),
                  ),
                ],
              ],
            ),
          ),
        ],
        if (updatedItems.isNotEmpty) ...[
          if (continueItems.isNotEmpty || readLaterItems.isNotEmpty)
            const SizedBox(height: 8),
          Row(
            children: [
              if (firstSection == 'updates') ...[
                Icon(Icons.bolt_rounded, size: 15.5, color: colors.accent),
                const SizedBox(width: 5),
              ],
              Expanded(
                child: Text(
                  '最新追更 · ${updatedItems.length}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: firstSection == 'updates' ? 12.5 : 11.5,
                    fontWeight: FontWeight.w700,
                    color: firstSection == 'updates'
                        ? colors.ink
                        : colors.muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              _buildOpenUpdatesButton(context, colors),
              if (firstSection == 'updates')
                _buildToggleButton(context, colors),
            ],
          ),
          const SizedBox(height: 4),
          SingleChildScrollView(
            key: const Key('shelf-latest-updates-strip'),
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < updatedItems.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: Key('shelf-quick-update-${updatedItems[i].bookKey}'),
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        JoveHaptics.play(context, JoveHapticCue.selection);
                        onOpenDetail(updatedItems[i].summary);
                      },
                      child: JoveSurfaceCard(
                        radius: 12,
                        borderWidth: 0.9,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minHeight: 26,
                            maxWidth: 196,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 5.5,
                                height: 5.5,
                                decoration: BoxDecoration(
                                  color: colors.accent,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  updatedItems[i].title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: colors.ink,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6.5,
                                  vertical: 2,
                                ),
                                decoration: ShapeDecoration(
                                  color: colors.accentContainer,
                                  shape: const StadiumBorder(),
                                ),
                                child: Text(
                                  '+${updatedItems[i].newlyAddedCount} 话',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: colors.onAccentContainer,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _QuickContinueCard extends StatelessWidget {
  const _QuickContinueCard({
    required this.api,
    required this.entry,
    required this.anchor,
    required this.onTap,
  });

  final CoreApi api;
  final ShelfEntry entry;
  final ReadingAnchor anchor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final chLabel = anchor.chapterTitle.isNotEmpty
        ? anchor.chapterTitle
        : anchor.chapterId;
    final pageText = anchor.readingMode == ReadingMode.webtoon
        ? '第 ${anchor.imageIndex + 1} 张 · ${(anchor.relativeOffset * 100).round()}%'
        : '第 ${anchor.imageIndex + 1} 页';

    return JoveSpringTap(
      key: Key('shelf-quick-continue-${entry.bookKey}'),
      onTap: onTap,
      pressedScale: 0.97,
      haptic: JoveHapticCue.action,
      child: JoveSurfaceCard(
        radius: 12,
        borderWidth: 0.9,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6.5),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 164, maxWidth: 224),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              JoveCoverImage(
                localOnly: true,
                api: api,
                sourceId: entry.sourceId,
                bookId: entry.bookId,
                coverUrl: entry.coverUrl,
                altCoverUrl: entry.altCoverUrl,
                title: '',
                width: 32,
                height: 45,
                radius: 6,
                showShadow: false,
              ),
              const SizedBox(width: 9),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.1,
                        color: colors.ink,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      chLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.muted,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 1.5),
                    Text(
                      entry.downloadedChapters > 0
                          ? '离线 · $pageText'
                          : pageText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: entry.downloadedChapters > 0
                            ? colors.ok
                            : colors.accent,
                        height: 1.15,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: colors.accent,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.play_arrow_rounded,
                  size: 16,
                  color: colors.onAccent,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReadLaterMiniCard extends StatelessWidget {
  const _ReadLaterMiniCard({
    required this.api,
    required this.entry,
    required this.busy,
    required this.onOpenDetail,
    required this.onMoveToShelf,
    required this.onRemove,
  });

  final CoreApi api;
  final ReadLaterEntry entry;
  final bool busy;
  final VoidCallback onOpenDetail;
  final VoidCallback onMoveToShelf;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return SizedBox(
      width: 198,
      child: JoveSurfaceCard(
        key: Key('shelf-read-later-card-${entry.bookKey}'),
        radius: 12,
        borderWidth: 0.9,
        padding: const EdgeInsets.fromLTRB(8, 7, 5, 5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            JoveSpringTap(
              key: Key('shelf-read-later-open-${entry.bookKey}'),
              onTap: onOpenDetail,
              pressedScale: 0.98,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Row(
                  children: [
                    JoveCoverImage(
                      localOnly: true,
                      api: api,
                      sourceId: entry.sourceId,
                      bookId: entry.bookId,
                      coverUrl: entry.coverUrl,
                      altCoverUrl: entry.altCoverUrl,
                      title: '',
                      width: 34,
                      height: 47,
                      radius: 6,
                      showShadow: false,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            entry.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.1,
                              color: colors.ink,
                              height: 1.24,
                            ),
                          ),
                          const SizedBox(height: 2.5),
                          Text(
                            entry.sourceId,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: colors.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 3),
            Row(
              children: [
                Expanded(
                  child: FilledButton.tonalIcon(
                    key: Key('shelf-read-later-to-shelf-${entry.bookKey}'),
                    onPressed: busy ? null : onMoveToShelf,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(44, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      tapTargetSize: MaterialTapTargetSize.padded,
                      backgroundColor: colors.accentContainer,
                      foregroundColor: colors.onAccentContainer,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(9),
                      ),
                      textStyle: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    icon: const Icon(Icons.library_add_outlined, size: 14.5),
                    label: const FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('转入书架', maxLines: 1),
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                IconButton(
                  key: Key('shelf-read-later-remove-${entry.bookKey}'),
                  tooltip: '移除稍后阅读',
                  onPressed: busy ? null : onRemove,
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.close_rounded,
                    size: 16.5,
                    color: colors.subtle,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AddCategoryDialog extends StatefulWidget {
  const _AddCategoryDialog();

  @override
  State<_AddCategoryDialog> createState() => _AddCategoryDialogState();
}

class _AddCategoryDialogState extends State<_AddCategoryDialog> {
  final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: const Text('新建书架分类'),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
        decoration: const InputDecoration(hintText: '例如：神作 / 待看 / 韩漫'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
          child: const Text('添加'),
        ),
      ],
    );
  }
}

class _EmptyShelfPrompt extends StatelessWidget {
  const _EmptyShelfPrompt({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(36, 0, 36, 100),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: colors.hairline, width: 0.9),
            ),
            child: Icon(icon, size: 26, color: colors.accent),
          ),
          const SizedBox(height: 14),
          Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
              color: colors.ink,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: colors.muted, height: 1.45),
          ),
          const SizedBox(height: 18),
          FilledButton(
            onPressed: onAction,
            style: FilledButton.styleFrom(
              backgroundColor: colors.accent,
              foregroundColor: colors.onAccent,
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 11),
              shape: const StadiumBorder(),
            ),
            child: Text(
              actionLabel,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}
