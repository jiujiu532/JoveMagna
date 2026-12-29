import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/keyword_blocker.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/tag_translations.dart';
import '../core/theme.dart';
import 'cover_image.dart';
import 'glass_surface.dart';
import 'keyword_block_sheet.dart';
import 'motion_primitives.dart';

part 'discover_feed.dart';

const List<(String, String)> _kJmRankingPeriods = <(String, String)>[
  ('day', '日榜'),
  ('week', '周榜'),
  ('month', '月榜'),
  ('all', '总榜'),
];

const List<(String, String)> _kJmCategories = <(String, String)>[
  ('all', '全部'),
  ('doujin', '同人'),
  ('single', '单本'),
  ('short', '短篇'),
  ('hanman', '韩漫'),
  ('meiman', '美漫'),
  ('3d', '3D'),
  ('cosplay', 'Cosplay'),
  ('another', '其他'),
];

String _periodLabelOf(String period) {
  for (final (key, label) in _kJmRankingPeriods) {
    if (key == period) return label;
  }
  return period;
}

String _categoryLabelOf(String category) {
  for (final (key, label) in _kJmCategories) {
    if (key == category) return label;
  }
  return category;
}

/// Tab 2：热门、最新、JM 专区（榜单/分类/每周推荐）、快捷方式、屏蔽器与分源搜索。
class DiscoverTab extends StatefulWidget {
  const DiscoverTab({
    super.key,
    required this.api,
    required this.sources,
    required this.onOpenDetail,
    this.externalQuery,
    this.externalJMTag = false,
    this.onExternalQueryHandled,
    this.refreshToken = 0,
    this.shelfBookKeys,
    this.readLaterBookKeys,
    this.onShelfChanged,
    this.onReadLaterChanged,
    this.translateTags = true,
    this.incognito = false,
  });

  final CoreApi api;
  final List<SourceDescriptor> sources;
  final void Function(MangaSummary summary) onOpenDetail;
  final String? externalQuery;
  final bool externalJMTag;
  final VoidCallback? onExternalQueryHandled;
  final int refreshToken;
  final Set<String>? shelfBookKeys;
  final Set<String>? readLaterBookKeys;
  final VoidCallback? onShelfChanged;
  final VoidCallback? onReadLaterChanged;
  final bool translateTags;
  final bool incognito;

  @override
  State<DiscoverTab> createState() => _DiscoverTabState();
}

class _DiscoverTabState extends State<DiscoverTab> {
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final _scroll = ScrollController();
  List<SearchHistoryItem> _searchHistory = const [];
  int _searchHistoryTicket = 0;
  int _favStateTicket = 0;
  int _shelfStateTicket = 0;
  bool _initialShelfChecked = false;
  bool _deepScrolled = false;
  String _selectedSource = 'all';
  String _kind = 'popular';
  String _rankingPeriod = 'day';
  String _jmCategory = 'all';
  String _query = '';
  String _searchKind = 'search';
  static final _jmNumber = RegExp(
    r'^(?:jm)?[0-9]{4,12}$',
    caseSensitive: false,
  );
  bool _groupSearch = true;
  bool _groupDiscover = false;
  _DiscoverFeed? _feed;
  String? _error;

  // 0.8.0 快捷方式、屏蔽规则、在架/稍后读角标与多选批量态。
  List<SearchShortcut> _shortcuts = const [];
  List<KeywordBlockRule> _blockRules = const [];
  Set<String> _loadedShelfKeys = const <String>{};
  final Set<String> _localAddedShelfKeys = <String>{};
  Set<String> _loadedReadLaterKeys = const <String>{};
  final Set<String> _revealedBookKeys = <String>{};
  bool _multiSelectMode = false;
  final Set<String> _selectedBookKeys = <String>{};
  bool _batchSubmitting = false;
  String? _toastMessage;
  Timer? _toastTimer;

  // 未协商 browseStream 的旧核心仍使用原来的整包接口。
  int _requestTicket = 0;
  int _page = 1;
  bool _loading = false;
  bool _showWarnings = false;
  List<MangaSummary> _items = const [];
  List<SourceSearchStatus> _searchStatuses = const [];
  List<String> _discoverWarnings = const [];

  static String _bookKeyOf(MangaSummary item) => item.bookKey.isNotEmpty
      ? item.bookKey
      : '${item.sourceId}::${item.bookId}';

  bool get _inSearchMode => _query.isNotEmpty;
  bool get _grouped =>
      _selectedSource == 'all' &&
      !_jmScope &&
      (_inSearchMode ? _groupSearch : _groupDiscover);
  String get _operation => _inSearchMode ? _searchKind : _kind;
  bool get _jmScope => _operation == 'tag' || _operation == 'id';
  String get _jmLabel => _operation == 'tag' ? 'JM 标签' : 'JM 编号';

  String get _effectiveQuery =>
      _inSearchMode ? _query : (_kind == 'category' ? _jmCategory : '');

  String get _effectivePeriod =>
      !_inSearchMode && _kind == 'ranking' ? _rankingPeriod : '';

  bool get _canSaveShortcut =>
      widget.api.discoverFav != null &&
      (_inSearchMode ||
          _kind == 'ranking' ||
          _kind == 'category' ||
          _kind == 'weekly');

  Set<String> get _effectiveShelfKeys => widget.shelfBookKeys != null
      ? <String>{...widget.shelfBookKeys!, ..._localAddedShelfKeys}
      : <String>{..._loadedShelfKeys, ..._localAddedShelfKeys};

  Set<String> get _effectiveReadLaterKeys =>
      widget.readLaterBookKeys ?? _loadedReadLaterKeys;

  Iterable<SourceDescriptor> _eligible(String operation) =>
      widget.sources.where(
        (s) =>
            s.enabled &&
            (widget.api.browse == null || s.operations.contains(operation)) &&
            (operation != 'tag' && operation != 'id' || s.id == 'JM'),
      );

