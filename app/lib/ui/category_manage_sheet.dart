import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/settings_writer.dart';
import '../core/theme.dart';

/// 解析书架写入操作的乐观锁基线修订：
/// 主壳挂载（[enforceLibraryRevision] 为 true）时严格沿用界面当前快照的 [libraryRevision]，
/// 缺失时直接抛出 [LibraryConflict]；独立挂载组件单测回退读取本机摘要。
Future<String> resolveLibraryWriteRevision(
  CoreApi api, {
  required String libraryRevision,
  required bool enforceLibraryRevision,
}) async {
  if (enforceLibraryRevision) {
    if (libraryRevision.isEmpty) throw const LibraryConflict();
    return libraryRevision;
  }
  return (await api.library?.summary())?.revision ?? '';
}

/// 将核心侧已变更的书架分类列表无冲突同步到前端 `SettingsWriter`。
Future<void> syncShelfCategoriesToWriter(
  CoreApi api,
  SettingsWriter writer,
  List<String> targetCategories,
) async {
  if (!writer.writable) return;
  if (AppSettings.sameSetting(writer.value.shelfCategories, targetCategories)) {
    return;
  }
  try {
    final latest = await api.getSettings();
    if (AppSettings.sameSetting(latest.shelfCategories, targetCategories)) {
      writer.adoptExternal(latest);
      return;
    }
  } catch (_) {
    // 读取设置异常时降级直接写入分类列表。
  }
  await writer.save(<String, Object?>{'shelfCategories': targetCategories});
}

/// 统一格式化智能批量下载入队结果提示。
String formatSmartEnqueueFeedback(SmartEnqueueResult result) {
  final skippedParts = <String>[
    if (result.skippedAlreadyDownloaded > 0)
      '跳过已下载 ${result.skippedAlreadyDownloaded} 话',
    if (result.skippedQueued > 0) '队列中 ${result.skippedQueued} 话',
    if (result.skippedNoCatalog > 0) '无目录 ${result.skippedNoCatalog} 本',
    if (result.skippedDisabledSource > 0)
      '停用源 ${result.skippedDisabledSource} 本',
  ];
  final base = '已入队 ${result.enqueuedChapters} 话';
  if (skippedParts.isEmpty) return base;
  return '$base（${skippedParts.join('，')}）';
}

List<String> _ensureDefaultCategory(Iterable<String> raw) {
  final out = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    final clean = item.trim();
    if (clean.isNotEmpty && seen.add(clean)) {
      out.add(clean);
    }
  }
  if (!seen.contains('默认')) {
    out.insert(0, '默认');
  }
  return out;
}

/// 书架多分类管理底部面板：支持新建、重命名、上下移动排序与安全删除。
class CategoryManageSheet extends StatefulWidget {
  const CategoryManageSheet({
    super.key,
    required this.api,
    required this.initialCategories,
    required this.shelf,
    required this.writer,
    required this.onRefresh,
    this.libraryRevision = '',
    this.enforceLibraryRevision = false,
    this.onCategoriesChanged,
    this.onCategoryRenamed,
  });

  final CoreApi api;
  final List<String> initialCategories;
  final List<ShelfEntry> shelf;
  final SettingsWriter writer;
  final Future<void> Function() onRefresh;
  final String libraryRevision;
  final bool enforceLibraryRevision;
  final ValueChanged<List<String>>? onCategoriesChanged;
  final void Function(String oldName, String newName)? onCategoryRenamed;

  @override
  State<CategoryManageSheet> createState() => _CategoryManageSheetState();
}

class _CategoryManageSheetState extends State<CategoryManageSheet> {
  late List<String> _categories = _ensureDefaultCategory(
    widget.initialCategories,
  );
  final TextEditingController _createCtrl = TextEditingController();
  bool _busy = false;
  String? _message;

  @override
  void dispose() {
    _createCtrl.dispose();
    super.dispose();
  }

