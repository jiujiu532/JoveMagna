import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/core_api.dart';
import '../core/download_feed.dart';
import '../core/models.dart';
import '../core/native_bridge.dart';
import '../core/settings_writer.dart';
import '../core/privacy_controller.dart';
import '../core/theme.dart';
import 'local_books_page.dart';
import 'migration_page.dart';
import 'privacy_page.dart';
import '../reader/live_reader_page.dart';
import 'detail_page.dart';
import 'discover_tab.dart';
import 'downloads_tab.dart';
import 'glass_surface.dart';
import 'image_favorites_page.dart';
import 'motion_primitives.dart';
import 'profile_tab.dart';
import 'shelf_tab.dart';
import 'shelf_updates.dart';

/// 正式端主壳：只在确认进入时创建页面；进度、下载和书架变更分别刷新。
class ShellPage extends StatefulWidget {
  const ShellPage({
    super.key,
    required this.api,
    required this.themeMode,
    required this.onThemeModeChanged,
    this.onAmoledChanged,
    this.privacy,
    this.transfer,
    this.exportBackupFile = NativeCoreBridge.exportBackupDocument,
    this.importBackupFile = NativeCoreBridge.importBackupDocument,
  });

  final CoreApi api;
  final PrivacyController? privacy;
  final TransferApi? transfer;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final ValueChanged<bool>? onAmoledChanged;
  final BackupFileExporter exportBackupFile;
  final BackupFileImporter importBackupFile;

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> with WidgetsBindingObserver {
  int _tabIndex = 0;
  bool _incognito = false;
  int _searchSession = 0;

  TransferApi? get _transfer {
    final api = widget.api;
    return widget.transfer ?? (api is LoopbackCoreApi ? api.transfer : null);
  }

  void _onPrivacyChanged() {
    final enabled = widget.privacy?.incognito ?? false;
    if (!mounted || enabled == _incognito) return;
    setState(() {
      _incognito = enabled;
      _pendingTagSearch = null;
      _pendingJMTag = false;
      _searchSession++;
    });
  }

  bool _startFailed = false;
  bool _foreground = true;
  int _libraryTicket = 0;
  int _historyTicket = 0;
  int _readLaterTicket = 0;
  int _openTicket = 0;
  int _backupEpoch = 0;
  String? _opening;
  String? _pendingTagSearch;
  bool _pendingJMTag = false;
  String _libraryRevision = '';
  ShelfSummaryState _summaryState = ShelfSummaryState.ready;
  String? _lastTheme;
  bool? _lastWifiOnly;
  Set<String> _capabilities = const {};
  List<SourceDescriptor> _sources = const [];
  List<ShelfEntry> _shelf = const [];
  List<HistoryEntry> _history = const [];
  List<ReadLaterEntry> _readLater = const [];
  SettingsWriter? _preferences;
  DownloadFeed? _feed;

  @override
  void initState() {
    super.initState();
    _incognito = widget.privacy?.incognito ?? false;
    widget.privacy?.addListener(_onPrivacyChanged);
    WidgetsBinding.instance.addObserver(this);
    unawaited(_bootstrapData());
  }

  @override
  void dispose() {
    widget.privacy?.removeListener(_onPrivacyChanged);
    WidgetsBinding.instance.removeObserver(this);
    _feed?.dispose();
    _preferences?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _feed?.foreground(_foreground);
  }

  void _notice(String message, [VoidCallback? retry]) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          action: retry == null
              ? null
              : SnackBarAction(label: '重试', onPressed: retry),
        ),
      );
  }

  Future<BootstrapData> _legacySnapshot() async {
    final (sources, settings, shelf, history) = await (
      widget.api.listSources(),
      widget.api.getSettings(),
      widget.api.listShelf(),
      widget.api.listHistory(),
    ).wait;
    return BootstrapData(
      capabilities: const {},
      sources: sources,
      settings: settings,
      shelfPreview: shelf,
      recent: history,
      downloads: null,
    );
  }

  Future<void> _bootstrapData() async {
    if (_startFailed) setState(() => _startFailed = false);
    try {
      final snapshot = await widget.api.bootstrap();
      if (!mounted) return;
      final data = snapshot ?? await _legacySnapshot();
      if (!mounted) return;
      _capabilities = data.capabilities;
      _sources = data.sources;
      _shelf = data.shelfPreview;
      // 非空启动预览可能被截断，首帧仍可读书，但不能拿它枚举全部追更目标。
      if (snapshot != null && _shelf.isNotEmpty && widget.api.library != null) {
        _summaryState = ShelfSummaryState.loading;
      }
      _history = data.recent;
      _readLater = data.readLaterPreview;
      _preferences = SettingsWriter(
        widget.api,
        data.settings,
        _notice,
        writable: _capabilities.contains('settingsPatch'),
      )..addListener(_applySettings);
      _lastWifiOnly = data.settings.downloadWifiOnly;
      _feed = DownloadFeed(
        widget.api,
        data.downloads,
        () => unawaited(_refreshLibrary(history: false)),
        () => _notice('下载明细未能刷新', () => unawaited(_feed!.refresh())),
        settingsProvider: () => _preferences?.value ?? data.settings,
      )..addListener(_downloadChanged);
      _activeDownloads = _feed!.active;
      _applySettings();
      if (_foreground) {
        _feed!.start();
      } else {
        _feed!.foreground(false);
      }
      // 首帧可直接按锚点读。离线角标和预览以外的条目不阻塞首屏。
      final needLibrarySync =
          snapshot != null && (_shelf.isNotEmpty || data.moreHistory);
      final needMoreReadLater =
          data.moreReadLater && widget.api.discoverFav != null;
      if (needLibrarySync || needMoreReadLater) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (needLibrarySync) {
            unawaited(_refreshLibrary(history: data.moreHistory));
          }
          if (needMoreReadLater) {
            unawaited(_syncReadLater());
          }
        });
      }
    } catch (_) {
      if (mounted) setState(() => _startFailed = true);
    }
  }

  void _applySettings() {
    final settings = _preferences!.value;
    final raw = settings.themeMode;
    if (_lastTheme != raw) {
      _lastTheme = raw;
      widget.onAmoledChanged?.call(raw == 'amoled');
      widget.onThemeModeChanged(switch (raw) {
        'light' => ThemeMode.light,
        'dark' || 'amoled' => ThemeMode.dark,
        _ => ThemeMode.system,
      });
    }
    if (_lastWifiOnly != settings.downloadWifiOnly) {
      _lastWifiOnly = settings.downloadWifiOnly;
      unawaited(_feed?.syncNetworkPolicy());
    }
    setState(() {});
  }

  void _toggleLightDarkTheme() {
    final mode = Theme.of(context).brightness == Brightness.dark
        ? 'light'
        : 'dark';
    unawaited(_preferences!.save({'themeMode': mode}));
  }

  int _activeDownloads = 0;
  void _downloadChanged() {
    final active = _feed!.active;
    if (active != _activeDownloads || _tabIndex == 2) {
      setState(() => _activeDownloads = active);
    }
  }

  Future<void> _refreshLibrary({
    bool history = true,
    bool invalidate = false,
  }) async {
    final ticket = ++_libraryTicket;
    final historyTicket = history ? ++_historyTicket : null;
    if (invalidate || _summaryState == ShelfSummaryState.failed) {
      // 写入或冲突后，旧条目可以继续展示，但不再代表完整检查集合或写入基线。
      setState(() {
        _libraryRevision = '';
        _summaryState = ShelfSummaryState.loading;
      });
    }
    try {
      final (snapshot, recent) = await (
        widget.api.library?.summary() ??
            widget.api.listShelf().then((items) => LibrarySnapshot('', items)),
        history ? widget.api.listHistory() : Future.value(_history),
      ).wait;
      if (!mounted) return;
      // 下载完成只刷新角标，不能因此丢掉正在返回的阅读历史。
      setState(() {
        if (ticket == _libraryTicket) {
          _shelf = snapshot.items;
          _libraryRevision = snapshot.revision;
          _summaryState = ShelfSummaryState.ready;
        }
        if (historyTicket == _historyTicket) _history = recent;
      });
    } catch (_) {
      if (mounted && ticket == _libraryTicket) {
        if (_summaryState == ShelfSummaryState.loading) {
          setState(() => _summaryState = ShelfSummaryState.failed);
        }
        _notice('书架未能刷新，已保留上次内容', () => unawaited(_refreshLibrary()));
      }
    }
  }

  void _selectTab(int index, {String? query, bool jmTag = false}) {
    if (_tabIndex == index && query == null) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _openTicket++;
    _opening = null;
    setState(() {
      _tabIndex = index;
      _pendingTagSearch = query;
      _pendingJMTag = jmTag;
    });
    _feed!.show(index == 2);
  }

  Future<void> _syncReadLater() async {
    final favApi = widget.api.discoverFav;
    if (favApi == null) return;
    final ticket = ++_readLaterTicket;
    try {
      final latest = await favApi.listReadLater();
      if (!mounted || ticket != _readLaterTicket) return;
      setState(() => _readLater = latest);
    } catch (_) {
      // 同步异常保留上次快照。
    }
  }

  Future<void> _moveReadLaterToShelf(ReadLaterEntry entry) async {
    final favApi = widget.api.discoverFav;
    if (favApi == null) return;
    final next = await favApi.moveReadLaterToShelf([entry.bookKey]);
    if (!mounted) return;
    _readLaterTicket++;
    setState(() => _readLater = next);
    await _refreshLibrary(history: false, invalidate: true);
    if (mounted) _notice('已将「${entry.title}」转入书架');
  }

  Future<void> _removeReadLater(ReadLaterEntry entry) async {
    final favApi = widget.api.discoverFav;
    if (favApi == null) return;
    final next = await favApi.removeReadLater([entry.bookKey]);
    if (!mounted) return;
    _readLaterTicket++;
    setState(() => _readLater = next);
  }

  Future<void> _refreshTransfers() async {
    if (!mounted) return;
    await _refreshLibrary(invalidate: true);
    if (mounted) await _feed?.refresh();
  }

  void _openTransferredBook(String sourceId, String bookId) {
    if (!mounted) return;
    final entry = _shelf
        .where((item) => item.sourceId == sourceId && item.bookId == bookId)
        .firstOrNull;
    final copy = _feed?.overview?.offlineBooks
        .where((item) => item.sourceId == sourceId && item.bookId == bookId)
        .firstOrNull;
    if (entry == null && copy == null) {
      _notice('本机目录已变化，请刷新书库后再试');
      return;
    }
    _openDetail(
      entry?.summary ??
          MangaSummary(
            sourceId: sourceId,
            bookId: bookId,
            bookKey: copy!.bookKey,
            title: copy.title,
            coverUrl: copy.coverUrl,
            defaultMode: copy.defaultMode,
          ),
      localOnly: copy != null || sourceId == 'local',
    );
  }

  void _openLibraryTool(Widget page) {
    _openTicket++;
    _opening = null;
    unawaited(
      Navigator.of(context)
          .push<void>(MaterialPageRoute<void>(builder: (_) => page)),
    );
  }

  void _openLocalBooks() => _openLibraryTool(
    LocalBooksPage(
      transfer: _transfer!,
      api: widget.api,
      onChanged: _refreshTransfers,
      onOpen: (sourceId, bookId, title) {
        if (!mounted) return;
        // 离线目录独立于书架和下载栏的延迟加载状态。
        _openDetail(
          MangaSummary(
            sourceId: sourceId,
            bookId: bookId,
            bookKey: '$sourceId::$bookId',
            title: title,
            coverUrl: '',
            defaultMode: ReadingMode.paged,
          ),
          localOnly: true,
        );
      },
    ),
  );

  void _openMigration() => _openLibraryTool(
    MigrationPage(
      transfer: _transfer!,
      api: widget.api,
      onChanged: _handleBackupRestored,
      onOpen: _openTransferredBook,
    ),
  );

  void _openPrivacy() => _openLibraryTool(
    PrivacyPage(controller: widget.privacy!, onRestored: _handleBackupRestored),
  );

  void _openImageFavorites() {
    _openTicket++;
    _opening = null;
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => ImageFavoritesPage(
            api: widget.api,
            onJumpToBook: _jumpFromImageFavorite,
          ),
        ),
      ),
    );
  }

  void _openDetail(
    MangaSummary summary, {
    String? heroTag,
    String? chapterKey,
    bool localOnly = false,
  }) {
    _openTicket++;
    _opening = null;
    unawaited(
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute<void>(
              builder: (_) => DetailPage(
                api: widget.api,
                summary: summary,
                heroTag: heroTag,
                localOnly: localOnly || summary.sourceId == 'local',
                initialTranslateTags: _preferences?.value.translateTags ?? true,
                onOpenReader: _openReader,
                onShelfChanged: () {
                  if (mounted) unawaited(_refreshLibrary(invalidate: true));
                },
                onCatalogChanged: () {
                  if (mounted) unawaited(_refreshLibrary(history: false));
                },
                onDownloadsChanged: _feed!.sync,
                initialChapterKey: chapterKey,
                onTagSearch: (tag) => _selectTab(1, query: tag),
                onJMTagSearch:
                    widget.api.browse != null &&
                        _sources.any(
                          (s) =>
                              s.id == 'JM' &&
                              s.enabled &&
                              s.operations.contains('tag'),
                        )
                    ? (tag) => _selectTab(1, query: tag, jmTag: true)
                    : null,
              ),
            ),
          )
          .then((_) {
            if (mounted && widget.api.discoverFav != null) {
              unawaited(_syncReadLater());
            }
          }),
    );
  }

  Future<void> _batchShelf(
    List<String> keys,
    String action, {
    String category = '',
    bool? following,
  }) async {
    final library = widget.api.library;
    if (library == null) throw const LibraryConflict();
    try {
      // 启动预览不含修订；不能拿后补的修订直接代替用户看到的快照提交。
      if (_libraryRevision.isEmpty) throw const LibraryConflict();
      await library.batch(
        _libraryRevision,
        keys,
        action: action,
        category: category,
        following: following,
      );
    } on LibraryConflict {
      if (mounted) await _refreshLibrary(history: false, invalidate: true);
      rethrow;
    }
    if (mounted) await _refreshLibrary(history: false, invalidate: true);
  }

  Future<void> _openReader(
    MangaDetail detail,
    ChapterSummary chapter, {
    ReadingAnchor? resumeAnchor,
    ReadingAnchor? returnOriginAnchor,
    bool resume = false,
    bool? resumeOnServer,
    bool localOnly = false,
    BuildContext? navigatorContext,
  }) async {
    Future<bool>? pending;
    final nav = Navigator.of(navigatorContext ?? context);
    await nav.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => LiveReaderPage(
          onClosing: (writes) => pending = writes,
          api: widget.api,
          detail: detail,
          initialChapter: chapter,
          initialAnchor: resumeAnchor,
          returnOriginAnchor: returnOriginAnchor,
          resume: resumeOnServer ?? (resume || resumeAnchor != null),
          resumeOnServer: resumeOnServer,
          localOnly: localOnly,
          settingsWriter: _preferences,
          onToggleTheme: _toggleLightDarkTheme,
          onDownloadsChanged: _feed!.sync,
        ),
      ),
    );
    // 不阻塞返回动画；等位置与读标都落定，再由入口读回本机快照，不采纳失败的位置。
    if (await pending == false) _notice('未能保存阅读位置');
  }

  Future<void> _jumpFromImageFavorite(
    BuildContext pageContext,
    ImageFavorite fav,
  ) async {
    final bookKey = fav.bookKey.isNotEmpty
        ? fav.bookKey
        : '${fav.sourceId}::${fav.bookId}';
    if (_opening == bookKey) return;
    _opening = bookKey;
    final ticket = ++_openTicket;
    try {
      MangaDetail? local;
      if (widget.api.library != null) {
        try {
          local = await widget.api.library!.cachedDetail(
            fav.sourceId,
            fav.bookId,
          );
        } catch (_) {
          local = null;
        }
        if (!mounted || ticket != _openTicket) return;
      }
      if (local == null || resolveFavoriteTargetChapter(local, fav) == null) {
        try {
          if (_capabilities.contains('offlineDetail')) {
            local = await widget.api.offlineDetail(
              fav.sourceId,
              fav.bookId,
              fav.chapterId,
            );
            local ??= await widget.api.offlineDetail(
              fav.sourceId,
              fav.bookId,
              '',
            );
          } else {
            local = await _legacyOffline(
              ShelfEntry(
                bookKey: bookKey,
                sourceId: fav.sourceId,
                bookId: fav.bookId,
                title: fav.bookTitle,
                coverUrl: fav.coverUrl,
                defaultMode: fav.readingMode.isNotEmpty
                    ? ReadingMode.fromWire(fav.readingMode)
                    : ReadingMode.webtoon,
              ),
            );
          }
        } catch (_) {
          local = null;
        }
        if (!mounted || ticket != _openTicket) return;
      }

      final sourceDisabled = _sources.any(
        (s) => s.id == fav.sourceId && !s.enabled,
      );
      final localHasTarget =
          local != null && resolveFavoriteTargetChapter(local, fav) != null;
      if (!localHasTarget && fav.sourceId == 'local') {
        _notice('请重新导入原文件后查看收藏页');
        return;
      }
      if (!localHasTarget && sourceDisabled) {
        _notice('本话未完整下载，来源已停用');
        return;
      }

      final detail = localHasTarget
          ? local
          : await widget.api.getDetail(fav.sourceId, fav.bookId);
      if (!mounted || !pageContext.mounted || ticket != _openTicket) return;

      final targetChapter = resolveFavoriteTargetChapter(detail, fav);
      if (targetChapter == null ||
          (targetChapter.missing && !targetChapter.downloaded)) {
        _notice('找不到收藏页所在章节，请从目录选择章节');
        return;
      }
      if (sourceDisabled && !targetChapter.downloaded) {
        _notice('本话未完整下载，来源已停用');
        return;
      }

      final shelfMatch = _shelf
          .where((e) => e.bookKey == detail.bookKey)
          .firstOrNull;
      final rawMainAnchor = detail.anchor ?? shelfMatch?.anchor;
      final favTargetAnchor = buildFavoriteTargetAnchor(
        detail: detail,
        targetChapter: targetChapter,
        favorite: fav,
        existingMainAnchor: rawMainAnchor,
      );
      final existingMainAnchor =
          isDistinctReturnOriginAnchor(rawMainAnchor, favTargetAnchor)
          ? rawMainAnchor
          : null;

      MangaDetail detailForReader = detail;
      if (widget.api.reader == null) {
        final filtered = detail.chapters
            .where(
              (ch) =>
                  (!ch.missing || ch.downloaded) &&
                  (ch.editionKey == targetChapter.editionKey ||
                      (existingMainAnchor != null &&
                          (ch.id == existingMainAnchor.chapterId ||
                              (existingMainAnchor.chapterKey.isNotEmpty &&
                                  ch.chapterKey ==
                                      existingMainAnchor.chapterKey)))),
            )
            .toList();
        if (filtered.isNotEmpty) {
          detailForReader = detail.copyWith(chapters: filtered);
        }
      }

      await _openReader(
        detailForReader,
        targetChapter,
        resumeAnchor: favTargetAnchor,
        returnOriginAnchor: existingMainAnchor,
        resume: false,
        resumeOnServer: false,
        localOnly: targetChapter.downloaded || detail.fromOffline,
        navigatorContext: pageContext,
      );
      if (mounted) await _refreshLibrary();
    } catch (_) {
      if (mounted && ticket == _openTicket) {
        _notice('暂时无法打开该收藏页所在章节');
      }
    } finally {
      if (ticket == _openTicket) _opening = null;
    }
  }

  // 缺少新接口的内核只读本机下载清单，不能用联网详情来判断禁用来源是否有副本。
  Future<MangaDetail?> _legacyOffline(ShelfEntry entry) async {
    final overview = _feed!.overview ?? await widget.api.getDownloadsOverview();
    final offline = overview.offlineBooks
        .where(
          (b) =>
              b.bookKey == entry.bookKey &&
              b.sourceId == entry.sourceId &&
              b.bookId == entry.bookId,
        )
        .firstOrNull;
    if (offline == null || offline.chapters.isEmpty) return null;
    final target = entry.anchor?.chapterId;
    if (target == null
        ? offline.chapters.first.index != 0
        : !offline.chapters.any((c) => c.id == target)) {
      return null;
    }
    return MangaDetail(
      sourceId: entry.sourceId,
      bookId: entry.bookId,
      bookKey: entry.bookKey,
      title: entry.title,
      coverUrl: entry.coverUrl,
      defaultMode: entry.defaultMode,
      chapters: offline.chapters,
      fromOffline: true,
      anchor: entry.anchor,
    );
  }

  Future<void> _quickRead(
    ShelfEntry entry, {
    bool preferEntryAnchor = false,
  }) async {
    if (_opening == entry.bookKey) return;
    _opening = entry.bookKey;
    final ticket = ++_openTicket;
    try {
      if (widget.api.reader != null) {
        MangaDetail? local;
        if (widget.api.library != null) {
          try {
            local = await widget.api.library!.cachedDetail(
              entry.sourceId,
              entry.bookId,
            );
          } catch (_) {
            local = null;
          }
          if (!mounted || ticket != _openTicket) return;
        }
        if (local == null || local.chapters.isEmpty) {
          try {
            local = _capabilities.contains('offlineDetail')
                ? await widget.api.offlineDetail(
                    entry.sourceId,
                    entry.bookId,
                    entry.anchor?.chapterId ?? '',
                  )
                : await _legacyOffline(entry);
            if ((local == null || local.chapters.isEmpty) &&
                _capabilities.contains('offlineDetail') &&
                entry.downloadedChapters > 0 &&
                (entry.anchor?.chapterId.isNotEmpty ?? false)) {
              local = await widget.api.offlineDetail(
                entry.sourceId,
                entry.bookId,
                '',
              );
            }
          } catch (_) {
            local = null;
          }
          if (!mounted || ticket != _openTicket) return;
        }
        final sourceDisabled = _sources.any(
          (s) => s.id == entry.sourceId && !s.enabled,
        );
        if (local == null || local.chapters.isEmpty) {
          if (entry.sourceId == 'local' || entry.downloadedChapters > 0) {
            _notice('离线副本已损坏或不可用，请在目录检查');
            _openDetail(entry.summary, localOnly: true);
            return;
          }
          if (sourceDisabled) {
            _notice('本话未完整下载，来源已停用');
            return;
          }
        }
        final detail = (local != null && local.chapters.isNotEmpty)
            ? local
            : await widget.api.getDetail(entry.sourceId, entry.bookId);
        if (!mounted ||
            ticket != _openTicket ||
            ModalRoute.of(context)?.isCurrent == false) {
          return;
        }
        if (detail.bookKey != entry.bookKey ||
            detail.sourceId != entry.sourceId ||
            detail.bookId != entry.bookId) {
          _notice('找不到原来的阅读位置，请从目录选择章节');
          return;
        }
        final anchor = preferEntryAnchor
            ? (entry.anchor ?? detail.anchor)
            : (detail.anchor ?? entry.anchor);
        if (anchor != null &&
            (anchor.bookKey != detail.bookKey ||
                anchor.sourceId != detail.sourceId ||
                anchor.bookId != detail.bookId)) {
          _notice('找不到原来的阅读位置，请从目录选择章节');
          return;
        }
        final target = anchor == null
            ? detail.chapters
                  .where((c) => !c.missing || c.downloaded)
                  .firstOrNull
            : anchor.resolveChapter(detail);
        if (target == null || (target.missing && !target.downloaded)) {
          _notice('找不到原来的阅读位置，请从目录选择章节');
          return;
        }
        if (sourceDisabled && !target.downloaded) {
          _notice('本话未完整下载，来源已停用');
          return;
        }
        final persistedTarget = detail.anchor?.resolveChapter(detail);
        final sameAsPersisted =
            detail.anchor == null ||
            (persistedTarget != null &&
                persistedTarget.id == target.id &&
                persistedTarget.chapterKey == target.chapterKey &&
                persistedTarget.editionKey == target.editionKey);
        await _openReader(
          detail,
          target,
          resumeAnchor: anchor,
          resume: anchor != null && sameAsPersisted,
          resumeOnServer: anchor != null ? sameAsPersisted : null,
          localOnly: target.downloaded || detail.fromOffline,
        );
        if (mounted) await _refreshLibrary();
        return;
      }
      final local = _capabilities.contains('offlineDetail')
          ? await widget.api.offlineDetail(
              entry.sourceId,
              entry.bookId,
              entry.anchor?.chapterId ?? '',
            )
          : await _legacyOffline(entry);
      if (!mounted || ticket != _openTicket) return;
      if (local == null &&
          _sources.any((s) => s.id == entry.sourceId && !s.enabled)) {
        _notice('本话未完整下载，来源已停用');
        return;
      }
      final detail =
          local ?? await widget.api.getDetail(entry.sourceId, entry.bookId);
      if (!mounted ||
          ticket != _openTicket ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      final anchor = preferEntryAnchor
          ? (entry.anchor ?? detail.anchor)
          : (detail.anchor ?? entry.anchor);
      final target = anchor == null
          ? detail.chapters.firstOrNull
          : anchor.resolveChapter(detail);
      if (target == null ||
          (target.missing && !target.downloaded) ||
          detail.bookKey != entry.bookKey ||
          detail.sourceId != entry.sourceId ||
          detail.bookId != entry.bookId ||
          (anchor != null &&
              (anchor.bookKey != detail.bookKey ||
                  anchor.sourceId != detail.sourceId ||
                  anchor.bookId != detail.bookId))) {
        _notice('找不到原来的阅读位置，请从目录选择章节');
        return;
      }
      // 快速续读和详情页选章都只在原译本内切换，不把缺失的书签当成下一话。
      final chapters = detail.chapters
          .where(
            (chapter) =>
                chapter.editionKey == target.editionKey &&
                (!chapter.missing || chapter.downloaded),
          )
          .toList();
      await _openReader(
        detail.copyWith(chapters: chapters),
        target,
        resumeAnchor: anchor,
      );
      if (mounted) await _refreshLibrary();
    } catch (_) {
      if (mounted && ticket == _openTicket) {
        _notice(
          '暂时无法打开本话',
          () => unawaited(
            _quickRead(entry, preferEntryAnchor: preferEntryAnchor),
          ),
        );
      }
    } finally {
      if (ticket == _openTicket) _opening = null;
    }
  }

  Future<void> _handleBackupRestored() async {
    try {
      final (freshSettings, freshSources) = await (
        widget.api.getSettings(),
        widget.api.listSources(),
      ).wait;
      if (!mounted) return;
      final oldPrefs = _preferences;
      oldPrefs?.removeListener(_applySettings);
      _preferences = SettingsWriter(
        widget.api,
        freshSettings,
        _notice,
        writable: _capabilities.contains('settingsPatch'),
      )..addListener(_applySettings);
      oldPrefs?.dispose();
      _sources = freshSources;
      _backupEpoch++;
      _applySettings();
    } catch (_) {
      if (mounted) setState(() => _backupEpoch++);
    }
    if (!mounted) return;
    await (
      _refreshLibrary(history: true, invalidate: true),
      widget.api.discoverFav != null ? _syncReadLater() : Future<void>.value(),
    ).wait;
    if (!mounted) return;
    final feed = _feed;
    if (feed != null) {
      await feed.refresh();
      if (mounted) feed.sync();
    }
  }

  Widget _pane(BuildContext context, int index) {
    final settings = _preferences!.value;
    final feed = _feed!;
    final hasLocalBooks =
        _capabilities.contains('localComicsV1') && _transfer != null;
    switch (index) {
      case 0:
        return ShelfTab(
          api: widget.api,
          shelf: _shelf,
          history: _history,
          readLater: _readLater,
          // 来源开关由独立接口写入，偏好快照可能仍是切换前的状态。
          settings: settings.copyWith(
            disabledSources: {
              ...settings.disabledSources,
              for (final source in _sources) source.id: !source.enabled,
            },
          ),
          loading: false,
          summaryState: _summaryState,
          libraryRevision: _libraryRevision,
          enforceLibraryRevision: widget.api.library != null,
          onRefresh: () async {
            await Future.wait(<Future<void>>[
              _refreshLibrary(),
              if (widget.api.discoverFav != null) _syncReadLater(),
            ]);
          },
          onOpenDetail: (s) =>
              _openDetail(s, heroTag: 'shelf-cover-${s.bookKey}'),
          onOpenOfflineDetail: (s) => _openDetail(
            s,
            heroTag: 'shelf-cover-${s.bookKey}',
            localOnly: true,
          ),
          onQuickRead: (entry) => unawaited(_quickRead(entry)),
          onOpenHistory: (h) => unawaited(
            _quickRead(
              ShelfEntry(
                anchor: h.anchor,
                sourceId: h.sourceId,
                bookId: h.bookId,
                bookKey: h.bookKey,
                title: h.title,
                coverUrl: h.coverUrl,
                altCoverUrl: h.altCoverUrl,
                defaultMode: h.defaultMode,
              ),
              preferEntryAnchor: true,
            ),
          ),
          onToggleTheme: _toggleLightDarkTheme,
          onGoDiscover: () => _selectTab(1),
          writer: _preferences!,
          onBatchMoveCategory: (books, category) => _batchShelf(
            books.map((book) => book.bookKey).toList(),
            'move',
            category: category,
          ),
          onBatchRemove: (keys) => _batchShelf(keys, 'remove'),
          onBatchFollow: (keys, enabled) =>
              _batchShelf(keys, 'follow', following: enabled),
          onOpenUpdate: (entry, key) =>
              _openDetail(entry.summary, chapterKey: key),
          onHistoryUpdated: (updated) {
            if (!mounted) return;
            _historyTicket++;
            setState(() => _history = updated);
          },
          onOpenImageFavorites: _openImageFavorites,
          onOpenLocalBooks: hasLocalBooks ? _openLocalBooks : null,
          onMoveReadLaterToShelf: _moveReadLaterToShelf,
          onRemoveReadLater: _removeReadLater,
          onDownloadsChanged: feed.sync,
        );
      case 1:
        final query = _pendingTagSearch;
        return DiscoverTab(
          // 每次切换无痕会话都让搜索页放弃旧的查询和结果。
          key: ValueKey(_searchSession),
          incognito: _incognito,
          api: widget.api,
          sources: _sources,
          externalQuery: query,
          externalJMTag: _pendingJMTag,
          translateTags: settings.translateTags,
          refreshToken: _backupEpoch,
          shelfBookKeys: _shelf.map((e) => e.bookKey).toSet(),
          readLaterBookKeys: _readLater.map((e) => e.bookKey).toSet(),
          onShelfChanged: () {
            if (mounted) {
              unawaited(_refreshLibrary(history: false, invalidate: true));
            }
          },
          onReadLaterChanged: () {
            if (mounted && widget.api.discoverFav != null) {
              unawaited(_syncReadLater());
            }
          },
          onExternalQueryHandled: () =>
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && query != null && _pendingTagSearch == query) {
                  setState(() => _pendingTagSearch = null);
                }
              }),
          onOpenDetail: (s) =>
              _openDetail(s, heroTag: 'discover-cover-${s.bookKey}'),
        );
      case 2:
        final overview = feed.overview;
        if (overview == null) {
          return _placeholder(feed.failed, '重新加载下载列表', feed.refresh);
        }
        return DownloadsTab(
          api: widget.api,
          overview: overview,
          settings: settings,
          writer: _preferences,
          onAllowCellularOnce: feed.allowCellularOnce,
          onCleanupCompleted: () async {
            await feed.refresh();
            if (mounted) {
              await _refreshLibrary(history: false, invalidate: true);
            }
          },
          onRefresh: feed.refresh,
          onAction:
              (
                action, {
                String taskId = '',
                String bookKey = '',
                String chapterId = '',
              }) async {
                try {
                  final next = await widget.api.downloadAction(
                    action: action,
                    taskId: taskId,
                    bookKey: bookKey,
                    chapterId: chapterId,
                  );
                  feed.applyAction(next);
                } catch (_) {
                  _notice('下载状态未更新，请刷新后重试');
                }
              },
          onClearCache: () async {
            try {
              await widget.api.clearCache();
              if (mounted) await feed.refresh();
            } catch (_) {
              _notice('缓存清理失败，请重试');
            }
          },
          onOpenOfflineBook: (book) => _openDetail(
            MangaSummary(
              sourceId: book.sourceId,
              bookId: book.bookId,
              bookKey: book.bookKey,
              title: book.title,
              coverUrl: book.coverUrl,
              defaultMode: book.defaultMode,
            ),
            localOnly: true,
          ),
        );
      default:
        return ProfileTab(
          api: widget.api,
          sources: _sources,
          settings: settings,
          onSourcesUpdated: (sources) => setState(() => _sources = sources),
          onSettingsUpdated: (next) =>
              _preferences!.save(settings.changesTo(next)),
          exportBackupFile: widget.exportBackupFile,
          importBackupFile: widget.importBackupFile,
          onBackupRestored: _handleBackupRestored,
          onOpenLocalBooks: hasLocalBooks ? _openLocalBooks : null,
          onOpenMigration:
              _capabilities.contains('migrationV1') && _transfer != null
              ? _openMigration
              : null,
          onOpenPrivacy: widget.privacy == null ? null : _openPrivacy,
          incognito: _incognito,
          onOpenImageFavorites: _openImageFavorites,
        );
    }
  }

  Widget _placeholder(
    bool failed,
    String label,
    Future<void> Function() retry,
  ) => Builder(
    builder: (context) {
      final colors = JoveColors.of(context);
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: failed
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 52,
                      height: 52,
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        shape: BoxShape.circle,
                        border: Border.all(color: colors.hairline),
                      ),
                      child: Icon(
                        Icons.menu_book_outlined,
                        color: colors.muted,
                        size: 24,
                      ),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      onPressed: () => unawaited(retry()),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(label),
                    ),
                  ],
                )
              : SizedBox.square(
                  dimension: 28,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.6,
                    color: colors.accent,
                  ),
                ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final feed = _feed;
    if (feed == null || _startFailed) {
      return Scaffold(
        body: _placeholder(_startFailed, '重新载入本机书库', _bootstrapData),
      );
    }
    final colors = JoveColors.of(context);
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Column(
            children: [
              if (_incognito)
                SafeArea(
                  bottom: false,
                  child: DecoratedBox(
                    key: const Key('shell-incognito-banner'),
                    decoration: BoxDecoration(
                      color: colors.accentContainer.withValues(
                        alpha: colors.isDark ? 0.62 : 0.78,
                      ),
                      border: Border(
                        bottom: BorderSide(
                          color: colors.accent.withValues(
                            alpha: colors.isDark ? 0.40 : 0.28,
                          ),
                          width: 0.85,
                        ),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 5,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.visibility_off_outlined,
                            size: 14,
                            color: colors.isDark
                                ? colors.accent
                                : colors.onAccentContainer,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              '暗幕无痕会话中 · 不记录搜索与阅读轨迹',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: colors.onAccentContainer,
                                height: 1.2,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              Expanded(
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: _incognito,
                  child: JovePaneStack(index: _tabIndex, builder: _pane),
                ),
              ),
            ],
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: JoveGlassNavDock(
              selectedIndex: _tabIndex,
              onSelected: _selectTab,
              items: [
                const JoveNavDockItem(
                  keyName: 'shelf',
                  icon: Icons.collections_bookmark_outlined,
                  activeIcon: Icons.collections_bookmark_rounded,
                  label: '书架',
                ),
                const JoveNavDockItem(
                  keyName: 'discover',
                  icon: Icons.explore_outlined,
                  activeIcon: Icons.explore_rounded,
                  label: '发现',
                ),
                JoveNavDockItem(
                  keyName: 'downloads',
                  icon: Icons.download_for_offline_outlined,
                  activeIcon: Icons.download_for_offline_rounded,
                  label: '下载',
                  badgeCount: feed.active,
                ),
                JoveNavDockItem(
                  keyName: 'profile',
                  icon: _incognito
                      ? Icons.visibility_off_outlined
                      : Icons.tune_outlined,
                  activeIcon: _incognito
                      ? Icons.visibility_off_rounded
                      : Icons.tune_rounded,
                  label: _incognito ? '无痕' : '我的',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
