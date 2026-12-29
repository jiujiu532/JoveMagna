import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/haptics.dart';
import '../core/models.dart';
import '../core/motion_tokens.dart';
import '../core/tag_translations.dart';
import '../core/theme.dart';
import 'category_manage_sheet.dart';
import 'cover_image.dart';
import 'glass_surface.dart';

part 'detail_chapters.dart';

typedef ReaderOpener = Future<void> Function(
  MangaDetail detail,
  ChapterSummary chapter, {
  ReadingAnchor? resumeAnchor,
  bool resume,
  bool localOnly,
});

typedef LegacyReaderOpener = Future<void> Function(
  MangaDetail detail,
  ChapterSummary chapter, {
  ReadingAnchor? resumeAnchor,
});

/// 漫画详情页：严格参考 Mihon 沉浸模糊头图 + 紧凑操作行 + 折叠简介 + 高密度章节行，
/// 搭配 Wenku8 悬浮液态玻璃返回/批量按钮与轻弹微交互。
class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.api,
    required this.summary,
    this.heroTag,
    required this.onOpenReader,
    required this.onShelfChanged,
    this.onCatalogChanged,
    required this.onDownloadsChanged,
    this.onReadLaterChanged,
    this.onTagSearch,
    this.onJMTagSearch,
    this.initialChapterKey,
    this.localOnly = false,
    this.initialTranslateTags = true,
  });

  final CoreApi api;
  final MangaSummary summary;
  final String? heroTag;
  final LegacyReaderOpener onOpenReader;
  final VoidCallback onShelfChanged;
  final VoidCallback? onCatalogChanged;
  final VoidCallback onDownloadsChanged;
  final VoidCallback? onReadLaterChanged;
  final ValueChanged<String>? onTagSearch;
  final ValueChanged<String>? onJMTagSearch;
  final String? initialChapterKey;
  final bool localOnly;
  final bool initialTranslateTags;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  final _scroll = ScrollController();
  final _header = GlobalKey();
  final _filters = <String>{};
  final _selected = <String>{};
  _Directory? _directory;
  MangaDetail? get _detail => _directory?.detail;
  String _edition = '';
  String? _pendingChapter;
  bool _autoOpenUpdate = false;
  int _book = 0;
  int _request = 0;
  bool _refreshing = false;
  bool _reading = false;
  bool _submitting = false;
  bool _changingShelf = false;
  bool _changingReadLater = false;
  bool _inReadLater = false;
  bool? _shelfOverride;
  bool _descending = false;
  bool _descExpanded = false;
  bool _tagsExpanded = false;
  late bool _translateTags = widget.initialTranslateTags;
  bool _selectMode = false;
  bool _allMatching = false;
  String? _rangeAnchorChapterKey;
  String? _error;
  bool _localFailed = false;
  bool _offlineOnly = false;
  bool get _localBook => widget.summary.sourceId == 'local';
  String? _toastMessage;
  Timer? _noticeTimer;
  Uint8List? _backdropBytes;

  bool get _markable =>
      widget.api.library != null &&
      _detail?.marksUnavailable == false &&
      (_detail?.catalogRevision.isNotEmpty ?? false);
  bool get _canDownload => widget.api.library == null || _markable;
  List<ChapterSummary> get _chapters =>
      _directory?.editions[_edition] ?? const [];
  List<ChapterSummary> get _visible =>
      _directory?.matching(_edition, _filters) ?? const [];

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(DetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialTranslateTags != oldWidget.initialTranslateTags) {
      _translateTags = widget.initialTranslateTags;
    }
    if (widget.api != oldWidget.api ||
        widget.summary.sourceId != oldWidget.summary.sourceId ||
        widget.summary.bookId != oldWidget.summary.bookId ||
        widget.summary.bookKey != oldWidget.summary.bookKey ||
        widget.initialChapterKey != oldWidget.initialChapterKey ||
        widget.localOnly != oldWidget.localOnly) {
      _start();
    }
  }

  @override
  void dispose() {
    _noticeTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _start() {
    _book++;
    _directory = null;
    _pendingChapter = widget.initialChapterKey;
    _autoOpenUpdate = _pendingChapter != null;
    _edition = '';
    _shelfOverride = null;
    _reading = _submitting = _changingShelf = _changingReadLater = false;
    _inReadLater = false;
    _descending = _descExpanded = _tagsExpanded = false;
    _filters.clear();
    _clearSelection();
    _toastMessage = null;
    _offlineOnly = widget.localOnly || _localBook;
    final book = widget.summary;
    _backdropBytes = JoveCoverCache.get(
      JoveCoverCache.keyOf(book.sourceId, book.bookId, book.coverUrl),
    );
    if (widget.api.discoverFav != null) {
      unawaited(_loadReadLaterState(_book));
    }
    unawaited(_load(allowOnline: !widget.localOnly));
  }

  bool _matches(MangaDetail d) =>
      d.sourceId == widget.summary.sourceId &&
      d.bookId == widget.summary.bookId &&
      d.bookKey == widget.summary.bookKey;

  Future<void> _load({bool allowOnline = true}) async {
    final request = ++_request;
    final book = widget.summary;
    final api = widget.api;
    setState(() {
      _refreshing = true;
      _error = null;
      _localFailed = false;
    });
    if (!allowOnline || _localBook) {
      MangaDetail? local;
      if (api.library != null) {
        try {
          final cached = await api.library!.cachedDetail(
            book.sourceId,
            book.bookId,
          );
          if (!mounted || request != _request) return;
          if (cached != null && _matches(cached)) local = cached;
        } catch (_) {
          if (!mounted || request != _request) return;
        }
      }
      if (local == null || local.chapters.isEmpty) {
        try {
          final offline = await api.offlineDetail(
            book.sourceId,
            book.bookId,
            '',
          );
          if (!mounted || request != _request) return;
          if (offline != null && _matches(offline)) local = offline;
        } catch (_) {
          if (!mounted || request != _request) return;
        }
      }
      if (local != null) {
        _refreshing = false;
        if (local.fromOffline && local.warning.isNotEmpty) {
          _error = local.warning;
        }
        _present(local);
        unawaited(_loadBackdrop(local, localOnly: true));
      } else {
        setState(() {
          _refreshing = false;
          _error = _localBook ? '本机没有这本书的内容，请重新导入原文件' : '暂无本机离线目录，请点击重试联网获取';
        });
      }
      return;
    }
    if (_detail == null && api.library != null) {
      try {
        final cached = await api.library!.cachedDetail(
          book.sourceId,
          book.bookId,
        );
        if (!mounted || request != _request) return;
        if (cached != null && _matches(cached)) _present(cached);
      } catch (_) {
        // 本机快照未读完整时，不拼接部分页，仍可尝试正常详情。
        if (!mounted || request != _request) return;
      }
    }
    try {
      final fresh = await api.getDetail(book.sourceId, book.bookId);
      if (!mounted || request != _request) return;
      if (!_matches(fresh) ||
          (fresh.chapters.isEmpty && _chapters.isNotEmpty)) {
        throw const FormatException();
      }
      _refreshing = false;
      if (!fresh.fromOffline) _offlineOnly = false;
      if (fresh.fromOffline && fresh.warning.isNotEmpty) _error = fresh.warning;
      _present(fresh);
      if (api.library != null && !fresh.fromOffline && _detail!.inShelf) {
        widget.onCatalogChanged?.call();
      }
      unawaited(_loadBackdrop(fresh, localOnly: fresh.fromOffline));
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() {
        _refreshing = false;
        _error = _detail == null ? '暂时无法获取目录，请重试' : '刷新失败，已保留本机目录';
      });
    }
  }

  Future<void> _loadBackdrop(MangaDetail d, {bool? localOnly}) async {
    if (_backdropBytes != null || (d.coverUrl.isEmpty && d.sourceId != 'JM')) {
      return;
    }
    final book = _book;
    final key = JoveCoverCache.keyOf(d.sourceId, d.bookId, d.coverUrl);
    try {
      final bytes =
          JoveCoverCache.get(key) ??
          await widget.api.fetchCoverBytes(
            sourceId: d.sourceId,
            bookId: d.bookId,
            coverUrl: d.coverUrl,
            altCoverUrl: d.altCoverUrl,
            localOnly: localOnly ?? (_offlineOnly || d.fromOffline),
          );
      JoveCoverCache.put(key, bytes);
      if (mounted && book == _book && _detail?.coverUrl == d.coverUrl) {
        setState(() => _backdropBytes = bytes);
      }
    } catch (_) {
      // 封面不可用不阻塞目录。
    }
  }

  void _present(MangaDetail d) {
    final next = _Directory(
      _shelfOverride == null ? d : d.copyWith(inShelf: _shelfOverride),
    );
    final initial = _autoOpenUpdate ? next.updateTarget(_pendingChapter) : null;
    final invalidate =
        _selectMode &&
        (_detail?.catalogRevision != d.catalogRevision ||
            _detail?.stateRevision != d.stateRevision ||
            !listEquals(
              _visible.map(_keyOf).toList(),
              next.matching(_edition, _filters).map(_keyOf).toList(),
            ));
    setState(() {
      if (invalidate) _clearSelection();
      if (_directory == null ||
          !next.editions.containsKey(_edition) ||
          initial != null) {
        _edition =
            initial?.editionKey ??
            next.current?.editionKey ??
            next.editions.keys.firstOrNull ??
            '';
      }
      _directory = next;
      if (!_markable) _filters.retainAll({'downloaded'});
    });
    if (invalidate) _showNotice('目录或筛选结果已更新，请重新选择并确认');
    if (initial == null || !_canRead(initial)) return;
    // 更新入口只消费一次。旧快照、已退出的路由和手动选章都不能抢导航。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _directory != next ||
          !_autoOpenUpdate ||
          _selectMode ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      unawaited(_openChapter(initial));
    });
  }

  Future<void> _refreshLocal() async {
    final request = ++_request;
    final d = _detail!;
    final api = widget.api;
    try {
      MangaDetail? snapshot;
      if (api.library != null) {
        snapshot = await api.library!.cachedDetail(d.sourceId, d.bookId);
      } else {
        final history = await api.listHistory();
        final entry = history.where((h) => h.bookKey == d.bookKey).firstOrNull;
        snapshot = d.copyWith(anchor: entry?.anchor);
      }
      if (!mounted || request != _request) return;
      if (snapshot == null ||
          !_matches(snapshot) ||
          (snapshot.chapters.isEmpty && d.chapters.isNotEmpty)) {
        throw const FormatException();
      }
      // 在线打开的详情页执行本机局部刷新（如下载入队、标已读、阅读返回）时，
      // 不应被 cachedDetail 的 fromOffline: true 降级成离线入口，以免未下载话误弹离线提示。
      final preserved =
          (!_offlineOnly && !d.fromOffline && snapshot.fromOffline)
          ? snapshot.copyWith(fromOffline: false)
          : snapshot;
      final coverChanged = preserved.coverUrl != d.coverUrl;
      if (coverChanged) {
        _backdropBytes = null;
      }
      _localFailed = false;
      _present(preserved);
      if (coverChanged) {
        unawaited(_loadBackdrop(preserved));
        widget.onShelfChanged();
      }
    } catch (_) {
      if (mounted && request == _request) setState(() => _localFailed = true);
    }
  }

  Future<void> _loadReadLaterState(int bookTicket) async {
    final fav = widget.api.discoverFav;
    if (fav == null) return;
    try {
      final list = await fav.listReadLater();
      if (!mounted || bookTicket != _book) return;
      final s = widget.summary;
      final targetKey = s.bookKey.isNotEmpty
          ? s.bookKey
          : '${s.sourceId}::${s.bookId}';
      final matched = list.any((e) => e.bookKey == targetKey);
      setState(() => _inReadLater = matched);
    } catch (_) {
      // 本机稍后读列表读取失败时不阻断详情加载。
    }
  }

  Future<void> _toggleReadLater() async {
    final d = _detail;
    final fav = widget.api.discoverFav;
    if (d == null || fav == null || _changingReadLater) return;
    final book = _book;
    _changingReadLater = true;
    try {
      JoveHaptics.play(context, JoveHapticCue.action);
      final wasIn = _inReadLater;
      if (wasIn) {
        await fav.removeReadLater(<String>[d.bookKey]);
      } else {
        await fav.upsertReadLater(<ReadLaterEntry>[
          ReadLaterEntry(
            bookKey: d.bookKey,
            sourceId: d.sourceId,
            bookId: d.bookId,
            title: d.title,
            coverUrl: d.coverUrl,
            altCoverUrl: d.altCoverUrl,
            authors: d.authors,
            tags: d.tags,
            defaultMode: d.defaultMode,
            addedAtMs: DateTime.now().millisecondsSinceEpoch,
          ),
        ]);
      }
      widget.onReadLaterChanged?.call();
      if (!mounted || book != _book) return;
      setState(() => _inReadLater = !wasIn);
      _showNotice(wasIn ? '已移出稍后阅读' : '已加入稍后阅读');
    } catch (_) {
      if (mounted && book == _book) _showNotice('稍后阅读未能更新，请重试');
    } finally {
      if (book == _book) _changingReadLater = false;
    }
  }

  String _jmCodeOf(MangaDetail d) {
    final raw = d.bookId.trim();
    if (raw.toUpperCase().startsWith('JM')) return raw.toUpperCase();
    return 'JM$raw';
  }

  Future<void> _copyJmCode(MangaDetail d) async {
    final code = _jmCodeOf(d);
    JoveHaptics.play(context, JoveHapticCue.selection);
    await Clipboard.setData(ClipboardData(text: code));
    if (mounted) _showNotice('已复制编号');
  }

  void _triggerSearch(ValueChanged<String> search, String term) {
    final navigator = Navigator.of(context);
    // 从迁移或本地漫画进入时，详情下还有工具页，搜索需要回到主壳。
    navigator.popUntil((route) => route.isFirst);
    search(term);
  }

  void _showTermMenu({
    required String rawTerm,
    required String displayLabel,
    required String kindLabel,
    required String blockMatchType,
    required String blockScope,
    ValueChanged<String>? onSearch,
  }) {
    final fav = widget.api.discoverFav;
    JoveHaptics.play(context, JoveHapticCue.selection);
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        backgroundColor: Colors.transparent,
        builder: (sheetCtx) {
          final colors = JoveColors.of(sheetCtx);
          return Material(
            key: const Key('detail-term-menu-sheet'),
            color: colors.isAmoled
                ? colors.surfaceContainerHigh
                : colors.surface,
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
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: colors.subtle.withValues(alpha: 0.42),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      displayLabel == rawTerm
                          ? '$kindLabel：$displayLabel'
                          : '$kindLabel：$displayLabel（$rawTerm）',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                        color: colors.ink,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Divider(height: 1, thickness: 0.7, color: colors.hairline),
                    const SizedBox(height: 4),
                    if (onSearch != null)
                      _MenuActionTile(
                        tileKey: const Key('detail-menu-search'),
                        icon: Icons.search_rounded,
                        iconColor: colors.accent,
                        label: '搜索此$kindLabel',
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          _triggerSearch(onSearch, rawTerm);
                        },
                      ),
                    _MenuActionTile(
                      tileKey: const Key('detail-menu-copy'),
                      icon: Icons.copy_rounded,
                      iconColor: colors.ink,
                      label: '复制$kindLabel',
                      onTap: () async {
                        Navigator.of(sheetCtx).pop();
                        await Clipboard.setData(ClipboardData(text: rawTerm));
                        if (mounted) _showNotice('已复制$kindLabel');
                      },
                    ),
                    if (fav != null)
                      _MenuActionTile(
                        tileKey: const Key('detail-menu-block'),
                        icon: Icons.block_rounded,
                        iconColor: colors.warning,
                        label: blockMatchType == 'tag_exact'
                            ? '加入精确标签屏蔽'
                            : '屏蔽此$kindLabel',
                        onTap: () async {
                          Navigator.of(sheetCtx).pop();
                          try {
                            await fav.saveBlockRule(
                              KeywordBlockRule(
                                pattern: rawTerm,
                                matchType: blockMatchType,
                                scope: blockScope,
                                enabled: true,
                              ),
                            );
                            if (mounted) {
                              _showNotice('已屏蔽$kindLabel：$displayLabel');
                            }
                          } catch (_) {
                            if (mounted) _showNotice('保存屏蔽规则失败');
                          }
                        },
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _toggleShelf() async {
    final d = _detail;
    if (d == null || _changingShelf) return;
    final book = _book;
    final notify = widget.onShelfChanged;
    _changingShelf = true;
    try {
      if (d.inShelf) {
        await widget.api.removeFromShelf(d.bookKey);
      } else {
        await widget.api.saveToShelf(
          ShelfEntry(
            bookKey: d.bookKey,
            sourceId: d.sourceId,
            bookId: d.bookId,
            title: d.title,
            coverUrl: d.coverUrl,
            altCoverUrl: d.altCoverUrl,
            authors: d.authors,
            tags: d.tags,
            defaultMode: d.defaultMode,
          ),
        );
      }
      notify();
      if (!mounted || book != _book) return;
      _shelfOverride = !d.inShelf;
      _present(_detail!);
      _showNotice(d.inShelf ? '已移出书架' : '已加入书架');
    } catch (_) {
      if (mounted && book == _book) _showNotice('书架未能更新，请重试');
    } finally {
      if (book == _book) _changingShelf = false;
    }
  }

  void _clearSelection() {
    _selectMode = false;
    _selected.clear();
    _allMatching = false;
    _rangeAnchorChapterKey = null;
  }

  bool _isSelectableChapter(ChapterSummary ch) =>
      !(ch.missing && !ch.downloaded);

  void _toggleSelectionMode() {
    if (_submitting) return;
    _autoOpenUpdate = false;
    setState(() {
      if (_selectMode) {
        _clearSelection();
      } else {
        _selectMode = true;
      }
    });
  }

  void _toggleChapter(ChapterSummary ch) {
    if (_submitting) return;
    _autoOpenUpdate = false;
    JoveHaptics.play(context, JoveHapticCue.selection);
    final key = _keyOf(ch);
    setState(() {
      _selectMode = true;
      _allMatching = false;
      if (!_selected.remove(key)) _selected.add(key);
      _rangeAnchorChapterKey = key;
    });
  }

  void _handleLongPressChapter(ChapterSummary ch) {
    if (_submitting) return;
    _autoOpenUpdate = false;
    final targetKey = _keyOf(ch);
    if (_selectMode &&
        _rangeAnchorChapterKey != null &&
        _rangeAnchorChapterKey != targetKey) {
      final visible = _visible;
      final anchorIdx = visible.indexWhere(
        (c) => _keyOf(c) == _rangeAnchorChapterKey,
      );
      final targetIdx = visible.indexWhere((c) => _keyOf(c) == targetKey);
      if (anchorIdx >= 0 && targetIdx >= 0) {
        JoveHaptics.play(context, JoveHapticCue.selection);
        final start = math.min(anchorIdx, targetIdx);
        final end = math.max(anchorIdx, targetIdx);
        setState(() {
          for (var i = start; i <= end; i++) {
            final item = visible[i];
            if (_isSelectableChapter(item)) {
              _selected.add(_keyOf(item));
            }
          }
          _rangeAnchorChapterKey = targetKey;
          _allMatching =
              visible.isNotEmpty && _selected.length == visible.length;
        });
        return;
      }
    }
    _toggleChapter(ch);
  }

  void _toggleAll() {
    final matches = _visible;
    setState(() {
      _allMatching = _selected.length != matches.length;
      _selected.clear();
      if (_allMatching) {
        _selected.addAll(matches.map(_keyOf));
        _rangeAnchorChapterKey = matches.isNotEmpty
            ? _keyOf(matches.last)
            : null;
      } else {
        _rangeAnchorChapterKey = null;
      }
    });
  }

  void _invertSelection() {
    if (_submitting) return;
    final matches = _visible;
    if (matches.isEmpty) return;
    JoveHaptics.play(context, JoveHapticCue.selection);
    setState(() {
      String? lastAdded;
      for (final item in matches) {
        final key = _keyOf(item);
        if (!_isSelectableChapter(item)) {
          _selected.remove(key);
          continue;
        }
        if (!_selected.remove(key)) {
          _selected.add(key);
          lastAdded = key;
        }
      }
      _allMatching = matches.isNotEmpty && _selected.length == matches.length;
      _rangeAnchorChapterKey = lastAdded;
    });
  }

  Future<void> _openSmartDownloadSheet(MangaDetail d) async {
    final smart = widget.api.smartShelf;
    if (smart == null || _submitting || _reading) return;
    _autoOpenUpdate = false;
    final scopeText = _edition.isNotEmpty
        ? '当前版本 · 共 ${_chapters.length} 话'
        : '共 ${d.chapters.length} 话';
    final option = await SmartDownloadSheet.show(
      context,
      scopeLabel: '${d.title} · $scopeText',
    );
    if (option == null || !mounted) return;
    final book = _book;
    final notifyDownloads = widget.onDownloadsChanged;
    setState(() => _submitting = true);
    try {
      final result = await smart.smartEnqueue(
        bookKeys: <String>[d.bookKey],
        mode: option.mode,
        limit: option.limit,
        editionKey: _edition,
      );
      notifyDownloads();
      if (!mounted || book != _book) return;
      if (_selectMode) setState(_clearSelection);
      _showNotice(formatSmartEnqueueFeedback(result));
      if (widget.api.library != null) {
        await _refreshLocal();
      } else if (!_offlineOnly && !d.fromOffline) {
        await _load(allowOnline: true);
      }
    } catch (_) {
      if (mounted && book == _book) {
        _showNotice('批量下载未能入队，请重试');
      }
    } finally {
      if (mounted && book == _book) setState(() => _submitting = false);
    }
  }

  Future<void> _apply(_ChapterAction action, {ChapterSummary? single}) async {
    final d = _detail;
    if (d == null || _submitting || _reading) return;
    final api = widget.api;
    final library = api.library;
    final download = action == _ChapterAction.download;
    final before = action == _ChapterAction.before;
    if (!_markable && !(download && library == null)) return;
    final selected = single != null
        ? [single]
        : _visible.where((c) => _selected.contains(_keyOf(c))).toList();
    if (selected.isEmpty || (before && selected.length != 1)) return;
    final target = selected.first;
    final chapters = before
        ? _chapters.takeWhile((c) => c != target).toList()
        : selected;
    if (chapters.isEmpty) {
      _showNotice('本话之前没有其他章节');
      return;
    }
    if (library != null &&
        (target.editionKey.isEmpty ||
            target.chapterKey.isEmpty ||
            chapters.any(
              (ch) =>
                  ch.editionKey != target.editionKey || ch.chapterKey.isEmpty,
            ) ||
            chapters.map(_keyOf).toSet().length != chapters.length)) {
      _showNotice('无法确认章节版本，请刷新后重新选择');
      return;
    }
    final toDownload = download
        ? chapters.where((ch) => !ch.downloaded && !ch.missing).toList()
        : const <ChapterSummary>[];
    if (download && toDownload.isEmpty) {
      _showNotice('所选章节已下载或来源已移除');
      return;
    }
    final book = _book;
    final filters = before ? <String>{} : Set.of(_filters);
    final allMatching = !before && single == null && _allMatching;
    final notify = download ? widget.onDownloadsChanged : widget.onShelfChanged;
    if (library != null && single == null) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(action.label),
          content: Text(
            before
                ? '将本版本中「${target.title}」之前的 ${chapters.length} 话标为已读，不含本话。'
                : download
                ? '将下载 ${toDownload.length} 话，跳过已下载和来源已移除的章节。'
                : '将对所选的 ${chapters.length} 话执行「${action.label}」。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('detail-confirm'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认'),
            ),
          ],
        ),
      );
      if (!mounted || book != _book || confirmed != true) return;
      if (!_selectMode ||
          _submitting ||
          _detail?.catalogRevision != d.catalogRevision ||
          _detail?.stateRevision != d.stateRevision ||
          !_selected.contains(_keyOf(target))) {
        _showNotice('目录或筛选结果已更新，请重新选择并确认');
        return;
      }
    }
    JoveHaptics.play(context, JoveHapticCue.action);
    setState(() {
      _submitting = true;
      _refreshing = false;
      _request++;
    });
    try {
      if (library != null) {
        await library.mark(
          d,
          chapters,
          action.mode,
          beforeKey: before ? target.chapterKey : '',
          allMatching: allMatching,
          filters: filters,
        );
      } else if (download) {
        // 新核心在同一临界区核对确认快照并入队。仅旧核心沿用原接口。
        await api.enqueueDownload(detail: d, chapters: toDownload);
      }
      notify();
      if (!mounted || book != _book) return;
      setState(_clearSelection);
      _showNotice(
        download
            ? '已加入离线队列（${toDownload.length} 话）'
            : '已更新 ${chapters.length} 话',
      );
      if (library != null) await _refreshLocal();
    } on LibraryConflict {
      if (!mounted || book != _book) return;
      setState(_clearSelection);
      _showNotice('目录或筛选结果已更新，请重新选择并确认');
      await _refreshLocal();
    } catch (_) {
      if (mounted && book == _book) {
        _showNotice(download ? '下载未能加入队列，请重试' : '章节状态未能保存，请重试');
      }
    } finally {
      if (mounted && book == _book) setState(() => _submitting = false);
    }
  }

  Future<void> _repairChapter(MangaDetail d, ChapterSummary ch) async {
    if (_submitting || _reading) return;
    final book = _book;
    final notifyDownloads = widget.onDownloadsChanged;
    JoveHaptics.play(context, JoveHapticCue.action);
    setState(() => _submitting = true);
    try {
      await widget.api.downloadAction(
        action: 'repairChapter',
        bookKey: d.bookKey,
        chapterId: ch.id,
      );
      notifyDownloads();
      if (!mounted || book != _book) return;
      _showNotice('已加入坏页修复队列');
      if (_offlineOnly || d.fromOffline) {
        await _load(allowOnline: false);
      } else if (widget.api.library != null) {
        await _refreshLocal();
      } else {
        await _load(allowOnline: true);
      }
    } catch (_) {
      if (mounted && book == _book) {
        _showNotice('坏页修复未能启动，请重试');
      }
    } finally {
      if (mounted && book == _book) setState(() => _submitting = false);
    }
  }

  void _showNotice(String message) {
    _noticeTimer?.cancel();
    setState(() => _toastMessage = message);
    _noticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _toastMessage = null);
    });
  }

  void _openCoverLightbox(MangaDetail d) {
    final bytes =
        _backdropBytes ??
        JoveCoverCache.get(
          JoveCoverCache.keyOf(d.sourceId, d.bookId, d.coverUrl),
        );
    if (bytes == null) return;
    final hasCustomCover =
        d.coverUrl.startsWith('jove-custom-cover://') &&
        widget.api.readerPro != null;
    unawaited(
      showDialog<void>(
        context: context,
        barrierColor: Colors.black.withValues(alpha: 0.88),
        builder: (ctx) => Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              onTap: () => Navigator.of(ctx).pop(),
              child: Center(
                child: InteractiveViewer(
                  minScale: 1.0,
                  maxScale: 4.0,
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Image.memory(bytes, fit: BoxFit.contain),
                    ),
                  ),
                ),
              ),
            ),
            if (hasCustomCover)
              Positioned(
                left: 0,
                right: 0,
                bottom: MediaQuery.paddingOf(ctx).bottom + 28,
                child: Center(
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: const Key('detail-restore-custom-cover'),
                      borderRadius: BorderRadius.circular(999),
                      onTap: () async {
                        Navigator.of(ctx).pop();
                        try {
                          await widget.api.readerPro!.clearCustomCover(
                            d.sourceId,
                            d.bookId,
                          );
                          if (!mounted) return;
                          await _refreshLocal();
                          _showNotice('已恢复原站封面');
                        } catch (_) {
                          if (mounted) _showNotice('恢复原站封面失败');
                        }
                      },
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 44),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.24),
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.restore_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                            SizedBox(width: 8),
                            Text(
                              '恢复原站封面',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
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
    );
  }

  ChapterSummary? get _primaryChapter {
    if (_pendingChapter == null && _detail?.anchor == null) {
      return _chapters.firstOrNull;
    }
    final target = _pendingChapter != null
        ? _directory?.updateTarget(_pendingChapter)
        : _directory?.current;
    return target?.editionKey == _edition ? target : null;
  }

  Future<void> _openChapter(ChapterSummary? target) async {
    final d = _detail;
    if (d == null || _reading || _submitting || _selectMode) return;
    if (target == null || !_canRead(target)) {
      _showNotice('原章节不可用，请从目录重新选章');
      return;
    }
    final hasReaderSession = widget.api.reader != null;
    final edition = hasReaderSession
        ? d.chapters
        : _directory!.editions[target.editionKey]!.where(_canRead).toList();
    final book = _book;
    final notify = widget.onShelfChanged;
    // 从本机目录进入正文后，先前发出的详情刷新不能覆盖返回时读取的最新状态。
    _request++;
    setState(() {
      _pendingChapter = null;
      _autoOpenUpdate = false;
      _reading = true;
      _refreshing = false;
    });
    try {
      final targetDetail = edition.length == d.chapters.length
          ? d
          : d.copyWith(chapters: edition);
      final isResume = target == _directory?.current && d.anchor != null;
      final resumeAnchor = isResume ? d.anchor : null;
      final openLocalOnly = _offlineOnly || d.fromOffline || target.downloaded;
      final opener = widget.onOpenReader;
      if (opener is ReaderOpener) {
        await opener(
          targetDetail,
          target,
          resumeAnchor: resumeAnchor,
          resume: isResume,
          localOnly: openLocalOnly,
        );
      } else {
        await opener(targetDetail, target, resumeAnchor: resumeAnchor);
      }
      notify();
      if (mounted && book == _book) await _refreshLocal();
    } catch (_) {
      if (mounted && book == _book) _showNotice('暂时无法打开本话，请重试');
    } finally {
      if (mounted && book == _book) setState(() => _reading = false);
    }
  }

  void _locate({bool reselect = false}) {
    final current = reselect ? null : _directory?.current;
    if (!reselect && current == null) {
      _showNotice('找不到原来的阅读位置，请重新选章');
      return;
    }
    final directory = _directory;
    setState(() {
      _autoOpenUpdate = false;
      if (current != null) _edition = current.editionKey;
      _filters.clear();
      _clearSelection();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || _directory != directory) return;
      final index = current == null ? 0 : _chapters.indexOf(current);
      final header = _header.currentContext?.size?.height;
      if (index < 0 || header == null) return;
      final row = _descending && !reselect
          ? _chapters.length - 1 - index
          : index;
      final position = _scroll.position;
      final offset =
          (header +
                  (row + .5) * _ChapterRow.extent(context) -
                  position.viewportDimension / 2)
              .clamp(0.0, position.maxScrollExtent);
      if (JoveMotion.reduceMotionOf(context)) {
        _scroll.jumpTo(offset);
      } else {
        unawaited(
          _scroll.animateTo(
            offset,
            duration: JoveMotion.tapScroll,
            curve: JoveMotion.ease,
          ),
        );
      }
    });
  }

  Widget _metaStatsWrap(MangaDetail d, JoveColors colors) {
    final items = <(IconData, String)>[
      if (d.pageCount > 0) (Icons.menu_book_outlined, '共 ${d.pageCount} 页'),
      if (d.likes.trim().isNotEmpty)
        (Icons.thumb_up_alt_outlined, '喜欢 ${d.likes.trim()}'),
      if (d.views.trim().isNotEmpty)
        (Icons.visibility_outlined, '浏览 ${d.views.trim()}'),
      if (d.pubDate.trim().isNotEmpty)
        (Icons.event_outlined, '发布 ${d.pubDate.trim()}'),
      if (d.updateDate.trim().isNotEmpty &&
          d.updateDate.trim() != d.pubDate.trim())
        (Icons.update_rounded, '更新 ${d.updateDate.trim()}'),
    ];
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final (icon, text) in items)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
              decoration: ShapeDecoration(
                color: colors.surfaceContainerLow,
                shape: StadiumBorder(
                  side: BorderSide(color: colors.hairline, width: 0.85),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 13, color: colors.accent),
                  const SizedBox(width: 4.5),
                  Flexible(
                    child: Text(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: colors.muted,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _structuredTermsRow({
    required String label,
    required String kindLabel,
    required String keyPrefix,
    required List<String> terms,
    String blockScope = 'all',
  }) {
    final colors = JoveColors.of(context);
    final search = widget.onTagSearch;
    final maxChipWidth = (MediaQuery.sizeOf(context).width - 48).clamp(
      120.0,
      420.0,
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        runSpacing: 6,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: colors.muted,
            ),
          ),
          for (final term in terms)
            _TermPill(
              pillKey: Key('$keyPrefix$term'),
              label: term,
              maxWidth: maxChipWidth,
              colors: colors,
              onTap: search == null || _selectMode
                  ? null
                  : () => _triggerSearch(search, term),
              onLongPress: _selectMode
                  ? null
                  : () => _showTermMenu(
                      rawTerm: term,
                      displayLabel: term,
                      kindLabel: kindLabel,
                      blockMatchType: 'contains',
                      blockScope: blockScope,
                      onSearch: search,
                    ),
            ),
        ],
      ),
    );
  }

  Widget _topics(List<String> terms, {bool category = false, bool jm = false}) {
    final colors = JoveColors.of(context);
    final search = jm ? widget.onJMTagSearch : widget.onTagSearch;
    final title = category
        ? '分类'
        : jm
        ? 'JM 标签'
        : '标签';
    const initialLimit = 10;
    final hasMore = !category && terms.length > initialLimit;
    final visibleTerms = (!hasMore || _tagsExpanded)
        ? terms
        : terms.take(initialLimit);
    final maxChipWidth = (MediaQuery.sizeOf(context).width - 48).clamp(
      120.0,
      420.0,
    );

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        runSpacing: 6,
        children: [
          Text(
            !jm && search != null ? '$title · 搜这个词' : title,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: colors.muted,
            ),
          ),
          if (!category)
            Semantics(
              button: true,
              label: _translateTags ? '当前汉化标签，点击切换原文' : '当前原文标签，点击切换汉化',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: const Key('detail-toggle-tag-lang'),
                  borderRadius: BorderRadius.circular(999),
                  onTap: () {
                    JoveHaptics.play(context, JoveHapticCue.selection);
                    setState(() => _translateTags = !_translateTags);
                  },
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: _translateTags
                          ? colors.accentContainer
                          : colors.surfaceContainerLow,
                      shape: StadiumBorder(
                        side: BorderSide(
                          color: _translateTags
                              ? colors.accent.withValues(
                                  alpha: colors.isDark ? 0.48 : 0.34,
                                )
                              : colors.hairline,
                          width: 0.85,
                        ),
                      ),
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 36,
                        minHeight: 28,
                      ),
                      child: Center(
                        widthFactor: 1,
                        heightFactor: 1,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          child: Text(
                            _translateTags ? '汉' : '原',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: _translateTags
                                  ? colors.onAccentContainer
                                  : colors.muted,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          for (final rawTag in visibleTerms)
            Builder(
              builder: (_) {
                final display = category
                    ? rawTag
                    : JoveTagTranslations.translate(
                        rawTag,
                        enabled: _translateTags,
                      );
                return _TermPill(
                  pillKey: Key(
                    category ? 'detail-category-$rawTag' : 'detail-tag-$rawTag',
                  ),
                  label: display,
                  maxWidth: maxChipWidth,
                  colors: colors,
                  onTap: search == null || _selectMode
                      ? null
                      : () => _triggerSearch(search, rawTag),
                  onLongPress: _selectMode
                      ? null
                      : () => _showTermMenu(
                          rawTerm: rawTag,
                          displayLabel: display,
                          kindLabel: category ? '分类' : '标签',
                          blockMatchType: category ? 'contains' : 'tag_exact',
                          blockScope: category ? 'all' : 'tag',
                          onSearch: search,
                        ),
                );
              },
            ),
          if (hasMore)
            Material(
              color: Colors.transparent,
              child: InkWell(
                key: const Key('detail-toggle-all-tags'),
                borderRadius: BorderRadius.circular(999),
                onTap: () {
                  JoveHaptics.play(context, JoveHapticCue.selection);
                  setState(() => _tagsExpanded = !_tagsExpanded);
                },
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: colors.surfaceContainerLow,
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: colors.accent.withValues(
                          alpha: colors.isDark ? 0.40 : 0.28,
                        ),
                        width: 0.85,
                      ),
                    ),
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 30,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 5,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _tagsExpanded
                                ? Icons.unfold_less_rounded
                                : Icons.unfold_more_rounded,
                            size: 15,
                            color: colors.accent,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              _tagsExpanded
                                  ? '收起标签'
                                  : '展开全部 ${terms.length} 个标签',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: colors.accent,
                                fontFeatures: const <FontFeature>[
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
            ),
        ],
      ),
    );
  }

  Widget _directoryControls(MangaDetail d, int count) {
    final colors = JoveColors.of(context);
    final editions = _directory!.editions;
    final keys = editions.keys.toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Divider(height: 1, thickness: 0.7, color: colors.hairline),
        const SizedBox(height: 12),
        if (keys.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: colors.accentContainer.withValues(
                  alpha: colors.isDark ? 0.50 : 0.72,
                ),
                shape: StadiumBorder(
                  side: BorderSide(
                    color: colors.accent.withValues(
                      alpha: colors.isDark ? 0.45 : 0.34,
                    ),
                    width: 0.9,
                  ),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 13),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    key: const Key('detail-edition'),
                    isExpanded: true,
                    borderRadius: BorderRadius.circular(16),
                    dropdownColor: colors.isAmoled
                        ? colors.surfaceContainerHigh
                        : colors.surface,
                    icon: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 19,
                      color: colors.onAccentContainer,
                    ),
                    value: _edition,
                    onChanged: _submitting
                        ? null
                        : (key) {
                            if (key == null || key == _edition) return;
                            setState(() {
                              _autoOpenUpdate = false;
                              _edition = key;
                              _clearSelection();
                            });
                          },
                    selectedItemBuilder: (_) => [
                      for (final (i, key) in keys.indexed)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Row(
                            children: [
                              Icon(
                                Icons.layers_outlined,
                                size: 15,
                                color: colors.accent,
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  '版本 ${i + 1} · ${editions[key]!.first.title}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: colors.onAccentContainer,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                    items: [
                      for (final (i, key) in keys.indexed)
                        DropdownMenuItem(
                          value: key,
                          child: Text(
                            '版本 ${i + 1} · ${editions[key]!.first.title}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: key == _edition
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: key == _edition
                                  ? colors.accent
                                  : colors.ink,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            Text(
              '${_filters.isEmpty ? '共' : '筛选出'} $count 话${_refreshing ? ' · 刷新中' : ''}',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                color: colors.ink,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (d.anchor != null)
                  JoveFilterPill(
                    key: const Key('detail-locate'),
                    label: '定位',
                    leading: Icons.my_location_rounded,
                    selected: false,
                    compact: true,
                    onTap: _selectMode ? null : _locate,
                  ),
                if (!_localBook &&
                    widget.api.smartShelf != null &&
                    _canDownload &&
                    d.chapters.isNotEmpty)
                  JoveFilterPill(
                    key: const Key('detail-smart-download-button'),
                    label: '批量下章',
                    leading: Icons.download_for_offline_outlined,
                    selected: false,
                    compact: true,
                    onTap: _submitting || _reading
                        ? null
                        : () => unawaited(_openSmartDownloadSheet(d)),
                  ),
                if (!_markable)
                  _filterChip(
                    'downloaded',
                    '仅看离线',
                    icon: Icons.offline_pin_outlined,
                  ),
              ],
            ),
          ],
        ),
        if (_markable) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 7,
            runSpacing: 6,
            children: [
              _filterChip('unread', '未读'),
              _filterChip(
                'bookmarked',
                '书签',
                icon: Icons.bookmark_border_rounded,
              ),
              _filterChip(
                'downloaded',
                '已下载',
                icon: Icons.offline_pin_outlined,
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _filterChip(String key, String label, {IconData? icon}) {
    final selected = _filters.contains(key);
    return JoveFilterPill(
      key: Key('detail-filter-$key'),
      label: label,
      leading: icon,
      selected: selected,
      compact: true,
      onTap: _submitting
          ? null
          : () {
              JoveHaptics.play(context, JoveHapticCue.selection);
              setState(() {
                _autoOpenUpdate = false;
                if (!selected) {
                  _filters.add(key);
                } else {
                  _filters.remove(key);
                }
                _selected.clear();
                _allMatching = false;
                _rangeAnchorChapterKey = null;
              });
            },
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_selectMode || _submitting,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && _selectMode && !_submitting) setState(_clearSelection);
    },
    child: _buildPage(context),
  );

  Widget _buildPage(BuildContext context) {
    final colors = JoveColors.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    final coverWidth = screenWidth < 310
        ? 84.0
        : (screenWidth < 360 ? 104.0 : 116.0);
    final coverHeight = coverWidth * 1.5;
    final topInset = MediaQuery.paddingOf(context).top;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final d = _detail;
    final chapters = _visible;
    final primary = _primaryChapter;
    final invalidTarget =
        (d?.anchor != null || _pendingChapter != null) &&
        (primary == null || !_canRead(primary));
    return Scaffold(
      backgroundColor: colors.background,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (d == null && _refreshing)
            const Center(child: CircularProgressIndicator())
          else if (d == null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 34,
                      color: colors.danger,
                    ),
                    const SizedBox(height: 10),
                    Text(_error!, textAlign: TextAlign.center),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () => unawaited(_load(allowOnline: true)),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            )
          else
            CustomScrollView(
              controller: _scroll,
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              slivers: [
                // 画报风（Playbill）多段羽化模糊头图
                SliverToBoxAdapter(
                  child: Stack(
                    key: _header,
                    children: [
                      if (!highContrast)
                        Positioned.fill(
                          child: ClipRect(
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                if (_backdropBytes != null) ...[
                                  ImageFiltered(
                                    imageFilter: ImageFilter.blur(
                                      sigmaX: 24,
                                      sigmaY: 24,
                                    ),
                                    child: Opacity(
                                      opacity: colors.isAmoled
                                          ? 0.22
                                          : (colors.isDark ? 0.32 : 0.24),
                                      child: Image.memory(
                                        _backdropBytes!,
                                        fit: BoxFit.cover,
                                        gaplessPlayback: true,
                                      ),
                                    ),
                                  ),
                                  DecoratedBox(
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: <Color>[
                                          colors.background.withValues(
                                            alpha: colors.isDark ? 0.16 : 0.20,
                                          ),
                                          colors.background.withValues(
                                            alpha: colors.isDark ? 0.44 : 0.48,
                                          ),
                                          colors.background.withValues(
                                            alpha: colors.isDark ? 0.76 : 0.78,
                                          ),
                                          colors.background.withValues(
                                            alpha: 0.94,
                                          ),
                                          colors.background,
                                        ],
                                        stops: const <double>[
                                          0.0,
                                          0.32,
                                          0.62,
                                          0.86,
                                          1.0,
                                        ],
                                      ),
                                    ),
                                  ),
                                ] else
                                  DecoratedBox(
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: <Color>[
                                          colors.accentContainer.withValues(
                                            alpha: colors.isAmoled
                                                ? 0.18
                                                : (colors.isDark ? 0.22 : 0.36),
                                          ),
                                          colors.background.withValues(
                                            alpha: 0.85,
                                          ),
                                          colors.background,
                                        ],
                                        stops: const <double>[0.0, 0.56, 1.0],
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(16, topInset + 62, 16, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (_localFailed || _error != null)
                              Container(
                                margin: const EdgeInsets.only(bottom: 12),
                                padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
                                decoration: BoxDecoration(
                                  color: colors.surfaceContainerLow,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: colors.hairline,
                                    width: 0.85,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.info_outline_rounded,
                                      size: 16,
                                      color: colors.warning,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        _localFailed ? '本机状态未能刷新，请重试' : _error!,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          color: colors.muted,
                                        ),
                                      ),
                                    ),
                                    TextButton(
                                      key: const Key('detail-retry'),
                                      onPressed: _submitting || _reading
                                          ? null
                                          : () => unawaited(
                                              _localFailed
                                                  ? _refreshLocal()
                                                  : _load(allowOnline: true),
                                            ),
                                      child: const Text('重试'),
                                    ),
                                  ],
                                ),
                              )
                            else if (d.warning.isNotEmpty) ...[
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 11,
                                  vertical: 7.5,
                                ),
                                margin: const EdgeInsets.only(bottom: 12),
                                decoration: BoxDecoration(
                                  color: colors.warning.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(11),
                                  border: Border.all(
                                    color: colors.warning.withValues(
                                      alpha: 0.34,
                                    ),
                                    width: 0.85,
                                  ),
                                ),
                                child: Text(
                                  d.warning,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: colors.warning,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Semantics(
                                  button: true,
                                  image: true,
                                  label: '查看封面大图',
                                  child: GestureDetector(
                                    onTap: () => _openCoverLightbox(d),
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(12),
                                        boxShadow: highContrast
                                            ? null
                                            : <BoxShadow>[
                                                BoxShadow(
                                                  color: Colors.black
                                                      .withValues(
                                                        alpha: colors.isDark
                                                            ? 0.44
                                                            : 0.14,
                                                      ),
                                                  blurRadius: 18,
                                                  offset: const Offset(0, 8),
                                                ),
                                              ],
                                      ),
                                      child: Stack(
                                        children: [
                                          JoveCoverImage(
                                            api: widget.api,
                                            sourceId: d.sourceId,
                                            bookId: d.bookId,
                                            coverUrl: d.coverUrl,
                                            altCoverUrl: d.altCoverUrl,
                                            localOnly:
                                                _offlineOnly ||
                                                _refreshing ||
                                                d.fromOffline ||
                                                _error != null,
                                            title: d.title,
                                            width: coverWidth,
                                            height: coverHeight,
                                            radius: 12,
                                            heroTag: widget.heroTag,
                                            showShadow: false,
                                            showBorder: false,
                                          ),
                                          Positioned.fill(
                                            child: IgnorePointer(
                                              child: DecoratedBox(
                                                decoration: BoxDecoration(
                                                  borderRadius:
                                                      BorderRadius.circular(12),
                                                  border: Border.all(
                                                    color: colors.isDark
                                                        ? colors.glassSpecular
                                                        : colors.hairline
                                                              .withValues(
                                                                alpha: 0.75,
                                                              ),
                                                    width: 0.85,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const SizedBox(height: 2),
                                      Text(
                                        d.title,
                                        maxLines: 3,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 19.5,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: -0.35,
                                          color: colors.ink,
                                          height: 1.24,
                                        ),
                                      ),
                                      if (d.authors.isNotEmpty) ...[
                                        const SizedBox(height: 8),
                                        Wrap(
                                          spacing: 5,
                                          runSpacing: 5,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Icon(
                                              Icons.person_outline_rounded,
                                              size: 14,
                                              color: colors.accent,
                                            ),
                                            for (final author in d.authors)
                                              _TermPill(
                                                pillKey: Key(
                                                  'detail-author-$author',
                                                ),
                                                label: author,
                                                maxWidth: 168,
                                                compact: true,
                                                colors: colors,
                                                onTap:
                                                    widget.onTagSearch ==
                                                            null ||
                                                        _selectMode
                                                    ? null
                                                    : () => _triggerSearch(
                                                        widget.onTagSearch!,
                                                        author,
                                                      ),
                                                onLongPress: _selectMode
                                                    ? null
                                                    : () => _showTermMenu(
                                                        rawTerm: author,
                                                        displayLabel: author,
                                                        kindLabel: '作者',
                                                        blockMatchType:
                                                            'contains',
                                                        blockScope: 'author',
                                                        onSearch:
                                                            widget.onTagSearch,
                                                      ),
                                              ),
                                          ],
                                        ),
                                      ],
                                      const SizedBox(height: 7),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 5,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.public_rounded,
                                                size: 13.5,
                                                color: colors.muted,
                                              ),
                                              const SizedBox(width: 4),
                                              Flexible(
                                                child: Text(
                                                  '${_localBook ? '本地漫画' : d.sourceId} · 默认${d.defaultMode.label}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w500,
                                                    color: colors.muted,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                          if (d.sourceId == 'JM' &&
                                              d.bookId.trim().isNotEmpty)
                                            Material(
                                              color: Colors.transparent,
                                              child: InkWell(
                                                key: const Key(
                                                  'detail-copy-jm-id',
                                                ),
                                                borderRadius:
                                                    BorderRadius.circular(999),
                                                onTap: () =>
                                                    unawaited(_copyJmCode(d)),
                                                child: DecoratedBox(
                                                  decoration: ShapeDecoration(
                                                    color:
                                                        colors.accentContainer,
                                                    shape: StadiumBorder(
                                                      side: BorderSide(
                                                        color: colors.accent
                                                            .withValues(
                                                              alpha:
                                                                  colors.isDark
                                                                  ? 0.42
                                                                  : 0.28,
                                                            ),
                                                        width: 0.8,
                                                      ),
                                                    ),
                                                  ),
                                                  child: Padding(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 8,
                                                          vertical: 3,
                                                        ),
                                                    child: Row(
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                        Flexible(
                                                          child: Text(
                                                            _jmCodeOf(d),
                                                            maxLines: 1,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style: TextStyle(
                                                              fontSize: 11.5,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w700,
                                                              color: colors
                                                                  .onAccentContainer,
                                                              fontFeatures:
                                                                  const <
                                                                    FontFeature
                                                                  >[
                                                                    FontFeature.tabularFigures(),
                                                                  ],
                                                            ),
                                                          ),
                                                        ),
                                                        const SizedBox(
                                                          width: 4,
                                                        ),
                                                        Icon(
                                                          Icons.copy_rounded,
                                                          size: 12,
                                                          color: colors
                                                              .onAccentContainer,
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                      if (d.anchor != null) ...[
                                        const SizedBox(height: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 9,
                                            vertical: 3.5,
                                          ),
                                          decoration: ShapeDecoration(
                                            color: colors.accentContainer,
                                            shape: StadiumBorder(
                                              side: BorderSide(
                                                color: colors.accent.withValues(
                                                  alpha: colors.isDark
                                                      ? 0.42
                                                      : 0.28,
                                                ),
                                                width: 0.8,
                                              ),
                                            ),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.play_circle_fill_rounded,
                                                size: 13,
                                                color: colors.accent,
                                              ),
                                              const SizedBox(width: 4.5),
                                              Flexible(
                                                child: Text(
                                                  '读至 ${d.anchor!.chapterTitle.isNotEmpty ? d.anchor!.chapterTitle : d.anchor!.chapterId}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.w600,
                                                    color: colors
                                                        .onAccentContainer,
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
                              ],
                            ),
                            _metaStatsWrap(d, colors),
                            const SizedBox(height: 14),
                            // 画报风四联轻卡片操作行（收藏 / 稍后读 / 批量选章 / 排序）
                            Row(
                              children: [
                                Expanded(
                                  child: _ActionTile(
                                    tileKey: const Key('detail-shelf-button'),
                                    icon: d.inShelf
                                        ? Icons.favorite_rounded
                                        : Icons.favorite_border_rounded,
                                    label: d.inShelf ? '已在书架' : '加入书架',
                                    active: d.inShelf,
                                    onTap: () => unawaited(_toggleShelf()),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                if (widget.api.discoverFav != null) ...[
                                  Expanded(
                                    child: _ActionTile(
                                      tileKey: const Key(
                                        'detail-read-later-button',
                                      ),
                                      icon: _inReadLater
                                          ? Icons.watch_later_rounded
                                          : Icons.watch_later_outlined,
                                      label: _inReadLater ? '已在稍后读' : '稍后阅读',
                                      active: _inReadLater,
                                      onTap: () =>
                                          unawaited(_toggleReadLater()),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                Expanded(
                                  child: _ActionTile(
                                    icon: _selectMode
                                        ? Icons.close_rounded
                                        : Icons.checklist_rounded,
                                    label: _selectMode
                                        ? '取消选章'
                                        : _markable
                                        ? '批量选章'
                                        : '批量缓存',
                                    active: _selectMode,
                                    onTap: _canDownload
                                        ? _toggleSelectionMode
                                        : null,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: _ActionTile(
                                    tileKey: const Key('detail-order'),
                                    icon: _descending
                                        ? Icons.south_rounded
                                        : Icons.north_rounded,
                                    label: _descending ? '倒序查看' : '正序查看',
                                    active: false,
                                    onTap: () => setState(
                                      () => _descending = !_descending,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            // 可展开简介 + 流式标签微胶囊
                            if (d.description.trim().isNotEmpty) ...[
                              const SizedBox(height: 12),
                              Semantics(
                                button: true,
                                expanded: _descExpanded,
                                label: _descExpanded ? '收起简介' : '展开简介',
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => setState(
                                    () => _descExpanded = !_descExpanded,
                                  ),
                                  child: AnimatedSize(
                                    duration: JoveMotion.duration(
                                      context,
                                      JoveMotion.enter,
                                    ),
                                    curve: JoveMotion.ease,
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          d.description.trim(),
                                          maxLines: _descExpanded ? 24 : 3,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: colors.muted,
                                            height: 1.56,
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Center(
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 1,
                                            ),
                                            decoration: ShapeDecoration(
                                              color: colors.surfaceContainerLow,
                                              shape: StadiumBorder(
                                                side: BorderSide(
                                                  color: colors.hairline,
                                                  width: 0.75,
                                                ),
                                              ),
                                            ),
                                            child: Icon(
                                              _descExpanded
                                                  ? Icons
                                                        .keyboard_arrow_up_rounded
                                                  : Icons
                                                        .keyboard_arrow_down_rounded,
                                              size: 16,
                                              color: colors.muted,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                            if (d.originals.isNotEmpty)
                              _structuredTermsRow(
                                label: '原作',
                                kindLabel: '原作',
                                keyPrefix: 'detail-original-',
                                terms: d.originals,
                              ),
                            if (d.characters.isNotEmpty)
                              _structuredTermsRow(
                                label: '角色',
                                kindLabel: '角色',
                                keyPrefix: 'detail-character-',
                                terms: d.characters,
                              ),
                            if (d.categories.isNotEmpty)
                              _topics(d.categories, category: true),
                            if (d.tags.isNotEmpty)
                              _topics(
                                d.tags,
                                jm:
                                    d.sourceId == 'JM' &&
                                    widget.onJMTagSearch != null,
                              ),
                            const SizedBox(height: 12),
                            _directoryControls(d, chapters.length),
                            if (invalidTarget && !_refreshing)
                              Text(
                                _pendingChapter != null
                                    ? '更新中的章节不可用，请从目录重新选章'
                                    : _directory?.current != null &&
                                          _directory?.current?.editionKey !=
                                              _edition
                                    ? '上次阅读在其他版本，可定位或重新选章'
                                    : '找不到原来的阅读位置，请从目录重新选章',
                                style: TextStyle(color: colors.danger),
                              ),
                            if (chapters.isEmpty)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 24,
                                ),
                                child: Center(
                                  child: Text(
                                    _filters.isEmpty ? '暂无章节' : '没有符合筛选条件的章节',
                                    style: TextStyle(color: colors.muted),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                // 高密度章节列表（含单章快捷离线下载按钮）
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    0,
                    16,
                    bottomInset + (_selectMode ? 144 : 96),
                  ),
                  sliver: SliverFixedExtentList.builder(
                    itemExtent: _ChapterRow.extent(context),
                    itemCount: chapters.length,
                    itemBuilder: (context, index) {
                      final ch =
                          chapters[_descending
                              ? chapters.length - 1 - index
                              : index];
                      final selected = _selectMode
                          ? _selected.contains(_keyOf(ch))
                          : null;
                      void onTap() => _selectMode
                          ? _toggleChapter(ch)
                          : unawaited(_openChapter(ch));
                      final onLongPress = _canDownload
                          ? () => _handleLongPressChapter(ch)
                          : null;
                      if (ch.damaged) {
                        return _DamagedChapterRow(
                          localBook: _localBook,
                          chapter: ch,
                          current: _directory?.current == ch,
                          showState: _markable,
                          selected: selected,
                          onTap: onTap,
                          onLongPress: onLongPress,
                          onRepair: _localBook || _submitting || _reading
                              ? null
                              : () => unawaited(_repairChapter(d, ch)),
                        );
                      }
                      return _ChapterRow(
                        chapter: ch,
                        current: _directory?.current == ch,
                        anchor: _directory?.current == ch ? d.anchor : null,
                        showState: _markable,
                        selected: selected,
                        onTap: onTap,
                        onLongPress: onLongPress,
                        onDownload: !_localBook && _canDownload
                            ? () => unawaited(
                                _apply(_ChapterAction.download, single: ch),
                              )
                            : null,
                      );
                    },
                  ),
                ),
              ],
            ),
          // 顶部悬浮液态玻璃返回/批量下载钮
          Positioned(
            top: topInset + 10,
            left: 16,
            right: 16,
            child: Row(
              children: [
                JoveGlassIconButton(
                  buttonKey: const Key('detail-back-button'),
                  icon: Icons.arrow_back_ios_new_rounded,
                  iconSize: 18,
                  label: '返回',
                  onPressed: () => _selectMode && !_submitting
                      ? setState(_clearSelection)
                      : Navigator.of(context).pop(),
                ),
                const Spacer(),
                if (_offlineOnly && !_localBook && d != null) ...[
                  JoveGlassIconButton(
                    buttonKey: const Key('detail-refresh-online-button'),
                    icon: Icons.refresh_rounded,
                    label: '刷新目录',
                    onPressed: _refreshing || _submitting || _reading
                        ? null
                        : () => unawaited(_load(allowOnline: true)),
                  ),
                  if (_canDownload) const SizedBox(width: 8),
                ],
                if (d != null && _canDownload)
                  JoveGlassIconButton(
                    buttonKey: const Key('detail-download-mode-button'),
                    active: _selectMode,
                    icon: _selectMode
                        ? Icons.close_rounded
                        : _markable
                        ? Icons.checklist_rounded
                        : Icons.download_outlined,
                    label: _selectMode
                        ? '退出选章'
                        : _markable
                        ? '批量选章'
                        : '批量下载',
                    onPressed: _submitting ? null : _toggleSelectionMode,
                  ),
              ],
            ),
          ),
          // 滚到长目录末尾时，全选和标记仍在手边。
          if (d != null && _selectMode)
            Positioned(
              left: 12,
              right: 12,
              bottom: bottomInset + 16,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 4, bottom: 6),
                    child: JoveGlassSurface(
                      radius: 22,
                      blurSigma: 0,
                      tintOverride: colors.glassTint,
                      shadowStrength: 0.55,
                      child: Material(
                        type: MaterialType.transparency,
                        child: InkWell(
                          key: const Key('detail-select-invert'),
                          borderRadius: BorderRadius.circular(22),
                          onTap: chapters.isEmpty || _submitting
                              ? null
                              : _invertSelection,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: 68,
                              minHeight: 44,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 13,
                                vertical: 8,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.swap_horiz_rounded,
                                    size: 18,
                                    color: chapters.isEmpty || _submitting
                                        ? colors.subtle
                                        : colors.accent,
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    '反选',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                      color: chapters.isEmpty || _submitting
                                          ? colors.subtle
                                          : colors.ink,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  _SelectionBar(
                    canEnqueue: !_localBook,
                    count: _selected.length,
                    allSelected:
                        chapters.isNotEmpty &&
                        _selected.length == chapters.length,
                    onSelectAll: chapters.isEmpty || _submitting
                        ? null
                        : _toggleAll,
                    markable: _markable,
                    onAction: _selected.isEmpty || _submitting
                        ? null
                        : (action) => unawaited(_apply(action)),
                  ),
                ],
              ),
            )
          else if (d != null && d.chapters.isNotEmpty && !_selectMode)
            Positioned(
              right: 18,
              bottom: bottomInset + 18,
              child: Builder(
                builder: (context) {
                  final readLabel = invalidTarget
                      ? '重新选章'
                      : d.anchor == null
                      ? '开始阅读'
                      : '继续阅读';
                  void handleReadAction() {
                    if (invalidTarget) {
                      _locate(reselect: true);
                    } else {
                      unawaited(_openChapter(primary));
                    }
                  }

                  return Semantics(
                    button: true,
                    enabled: !_reading,
                    label: readLabel,
                    child: FocusableActionDetector(
                      enabled: !_reading,
                      mouseCursor: _reading
                          ? SystemMouseCursors.basic
                          : SystemMouseCursors.click,
                      actions: <Type, Action<Intent>>{
                        ActivateIntent: CallbackAction<ActivateIntent>(
                          onInvoke: (_) {
                            if (!_reading) {
                              JoveHaptics.play(context, JoveHapticCue.action);
                              handleReadAction();
                            }
                            return null;
                          },
                        ),
                        ButtonActivateIntent:
                            CallbackAction<ButtonActivateIntent>(
                              onInvoke: (_) {
                                if (!_reading) {
                                  JoveHaptics.play(
                                    context,
                                    JoveHapticCue.action,
                                  );
                                  handleReadAction();
                                }
                                return null;
                              },
                            ),
                      },
                      child: Builder(
                        builder: (focusContext) {
                          final hasFocus = Focus.of(focusContext).hasFocus;
                          return JoveSpringTap(
                            key: const Key('detail-read-button'),
                            onTap: _reading ? null : handleReadAction,
                            pressedScale: 0.94,
                            haptic: JoveHapticCue.action,
                            child: Container(
                              constraints: const BoxConstraints(minHeight: 48),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 12,
                              ),
                              decoration: ShapeDecoration(
                                color: colors.accent,
                                shape: StadiumBorder(
                                  side: hasFocus
                                      ? BorderSide(
                                          color: colors.onAccent,
                                          width: 2,
                                          strokeAlign:
                                              BorderSide.strokeAlignInside,
                                        )
                                      : BorderSide.none,
                                ),
                                shadows: highContrast
                                    ? null
                                    : <BoxShadow>[
                                        BoxShadow(
                                          color: Colors.black.withValues(
                                            alpha: colors.isDark ? 0.38 : 0.16,
                                          ),
                                          blurRadius: 16,
                                          offset: const Offset(0, 6),
                                        ),
                                      ],
                              ),
                              child: ExcludeSemantics(
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      invalidTarget
                                          ? Icons.format_list_bulleted_rounded
                                          : Icons.play_arrow_rounded,
                                      size: 20,
                                      color: colors.onAccent,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      readLabel,
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: -0.1,
                                        color: colors.onAccent,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
          if (_toastMessage != null)
            Positioned(
              top: topInset + 64,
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
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    this.tileKey,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final Key? tileKey;
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final enabled = onTap != null;
    final iconColor = !enabled
        ? colors.subtle
        : (active ? colors.accent : colors.ink.withValues(alpha: 0.86));
    final labelColor = !enabled
        ? colors.subtle
        : (active ? colors.onAccentContainer : colors.muted);
    final bgColor = active
        ? colors.accentContainer
        : colors.surfaceContainerLow.withValues(alpha: enabled ? 1.0 : 0.6);
    final borderColor = active
        ? colors.accent.withValues(alpha: colors.isDark ? 0.48 : 0.34)
        : colors.hairline;

    return Semantics(
      button: true,
      enabled: enabled,
      selected: active,
      label: label,
      child: JoveSpringTap(
        key: tileKey,
        onTap: onTap,
        pressedScale: 0.94,
        haptic: JoveHapticCue.selection,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 54),
          child: AnimatedContainer(
            duration: JoveMotion.duration(
              context,
              const Duration(milliseconds: 160),
            ),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: borderColor, width: 0.85),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 19, color: iconColor),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                        color: labelColor,
                      ),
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

class _TermPill extends StatelessWidget {
  const _TermPill({
    required this.pillKey,
    required this.label,
    required this.maxWidth,
    required this.colors,
    this.compact = false,
    this.onTap,
    this.onLongPress,
  });

  final Key pillKey;
  final String label;
  final double maxWidth;
  final JoveColors colors;
  final bool compact;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: pillKey,
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        onLongPress: onLongPress,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: colors.surfaceContainerLow,
            shape: StadiumBorder(
              side: BorderSide(color: colors.hairline, width: 0.85),
            ),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: compact ? 36 : 48,
              minHeight: compact ? 26 : 30,
              maxWidth: maxWidth,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 9 : 11,
                  vertical: compact ? 3.5 : 5,
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: compact ? FontWeight.w600 : FontWeight.w500,
                    color: colors.ink.withValues(alpha: 0.92),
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

class _MenuActionTile extends StatelessWidget {
  const _MenuActionTile({
    required this.tileKey,
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.onTap,
  });

  final Key tileKey;
  final IconData icon;
  final Color iconColor;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return InkWell(
      key: tileKey,
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 50),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: iconColor.withValues(
                    alpha: colors.isDark ? 0.16 : 0.12,
                  ),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 18, color: iconColor),
              ),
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
            ],
          ),
        ),
      ),
    );
  }
}

class _DamagedChapterRow extends StatelessWidget {
  final bool localBook;

  const _DamagedChapterRow({
    required this.localBook,
    required this.chapter,
    required this.current,
    required this.showState,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onRepair,
  });

  final ChapterSummary chapter;
  final bool current;
  final bool showState;
  final bool? selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onRepair;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final state = switch (chapter.readState) {
      'read' => '已读',
      'inProgress' => '在读',
      'unread' => '未读',
      _ => '',
    };
    final prefixParts = <String>[
      if (current) '上次阅读',
      if (showState && state.isNotEmpty) state,
    ];
    final promptText = [
      ...prefixParts,
      localBook ? '本地文件损坏 · 请重新导入原文件' : '副本损坏 · 点此修复',
    ].join(' · ');

    return Semantics(
      checked: selected,
      child: InkWell(
        key: Key('detail-chapter-${chapter.id}'),
        borderRadius: BorderRadius.circular(8),
        onTap: (selected == null && onRepair != null) ? onRepair : onTap,
        onLongPress: onLongPress,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.warning.withValues(
              alpha: colors.isDark ? 0.08 : 0.07,
            ),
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
                else
                  SizedBox(
                    width: 22,
                    child: Icon(
                      Icons.warning_amber_rounded,
                      size: 17,
                      color: colors.warning,
                    ),
                  ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        chapter.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          height: 1.38,
                          fontWeight: current
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: current
                              ? colors.accent
                              : showState && chapter.readState == 'read'
                              ? colors.muted
                              : colors.ink,
                        ),
                      ),
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: selected == null ? onRepair : null,
                        child: Text(
                          promptText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.38,
                            fontWeight: FontWeight.w600,
                            color: colors.warning,
                          ),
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
                if (selected == null && !localBook)
                  IconButton(
                    key: Key('detail-repair-${chapter.id}'),
                    tooltip: '修复坏页',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 48,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: onRepair,
                    icon: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: colors.warning.withValues(
                          alpha: colors.isDark ? 0.18 : 0.14,
                        ),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: colors.warning.withValues(alpha: 0.42),
                          width: 0.85,
                        ),
                      ),
                      child: Icon(
                        Icons.build_circle_outlined,
                        size: 16,
                        color: colors.warning,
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