  int _countForCategory(String cat) =>
      widget.shelf.where((e) => e.belongsToCategory(cat)).length;

  Future<void> _submitManage({
    required String mode,
    required List<String> fallbackCategories,
    String name = '',
    String newName = '',
    List<String> order = const <String>[],
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final smart = widget.api.smartShelf;
      List<String> nextCats;
      if (smart != null) {
        final revision = await resolveLibraryWriteRevision(
          widget.api,
          libraryRevision: widget.libraryRevision,
          enforceLibraryRevision: widget.enforceLibraryRevision,
        );
        final returned = await smart.manageCategory(
          revision,
          mode: mode,
          name: name,
          newName: newName,
          order: order,
        );
        nextCats = _ensureDefaultCategory(
          returned.isNotEmpty ? returned : fallbackCategories,
        );
        await syncShelfCategoriesToWriter(widget.api, widget.writer, nextCats);
      } else {
        nextCats = _ensureDefaultCategory(fallbackCategories);
        await widget.writer.save(<String, Object?>{
          'shelfCategories': nextCats,
        });
      }
      if (mode == 'rename' && name.isNotEmpty && newName.isNotEmpty) {
        widget.onCategoryRenamed?.call(name, newName);
      }
      widget.onCategoriesChanged?.call(nextCats);
      await widget.onRefresh();
      if (!mounted) return;
      setState(() => _categories = nextCats);
    } on LibraryConflict {
      await widget.onRefresh();
      if (mounted) {
        setState(() => _message = '书架状态已变更，已刷新请重试');
      }
    } catch (_) {
      if (mounted) {
        setState(() => _message = '分类操作未能保存，请重试');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleCreate() async {
    final clean = _createCtrl.text.trim();
    if (clean.isEmpty) {
      setState(() => _message = '请输入分类名称');
      return;
    }
    if (_categories.contains(clean)) {
      setState(() => _message = '分类「$clean」已存在');
      return;
    }
    JoveHaptics.play(context, JoveHapticCue.action);
    final fallback = <String>[..._categories, clean];
    await _submitManage(
      mode: 'create',
      name: clean,
      fallbackCategories: fallback,
    );
    if (mounted && _message == null) {
      _createCtrl.clear();
    }
  }

  Future<void> _handleMove(int index, int delta) async {
    final targetIndex = index + delta;
    if (targetIndex < 0 || targetIndex >= _categories.length) return;
    JoveHaptics.play(context, JoveHapticCue.selection);
    final reordered = List<String>.of(_categories);
    final moved = reordered.removeAt(index);
    reordered.insert(targetIndex, moved);
    await _submitManage(
      mode: 'reorder',
      order: reordered,
      fallbackCategories: reordered,
    );
  }

  Future<void> _promptRename(String oldName) async {
    if (oldName == '默认' || _busy) return;
    final nextName = await showDialog<String>(
      context: context,
      builder: (_) => _RenameCategoryDialog(initialName: oldName),
    );
    if (nextName == null || !mounted) return;
    final clean = nextName.trim();
    if (clean.isEmpty || clean == oldName) return;
    if (clean == '默认') {
      setState(() => _message = '不能重命名为「默认」');
      return;
    }
    JoveHaptics.play(context, JoveHapticCue.action);
    final fallback = <String>[];
    for (final c in _categories) {
      final mapped = c == oldName ? clean : c;
      if (!fallback.contains(mapped)) fallback.add(mapped);
    }
    await _submitManage(
      mode: 'rename',
      name: oldName,
      newName: clean,
      fallbackCategories: fallback,
    );
  }

  Future<void> _promptDelete(String name) async {
    if (name == '默认' || _busy) return;
    final colors = JoveColors.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('删除分类「$name」'),
        content: const Text('仅移除该分类标签，不会删除漫画或离线章节，无其他分类的漫画将自动归入默认'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('category-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: colors.danger,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除分类'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    JoveHaptics.play(context, JoveHapticCue.action);
    final fallback = _categories.where((c) => c != name).toList();
    await _submitManage(
      mode: 'delete',
      name: name,
      fallbackCategories: fallback,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: Material(
        key: const Key('category-manage-sheet'),
        color: sheetBg,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          side: BorderSide(color: colors.hairline, width: 0.85),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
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
                Row(
                  children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: colors.accentContainer.withValues(
                          alpha: colors.isDark ? 0.65 : 0.8,
                        ),
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Icon(
                        Icons.folder_copy_outlined,
                        size: 16.5,
                        color: colors.accent,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '书架分类管理',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.2,
                          color: colors.ink,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      constraints: const BoxConstraints(
                        minWidth: 44,
                        minHeight: 44,
                      ),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(
                        Icons.close_rounded,
                        size: 20,
                        color: colors.muted,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('category-create-input'),
                        controller: _createCtrl,
                        enabled: !_busy,
                        onSubmitted: (_) => unawaited(_handleCreate()),
                        style: TextStyle(fontSize: 13.5, color: colors.ink),
                        decoration: InputDecoration(
                          constraints: const BoxConstraints(minHeight: 44),
                          filled: true,
                          fillColor: colors.surfaceContainerLow,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 12,
                          ),
                          hintText: '新建分类（如：热血 / 韩漫 / 神作）',
                          hintStyle: TextStyle(
                            fontSize: 13,
                            color: colors.subtle,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: colors.hairline),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: colors.hairline),
                          ),
                          disabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(
                              color: colors.hairline.withValues(alpha: 0.55),
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(
                              color: colors.accent,
                              width: 1.3,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const Key('category-create-submit'),
                      onPressed: _busy
                          ? null
                          : () => unawaited(_handleCreate()),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(60, 44),
                        padding: const EdgeInsets.symmetric(horizontal: 15),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: const Text('新建'),
                    ),
                  ],
                ),
                if (_busy) ...[
                  const SizedBox(height: 8),
                  const LinearProgressIndicator(),
                ],
                if (_message != null) ...[
                  const SizedBox(height: 8),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _message!,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: colors.warning,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final stackActions =
                        constraints.maxWidth < 310 ||
                        MediaQuery.textScalerOf(context).scale(14) > 20;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final (index, cat) in _categories.indexed)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 7),
                            child: _CategoryManageRow(
                              name: cat,
                              bookCount: _countForCategory(cat),
                              isFirst: index == 0,
                              isLast: index == _categories.length - 1,
                              locked: cat == '默认',
                              busy: _busy,
                              stackActions: stackActions,
                              onMoveUp: () => unawaited(_handleMove(index, -1)),
                              onMoveDown: () =>
                                  unawaited(_handleMove(index, 1)),
                              onRename: () => unawaited(_promptRename(cat)),
                              onDelete: () => unawaited(_promptDelete(cat)),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RenameCategoryDialog extends StatefulWidget {
  const _RenameCategoryDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameCategoryDialog> createState() => _RenameCategoryDialogState();
}

class _RenameCategoryDialogState extends State<_RenameCategoryDialog> {
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.initialName,
  );

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text('重命名「${widget.initialName}」'),
      content: TextField(
        key: const Key('category-rename-input'),
        controller: _ctrl,
        autofocus: true,
        onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
        decoration: const InputDecoration(hintText: '输入新的分类名称'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('category-rename-confirm'),
          onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _CategoryManageRow extends StatelessWidget {
  const _CategoryManageRow({
    required this.name,
    required this.bookCount,
    required this.isFirst,
    required this.isLast,
    required this.locked,
    required this.busy,
    required this.stackActions,
    required this.onMoveUp,
    required this.onMoveDown,
    required this.onRename,
    required this.onDelete,
  });

  final String name;
  final int bookCount;
  final bool isFirst;
  final bool isLast;
  final bool locked;
  final bool busy;
  final bool stackActions;
  final VoidCallback onMoveUp;
  final VoidCallback onMoveDown;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final titleRow = Row(
      children: [
        Icon(
          locked ? Icons.lock_outline_rounded : Icons.label_outline_rounded,
          size: 17.5,
          color: locked ? colors.subtle : colors.accent,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: colors.ink,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
          decoration: ShapeDecoration(
            color: locked
                ? colors.surfaceContainer
                : colors.accentContainer.withValues(
                    alpha: colors.isDark ? 0.65 : 0.8,
                  ),
            shape: StadiumBorder(
              side: BorderSide(
                color: locked
                    ? colors.hairline
                    : colors.accent.withValues(
                        alpha: colors.isDark ? 0.35 : 0.24,
                      ),
                width: 0.75,
              ),
            ),
          ),
          child: Text(
            '$bookCount 本',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: locked ? colors.muted : colors.onAccentContainer,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );

    final actionButtons = Wrap(
      spacing: 2,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      alignment: WrapAlignment.end,
      children: [
        IconButton(
          key: Key('category-up-$name'),
          tooltip: '上移分类',
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          padding: EdgeInsets.zero,
          onPressed: busy || isFirst ? null : onMoveUp,
          icon: Icon(
            Icons.arrow_upward_rounded,
            size: 18.5,
            color: busy || isFirst
                ? colors.subtle.withValues(alpha: 0.45)
                : colors.muted,
          ),
        ),
        IconButton(
          key: Key('category-down-$name'),
          tooltip: '下移分类',
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          padding: EdgeInsets.zero,
          onPressed: busy || isLast ? null : onMoveDown,
          icon: Icon(
            Icons.arrow_downward_rounded,
            size: 18.5,
            color: busy || isLast
                ? colors.subtle.withValues(alpha: 0.45)
                : colors.muted,
          ),
        ),
        if (locked)
          ConstrainedBox(
            key: const Key('category-locked-默认'),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            child: Center(
              widthFactor: 1,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: ShapeDecoration(
                  color: colors.surfaceContainer,
                  shape: StadiumBorder(
                    side: BorderSide(color: colors.hairline, width: 0.75),
                  ),
                ),
                child: Text(
                  '锁定',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: colors.subtle,
                  ),
                ),
              ),
            ),
          )
        else ...[
          IconButton(
            key: Key('category-rename-$name'),
            tooltip: '重命名分类',
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            padding: EdgeInsets.zero,
            onPressed: busy ? null : onRename,
            icon: Icon(
              Icons.edit_outlined,
              size: 18,
              color: busy
                  ? colors.subtle.withValues(alpha: 0.45)
                  : colors.muted,
            ),
          ),
          IconButton(
            key: Key('category-delete-$name'),
            tooltip: '删除分类',
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            padding: EdgeInsets.zero,
            onPressed: busy ? null : onDelete,
            icon: Icon(
              Icons.delete_outline_rounded,
              size: 18.5,
              color: busy
                  ? colors.subtle.withValues(alpha: 0.45)
                  : colors.danger,
            ),
          ),
        ],
      ],
    );

    return Container(
      key: Key('category-manage-row-$name'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: colors.hairline.withValues(alpha: 0.85),
          width: 0.85,
        ),
      ),
      child: stackActions
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                titleRow,
                const SizedBox(height: 4),
                Align(alignment: Alignment.centerRight, child: actionButtons),
              ],
            )
          : Row(
              children: [
                Expanded(child: titleRow),
                const SizedBox(width: 4),
                actionButtons,
              ],
            ),
    );
  }
}

/// 多分类三态差量分配结果。
@immutable
class CategoryAssignDecision {
  const CategoryAssignDecision({
    required this.addCategories,
    required this.removeCategories,
    required this.createdCategories,
  });

  final List<String> addCategories;
  final List<String> removeCategories;
  final List<String> createdCategories;

  bool get hasChanges =>
      addCategories.isNotEmpty || removeCategories.isNotEmpty;
}

/// 多分类三态分配抽屉：未触碰的半选（`null`）分类保持不变，只提交用户显式勾选/取消的差量。
class CategoryAssignSheet extends StatefulWidget {
  const CategoryAssignSheet({
    super.key,
    required this.categories,
    required this.selectedEntries,
  });

  final List<String> categories;
  final List<ShelfEntry> selectedEntries;

  @override
  State<CategoryAssignSheet> createState() => _CategoryAssignSheetState();
}

class _CategoryAssignSheetState extends State<CategoryAssignSheet> {
  late final List<String> _categories = _buildInitialCategoryOrder();
  final List<String> _created = <String>[];
  final Map<String, bool> _overrides = <String, bool>{};
  final TextEditingController _newCatCtrl = TextEditingController();
  String? _hint;

  List<String> _buildInitialCategoryOrder() {
    final base = _ensureDefaultCategory(widget.categories);
    final seen = base.toSet();
    for (final entry in widget.selectedEntries) {
      for (final cat in entry.effectiveCategories) {
        if (seen.add(cat)) base.add(cat);
      }
    }
    return base;
  }

  @override
  void dispose() {
    _newCatCtrl.dispose();
    super.dispose();
  }

  bool? _initialState(String cat) {
    if (_created.contains(cat)) return false;
    if (widget.selectedEntries.isEmpty) return false;
    final hits = widget.selectedEntries
        .where((e) => e.belongsToCategory(cat))
        .length;
    if (hits == 0) return false;
    if (hits == widget.selectedEntries.length) return true;
    return null;
  }

  bool? _currentState(String cat) =>
      _overrides.containsKey(cat) ? _overrides[cat] : _initialState(cat);

  void _toggleCategory(String cat) {
    JoveHaptics.play(context, JoveHapticCue.selection);
    final init = _initialState(cat);
    final cur = _currentState(cat);
    setState(() {
      _hint = null;
      if (init == null) {
        // 半选三态流转：半选(null) -> 全选(true) -> 全不选(false) -> 恢复半选不改动(null)
        if (cur == null) {
          _overrides[cat] = true;
        } else if (cur == true) {
          _overrides[cat] = false;
        } else {
          _overrides.remove(cat);
        }
      } else {
        final next = !(cur ?? false);
        if (next == init) {
          _overrides.remove(cat);
        } else {
          _overrides[cat] = next;
        }
      }
    });
  }

  void _createAndSelectCategory() {
    final clean = _newCatCtrl.text.trim();
    if (clean.isEmpty) return;
    JoveHaptics.play(context, JoveHapticCue.action);
    setState(() {
      _hint = null;
      if (!_categories.contains(clean)) {
        _categories.add(clean);
        _created.add(clean);
      }
      _overrides[clean] = true;
      _newCatCtrl.clear();
    });
  }

  void _submit() {
    final add = <String>[];
    final remove = <String>[];
    for (final cat in _categories) {
      if (!_overrides.containsKey(cat)) continue;
      if (_overrides[cat] == true) {
        add.add(cat);
      } else {
        remove.add(cat);
      }
    }
    Navigator.of(context).pop(
      CategoryAssignDecision(
        addCategories: add,
        removeCategories: remove,
        createdCategories: List<String>.unmodifiable(_created),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    return Padding(
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: Material(
        key: const Key('category-assign-sheet'),
        color: sheetBg,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          side: BorderSide(color: colors.hairline, width: 0.85),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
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
                  '分配分类 · 已选 ${widget.selectedEntries.length} 本',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.2,
                    color: colors.ink,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '可同时勾选多个分类；保持横线半选状态的分类不会覆盖各漫画原有归属',
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.muted,
                    height: 1.38,
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('assign-create-input'),
                        controller: _newCatCtrl,
                        onSubmitted: (_) => _createAndSelectCategory(),
                        style: TextStyle(fontSize: 13.5, color: colors.ink),
                        decoration: InputDecoration(
                          constraints: const BoxConstraints(minHeight: 44),
                          filled: true,
                          fillColor: colors.surfaceContainerLow,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 12,
                          ),
                          hintText: '新建分类并勾选…',
                          hintStyle: TextStyle(
                            fontSize: 13,
                            color: colors.subtle,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: colors.hairline),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: colors.hairline),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(
                              color: colors.accent,
                              width: 1.3,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      key: const Key('assign-create-submit'),
                      onPressed: _createAndSelectCategory,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(52, 44),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        backgroundColor: colors.accentContainer,
                        foregroundColor: colors.onAccentContainer,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('添加'),
                    ),
                  ],
                ),
                if (_hint != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    _hint!,
                    style: TextStyle(fontSize: 12, color: colors.warning),
                  ),
                ],
                const SizedBox(height: 12),
                for (final cat in _categories)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 7),
                    child: Builder(
                      builder: (context) {
                        final state = _currentState(cat);
                        final touched = _overrides.containsKey(cat);
                        final statusLabel = state == null
                            ? '部分包含'
                            : touched
                            ? (state ? '将添加' : '将移除')
                            : '';
                        final rowBg = touched
                            ? colors.accentContainer.withValues(
                                alpha: colors.isDark ? 0.34 : 0.48,
                              )
                            : colors.surfaceContainerLow;
                        final rowBorder = touched
                            ? colors.accent.withValues(
                                alpha: colors.isDark ? 0.62 : 0.48,
                              )
                            : colors.hairline.withValues(alpha: 0.85);
                        return Material(
                          color: rowBg,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: BorderSide(
                              color: rowBorder,
                              width: touched ? 0.95 : 0.85,
                            ),
                          ),
                          child: InkWell(
                            key: Key('assign-category-$cat'),
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => _toggleCategory(cat),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 48),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                child: Row(
                                  children: [
                                    Checkbox(
                                      key: Key('assign-checkbox-$cat'),
                                      tristate: true,
                                      value: state,
                                      activeColor: colors.accent,
                                      checkColor: colors.onAccent,
                                      side: BorderSide(
                                        color: colors.subtle,
                                        width: 1.35,
                                      ),
                                      onChanged: (_) => _toggleCategory(cat),
                                    ),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Text(
                                        cat,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: state == true
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: colors.ink,
                                        ),
                                      ),
                                    ),
                                    if (statusLabel.isNotEmpty) ...[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: ShapeDecoration(
                                          color: touched
                                              ? colors.accentContainer
                                              : colors.surfaceContainer,
                                          shape: StadiumBorder(
                                            side: BorderSide(
                                              color: touched
                                                  ? colors.accent.withValues(
                                                      alpha: 0.36,
                                                    )
                                                  : colors.hairline,
                                              width: 0.75,
                                            ),
                                          ),
                                        ),
                                        child: Text(
                                          statusLabel,
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: touched
                                                ? colors.onAccentContainer
                                                : colors.muted,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const SizedBox(width: 6),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                const SizedBox(height: 8),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(64, 44),
                        foregroundColor: colors.muted,
                      ),
                      child: const Text('取消'),
                    ),
                    FilledButton.icon(
                      key: const Key('assign-categories-submit'),
                      onPressed: _submit,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(96, 44),
                      ),
                      icon: const Icon(Icons.check_rounded, size: 18),
                      label: const Text('应用分类'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 智能批量下载动作项定义。
@immutable
class SmartDownloadOption {
  const SmartDownloadOption({
    required this.keyName,
    required this.mode,
    required this.limit,
    required this.title,
    required this.subtitle,
    required this.icon,
  });

  final String keyName;
  final String mode;
  final int limit;
  final String title;
  final String subtitle;
  final IconData icon;

  static const List<SmartDownloadOption> presets = <SmartDownloadOption>[
    SmartDownloadOption(
      keyName: 'smart-dl-next-1',
      mode: 'next_n',
      limit: 1,
      title: '接下来 1 话',
      subtitle: '从当前续读进度起缓存紧邻下一话',
      icon: Icons.looks_one_outlined,
    ),
    SmartDownloadOption(
      keyName: 'smart-dl-next-5',
      mode: 'next_n',
      limit: 5,
      title: '接下来 5 话',
      subtitle: '按每本进度向后缓存最多 5 话',
      icon: Icons.filter_5_rounded,
    ),
    SmartDownloadOption(
      keyName: 'smart-dl-next-10',
      mode: 'next_n',
      limit: 10,
      title: '接下来 10 话',
      subtitle: '通勤离线推荐，自动跳过已下载话',
      icon: Icons.playlist_add_rounded,
    ),
    SmartDownloadOption(
      keyName: 'smart-dl-next-25',
      mode: 'next_n',
      limit: 25,
      title: '接下来 25 话',
      subtitle: '长途离线储备，每本最多入队 25 话',
      icon: Icons.library_add_check_outlined,
    ),
    SmartDownloadOption(
      keyName: 'smart-dl-all-unread',
      mode: 'all_unread',
      limit: 0,
      title: '全部未读章节',
      subtitle: '将尚未读完的所有章节加入下载队列',
      icon: Icons.mark_chat_unread_outlined,
    ),
    SmartDownloadOption(
      keyName: 'smart-dl-all-bookmarked',
      mode: 'all_bookmarked',
      limit: 0,
      title: '全部书签章节',
      subtitle: '仅缓存已添加书签标记的精选章节',
      icon: Icons.bookmarks_outlined,
    ),
  ];
}

/// 书架多选与漫画详情页共用的智能批量下载底部面板。
class SmartDownloadSheet extends StatelessWidget {
  const SmartDownloadSheet({super.key, required this.scopeLabel});

  final String scopeLabel;

  static Future<SmartDownloadOption?> show(
    BuildContext context, {
    required String scopeLabel,
  }) => showModalBottomSheet<SmartDownloadOption>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => SmartDownloadSheet(scopeLabel: scopeLabel),
  );

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final sheetBg = colors.isAmoled
        ? colors.surfaceContainerHigh
        : colors.surface;
    return Material(
      key: const Key('smart-download-sheet'),
      color: sheetBg,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
        side: BorderSide(color: colors.hairline, width: 0.85),
      ),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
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
              Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: colors.accentContainer.withValues(
                        alpha: colors.isDark ? 0.65 : 0.8,
                      ),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Icon(
                      Icons.download_for_offline_outlined,
                      size: 18,
                      color: colors.accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '智能批量下载',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.2,
                            color: colors.ink,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          scopeLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.muted,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 20,
                      color: colors.muted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              for (final option in SmartDownloadOption.presets)
                Padding(
                  padding: const EdgeInsets.only(bottom: 7),
                  child: Material(
                    color: colors.surfaceContainerLow,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(
                        color: colors.hairline.withValues(alpha: 0.85),
                        width: 0.85,
                      ),
                    ),
                    child: InkWell(
                      key: Key(option.keyName),
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        JoveHaptics.play(context, JoveHapticCue.action);
                        Navigator.of(context).pop(option);
                      },
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 52),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 8,
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: colors.accentContainer.withValues(
                                    alpha: colors.isDark ? 0.52 : 0.72,
                                  ),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Icon(
                                  option.icon,
                                  size: 17.5,
                                  color: colors.accent,
                                ),
                              ),
                              const SizedBox(width: 11),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      option.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: -0.1,
                                        color: colors.ink,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      option.subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: colors.muted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 6),
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 18,
                                color: colors.subtle,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