  bool _selected(SourceDescriptor source) =>
      _selectedSource == 'all' || source.id == _selectedSource;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_handleSearchFocusChange);
    _scroll.addListener(_handleScrollDepth);
    if (_eligible('popular').isEmpty && _eligible('latest').isNotEmpty) {
      _kind = 'latest';
    }
    if (widget.api.reliability != null) {
      unawaited(_loadSearchHistory());
    }
    if (widget.api.discoverFav != null) {
      unawaited(_loadDiscoverFavState());
    }
    if (!_consumeQuery()) unawaited(_load());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialShelfChecked) {
      _initialShelfChecked = true;
      _maybeLoadLocalShelfKeys();
    }
  }

  void _maybeLoadLocalShelfKeys() {
    if (widget.shelfBookKeys != null) return;
    // 在 0.7.x 主壳回归测试（非 PeriodBrowseApi 且非 LoopbackCoreApi）中不重读已由主壳持有的书架。
    final inShellPane =
        context.findAncestorWidgetOfExactType<JovePaneStack>() != null;
    final shouldLoad =
        !inShellPane ||
        widget.api is LoopbackCoreApi ||
        widget.api.browse is PeriodBrowseApi;
    if (shouldLoad) {
      unawaited(_loadLocalShelfKeys());
    }
  }

  Future<void> _loadLocalShelfKeys() async {
    final ticket = ++_shelfStateTicket;
    try {
      Set<String> keys;
      if (widget.api.library != null) {
        try {
          final snap = await widget.api.library!.summary();
          keys = snap.items.map((e) => e.bookKey).toSet();
        } catch (_) {
          final items = await widget.api.listShelf();
          keys = items.map((e) => e.bookKey).toSet();
        }
      } else {
        final items = await widget.api.listShelf();
        keys = items.map((e) => e.bookKey).toSet();
      }
      if (!mounted || ticket != _shelfStateTicket) return;
      setState(() => _loadedShelfKeys = keys);
    } catch (_) {
      // 本机书架键集读取异常不阻断发现主流程。
    }
  }

  Future<void> _loadDiscoverFavState() async {
    final fav = widget.api.discoverFav;
    if (fav == null) return;
    final ticket = ++_favStateTicket;
    try {
      final (shortcuts, rules, readLater) = await (
        fav.listSearchShortcuts(),
        fav.listBlockRules(),
        widget.readLaterBookKeys == null
            ? fav.listReadLater()
            : Future.value(const <ReadLaterEntry>[]),
      ).wait;
      if (!mounted || ticket != _favStateTicket) return;
      setState(() {
        _shortcuts = shortcuts;
        _blockRules = rules;
        if (widget.readLaterBookKeys == null) {
          _loadedReadLaterKeys = readLater.map((e) => e.bookKey).toSet();
        }
      });
    } catch (_) {
      // 偏好数据读取失败时不阻塞发现流。
    }
  }

  void _showToast(String message) {
    _toastTimer?.cancel();
    if (!mounted) return;
    setState(() => _toastMessage = message);
    _toastTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _toastMessage = null);
    });
  }

  void _handleSearchFocusChange() {
    if (mounted) setState(() {});
  }

  void _handleScrollDepth() {
    if (!_scroll.hasClients) return;
    final deep = _scroll.offset > 160;
    if (deep != _deepScrolled && mounted) {
      setState(() => _deepScrolled = deep);
    }
  }

  Future<void> _loadSearchHistory() async {
    if (widget.incognito) return;
    final rel = widget.api.reliability;
    if (rel == null) return;
    final ticket = ++_searchHistoryTicket;
    try {
      final items = await rel.listSearchHistory();
      if (!mounted || ticket != _searchHistoryTicket) return;
      setState(() => _searchHistory = items);
    } catch (_) {
      // 本机搜索历史读取异常时不阻断发现流。
    }
  }

  Future<void> _recordSearchHistory({
    required String query,
    required String kind,
    required String sourceId,
  }) async {
    final rel = widget.api.reliability;
    if (rel == null) return;
    final ticket = ++_searchHistoryTicket;
    try {
      final items = await rel.recordSearchHistory(
        query: query,
        kind: kind,
        sourceId: sourceId,
      );
      if (!mounted || ticket != _searchHistoryTicket) return;
      setState(() => _searchHistory = items);
    } catch (_) {
      // 记录失败时不阻断搜索主流程。
    }
  }

  Future<void> _deleteSearchHistoryItem(SearchHistoryItem item) async {
    final rel = widget.api.reliability;
    if (rel == null) {
      setState(() {
        _searchHistory = _searchHistory
            .where(
              (e) =>
                  e.query != item.query ||
                  e.kind != item.kind ||
                  e.sourceId != item.sourceId,
            )
            .toList();
      });
      return;
    }
    final ticket = ++_searchHistoryTicket;
    try {
      final items = await rel.deleteSearchHistory(
        query: item.query,
        kind: item.kind,
        sourceId: item.sourceId,
      );
      if (!mounted || ticket != _searchHistoryTicket) return;
      setState(() => _searchHistory = items);
    } catch (_) {
      // 删除失败保持当前显示。
    }
  }

  Future<void> _clearSearchHistory() async {
    final rel = widget.api.reliability;
    if (rel == null) {
      setState(() => _searchHistory = const []);
      return;
    }
    final ticket = ++_searchHistoryTicket;
    try {
      final items = await rel.deleteSearchHistory(all: true);
      if (!mounted || ticket != _searchHistoryTicket) return;
      setState(() => _searchHistory = items);
    } catch (_) {
      // 清空失败保持当前显示。
    }
  }

  @override
  void didUpdateWidget(covariant DiscoverTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.shelfBookKeys != widget.shelfBookKeys &&
        widget.shelfBookKeys != null) {
      _localAddedShelfKeys.retainAll(widget.shelfBookKeys!);
    }
    if ((widget.externalQuery != oldWidget.externalQuery ||
            widget.externalJMTag != oldWidget.externalJMTag) &&
        _consumeQuery()) {
      return;
    }
    if (oldWidget.api != widget.api) {
      _searchHistory = const [];
      _shortcuts = const [];
      _blockRules = const [];
      _loadedShelfKeys = const <String>{};
      _localAddedShelfKeys.clear();
      _loadedReadLaterKeys = const <String>{};
      if (widget.api.reliability != null) {
        unawaited(_loadSearchHistory());
      }
      if (widget.api.discoverFav != null) {
        unawaited(_loadDiscoverFavState());
      }
      _maybeLoadLocalShelfKeys();
      unawaited(_load());
      return;
    }
    if (oldWidget.refreshToken != widget.refreshToken) {
      if (widget.api.reliability != null) {
        unawaited(_loadSearchHistory());
      }
      if (widget.api.discoverFav != null) {
        unawaited(_loadDiscoverFavState());
      }
      _maybeLoadLocalShelfKeys();
    }
    final available = _eligible(_operation).map((s) => s.id).toSet();
    _feed?.retainSources(available);
    if (_feed == null) {
      _legacySources.retainAll(available);
      _filterLegacy(_legacySources);
    }
    if (_selectedSource != 'all' && !available.contains(_selectedSource)) {
      _selectedSource = 'all';
      _requestTicket++;
      _loading = false;
      _items = const [];
      _searchStatuses = const [];
      _discoverWarnings = const [];
      if (_feed == null) _error = '原来源已停用，请重新搜索或刷新';
    }
    // 回到全部源或重新启用来源时，沿用已提交的查询，只补尚未请求的来源。
    final feed = _feed;
    if (feed != null &&
        _selectedSource == 'all' &&
        available.length > feed.pages.length) {
      unawaited(feed.include(_eligible(_operation)));
    }
  }

  // 懒挂载时标签可能已就绪，此时不应先发一轮热门请求。
  bool _consumeQuery() {
    final query = widget.externalQuery?.trim();
    if (query == null || query.isEmpty) return false;
    _searchCtrl.text = query;
    widget.onExternalQueryHandled?.call();
    unawaited(_runSearch(kind: widget.externalJMTag ? 'tag' : 'search'));
    return true;
  }

  @override
  void dispose() {
    _toastTimer?.cancel();
    _feed?.dispose();
    _scroll.removeListener(_handleScrollDepth);
    _scroll.dispose();
    _searchFocus.removeListener(_handleSearchFocusChange);
    _searchFocus.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _runSearch({String? kind}) {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty && !_inSearchMode && _feed != null) return Future.value();
    _query = q;
    // 流接口把编号和数字关键词分开。只对用户直接提交的编号做识别，外部意图保持原义。
    _searchKind = widget.api.browse == null
        ? 'search'
        : kind ??
              (_jmNumber.hasMatch(q) && _eligible('id').any(_selected)
                  ? 'id'
                  : 'search');
    if (_jmScope) _selectedSource = 'all';
    if (!widget.incognito && q.isNotEmpty) {
      if (widget.api.reliability != null) {
        unawaited(
          _recordSearchHistory(
            query: q,
            kind: _searchKind,
            sourceId: _selectedSource == 'all' ? '' : _selectedSource,
          ),
        );
      } else if (!_jmScope) {
        final next = List<SearchHistoryItem>.of(_searchHistory)
          ..removeWhere((item) => item.query == q)
          ..insert(0, SearchHistoryItem(query: q, kind: _searchKind));
        if (next.length > 8) next.removeRange(8, next.length);
        _searchHistory = next;
      }
    }
    if (_scroll.hasClients && _scroll.offset > 0) {
      _deepScrolled = false;
      _scroll.jumpTo(0);
    }
    return _load();
  }

  void _selectSource(String id) {
    final feed = _feed;
    if (id == _selectedSource && feed != null) return;
    setState(() {
      _selectedSource = id;
      _error = null;
    });
    if (feed != null) {
      unawaited(feed.include(_eligible(_operation).where(_selected)));
    } else {
      unawaited(_inSearchMode ? _runSearch() : _load());
    }
  }

  Future<void> _load({int page = 1}) async {
    final ticket = ++_requestTicket;
    final api = widget.api.browse;
    _feed?.dispose();
    final feed = api == null
        ? null
        : _DiscoverFeed(
            api,
            _operation,
            _effectiveQuery,
            () => setState(() {}),
            period: _effectivePeriod,
          );
    final sources = _eligible(_operation);
    if (!sources.any(_selected)) _selectedSource = 'all';
    setState(() {
      _feed = feed;
      _page = page;
      _error = null;
      _loading = feed == null;
      _showWarnings = false;
      _items = const [];
      _searchStatuses = const [];
      _discoverWarnings = const [];
      _revealedBookKeys.clear();
      _multiSelectMode = false;
      _selectedBookKeys.clear();
    });
    if (feed != null) return feed.include(sources.where(_selected));
    // 整包旧接口没有单源取消：此轮允许集只能缩小，重启来源也不接收旧请求的迟到结果。
    _legacySources = sources.where(_selected).map((s) => s.id).toSet();

    try {
      if (_inSearchMode) {
        final response = await widget.api.search(
          query: _query,
          sourceId: _selectedSource,
          page: 1,
        );
        if (!mounted || ticket != _requestTicket) return;
        _items = response.items;
        _searchStatuses = response.sourceResults;
      } else {
        final response = await widget.api.discover(
          sourceId: _selectedSource,
          kind: _kind,
          page: page,
        );
        if (!mounted || ticket != _requestTicket) return;
        _items = response.items;
        _discoverWarnings = response.errors;
      }
    } catch (e) {
      if (!mounted || ticket != _requestTicket) return;
      _error = e.toString();
    }
    _filterLegacy(_legacySources);
    setState(() => _loading = false);
  }

  Set<String> _legacySources = {};

  void _filterLegacy(Set<String> enabled) {
    _items = _items.where((item) => enabled.contains(item.sourceId)).toList();
    _searchStatuses = _searchStatuses
        .where((status) => enabled.contains(status.sourceId))
        .toList();
    _discoverWarnings = _discoverWarnings.where((warning) {
      final id = warning.split(':').first;
      return !widget.sources.any((s) => s.id == id && !enabled.contains(id));
    }).toList();
  }

  void _loadPage(_SourcePage page) {
    final feed = _feed;
    if (feed == null) return;
    setState(() => unawaited(feed.loadPage(page)));
  }

  String _buildShortcutLabel() {
    final op = _operation;
    return switch (op) {
      'ranking' => '排行榜 · ${_periodLabelOf(_rankingPeriod)}',
      'category' => '分类 · ${_categoryLabelOf(_jmCategory)}',
      'weekly' => '每周推荐',
      'tag' => '标签 · $_query',
      'id' =>
        _query.toUpperCase().startsWith('JM')
            ? _query.toUpperCase()
            : 'JM$_query',
      _ => _query,
    };
  }

  Future<void> _saveCurrentAsShortcut() async {
    final fav = widget.api.discoverFav;
    if (fav == null || !_canSaveShortcut) return;
    final op = _operation;
    final draft = SearchShortcut(
      label: _buildShortcutLabel(),
      kind: op,
      query: _effectiveQuery,
      period: _effectivePeriod,
      sourceId: _jmScope ? 'JM' : _selectedSource,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      await fav.saveSearchShortcut(draft);
      final fresh = await fav.listSearchShortcuts();
      if (!mounted) return;
      setState(() => _shortcuts = fresh);
      _showToast('已存为快捷方式');
    } catch (_) {
      _showToast('保存快捷方式失败');
    }
  }

  Future<void> _deleteShortcut(SearchShortcut shortcut) async {
    final fav = widget.api.discoverFav;
    if (fav == null) return;
    try {
      JoveHaptics.play(context, JoveHapticCue.selection);
      final fresh = await fav.deleteSearchShortcut(shortcut.id);
      if (!mounted) return;
      setState(() => _shortcuts = fresh);
    } catch (_) {
      _showToast('删除快捷方式失败');
    }
  }

  void _replayShortcut(SearchShortcut sc) {
    JoveHaptics.play(context, JoveHapticCue.selection);
    final kind = sc.kind.isEmpty ? 'search' : sc.kind;
    if (kind == 'ranking' || kind == 'category' || kind == 'weekly') {
      _searchCtrl.clear();
      _query = '';
      _kind = kind;
      if (kind == 'ranking' && sc.period.isNotEmpty) {
        _rankingPeriod = sc.period;
      } else if (kind == 'category') {
        _jmCategory = sc.query.isEmpty ? 'all' : sc.query;
      }
      if (sc.sourceId.isNotEmpty &&
          sc.sourceId != 'all' &&
          _eligible(kind).any((s) => s.id == sc.sourceId)) {
        _selectedSource = sc.sourceId;
      } else {
        _selectedSource = 'all';
      }
      if (_scroll.hasClients && _scroll.offset > 0) {
        _deepScrolled = false;
        _scroll.jumpTo(0);
      }
      unawaited(_load());
      return;
    }

    // 搜索/标签/编号类快捷方式：显式透传原 kind，纯数字 search 绝不变 id 直查。
    _searchCtrl.text = sc.query;
    if (kind != 'tag' &&
        kind != 'id' &&
        sc.sourceId.isNotEmpty &&
        sc.sourceId != 'all' &&
        _eligible(kind).any((s) => s.id == sc.sourceId)) {
      _selectedSource = sc.sourceId;
    } else {
      _selectedSource = 'all';
    }
    unawaited(_runSearch(kind: kind));
  }

  Future<void> _quickAddToShelf(MangaSummary item) async {
    final key = _bookKeyOf(item);
    if (_effectiveShelfKeys.contains(key)) {
      _showToast('已在书架');
      return;
    }
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      await widget.api.saveToShelf(
        ShelfEntry(
          bookKey: key,
          sourceId: item.sourceId,
          bookId: item.bookId,
          title: item.title,
          coverUrl: item.coverUrl,
          altCoverUrl: item.altCoverUrl,
          authors: item.authors,
          tags: item.tags,
          defaultMode: item.defaultMode,
          category: '默认',
          addedAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      if (!mounted) return;
      setState(() {
        _localAddedShelfKeys.add(key);
        _loadedShelfKeys = <String>{..._loadedShelfKeys, key};
      });
      widget.onShelfChanged?.call();
      _showToast('已加入书架');
    } catch (_) {
      _showToast('加入书架失败');
    }
  }

  Future<void> _quickToggleReadLater(MangaSummary item) async {
    final fav = widget.api.discoverFav;
    if (fav == null) return;
    final key = _bookKeyOf(item);
    final inReadLater = _effectiveReadLaterKeys.contains(key);
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      final updated = inReadLater
          ? await fav.removeReadLater(<String>[key])
          : await fav.upsertReadLater(<ReadLaterEntry>[
              ReadLaterEntry.fromSummary(item),
            ]);
      if (!mounted) return;
      setState(() {
        _loadedReadLaterKeys = updated.map((e) => e.bookKey).toSet();
      });
      widget.onReadLaterChanged?.call();
      _showToast(inReadLater ? '已移出稍后阅读' : '已加入稍后阅读');
    } catch (_) {
      _showToast('稍后阅读状态未能更新');
    }
  }

  Future<void> _quickAddBlockRule({
    required String pattern,
    required String matchType,
    required String scope,
    required String label,
  }) async {
    final fav = widget.api.discoverFav;
    if (fav == null) return;
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      await fav.saveBlockRule(
        KeywordBlockRule(
          pattern: pattern,
          matchType: matchType,
          scope: scope,
          enabled: true,
        ),
      );
      final fresh = await fav.listBlockRules();
      if (!mounted) return;
      setState(() => _blockRules = fresh);
      _showToast('已屏蔽$label');
    } catch (_) {
      _showToast('添加屏蔽规则失败');
    }
  }

  void _enterMultiSelectWith(MangaSummary item) {
    final key = _bookKeyOf(item);
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() {
      _multiSelectMode = true;
      _selectedBookKeys
        ..clear()
        ..add(key);
    });
  }

  void _toggleCardSelection(MangaSummary item) {
    if (_batchSubmitting) return;
    final key = _bookKeyOf(item);
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() {
      if (!_selectedBookKeys.remove(key)) {
        _selectedBookKeys.add(key);
      }
    });
  }

  void _exitMultiSelect() {
    if (_batchSubmitting) return;
    setState(() {
      _multiSelectMode = false;
      _selectedBookKeys.clear();
    });
  }

  Future<void> _batchAddShelf(List<MangaSummary> visibleItems) async {
    if (_batchSubmitting) return;
    final targets = visibleItems
        .where((item) => _selectedBookKeys.contains(_bookKeyOf(item)))
        .toList();
    if (targets.isEmpty) return;
    setState(() => _batchSubmitting = true);
    var added = 0;
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      final existing = _effectiveShelfKeys;
      final newlyAddedKeys = <String>{};
      for (final item in targets) {
        final key = _bookKeyOf(item);
        if (existing.contains(key)) continue;
        await widget.api.saveToShelf(
          ShelfEntry(
            bookKey: key,
            sourceId: item.sourceId,
            bookId: item.bookId,
            title: item.title,
            coverUrl: item.coverUrl,
            altCoverUrl: item.altCoverUrl,
            authors: item.authors,
            tags: item.tags,
            defaultMode: item.defaultMode,
            category: '默认',
            addedAtMs: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        newlyAddedKeys.add(key);
        added++;
      }
      if (!mounted) return;
      setState(() {
        _localAddedShelfKeys.addAll(newlyAddedKeys);
        _loadedShelfKeys = <String>{..._loadedShelfKeys, ...newlyAddedKeys};
        _batchSubmitting = false;
        _multiSelectMode = false;
        _selectedBookKeys.clear();
      });
      if (added > 0) widget.onShelfChanged?.call();
      _showToast(added > 0 ? '已批量加入书架（$added 本）' : '所选作品均已在书架');
    } catch (_) {
      if (mounted) {
        setState(() => _batchSubmitting = false);
        _showToast('批量加入书架失败');
      }
    }
  }

  Future<void> _batchAddReadLater(List<MangaSummary> visibleItems) async {
    final fav = widget.api.discoverFav;
    if (fav == null || _batchSubmitting) return;
    final targets = visibleItems
        .where((item) => _selectedBookKeys.contains(_bookKeyOf(item)))
        .toList();
    if (targets.isEmpty) return;
    setState(() => _batchSubmitting = true);
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      final entries = targets.map(ReadLaterEntry.fromSummary).toList();
      final updated = await fav.upsertReadLater(entries);
      if (!mounted) return;
      setState(() {
        _loadedReadLaterKeys = updated.map((e) => e.bookKey).toSet();
        _batchSubmitting = false;
        _multiSelectMode = false;
        _selectedBookKeys.clear();
      });
      widget.onReadLaterChanged?.call();
      _showToast('已加入稍后阅读（${targets.length} 本）');
    } catch (_) {
      if (mounted) {
        setState(() => _batchSubmitting = false);
        _showToast('批量加入稍后阅读失败');
      }
    }
  }

  void _openBlockRulesSheet() {
    final fav = widget.api.discoverFav;
    if (fav == null) return;
    unawaited(
      KeywordBlockSheet.show(
        context,
        discoverFav: fav,
        initialRules: _blockRules,
        onRulesChanged: (rules) {
          if (mounted) setState(() => _blockRules = rules);
        },
      ),
    );
  }

  void _openBlockedReasonsSheet(List<MangaSummary> rawItems) {
    unawaited(
      BlockedReasonsSheet.show(
        context,
        allItems: rawItems,
        initialRules: _blockRules,
        initialRevealedKeys: _revealedBookKeys,
        discoverFav: widget.api.discoverFav,
        onRevealBook: (bookKey) {
          if (mounted) setState(() => _revealedBookKeys.add(bookKey));
        },
        onRevealAll: () {
          if (!mounted) return;
          setState(() {
            for (final item in rawItems) {
              _revealedBookKeys.add(_bookKeyOf(item));
            }
          });
        },
        onRulesChanged: (rules) {
          if (mounted) setState(() => _blockRules = rules);
        },
      ),
    );
  }

  void _showCardQuickSheet(MangaSummary item) {
    final key = _bookKeyOf(item);
    final inShelf = _effectiveShelfKeys.contains(key);
    final inReadLater = _effectiveReadLaterKeys.contains(key);
    final hasFav = widget.api.discoverFav != null;
    JoveHaptics.play(context, JoveHapticCue.selection);
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Colors.transparent,
        builder: (sheetCtx) {
          final colors = JoveColors.of(sheetCtx);
          final sheetBg = colors.isAmoled
              ? colors.surfaceContainerHigh
              : colors.surface;
          final groupBg = colors.isAmoled
              ? colors.surfaceContainer
              : colors.surfaceContainerLow;
          return Material(
            key: const Key('discover-card-quick-sheet'),
            color: sheetBg,
            shape: RoundedRectangleBorder(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(22),
              ),
              side: BorderSide(color: colors.hairline, width: 0.9),
            ),
            clipBehavior: Clip.antiAlias,
            child: SafeArea(
              top: false,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: colors.subtle.withValues(alpha: 0.36),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: colors.hairline,
                              width: 0.85,
                            ),
                          ),
                          child: JoveCoverImage(
                            api: widget.api,
                            sourceId: item.sourceId,
                            bookId: item.bookId,
                            coverUrl: item.coverUrl,
                            altCoverUrl: item.altCoverUrl,
                            title: item.title,
                            width: 44,
                            height: 64,
                            radius: 7.5,
                            showShadow: false,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: ShapeDecoration(
                                  color: colors.accentContainer,
                                  shape: StadiumBorder(
                                    side: BorderSide(
                                      color: colors.accent.withValues(
                                        alpha: colors.isDark ? 0.42 : 0.28,
                                      ),
                                      width: 0.8,
                                    ),
                                  ),
                                ),
                                child: Text(
                                  item.sourceId,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: colors.onAccentContainer,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 5),
                              Text(
                                item.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.15,
                                  color: colors.ink,
                                  height: 1.25,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    JoveSurfaceCard(
                      color: groupBg,
                      radius: 14,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _QuickSheetActionRow(
                            actionKey: const Key('quick-sheet-add-shelf'),
                            icon: inShelf
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            iconColor: inShelf ? colors.accent : colors.ink,
                            label: inShelf ? '已在书架' : '加入书架（默认分类）',
                            onTap: () {
                              Navigator.of(sheetCtx).pop();
                              unawaited(_quickAddToShelf(item));
                            },
                          ),
                          if (hasFav) ...[
                            Divider(
                              height: 1,
                              indent: 40,
                              endIndent: 8,
                              thickness: 0.7,
                              color: colors.hairline,
                            ),
                            _QuickSheetActionRow(
                              actionKey: const Key(
                                'quick-sheet-toggle-readlater',
                              ),
                              icon: inReadLater
                                  ? Icons.watch_later_rounded
                                  : Icons.watch_later_outlined,
                              iconColor: inReadLater ? colors.ok : colors.ink,
                              label: inReadLater ? '移出稍后阅读' : '加入稍后阅读',
                              onTap: () {
                                Navigator.of(sheetCtx).pop();
                                unawaited(_quickToggleReadLater(item));
                              },
                            ),
                          ],
                          Divider(
                            height: 1,
                            indent: 40,
                            endIndent: 8,
                            thickness: 0.7,
                            color: colors.hairline,
                          ),
                          _QuickSheetActionRow(
                            actionKey: const Key(
                              'quick-sheet-enter-multiselect',
                            ),
                            icon: Icons.checklist_rounded,
                            iconColor: colors.ink,
                            label: '多选当前结果',
                            onTap: () {
                              Navigator.of(sheetCtx).pop();
                              _enterMultiSelectWith(item);
                            },
                          ),
                        ],
                      ),
                    ),
                    if (hasFav &&
                        (item.authors.isNotEmpty || item.tags.isNotEmpty)) ...[
                      const SizedBox(height: 14),
                      Text(
                        '快捷屏蔽作者或标签',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: colors.muted,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final author in item.authors)
                            ActionChip(
                              key: Key('quick-block-author-$author'),
                              backgroundColor: groupBg,
                              side: BorderSide(
                                color: colors.hairline,
                                width: 0.85,
                              ),
                              shape: const StadiumBorder(),
                              avatar: Icon(
                                Icons.person_off_outlined,
                                size: 14.5,
                                color: colors.warning,
                              ),
                              label: Text(
                                '作者：$author',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: colors.ink,
                                ),
                              ),
                              onPressed: () {
                                Navigator.of(sheetCtx).pop();
                                unawaited(
                                  _quickAddBlockRule(
                                    pattern: author,
                                    matchType: 'contains',
                                    scope: 'author',
                                    label: '作者「$author」',
                                  ),
                                );
                              },
                            ),
                          for (final tag in item.tags.take(12))
                            ActionChip(
                              key: Key('quick-block-tag-$tag'),
                              backgroundColor: groupBg,
                              side: BorderSide(
                                color: colors.hairline,
                                width: 0.85,
                              ),
                              shape: const StadiumBorder(),
                              avatar: Icon(
                                Icons.block_rounded,
                                size: 14.5,
                                color: colors.warning,
                              ),
                              label: Text(
                                JoveTagTranslations.translate(
                                  tag,
                                  enabled: widget.translateTags,
                                ),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: colors.ink,
                                ),
                              ),
                              onPressed: () {
                                Navigator.of(sheetCtx).pop();
                                unawaited(
                                  _quickAddBlockRule(
                                    pattern: tag,
                                    matchType: 'tag_exact',
                                    scope: 'tag',
                                    label:
                                        '标签「${JoveTagTranslations.translate(tag, enabled: widget.translateTags)}」',
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final sources = _eligible(_operation).toList();
    final feed = _feed;
    final pages = <_SourcePage>[
      for (final source in sources.where(_selected)) ?feed?.pages[source.id],
    ];
    final rawItems = feed == null
        ? _items
        : [
            for (final item in feed.items)
              if (_selectedSource == 'all' || _selectedSource == item.sourceId)
                item,
          ];
    // 状态按来源顺序，正文按实际到达顺序。慢源只能在末尾增加分组或封面。
    final rawGroups = <String, List<MangaSummary>>{};
    for (final item in rawItems) {
      (rawGroups[item.sourceId] ??= []).add(item);
    }

    final visibleItems = <MangaSummary>[];
    var blockedCount = 0;
    if (_blockRules.isEmpty) {
      visibleItems.addAll(rawItems);
    } else {
      for (final item in rawItems) {
        final key = _bookKeyOf(item);
        if (!_revealedBookKeys.contains(key) &&
            JoveKeywordBlocker.evaluate(item, _blockRules).isNotEmpty) {
          blockedCount++;
        } else {
          visibleItems.add(item);
        }
      }
    }

    final visibleGroups = <String, List<MangaSummary>>{};
    for (final item in visibleItems) {
      (visibleGroups[item.sourceId] ??= []).add(item);
    }

    final shelfKeys = _effectiveShelfKeys;
    final readLaterKeys = _effectiveReadLaterKeys;
    final inShellPane =
        context.findAncestorWidgetOfExactType<JovePaneStack>() != null;
    final bottomPad = MediaQuery.paddingOf(context).bottom;

    return PopScope(
      canPop: !_multiSelectMode || _batchSubmitting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _multiSelectMode && !_batchSubmitting) {
          _exitMultiSelect();
        }
      },
      child: SafeArea(
        bottom: false,
        child: Stack(
          fit: StackFit.expand,
          children: [
            RefreshIndicator(
              onRefresh: () => _load(page: _page),
              color: colors.accent,
              backgroundColor: colors.surface,
              child: CustomScrollView(
                controller: _scroll,
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                slivers: [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _searchBar(colors),
                          if (_shortcuts.isNotEmpty) _shortcutsBar(colors),
                          if (_shouldShowSearchHistory)
                            _recentSearchBar(colors),
                          if (!_jmScope) _sourceBar(sources),
                          if (!_inSearchMode) ...[
                            _listingBar(colors),
                            if (_kind == 'ranking') _rankingPeriodBar(colors),
                            if (_kind == 'category') _categorySubBar(colors),
                          ] else if (widget.api.discoverFav != null)
                            _searchToolsBar(colors),
                          if (_showWarnings && _discoverWarnings.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 6, bottom: 2),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: colors.warning.withValues(
                                    alpha: colors.isDark ? 0.10 : 0.08,
                                  ),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: colors.warning.withValues(
                                      alpha: 0.30,
                                    ),
                                    width: 0.85,
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 7,
                                  ),
                                  child: Text(
                                    _discoverWarnings.join('\n'),
                                    maxLines: 4,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colors.ink,
                                      height: 1.4,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          if (pages.isNotEmpty || _searchStatuses.isNotEmpty)
                            _statusBar(colors, pages, rawGroups),
                          if (blockedCount > 0)
                            _blockedBanner(colors, blockedCount, rawItems),
                        ],
                      ),
                    ),
                  ),
                  if (visibleItems.isEmpty)
                    _empty(
                      colors,
                      pages,
                      blockedCount: blockedCount,
                      rawItems: rawItems,
                    )
                  else ...[
                    if (_grouped)
                      _groupList(
                        colors,
                        visibleGroups,
                        shelfKeys: shelfKeys,
                        readLaterKeys: readLaterKeys,
                      )
                    else
                      _grid(
                        visibleItems,
                        shelfKeys: shelfKeys,
                        readLaterKeys: readLaterKeys,
                      ),
                    if (feed == null && !_inSearchMode) _legacyPager(colors),
                    if (feed != null &&
                        !_grouped &&
                        pages.any((p) => p.canAdvance(feed.kind)))
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Wrap(
                            alignment: WrapAlignment.center,
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final page in pages)
                                if (page.canAdvance(feed.kind))
                                  _nextButton(
                                    page,
                                    showSource: pages.length > 1,
                                  ),
                            ],
                          ),
                        ),
                      ),
                    SliverToBoxAdapter(
                      child: SizedBox(
                        height: bottomPad + (_multiSelectMode ? 156 : 98),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (_multiSelectMode)
              Positioned(
                left: 12,
                right: 12,
                bottom: bottomPad + (inShellPane ? 84 : 14),
                child: _buildBatchBar(colors, visibleItems),
              ),
            if (_toastMessage != null)
              Positioned(
                top: 14,
                left: 24,
                right: 24,
                child: IgnorePointer(
                  child: Center(
                    child: JoveGlassSurface(
                      radius: 18,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 9,
                      ),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          _toastMessage!,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: colors.ink,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _searchBar(JoveColors colors) {
    final jm =
        _feed == null ||
        _eligible('id').any((s) => _selected(s) && s.id == 'JM');
    final focused = _searchFocus.hasFocus;
    final fill = focused
        ? (colors.isAmoled ? colors.surfaceContainer : colors.surface)
        : colors.surfaceContainerLow;
    return AnimatedContainer(
      duration: JoveMotion.duration(context, JoveMotion.contact),
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.fromLTRB(13, 0, 5, 0),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: focused ? colors.accent : colors.hairline,
          width: focused ? 1.25 : 1.0,
        ),
      ),
      child: Row(
        children: [
          ExcludeSemantics(
            child: Icon(
              _operation == 'tag' ? Icons.sell_outlined : Icons.search_rounded,
              size: 18.5,
              color: focused ? colors.accent : colors.muted,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              key: const Key('discover-search-input'),
              controller: _searchCtrl,
              focusNode: _searchFocus,
              textInputAction: TextInputAction.search,
              cursorColor: colors.accent,
              onSubmitted: (_) => unawaited(_runSearch()),
              onChanged: (text) {
                if (text.isEmpty && _inSearchMode && _feed != null) {
                  unawaited(_runSearch());
                } else if (widget.api.reliability != null) {
                  setState(() {});
                }
              },
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: colors.ink,
              ),
              decoration: InputDecoration(
                filled: false,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 11),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                hintText: jm ? '搜索漫画或输入 JM 编号…' : '搜索漫画…',
                hintStyle: TextStyle(fontSize: 13.5, color: colors.subtle),
              ),
            ),
          ),
          ValueListenableBuilder(
            valueListenable: _searchCtrl,
            builder: (_, value, _) => value.text.isEmpty && !_inSearchMode
                ? const SizedBox.shrink()
                : IconButton(
                    key: const Key('discover-search-clear'),
                    tooltip: '清空搜索',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 38,
                      minHeight: 44,
                    ),
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.close_rounded,
                      size: 17.5,
                      color: colors.muted,
                    ),
                    onPressed: () {
                      _searchCtrl.clear();
                      unawaited(_runSearch());
                    },
                  ),
          ),
          ValueListenableBuilder(
            valueListenable: _searchCtrl,
            builder: (_, value, _) {
              final hasDraft = value.text.trim().isNotEmpty || focused;
              return TextButton(
                key: const Key('discover-search-submit'),
                style: TextButton.styleFrom(
                  foregroundColor: hasDraft
                      ? colors.onAccentContainer
                      : colors.accent,
                  backgroundColor: hasDraft
                      ? colors.accentContainer
                      : Colors.transparent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 6,
                  ),
                  minimumSize: const Size(48, 36),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                onPressed: () => unawaited(_runSearch()),
                child: const Text(
                  '搜索',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _shortcutsBar(JoveColors colors) {
    final maxChipTextWidth = math.max(
      110.0,
      MediaQuery.sizeOf(context).width - 116.0,
    );
    return Padding(
      key: const Key('discover-shortcuts-bar'),
      padding: const EdgeInsets.only(top: 5),
      child: _horizontal([
        for (final sc in _shortcuts)
          _SearchShortcutChip(
            shortcut: sc,
            colors: colors,
            maxTextWidth: maxChipTextWidth,
            onTap: () => _replayShortcut(sc),
            onDelete: () => unawaited(_deleteShortcut(sc)),
          ),
      ]),
    );
  }

  bool get _shouldShowSearchHistory =>
      !widget.incognito &&
      _searchHistory.isNotEmpty &&
      (widget.api.reliability != null
          ? (!_deepScrolled ||
                !_inSearchMode ||
                _searchCtrl.text.trim().isEmpty ||
                _searchFocus.hasFocus)
          : !_inSearchMode);

  Widget _recentSearchBar(JoveColors colors) {
    final maxChipTextWidth = math.max(
      110.0,
      MediaQuery.sizeOf(context).width - 108.0,
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 2),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final item in _searchHistory)
            _SearchHistoryChip(
              item: item,
              colors: colors,
              maxTextWidth: maxChipTextWidth,
              onTap: () {
                final targetKind = item.kind.isEmpty ? 'search' : item.kind;
                _searchCtrl.text = item.query;
                if (item.sourceId.isNotEmpty &&
                    _eligible(targetKind).any((s) => s.id == item.sourceId)) {
                  _selectedSource = item.sourceId;
                }
                unawaited(_runSearch(kind: targetKind));
              },
              onDelete: () => unawaited(_deleteSearchHistoryItem(item)),
            ),
          TextButton(
            key: const Key('discover-clear-search-history'),
            onPressed: () => unawaited(_clearSearchHistory()),
            style: TextButton.styleFrom(
              foregroundColor: colors.subtle,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: const Size(44, 30),
              textStyle: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
            child: const Text('清空'),
          ),
        ],
      ),
    );
  }

  Widget _horizontal(List<Widget> children, {double spacing = 8}) =>
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(spacing: spacing, children: children),
      );

  Widget _sourceBar(List<SourceDescriptor> sources) => Padding(
    padding: const EdgeInsets.only(top: 3),
    child: _horizontal(spacing: 7, [
      _SourceChip(
        key: const Key('source-chip-all'),
        label: '全部源',
        selected: _selectedSource == 'all',
        onTap: () => _selectSource('all'),
      ),
      for (final src in sources)
        _SourceChip(
          key: Key('source-chip-${src.id}'),
          label: src.name,
          selected: _selectedSource == src.id,
          onTap: () => _selectSource(src.id),
        ),
    ]),
  );

  Widget _listingBar(JoveColors colors) {
    final hasBrowse = widget.api.browse != null;
    final hasFav = widget.api.discoverFav != null;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Wrap(
        spacing: 4,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final kind in ['popular', 'latest'])
            if (_feed == null ||
                _eligible(kind).any(_selected) ||
                (_kind != 'popular' &&
                    _kind != 'latest' &&
                    _eligible(kind).isNotEmpty))
              _KindPill(
                pillKey: Key('discover-kind-$kind'),
                label: kind == 'popular' ? '热门' : '最新',
                selected: _kind == kind,
                onTap: () {
                  if (_kind == kind && _feed != null) return;
                  _kind = kind;
                  unawaited(_load());
                },
              ),
          if (hasBrowse)
            for (final (kind, label) in const [
              ('ranking', '排行榜'),
              ('category', '分类'),
              ('weekly', '每周推荐'),
            ])
              if (_eligible(kind).isNotEmpty)
                _KindPill(
                  pillKey: Key('discover-kind-$kind'),
                  label: label,
                  selected: _kind == kind,
                  onTap: () {
                    if (_kind == kind && _feed != null) return;
                    _kind = kind;
                    unawaited(_load());
                  },
                ),
          if (_canSaveShortcut) _saveShortcutButton(colors),
          if (hasFav) _blockRulesButton(colors),
          if (_discoverWarnings.isNotEmpty)
            TextButton.icon(
              onPressed: () => setState(() => _showWarnings = !_showWarnings),
              style: TextButton.styleFrom(
                foregroundColor: colors.warning,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: const Size(48, 34),
              ),
              icon: const Icon(Icons.info_outline_rounded, size: 15.5),
              label: Text(
                '${_discoverWarnings.length} 源异常',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                  color: colors.warning,
                ),
              ),
            ),
          if (_feed == null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                '第 $_page 页',
                style: TextStyle(
                  fontSize: 12,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                  color: colors.muted,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _searchToolsBar(JoveColors colors) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (_canSaveShortcut) _saveShortcutButton(colors),
        _blockRulesButton(colors),
      ],
    ),
  );

  Widget _saveShortcutButton(JoveColors colors) => TextButton.icon(
    key: const Key('discover-save-shortcut-button'),
    onPressed: () => unawaited(_saveCurrentAsShortcut()),
    style: TextButton.styleFrom(
      foregroundColor: colors.accent,
      backgroundColor: colors.accent.withValues(
        alpha: colors.isDark ? 0.11 : 0.08,
      ),
      side: BorderSide(
        color: colors.accent.withValues(alpha: colors.isDark ? 0.34 : 0.24),
        width: 0.85,
      ),
      shape: const StadiumBorder(),
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
      minimumSize: const Size(48, 34),
    ),
    icon: const Icon(Icons.bookmark_add_outlined, size: 15),
    label: const Text(
      '存为快捷方式',
      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    ),
  );

  Widget _blockRulesButton(JoveColors colors) {
    final activeCount = _blockRules.where((r) => r.enabled).length;
    final active = activeCount > 0;
    return IconButton(
      key: const Key('discover-block-rules-button'),
      tooltip: active ? '屏蔽规则（已启用 $activeCount 条）' : '屏蔽规则',
      style: IconButton.styleFrom(
        backgroundColor: active
            ? colors.accentContainer.withValues(alpha: 0.85)
            : Colors.transparent,
        minimumSize: const Size(42, 42),
        tapTargetSize: MaterialTapTargetSize.padded,
      ),
      onPressed: _openBlockRulesSheet,
      icon: Icon(
        active ? Icons.shield_rounded : Icons.shield_outlined,
        size: 18.5,
        color: active ? colors.onAccentContainer : colors.muted,
      ),
    );
  }

  Widget _rankingPeriodBar(JoveColors colors) => Padding(
    key: const Key('discover-ranking-period-bar'),
    padding: const EdgeInsets.only(top: 3),
    child: _horizontal(spacing: 7, [
      for (final (period, label) in _kJmRankingPeriods)
        _SubFilterPill(
          pillKey: Key('discover-period-$period'),
          label: label,
          selected: _rankingPeriod == period,
          colors: colors,
          onTap: () {
            if (_rankingPeriod == period && _feed != null) return;
            _rankingPeriod = period;
            unawaited(_load());
          },
        ),
    ]),
  );

  Widget _categorySubBar(JoveColors colors) => Padding(
    key: const Key('discover-category-bar'),
    padding: const EdgeInsets.only(top: 6, bottom: 2),
    child: _horizontal(spacing: 7, [
      for (final (cat, label) in _kJmCategories)
        _SubFilterPill(
          pillKey: Key('discover-cat-$cat'),
          label: label,
          selected: _jmCategory == cat,
          colors: colors,
          onTap: () {
            if (_jmCategory == cat && _feed != null) return;
            _jmCategory = cat;
            unawaited(_load());
          },
        ),
    ]),
  );

  Widget _blockedBanner(
    JoveColors colors,
    int blockedCount,
    List<MangaSummary> rawItems,
  ) {
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 2),
      child: Material(
        color: colors.warning.withValues(alpha: colors.isDark ? 0.11 : 0.09),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: colors.warning.withValues(alpha: 0.34),
            width: 0.9,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const Key('discover-blocked-banner'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => _openBlockedReasonsSheet(rawItems),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 38),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  Icon(Icons.shield_outlined, size: 16, color: colors.warning),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '已按规则过滤 $blockedCount 本 · 查看原因',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        color: colors.warning,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: colors.warning,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBatchBar(JoveColors colors, List<MangaSummary> visibleItems) {
    final visibleKeys = visibleItems.map(_bookKeyOf).toSet();
    final selectedVisibleCount = _selectedBookKeys
        .where(visibleKeys.contains)
        .length;
    final allVisibleSelected =
        visibleKeys.isNotEmpty && selectedVisibleCount == visibleKeys.length;
    final hasFav = widget.api.discoverFav != null;

    return JoveGlassSurface(
      key: const Key('discover-batch-bar'),
      radius: 20,
      blurSigma: 12,
      shadowStrength: 0.9,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 6,
        children: [
          Wrap(
            spacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                key: const Key('discover-batch-select-all'),
                style: TextButton.styleFrom(
                  foregroundColor: colors.accent,
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(48, 36),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                ),
                onPressed: _batchSubmitting || visibleKeys.isEmpty
                    ? null
                    : () {
                        JoveHaptics.play(context, JoveHapticCue.selection);
                        setState(() {
                          if (allVisibleSelected) {
                            _selectedBookKeys.removeAll(visibleKeys);
                          } else {
                            // 只把当前时刻已加载且可见的卡片加入勾选集合，慢源后续批次不会自动混入。
                            _selectedBookKeys.addAll(visibleKeys);
                          }
                        });
                      },
                child: Text(allVisibleSelected ? '清空' : '全选可见'),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: ShapeDecoration(
                  color: colors.surfaceContainerLow,
                  shape: StadiumBorder(
                    side: BorderSide(color: colors.hairline, width: 0.85),
                  ),
                ),
                child: Text(
                  '已选 $selectedVisibleCount 本',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                    color: colors.ink,
                  ),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton(
                key: const Key('discover-batch-add-shelf'),
                style: FilledButton.styleFrom(
                  backgroundColor: colors.accent,
                  foregroundColor: colors.onAccent,
                  disabledBackgroundColor: colors.surfaceContainerHighest
                      .withValues(alpha: 0.65),
                  disabledForegroundColor: colors.subtle,
                  minimumSize: const Size(88, 38),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 8,
                  ),
                  shape: const StadiumBorder(),
                  textStyle: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                onPressed: _batchSubmitting || selectedVisibleCount == 0
                    ? null
                    : () => unawaited(_batchAddShelf(visibleItems)),
                child: const Text('批量加入书架'),
              ),
              if (hasFav)
                OutlinedButton(
                  key: const Key('discover-batch-add-readlater'),
                  style: OutlinedButton.styleFrom(
                    backgroundColor: colors.accentContainer,
                    foregroundColor: colors.onAccentContainer,
                    disabledBackgroundColor: colors.surfaceContainerLow,
                    disabledForegroundColor: colors.subtle,
                    side: BorderSide(
                      color: selectedVisibleCount == 0 || _batchSubmitting
                          ? colors.hairline
                          : colors.accent.withValues(
                              alpha: colors.isDark ? 0.45 : 0.30,
                            ),
                      width: 0.85,
                    ),
                    minimumSize: const Size(88, 38),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 8,
                    ),
                    shape: const StadiumBorder(),
                    textStyle: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  onPressed: _batchSubmitting || selectedVisibleCount == 0
                      ? null
                      : () => unawaited(_batchAddReadLater(visibleItems)),
                  child: const Text('批量加入稍后读'),
                ),
              IconButton(
                key: const Key('discover-batch-exit'),
                tooltip: '退出多选',
                onPressed: _batchSubmitting ? null : _exitMultiSelect,
                icon: Icon(Icons.close_rounded, size: 20, color: colors.muted),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _statusBar(
    JoveColors colors,
    List<_SourcePage> pages,
    Map<String, List<MangaSummary>> groups,
  ) {
    return Row(
      children: [
        Expanded(
          child: _horizontal(spacing: 6, [
            for (final status in _searchStatuses)
              _status(
                colors,
                status.sourceId,
                status.ok ? '${status.count}' : '失败',
                !status.ok
                    ? _SourceStatusTone.error
                    : (status.count == 0
                          ? _SourceStatusTone.empty
                          : _SourceStatusTone.ok),
              ),
            for (final page in pages) ...[
              _status(
                colors,
                page.source.id,
                page.label(groups[page.source.id]?.length ?? 0),
                page.toneOf(groups[page.source.id]?.length ?? 0),
              ),
              if (page.retryable)
                TextButton.icon(
                  key: Key('discover-retry-${page.source.id}'),
                  style: TextButton.styleFrom(
                    foregroundColor: colors.accent,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    minimumSize: const Size(48, 32),
                  ),
                  onPressed: () => _loadPage(page),
                  icon: const Icon(Icons.refresh_rounded, size: 15.5),
                  label: const Text(
                    '重试',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                ),
            ],
          ]),
        ),
        if (_jmScope)
          _keywordButton()
        else if (_selectedSource == 'all' &&
            (pages.length > 1 || _feed == null))
          IconButton(
            key: const Key('discover-view-toggle'),
            tooltip: _grouped ? '切换到混排' : '按来源分组',
            onPressed: () => setState(() {
              if (_inSearchMode) {
                _groupSearch = !_groupSearch;
              } else {
                _groupDiscover = !_groupDiscover;
              }
            }),
            icon: Icon(
              _grouped ? Icons.grid_view_rounded : Icons.view_carousel_outlined,
              size: 19.5,
              color: colors.accent,
            ),
          ),
      ],
    );
  }

  Widget _status(
    JoveColors colors,
    String id,
    String label,
    _SourceStatusTone tone,
  ) {
    final (dotColor, textColor, bg, border) = switch (tone) {
      _SourceStatusTone.ok => (
        colors.ok,
        colors.ink,
        colors.surfaceContainerLow,
        colors.hairline,
      ),
      _SourceStatusTone.loading => (
        colors.accent,
        colors.muted,
        colors.surfaceContainerLow,
        colors.hairline,
      ),
      _SourceStatusTone.empty => (
        colors.subtle,
        colors.muted,
        colors.surfaceContainerLow,
        colors.hairline,
      ),
      _SourceStatusTone.partial => (
        colors.warning,
        colors.warning,
        colors.warning.withValues(alpha: colors.isDark ? 0.12 : 0.09),
        colors.warning.withValues(alpha: 0.36),
      ),
      _SourceStatusTone.error => (
        colors.danger,
        colors.danger,
        colors.danger.withValues(alpha: colors.isDark ? 0.12 : 0.09),
        colors.danger.withValues(alpha: 0.36),
      ),
    };
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Center(
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: bg,
            shape: StadiumBorder(side: BorderSide(color: border, width: 0.85)),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ExcludeSemantics(
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 5.5),
                Text(
                  key: Key('search-status-$id'),
                  '${_jmScope ? _jmLabel : id}: $label',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                    color: textColor,
                    height: 1.15,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _keywordButton() => TextButton(
    onPressed: () => unawaited(_runSearch(kind: 'search')),
    child: const Text('搜这个词'),
  );

  Widget _empty(
    JoveColors colors,
    List<_SourcePage> pages, {
    required int blockedCount,
    required List<MangaSummary> rawItems,
  }) {
    final allBlocked =
        _error == null &&
        blockedCount > 0 &&
        !pages.any((page) => page.result == null);
    final message =
        _error ??
        (allBlocked
            ? '当前结果中的 $blockedCount 本作品均已被屏蔽规则过滤'
            : switch (pages) {
                [] when _jmScope => '$_jmLabel暂不可用',
                [] when _feed != null => '暂无可用来源，请检查来源设置',
                _ when pages.any((page) => page.result == null) => '正在获取作品…',
                _ when pages.any((page) => page.retryable) =>
                  '部分来源未返回完整结果，可单独重试',
                _ => _inSearchMode ? '没有找到匹配的作品' : '当前来源暂无可展示作品',
              });
    return SliverFillRemaining(
      hasScrollBody: false,
      child: Center(
        child: _loading
            ? CircularProgressIndicator(strokeWidth: 2.4, color: colors.accent)
            : Padding(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 340),
                  child: allBlocked
                      ? JoveSurfaceCard(
                          color: colors.surfaceContainerLow,
                          radius: 16,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 22,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: colors.warning.withValues(
                                    alpha: colors.isDark ? 0.14 : 0.10,
                                  ),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: colors.warning.withValues(
                                      alpha: 0.34,
                                    ),
                                    width: 0.9,
                                  ),
                                ),
                                child: Icon(
                                  Icons.shield_outlined,
                                  size: 20,
                                  color: colors.warning,
                                ),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                message,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                  color: colors.ink,
                                  height: 1.4,
                                ),
                              ),
                              const SizedBox(height: 14),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  backgroundColor: colors.accentContainer,
                                  foregroundColor: colors.onAccentContainer,
                                  side: BorderSide(
                                    color: colors.accent.withValues(
                                      alpha: colors.isDark ? 0.45 : 0.32,
                                    ),
                                    width: 0.9,
                                  ),
                                  shape: const StadiumBorder(),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 9,
                                  ),
                                ),
                                onPressed: () =>
                                    _openBlockedReasonsSheet(rawItems),
                                icon: const Icon(
                                  Icons.visibility_outlined,
                                  size: 17,
                                ),
                                label: const Text('查看原因或临时显示'),
                              ),
                            ],
                          ),
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_error != null) ...[
                              Icon(
                                Icons.wifi_off_rounded,
                                size: 32,
                                color: colors.subtle,
                              ),
                              const SizedBox(height: 10),
                            ],
                            Text(
                              message,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 13,
                                color: colors.muted,
                                height: 1.4,
                              ),
                            ),
                            if (_error != null) ...[
                              const SizedBox(height: 14),
                              FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: colors.accent,
                                  foregroundColor: colors.onAccent,
                                  shape: const StadiumBorder(),
                                ),
                                onPressed: () => unawaited(_load(page: _page)),
                                child: const Text('重试'),
                              ),
                            ],
                            if (_jmScope && pages.isEmpty) ...[
                              const SizedBox(height: 8),
                              _keywordButton(),
                            ],
                          ],
                        ),
                ),
              ),
      ),
    );
  }

  Widget _card(
    MangaSummary item, {
    required Set<String> shelfKeys,
    required Set<String> readLaterKeys,
    int? rank,
  }) {
    final key = _bookKeyOf(item);
    return _DiscoverCoverTile(
      api: widget.api,
      item: item,
      bookKey: key,
      rank: rank,
      inShelf: shelfKeys.contains(key),
      inReadLater: readLaterKeys.contains(key),
      selected: _multiSelectMode ? _selectedBookKeys.contains(key) : null,
      onTap: () => _multiSelectMode
          ? _toggleCardSelection(item)
          : widget.onOpenDetail(item),
      onLongPress: () => _multiSelectMode
          ? _toggleCardSelection(item)
          : _showCardQuickSheet(item),
    );
  }

  Widget _groupList(
    JoveColors colors,
    Map<String, List<MangaSummary>> groups, {
    required Set<String> shelfKeys,
    required Set<String> readLaterKeys,
  }) {
    final entries = groups.entries.toList();
    final titleReserve =
        MediaQuery.textScalerOf(context).scale(12.2) * 1.30 * 2 + 8.0;
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      sliver: SliverList.separated(
        itemCount: entries.length,
        separatorBuilder: (_, _) => const SizedBox(height: 16),
        itemBuilder: (context, idx) {
          final id = entries[idx].key;
          final books = entries[idx].value;
          final page = _feed?.pages[id];
          final more = page != null && page.canAdvance(_operation);
          return Column(
            key: ValueKey(id),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '$id · ${books.length} 本',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.15,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        color: colors.ink,
                      ),
                    ),
                  ),
                  TextButton(
                    key: Key('discover-only-$id'),
                    style: TextButton.styleFrom(
                      foregroundColor: colors.accent,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      minimumSize: const Size(48, 34),
                    ),
                    onPressed: () => _selectSource(id),
                    child: const Text('仅看此源'),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              SizedBox(
                height: 162.0 + titleReserve,
                child: ListView.separated(
                  key: PageStorageKey('discover-$_requestTicket-$id'),
                  scrollDirection: Axis.horizontal,
                  itemCount: books.length + (more ? 1 : 0),
                  separatorBuilder: (_, _) => const SizedBox(width: 10),
                  itemBuilder: (_, i) => i == books.length
                      ? Center(child: _nextButton(page!))
                      : SizedBox(
                          width: 108,
                          child: _card(
                            books[i],
                            shelfKeys: shelfKeys,
                            readLaterKeys: readLaterKeys,
                          ),
                        ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _grid(
    List<MangaSummary> items, {
    required Set<String> shelfKeys,
    required Set<String> readLaterKeys,
  }) {
    final width = MediaQuery.sizeOf(context).width;
    final columns = width >= 720
        ? 5
        : (width >= 480 ? 4 : (width >= 340 ? 3 : 2));
    final availWidth = math.max(120.0, width - 24.0);
    final colWidth = (availWidth - (columns - 1) * 10.0) / columns;
    final posterHeight = colWidth * (width < 320 ? 1.32 : 1.48);
    final titleReserve =
        MediaQuery.textScalerOf(context).scale(12.2) * 1.28 * 2 + 6.0;
    final showRank =
        !_inSearchMode && (_kind == 'popular' || _kind == 'ranking');
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 14),
      sliver: SliverGrid.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          mainAxisSpacing: 14,
          crossAxisSpacing: 10,
          mainAxisExtent: posterHeight + titleReserve,
        ),
        itemCount: items.length,
        itemBuilder: (_, index) => _card(
          items[index],
          shelfKeys: shelfKeys,
          readLaterKeys: readLaterKeys,
          rank: showRank && index < 10 ? index + 1 : null,
        ),
      ),
    );
  }

  Widget _nextButton(_SourcePage page, {bool showSource = false}) {
    final colors = JoveColors.of(context);
    return OutlinedButton(
      key: Key('discover-next-${page.source.id}'),
      style: OutlinedButton.styleFrom(
        backgroundColor: colors.accentContainer,
        foregroundColor: colors.onAccentContainer,
        side: BorderSide(
          color: colors.accent.withValues(alpha: colors.isDark ? 0.45 : 0.30),
          width: 0.9,
        ),
        shape: const StadiumBorder(),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
      ),
      onPressed: () => _loadPage(page),
      child: Text(showSource ? '${page.source.id} · 下一页' : '下一页'),
    );
  }

  Widget _legacyPager(JoveColors colors) => SliverToBoxAdapter(
    child: Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 14,
        runSpacing: 8,
        children: [
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              backgroundColor: colors.surfaceContainerLow,
              foregroundColor: colors.ink,
              side: BorderSide(color: colors.hairline, width: 0.9),
              shape: const StadiumBorder(),
            ),
            onPressed: _page > 1
                ? () => unawaited(_load(page: _page - 1))
                : null,
            child: const Text('上一页'),
          ),
          Text(
            '第 $_page 页',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              color: colors.muted,
            ),
          ),
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              backgroundColor: colors.accentContainer,
              foregroundColor: colors.onAccentContainer,
              side: BorderSide(
                color: colors.accent.withValues(
                  alpha: colors.isDark ? 0.45 : 0.30,
                ),
                width: 0.9,
              ),
              shape: const StadiumBorder(),
            ),
            onPressed: () => unawaited(_load(page: _page + 1)),
            child: const Text('下一页'),
          ),
        ],
      ),
    ),
  );
}

class _SourceChip extends StatelessWidget {
  const _SourceChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bg = selected ? colors.accentContainer : colors.surfaceContainerLow;
    final fg = selected ? colors.onAccentContainer : colors.muted;
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.36)
        : colors.hairline;
    return Semantics(
      selected: selected,
      button: true,
      child: JoveSpringTap(
        onTap: onTap,
        pressedScale: 0.95,
        haptic: JoveHapticCue.selection,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 44),
          child: Center(
            child: AnimatedContainer(
              duration: JoveMotion.duration(context, JoveMotion.contact),
              padding: const EdgeInsets.symmetric(
                horizontal: 13,
                vertical: 6.5,
              ),
              decoration: ShapeDecoration(
                color: bg,
                shape: StadiumBorder(
                  side: BorderSide(color: border, width: 0.9),
                ),
              ),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: fg,
                  height: 1.15,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _KindPill extends StatelessWidget {
  const _KindPill({
    this.pillKey,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Key? pillKey;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: pillKey,
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 38),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      letterSpacing: -0.1,
                      color: selected ? colors.ink : colors.muted,
                      height: 1.2,
                    ),
                  ),
                  const SizedBox(height: 3.5),
                  AnimatedContainer(
                    duration: JoveMotion.duration(context, JoveMotion.contact),
                    width: selected ? 16 : 0,
                    height: 2.2,
                    decoration: BoxDecoration(
                      color: selected ? colors.accent : Colors.transparent,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SubFilterPill extends StatelessWidget {
  const _SubFilterPill({
    required this.pillKey,
    required this.label,
    required this.selected,
    required this.colors,
    required this.onTap,
  });

  final Key pillKey;
  final String label;
  final bool selected;
  final JoveColors colors;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bg = selected ? colors.accentContainer : colors.surfaceContainerLow;
    final fg = selected ? colors.onAccentContainer : colors.muted;
    final border = selected
        ? colors.accent.withValues(alpha: colors.isDark ? 0.50 : 0.35)
        : colors.hairline;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: pillKey,
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 44, minHeight: 34),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: AnimatedContainer(
                duration: JoveMotion.duration(context, JoveMotion.contact),
                padding: const EdgeInsets.symmetric(
                  horizontal: 11.5,
                  vertical: 5,
                ),
                decoration: ShapeDecoration(
                  color: bg,
                  shape: StadiumBorder(
                    side: BorderSide(color: border, width: 0.85),
                  ),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: fg,
                    height: 1.15,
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

class _QuickSheetActionRow extends StatelessWidget {
  const _QuickSheetActionRow({
    required this.actionKey,
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.onTap,
  });

  final Key actionKey;
  final IconData icon;
  final Color iconColor;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return InkWell(
      key: actionKey,
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          child: Row(
            children: [
              Icon(icon, size: 19.5, color: iconColor),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: colors.ink,
                  ),
                ),
              ),
              Icon(Icons.chevron_right_rounded, size: 18, color: colors.subtle),
            ],
          ),
        ),
      ),
    );
  }
}

class _DiscoverCoverTile extends StatelessWidget {
  const _DiscoverCoverTile({
    required this.api,
    required this.item,
    required this.bookKey,
    required this.inShelf,
    required this.inReadLater,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    this.rank,
  });

  static const double _posterRadius = 12.0;

  final CoreApi api;
  final MangaSummary item;
  final String bookKey;
  final int? rank;
  final bool inShelf;
  final bool inReadLater;
  final bool? selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final scheme = Theme.of(context).colorScheme;
    final isChecked = selected == true;
    final hasBottomMeta = rank != null || inShelf || inReadLater;
    final badgeScaler = MediaQuery.textScalerOf(context)
        .clamp(minScaleFactor: 1.0, maxScaleFactor: 1.3);

    return Semantics(
      selected: isChecked,
      checked: selected,
      child: JoveSpringTap(
        key: Key('discover-card-${item.bookKey}'),
        onTap: onTap,
        onLongPress: onLongPress,
        pressedScale: 0.965,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  JoveCoverImage(
                    api: api,
                    sourceId: item.sourceId,
                    bookId: item.bookId,
                    coverUrl: item.coverUrl,
                    altCoverUrl: item.altCoverUrl,
                    title: item.title,
                    radius: _posterRadius,
                    showShadow: false,
                    heroTag: 'discover-cover-${item.bookKey}',
                  ),
                  if (hasBottomMeta)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(_posterRadius),
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            child: FractionallySizedBox(
                              widthFactor: 1,
                              heightFactor: 0.44,
                              child: const DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: <Color>[
                                      Color(0x00050608),
                                      Color(0x6B050608),
                                      Color(0xD8050608),
                                    ],
                                    stops: <double>[0.0, 0.54, 1.0],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(_posterRadius),
                          color: isChecked
                              ? colors.accent.withValues(alpha: 0.14)
                              : null,
                          border: Border.all(
                            color: isChecked
                                ? colors.accent
                                : (colors.isDark
                                      ? colors.ink.withValues(alpha: 0.11)
                                      : colors.hairline.withValues(
                                          alpha: 0.85,
                                        )),
                            width: isChecked ? 2.0 : 0.85,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 6,
                    right: selected != null ? 32 : 6,
                    top: 6,
                    child: IgnorePointer(
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2.2,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xAD07090F),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: const Color(0x28F4F0E6),
                              width: 0.65,
                            ),
                          ),
                          child: Text(
                            item.sourceId,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textScaler: badgeScaler,
                            style: const TextStyle(
                              fontSize: 9.2,
                              fontWeight: FontWeight.w600,
                              color: JovePalette.darkInk,
                              height: 1.15,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (selected != null)
                    Positioned(
                      right: 6,
                      top: 6,
                      child: IgnorePointer(
                        child: Container(
                          width: 22,
                          height: 22,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isChecked
                                ? colors.accent
                                : const Color(0x9E06080C),
                            border: isChecked
                                ? null
                                : Border.all(
                                    color: JovePalette.darkInk.withValues(
                                      alpha: 0.72,
                                    ),
                                    width: 1.1,
                                  ),
                          ),
                          child: isChecked
                              ? Icon(
                                  Icons.check_rounded,
                                  size: 14.5,
                                  color: colors.onAccent,
                                )
                              : null,
                        ),
                      ),
                    ),
                  if (hasBottomMeta)
                    Positioned(
                      left: 7,
                      right: 6,
                      bottom: 6,
                      child: IgnorePointer(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            if (rank != null) _GalleryRankMark(rank: rank!),
                            if (rank != null && (inShelf || inReadLater))
                              const SizedBox(width: 4),
                            if (inShelf || inReadLater)
                              Expanded(
                                child: Align(
                                  alignment: rank != null
                                      ? AlignmentDirectional.bottomEnd
                                      : AlignmentDirectional.bottomStart,
                                  child: Wrap(
                                    alignment: rank != null
                                        ? WrapAlignment.end
                                        : WrapAlignment.start,
                                    spacing: 3.5,
                                    runSpacing: 3,
                                    children: [
                                      if (inShelf)
                                        _CardStatusBadge(
                                          badgeKey: Key(
                                            'discover-badge-shelf-$bookKey',
                                          ),
                                          label: '在架',
                                          background: colors.accentContainer
                                              .withValues(alpha: 0.94),
                                          borderColor: colors.accent.withValues(
                                            alpha: 0.48,
                                          ),
                                          foreground: colors.onAccentContainer,
                                          textScaler: badgeScaler,
                                        ),
                                      if (inReadLater)
                                        _CardStatusBadge(
                                          badgeKey: Key(
                                            'discover-badge-readlater-$bookKey',
                                          ),
                                          label: '稍后读',
                                          background: colors.okContainer
                                              .withValues(alpha: 0.94),
                                          borderColor: colors.ok.withValues(
                                            alpha: 0.45,
                                          ),
                                          foreground:
                                              scheme.onTertiaryContainer,
                                          textScaler: badgeScaler,
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.2,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.1,
                color: colors.ink,
                height: 1.25,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GalleryRankMark extends StatelessWidget {
  const _GalleryRankMark({required this.rank});

  final int rank;

  @override
  Widget build(BuildContext context) {
    final isTop3 = rank <= 3;
    final label = rank.toString().padLeft(2, '0');
    final scaler = MediaQuery.textScalerOf(context)
        .clamp(minScaleFactor: 1.0, maxScaleFactor: 1.22);
    return ExcludeSemantics(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            textScaler: scaler,
            style: TextStyle(
              fontSize: isTop3 ? 18.5 : 17.0,
              fontWeight: FontWeight.w800,
              fontStyle: FontStyle.italic,
              letterSpacing: -0.6,
              height: 1.0,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              color: isTop3 ? JovePalette.darkActive : JovePalette.darkInk,
              shadows: const <Shadow>[
                Shadow(
                  color: Color(0xE6050608),
                  blurRadius: 7,
                  offset: Offset(0, 1.5),
                ),
              ],
            ),
          ),
          if (isTop3) ...[
            const SizedBox(height: 2),
            Container(
              width: 13,
              height: 1.8,
              decoration: BoxDecoration(
                color: JovePalette.darkPrimary,
                borderRadius: BorderRadius.circular(99),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CardStatusBadge extends StatelessWidget {
  const _CardStatusBadge({
    required this.badgeKey,
    required this.label,
    required this.background,
    required this.borderColor,
    required this.foreground,
    required this.textScaler,
  });

  final Key badgeKey;
  final String label;
  final Color background;
  final Color borderColor;
  final Color foreground;
  final TextScaler textScaler;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: badgeKey,
      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(5.5),
        border: Border.all(color: borderColor, width: 0.7),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textScaler: textScaler,
        style: TextStyle(
          fontSize: 9.2,
          fontWeight: FontWeight.w700,
          color: foreground,
          height: 1.15,
        ),
      ),
    );
  }
}

class _SearchShortcutChip extends StatelessWidget {
  const _SearchShortcutChip({
    required this.shortcut,
    required this.colors,
    required this.maxTextWidth,
    required this.onTap,
    required this.onDelete,
  });

  final SearchShortcut shortcut;
  final JoveColors colors;
  final double maxTextWidth;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final prefixIcon = switch (shortcut.kind) {
      'ranking' => Icons.leaderboard_outlined,
      'category' => Icons.category_outlined,
      'weekly' => Icons.auto_awesome_outlined,
      'tag' => Icons.sell_outlined,
      'id' => Icons.tag_rounded,
      _ => Icons.bolt_rounded,
    };

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: colors.accentContainer.withValues(
          alpha: colors.isDark ? 0.56 : 0.78,
        ),
        shape: StadiumBorder(
          side: BorderSide(
            color: colors.accent.withValues(alpha: colors.isDark ? 0.40 : 0.28),
            width: 0.85,
          ),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            key: Key('discover-shortcut-chip-${shortcut.id}'),
            borderRadius: const BorderRadius.horizontal(
              left: Radius.circular(999),
            ),
            onTap: onTap,
            onLongPress: onDelete,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 5.5, 7, 5.5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ExcludeSemantics(
                    child: Icon(
                      prefixIcon,
                      size: 13.5,
                      color: colors.onAccentContainer,
                    ),
                  ),
                  const SizedBox(width: 4.5),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxTextWidth),
                    child: Text(
                      shortcut.label.isNotEmpty
                          ? shortcut.label
                          : shortcut.query,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: colors.onAccentContainer,
                        height: 1.15,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Container(
            width: 0.8,
            height: 11,
            color: colors.onAccentContainer.withValues(alpha: 0.16),
          ),
          InkWell(
            key: Key('discover-shortcut-delete-${shortcut.id}'),
            borderRadius: const BorderRadius.horizontal(
              right: Radius.circular(999),
            ),
            onTap: onDelete,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 5.5, 8.5, 5.5),
              child: Icon(
                Icons.close_rounded,
                size: 13.5,
                color: colors.onAccentContainer.withValues(alpha: 0.85),
                semanticLabel: '删除快捷方式 ${shortcut.label}',
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SearchHistoryChip extends StatelessWidget {
  const _SearchHistoryChip({
    required this.item,
    required this.colors,
    required this.maxTextWidth,
    required this.onTap,
    required this.onDelete,
  });

  final SearchHistoryItem item;
  final JoveColors colors;
  final double maxTextWidth;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final prefixIcon = switch (item.kind) {
      'tag' => Icons.sell_outlined,
      'id' => Icons.tag_rounded,
      _ => null,
    };

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: colors.surfaceContainerLow,
        shape: StadiumBorder(
          side: BorderSide(color: colors.hairline, width: 0.85),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            key: Key('search-history-chip-${item.query}'),
            borderRadius: const BorderRadius.horizontal(
              left: Radius.circular(999),
            ),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(11, 5.5, 7, 5.5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (prefixIcon != null) ...[
                    ExcludeSemantics(
                      child: Icon(prefixIcon, size: 13, color: colors.accent),
                    ),
                    const SizedBox(width: 4),
                  ],
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxTextWidth),
                    child: Text(
                      item.query,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: colors.ink,
                        height: 1.15,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Container(width: 0.8, height: 11, color: colors.hairline),
          InkWell(
            key: Key('search-history-delete-${item.query}'),
            borderRadius: const BorderRadius.horizontal(
              right: Radius.circular(999),
            ),
            onTap: onDelete,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 5.5, 8.5, 5.5),
              child: Icon(
                Icons.close_rounded,
                size: 13.5,
                color: colors.subtle,
                semanticLabel: '删除搜索记录 ${item.query}',
              ),
            ),
          ),
        ],
      ),
    );
  }
}
