import 'dart:convert';
import 'dart:typed_data';

import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';

/// 有效 1x1 浅灰 PNG，用于无网络、无原生库的纯 Dart 自动化测试。
final Uint8List kValidPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class FakeCoreApi implements CoreApi {
  @override
  ReaderApi? get reader => null;

  @override
  LibraryApi? get library => null;

  @override
  BrowseApi? get browse => null;

  bool discoverFavEnabled = true;
  DiscoverFavApi? fakeDiscoverFav;
  late final DiscoverFavApi _defaultDiscoverFav = _FakeDiscoverFavApi(this);

  @override
  DiscoverFavApi? get discoverFav =>
      fakeDiscoverFav ?? (discoverFavEnabled ? _defaultDiscoverFav : null);

  bool readerProEnabled = true;
  ReaderProApi? fakeReaderPro;
  late final ReaderProApi _defaultReaderPro = _FakeReaderProApi(this);

  @override
  ReaderProApi? get readerPro =>
      fakeReaderPro ?? (readerProEnabled ? _defaultReaderPro : null);

  ReliabilityApi? fakeReliability;

  @override
  ReliabilityApi? get reliability => fakeReliability;

  bool smartShelfEnabled = true;
  SmartShelfApi? fakeSmartShelf;
  late final SmartShelfApi _defaultSmartShelf = _FakeSmartShelfApi(this);

  @override
  SmartShelfApi? get smartShelf =>
      fakeSmartShelf ?? (smartShelfEnabled ? _defaultSmartShelf : null);

  FakeCoreApi() {
    _sources = <SourceDescriptor>[
      const SourceDescriptor(
        id: 'ManhwaClub',
        name: 'ManhwaClub',
        baseUrl: 'https://manhwaclub.net',
        icon: 'M',
        enabled: true,
        kind: 'general',
        defaultMode: ReadingMode.webtoon,
      ),
      const SourceDescriptor(
        id: 'MangaRead',
        name: 'MangaRead',
        baseUrl: 'https://www.mangaread.org',
        icon: 'R',
        enabled: true,
        kind: 'general',
        defaultMode: ReadingMode.paged,
      ),
      const SourceDescriptor(
        id: 'JM',
        name: 'JMComic (游客)',
        baseUrl: 'https://18comic.vip',
        icon: 'JM',
        enabled: true,
        kind: 'jm',
        defaultMode: ReadingMode.paged,
      ),
    ];
  }

  late List<SourceDescriptor> _sources;
  final List<ShelfEntry> _shelf = <ShelfEntry>[];
  final List<HistoryEntry> _history = <HistoryEntry>[];
  final List<SearchHistoryItem> searchHistory = <SearchHistoryItem>[];
  final Map<String, ReadingAnchor> _anchors = <String, ReadingAnchor>{};
  final List<DownloadTask> _tasks = <DownloadTask>[];
  final Map<String, Set<String>> _downloadedChapters = <String, Set<String>>{};
  final Map<String, BookReaderPrefs> bookPrefsMap = <String, BookReaderPrefs>{};
  final Map<String, Uint8List> customCoverBytesMap = <String, Uint8List>{};
  final List<ImageFavorite> imageFavorites = <ImageFavorite>[];
  final Map<String, Uint8List> imageFavoriteBytesMap = <String, Uint8List>{};
  final List<ReadLaterEntry> readLaterEntries = <ReadLaterEntry>[];
  final List<SearchShortcut> searchShortcuts = <SearchShortcut>[];
  final List<KeywordBlockRule> blockRules = <KeywordBlockRule>[];
  final List<LibraryUpdate> fakeUpdates = <LibraryUpdate>[];
  final Map<String, Map<String, String>> chapterReadStates =
      <String, Map<String, String>>{};
  final Map<String, Set<String>> bookmarkedChapters = <String, Set<String>>{};
  int lastViewedUpdatesAtMs = 0;
  bool unmeteredWifiState = true;
  bool allowCellularOnceState = false;
  AppSettings _settings = const AppSettings();
  int _downloadRevision = 0;

  @override
  Future<BootstrapData?> bootstrap() async => BootstrapData(
    capabilities: {
      'offlineDetail',
      'downloadSummary',
      'settingsPatch',
      'localCover',
      if (readerProEnabled) 'readerProV1',
      if (discoverFavEnabled) 'discoverFavV1',
      if (smartShelfEnabled) 'smartShelfV1',
    },
    sources: await listSources(),
    settings: _settings,
    shelfPreview: _shelf.take(48).toList(),
    recent: await listHistory(),
    downloads: await downloadSummary(),
    readLaterPreview: readLaterEntries.take(48).toList(),
    moreReadLater: readLaterEntries.length > 48,
  );

  @override
  Future<DownloadSummary> downloadSummary({DownloadSummary? after}) async =>
      DownloadSummary(
        epoch: 'test',
        cursor: _downloadRevision,
        offlineRevision: _downloadRevision,
        active: _tasks
            .where((t) => t.status == 'queued' || t.status == 'downloading')
            .length,
        tasks: List.of(_tasks),
        waitingForWifi:
            _settings.downloadWifiOnly &&
            !unmeteredWifiState &&
            !allowCellularOnceState &&
            _tasks.any(
              (t) => t.status == 'queued' || t.status == 'downloading',
            ),
        unmeteredWifi: unmeteredWifiState,
        allowCellularOnce: allowCellularOnceState,
      );

  @override
  void cancelDownloadWait() {}

  @override
  Future<AppSettings> patchSettings(
    int baseRevision,
    Map<String, Object?> changes,
  ) async {
    if (baseRevision != _settings.revision) throw SettingsConflict(_settings);
    return _settings = _settings
        .merge(changes)
        .copyWith(revision: baseRevision + 1);
  }

  final List<ReadingAnchor> savedAnchorsLog = <ReadingAnchor>[];
  bool failNextImageOnce = false;

  static const MangaSummary sampleStripBook = MangaSummary(
    sourceId: 'ManhwaClub',
    bookId: 'solo-arc',
    bookKey: 'ManhwaClub::solo-arc',
    title: '夜行漫游录',
    coverUrl: 'https://example.invalid/cover-1.png',
    authors: <String>['测试作者'],
    tags: <String>['奇幻', '条漫'],
    defaultMode: ReadingMode.webtoon,
  );

  static const MangaSummary samplePagedBook = MangaSummary(
    sourceId: 'JM',
    bookId: '422866',
    bookKey: 'JM::422866',
    title: '海港画集 422866',
    coverUrl: 'https://example.invalid/cover-2.png',
    authors: <String>['画师乙'],
    tags: <String>['页漫', '单行本'],
    defaultMode: ReadingMode.paged,
  );

  @override
  Future<List<SourceDescriptor>> listSources() async =>
      List<SourceDescriptor>.of(_sources);

  @override
  Future<List<SourceDescriptor>> setSourceEnabled(
    String sourceId,
    bool enabled,
  ) async {
    _sources = _sources
        .map(
          (s) => s.id == sourceId
              ? SourceDescriptor(
                  id: s.id,
                  name: s.name,
                  baseUrl: s.baseUrl,
                  icon: s.icon,
                  enabled: enabled,
                  kind: s.kind,
                  defaultMode: s.defaultMode,
                )
              : s,
        )
        .toList();
    final disabled = Map.of(_settings.disabledSources);
    if (enabled) {
      disabled.remove(sourceId);
    } else {
      disabled[sourceId] = true;
    }
    _settings = _settings.copyWith(
      disabledSources: disabled,
      revision: _settings.revision + 1,
    );
    return listSources();
  }

  @override
  Future<SourceProbeResult> probeSource(String sourceId) async =>
      SourceProbeResult(
        sourceId: sourceId,
        ok: true,
        latencyMs: 42,
        status: 200,
      );

  @override
  Future<DiscoverResponse> discover({
    required String sourceId,
    required String kind,
    int page = 1,
  }) async => DiscoverResponse(
    sourceId: sourceId,
    kind: kind,
    page: page,
    items: const <MangaSummary>[sampleStripBook, samplePagedBook],
  );

  @override
  Future<SearchResponse> search({
    required String query,
    String sourceId = 'all',
    int page = 1,
  }) async => SearchResponse(
    query: query,
    page: page,
    items: const <MangaSummary>[sampleStripBook],
    sourceResults: const <SourceSearchStatus>[
      SourceSearchStatus(
        sourceId: 'ManhwaClub',
        ok: true,
        count: 1,
        latencyMs: 55,
      ),
      SourceSearchStatus(
        sourceId: 'MangaRead',
        ok: false,
        count: 0,
        latencyMs: 120,
        error: 'timeout',
      ),
    ],
  );

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async =>
      _detail(sourceId, bookId);

  @override
  Future<MangaDetail?> offlineDetail(
    String sourceId,
    String bookId,
    String chapterId,
  ) async {
    final detail = _detail(sourceId, bookId);
    final target =
        detail.anchor?.chapterId ?? (chapterId.isEmpty ? 'ch-1' : chapterId);
    return detail.chapters.any((c) => c.id == target && c.downloaded)
        ? detail
        : null;
  }

  MangaDetail _detail(String sourceId, String bookId) {
    final key = '$sourceId::$bookId';
    final isJm = sourceId == 'JM';
    final dlSet = _downloadedChapters[key] ?? const <String>{};
    final inShelf = _shelf.any((e) => e.bookKey == key);
    final prefs = bookPrefsMap[key];
    return MangaDetail(
      sourceId: sourceId,
      bookId: bookId,
      bookKey: key,
      title: isJm ? samplePagedBook.title : sampleStripBook.title,
      coverUrl: (prefs?.customCoverUrl.isNotEmpty ?? false)
          ? prefs!.customCoverUrl
          : (isJm ? samplePagedBook.coverUrl : sampleStripBook.coverUrl),
      description: '用于验证独立安卓端全链路流程的测试作品。',
      authors: isJm ? samplePagedBook.authors : sampleStripBook.authors,
      tags: isJm ? samplePagedBook.tags : sampleStripBook.tags,
      defaultMode: isJm ? ReadingMode.paged : ReadingMode.webtoon,
      inShelf: inShelf,
      anchor: _anchors[key],
      readerPrefs: prefs,
      chapters: <ChapterSummary>[
        ChapterSummary(
          id: 'ch-1',
          index: 0,
          title: '第 1 话 · 启程',
          downloaded: dlSet.contains('ch-1'),
          offlinePages: dlSet.contains('ch-1') ? 3 : 0,
        ),
        ChapterSummary(
          id: 'ch-2',
          index: 1,
          title: '第 2 话 · 夜航',
          downloaded: dlSet.contains('ch-2'),
          offlinePages: dlSet.contains('ch-2') ? 3 : 0,
        ),
      ],
    );
  }

  @override
  Future<ChapterManifest> getChapterManifest({
    required String sourceId,
    required String bookId,
    required String chapterId,
    required String chapterTitle,
    String editionKey = '',
    String chapterKey = '',
  }) async {
    final key = '$sourceId::$bookId';
    final offline = _downloadedChapters[key]?.contains(chapterId) ?? false;
    return ChapterManifest(
      sourceId: sourceId,
      bookId: bookId,
      bookKey: key,
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      editionKey: editionKey,
      chapterKey: chapterKey,
      revision: 'rev-1',
      offline: offline,
      pages: List<PageEntry>.generate(
        3,
        (i) => PageEntry(
          imageId: '$chapterId-img-$i',
          index: i,
          width: 800,
          height: 1200,
          imageToken: '$key::$chapterId::$i',
          offlineReady: offline,
        ),
      ),
    );
  }

  @override
  Future<Uint8List> fetchImageBytes(String imageToken) async {
    if (failNextImageOnce) {
      failNextImageOnce = false;
      throw StateError('simulated image failure');
    }
    return kValidPngBytes;
  }

  @override
  Future<Uint8List> fetchCoverBytes({
    required String sourceId,
    required String bookId,
    required String coverUrl,
    String altCoverUrl = '',
    bool localOnly = false,
  }) async => customCoverBytesMap['$sourceId::$bookId'] ?? kValidPngBytes;

  @override
  Future<List<ShelfEntry>> listShelf() async => _shelf
      .map(
        (e) => ShelfEntry(
          bookKey: e.bookKey,
          sourceId: e.sourceId,
          bookId: e.bookId,
          title: e.title,
          coverUrl: e.coverUrl,
          altCoverUrl: e.altCoverUrl,
          authors: e.authors,
          tags: e.tags,
          defaultMode: e.defaultMode,
          category: e.effectiveCategories.first,
          categories: e.effectiveCategories,
          addedAtMs: e.addedAtMs,
          following: e.following,
          autoDownload: e.autoDownload,
          unreadCount: e.unreadCount,
          newlyAddedCount: e.newlyAddedCount,
          unviewedAddedCount: e.unviewedAddedCount,
          downloadedChapters: _downloadedChapters[e.bookKey]?.length ?? 0,
          anchor: _anchors[e.bookKey] ?? e.anchor,
        ),
      )
      .toList();

  @override
  Future<List<ShelfEntry>> saveToShelf(ShelfEntry entry) async {
    _shelf.removeWhere((e) => e.bookKey == entry.bookKey);
    _shelf.insert(0, entry);
    return listShelf();
  }

  @override
  Future<List<ShelfEntry>> removeFromShelf(String bookKey) async {
    _shelf.removeWhere((e) => e.bookKey == bookKey);
    return listShelf();
  }

  @override
  Future<List<HistoryEntry>> listHistory() async =>
      List<HistoryEntry>.of(_history);

  @override
  Future<void> saveProgress({
    required ReadingAnchor anchor,
    required String title,
    required String coverUrl,
    String altCoverUrl = '',
  }) async {
    _anchors[anchor.bookKey] = anchor;
    savedAnchorsLog.add(anchor);
    _history.removeWhere((h) => h.bookKey == anchor.bookKey);
    _history.insert(
      0,
      HistoryEntry(
        bookKey: anchor.bookKey,
        sourceId: anchor.sourceId,
        bookId: anchor.bookId,
        title: title,
        coverUrl: coverUrl,
        altCoverUrl: altCoverUrl,
        defaultMode: anchor.readingMode,
        anchor: anchor,
      ),
    );
  }

  @override
  Future<DownloadsOverview> getDownloadsOverview() async {
    final offlineBooks = <OfflineBookSummary>[];
    for (final entry in _downloadedChapters.entries) {
      if (entry.value.isEmpty) continue;
      final parts = entry.key.split('::');
      offlineBooks.add(
        OfflineBookSummary(
          bookKey: entry.key,
          sourceId: parts.first,
          bookId: parts.last,
          title: parts.first == 'JM'
              ? samplePagedBook.title
              : sampleStripBook.title,
          coverUrl: sampleStripBook.coverUrl,
          defaultMode: ReadingMode.webtoon,
          chapters: entry.value
              .map(
                (id) => ChapterSummary(
                  id: id,
                  index: 0,
                  title: id,
                  downloaded: true,
                  offlinePages: 3,
                ),
              )
              .toList(),
          totalBytes: entry.value.length * 1024 * 256,
          chapterCount: entry.value.length,
        ),
      );
    }
    return DownloadsOverview(
      tasks: List<DownloadTask>.of(_tasks),
      offlineBooks: offlineBooks,
      storage: StorageStats(
        offlineBytes: offlineBooks.fold<int>(0, (s, b) => s + b.totalBytes),
        cacheBytes: 4096,
        offlineBooks: offlineBooks.length,
      ),
      waitingForWifi:
          _settings.downloadWifiOnly &&
          !unmeteredWifiState &&
          !allowCellularOnceState &&
          _tasks.any((t) => t.status == 'queued' || t.status == 'downloading'),
      unmeteredWifi: unmeteredWifiState,
      allowCellularOnce: allowCellularOnceState,
    );
  }

  @override
  Future<List<DownloadTask>> enqueueDownload({
    required MangaDetail detail,
    required List<ChapterSummary> chapters,
  }) async {
    final dlSet = _downloadedChapters.putIfAbsent(
      detail.bookKey,
      () => <String>{},
    );
    final created = <DownloadTask>[];
    for (final ch in chapters) {
      dlSet.add(ch.id);
      final task = DownloadTask(
        taskId: '${detail.bookKey}::${ch.id}',
        bookKey: detail.bookKey,
        sourceId: detail.sourceId,
        bookId: detail.bookId,
        bookTitle: detail.title,
        coverUrl: detail.coverUrl,
        chapterId: ch.id,
        chapterTitle: ch.title,
        status: 'completed',
        completedPages: 3,
        totalPages: 3,
        bytesWritten: 262144,
      );
      _tasks.removeWhere((t) => t.taskId == task.taskId);
      _tasks.insert(0, task);
      _downloadRevision++;
      created.add(task);
    }
    return created;
  }

  @override
  Future<DownloadsOverview> downloadAction({
    required String action,
    String taskId = '',
    String bookKey = '',
    String chapterId = '',
  }) async {
    switch (action) {
      case 'cancel':
        _tasks.removeWhere((t) => t.taskId == taskId);
      case 'pause':
        final idx = _tasks.indexWhere((t) => t.taskId == taskId);
        if (idx >= 0) {
          final cur = _tasks[idx];
          _tasks[idx] = DownloadTask(
            taskId: cur.taskId,
            bookKey: cur.bookKey,
            sourceId: cur.sourceId,
            bookId: cur.bookId,
            bookTitle: cur.bookTitle,
            coverUrl: cur.coverUrl,
            chapterId: cur.chapterId,
            chapterTitle: cur.chapterTitle,
            editionKey: cur.editionKey,
            chapterKey: cur.chapterKey,
            status: 'paused',
            completedPages: cur.completedPages,
            totalPages: cur.totalPages,
            bytesWritten: cur.bytesWritten,
            updatedAtMs: cur.updatedAtMs,
          );
        }
      case 'resume':
        final idx = _tasks.indexWhere((t) => t.taskId == taskId);
        if (idx >= 0) {
          final cur = _tasks[idx];
          _tasks[idx] = DownloadTask(
            taskId: cur.taskId,
            bookKey: cur.bookKey,
            sourceId: cur.sourceId,
            bookId: cur.bookId,
            bookTitle: cur.bookTitle,
            coverUrl: cur.coverUrl,
            chapterId: cur.chapterId,
            chapterTitle: cur.chapterTitle,
            editionKey: cur.editionKey,
            chapterKey: cur.chapterKey,
            status: 'queued',
            completedPages: cur.completedPages,
            totalPages: cur.totalPages,
            bytesWritten: cur.bytesWritten,
            updatedAtMs: cur.updatedAtMs,
          );
        }
      case 'resumePending':
      case 'resume_pending':
        for (var i = 0; i < _tasks.length; i++) {
          final cur = _tasks[i];
          if (cur.status == 'paused' && cur.pendingResume) {
            _tasks[i] = DownloadTask(
              taskId: cur.taskId,
              bookKey: cur.bookKey,
              sourceId: cur.sourceId,
              bookId: cur.bookId,
              bookTitle: cur.bookTitle,
              coverUrl: cur.coverUrl,
              chapterId: cur.chapterId,
              chapterTitle: cur.chapterTitle,
              editionKey: cur.editionKey,
              chapterKey: cur.chapterKey,
              status: 'queued',
              completedPages: cur.completedPages,
              totalPages: cur.totalPages,
              bytesWritten: cur.bytesWritten,
              updatedAtMs: cur.updatedAtMs,
            );
          }
        }
      case 'resumeAll':
      case 'resume_all':
        for (var i = 0; i < _tasks.length; i++) {
          final cur = _tasks[i];
          if (cur.status == 'paused') {
            _tasks[i] = DownloadTask(
              taskId: cur.taskId,
              bookKey: cur.bookKey,
              sourceId: cur.sourceId,
              bookId: cur.bookId,
              bookTitle: cur.bookTitle,
              coverUrl: cur.coverUrl,
              chapterId: cur.chapterId,
              chapterTitle: cur.chapterTitle,
              editionKey: cur.editionKey,
              chapterKey: cur.chapterKey,
              status: 'queued',
              completedPages: cur.completedPages,
              totalPages: cur.totalPages,
              bytesWritten: cur.bytesWritten,
              updatedAtMs: cur.updatedAtMs,
            );
          }
        }
      case 'pauseAll':
      case 'pause_all':
        for (var i = 0; i < _tasks.length; i++) {
          final cur = _tasks[i];
          if (cur.status == 'queued' || cur.status == 'downloading') {
            _tasks[i] = DownloadTask(
              taskId: cur.taskId,
              bookKey: cur.bookKey,
              sourceId: cur.sourceId,
              bookId: cur.bookId,
              bookTitle: cur.bookTitle,
              coverUrl: cur.coverUrl,
              chapterId: cur.chapterId,
              chapterTitle: cur.chapterTitle,
              editionKey: cur.editionKey,
              chapterKey: cur.chapterKey,
              status: 'paused',
              completedPages: cur.completedPages,
              totalPages: cur.totalPages,
              bytesWritten: cur.bytesWritten,
              updatedAtMs: cur.updatedAtMs,
            );
          }
        }
      case 'retryFailed':
      case 'retry_failed':
        for (var i = 0; i < _tasks.length; i++) {
          final cur = _tasks[i];
          if (cur.status == 'failed') {
            _tasks[i] = DownloadTask(
              taskId: cur.taskId,
              bookKey: cur.bookKey,
              sourceId: cur.sourceId,
              bookId: cur.bookId,
              bookTitle: cur.bookTitle,
              coverUrl: cur.coverUrl,
              chapterId: cur.chapterId,
              chapterTitle: cur.chapterTitle,
              editionKey: cur.editionKey,
              chapterKey: cur.chapterKey,
              status: 'queued',
              completedPages: cur.completedPages,
              totalPages: cur.totalPages,
              bytesWritten: cur.bytesWritten,
              updatedAtMs: cur.updatedAtMs,
            );
          }
        }
      case 'clearFinished':
      case 'clear_finished':
        _tasks.removeWhere(
          (t) => t.status == 'completed' || t.status == 'cancelled',
        );
      case 'deleteChapter':
        _downloadedChapters[bookKey]?.remove(chapterId);
      case 'repairChapter':
      case 'repair_chapter':
        if (bookKey.isNotEmpty && chapterId.isNotEmpty) {
          final parts = bookKey.split('::');
          _tasks.insert(
            0,
            DownloadTask(
              taskId: '$bookKey::$chapterId',
              bookKey: bookKey,
              sourceId: parts.first,
              bookId: parts.last,
              bookTitle: sampleStripBook.title,
              coverUrl: sampleStripBook.coverUrl,
              chapterId: chapterId,
              chapterTitle: chapterId,
              status: 'completed',
              completedPages: 3,
              totalPages: 3,
              bytesWritten: 262144,
              repairOnly: true,
            ),
          );
        }
    }
    return getDownloadsOverview();
  }

  @override
  Future<void> clearCache() async {}

  @override
  Future<AppSettings> getSettings() async => _settings;

  @override
  Future<AppSettings> saveSettings(AppSettings settings) async {
    _settings = settings.copyWith(revision: _settings.revision + 1);
    return _settings;
  }

  @override
  void dispose() {}

  void addHistoryForTest(HistoryEntry entry) => _history.insert(0, entry);
  void setTasksForTest(List<DownloadTask> tasks) {
    _tasks
      ..clear()
      ..addAll(tasks);
  }

  void clearHistoryForTest({
    String eventId = '',
    String bookKey = '',
    bool all = false,
  }) {
    if (all) {
      _history.clear();
    } else if (eventId.isNotEmpty) {
      _history.removeWhere((h) => h.eventId == eventId);
    } else if (bookKey.isNotEmpty) {
      _history.removeWhere((h) => h.bookKey == bookKey);
    }
  }
}

class _FakeReaderProApi implements ReaderProApi {
  _FakeReaderProApi(this._core);

  final FakeCoreApi _core;
  int _coverRev = 0;
  int _favSeq = 0;

  @override
  Future<BookReaderPrefs?> getBookPrefs(String sourceId, String bookId) async =>
      _core.bookPrefsMap['$sourceId::$bookId'];

  @override
  Future<BookReaderPrefs?> saveBookPrefs(
    String sourceId,
    String bookId,
    BookReaderPrefs prefs, {
    bool reset = false,
    bool clearCustomCover = false,
  }) async {
    final key = '$sourceId::$bookId';
    final existing = _core.bookPrefsMap[key];
    if (clearCustomCover) {
      _core.customCoverBytesMap.remove(key);
    }
    final keptCover = clearCustomCover
        ? ''
        : (prefs.customCoverUrl.isNotEmpty
              ? prefs.customCoverUrl
              : (existing?.customCoverUrl ?? ''));
    final now = DateTime.now().millisecondsSinceEpoch;
    if (reset) {
      if (keptCover.isEmpty) {
        _core.bookPrefsMap.remove(key);
        return null;
      }
      final onlyCover = BookReaderPrefs(
        bookKey: key,
        customCoverUrl: keptCover,
        updatedAtMs: now,
      );
      _core.bookPrefsMap[key] = onlyCover;
      return onlyCover;
    }
    final saved = prefs.copyWith(
      bookKey: key,
      customCoverUrl: keptCover,
      updatedAtMs: now,
    );
    _core.bookPrefsMap[key] = saved;
    return saved;
  }

  @override
  Future<BookReaderPrefs> setCustomCover(
    String sourceId,
    String bookId,
    Uint8List bytes,
  ) async {
    final key = '$sourceId::$bookId';
    _core.customCoverBytesMap[key] = Uint8List.fromList(bytes);
    final existing = _core.bookPrefsMap[key] ?? BookReaderPrefs(bookKey: key);
    final saved = existing.copyWith(
      bookKey: key,
      customCoverUrl: 'jove-custom-cover://$key?v=${++_coverRev}',
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _core.bookPrefsMap[key] = saved;
    return saved;
  }

  @override
  Future<BookReaderPrefs?> clearCustomCover(
    String sourceId,
    String bookId,
  ) async {
    final key = '$sourceId::$bookId';
    _core.customCoverBytesMap.remove(key);
    final existing = _core.bookPrefsMap[key];
    if (existing == null) return null;
    final next = existing.copyWith(
      customCoverUrl: '',
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    if (!next.hasOverrides && next.detectedMode.isEmpty) {
      _core.bookPrefsMap.remove(key);
      return null;
    }
    _core.bookPrefsMap[key] = next;
    return next;
  }

  @override
  Future<({List<ImageFavorite> items, int totalBytes})> listImageFavorites({
    String bookKey = '',
  }) async {
    final filter = bookKey.trim();
    final items = filter.isEmpty
        ? List<ImageFavorite>.of(_core.imageFavorites)
        : _core.imageFavorites.where((e) => e.bookKey == filter).toList();
    final totalBytes = items.fold<int>(0, (sum, e) => sum + e.byteSize);
    return (items: items, totalBytes: totalBytes);
  }

  @override
  Future<Uint8List> fetchImageFavoriteBytes(String id) async {
    final raw = _core.imageFavoriteBytesMap[id];
    if (raw == null) {
      throw StateError('image favorite not found: $id');
    }
    return raw;
  }

  @override
  Future<ImageFavorite> addImageFavorite({
    required ImageFavorite draft,
    Uint8List? imageBytes,
  }) async {
    final id = draft.id.isNotEmpty ? draft.id : 'fav-${++_favSeq}';
    final bytes = imageBytes ?? kValidPngBytes;
    _core.imageFavoriteBytesMap[id] = Uint8List.fromList(bytes);
    final saved = draft.copyWith(
      id: id,
      readingMode: draft.readingMode.isNotEmpty ? draft.readingMode : 'webtoon',
      hasLocalImage: true,
      byteSize: bytes.length,
      createdAtMs: draft.createdAtMs > 0
          ? draft.createdAtMs
          : DateTime.now().millisecondsSinceEpoch,
    );
    _core.imageFavorites.removeWhere(
      (e) =>
          e.id == id ||
          (e.bookKey == saved.bookKey &&
              e.chapterId == saved.chapterId &&
              e.imageId == saved.imageId &&
              (e.relativeOffset * 100).round() ==
                  (saved.relativeOffset * 100).round()),
    );
    _core.imageFavorites.insert(0, saved);
    return saved;
  }

  @override
  Future<void> deleteImageFavorite(String id) async {
    _core.imageFavorites.removeWhere((e) => e.id == id);
    _core.imageFavoriteBytesMap.remove(id);
  }
}

class _FakeDiscoverFavApi implements DiscoverFavApi {
  _FakeDiscoverFavApi(this._core);

  final FakeCoreApi _core;
  int _shortcutSeq = 0;
  int _ruleSeq = 0;

  @override
  Future<List<ReadLaterEntry>> listReadLater() async =>
      List<ReadLaterEntry>.of(_core.readLaterEntries);

  @override
  Future<List<ReadLaterEntry>> upsertReadLater(
    List<ReadLaterEntry> items,
  ) async {
    for (final item in items) {
      _core.readLaterEntries.removeWhere((e) => e.bookKey == item.bookKey);
      _core.readLaterEntries.insert(
        0,
        item.addedAtMs > 0 ? item : ReadLaterEntry.fromSummary(item.summary),
      );
    }
    return List<ReadLaterEntry>.of(_core.readLaterEntries);
  }

  @override
  Future<List<ReadLaterEntry>> removeReadLater(
    List<String> bookKeys, {
    bool clearAll = false,
  }) async {
    if (clearAll) {
      _core.readLaterEntries.clear();
    } else {
      final targets = bookKeys.toSet();
      _core.readLaterEntries.removeWhere((e) => targets.contains(e.bookKey));
    }
    return List<ReadLaterEntry>.of(_core.readLaterEntries);
  }

  @override
  Future<List<ReadLaterEntry>> moveReadLaterToShelf(
    List<String> bookKeys, {
    String category = '默认',
  }) async {
    final targets = bookKeys.toSet();
    final matched = _core.readLaterEntries
        .where((e) => targets.contains(e.bookKey))
        .toList();
    for (final item in matched) {
      if (!_core._shelf.any((s) => s.bookKey == item.bookKey)) {
        await _core.saveToShelf(
          ShelfEntry(
            bookKey: item.bookKey,
            sourceId: item.sourceId,
            bookId: item.bookId,
            title: item.title,
            coverUrl: item.coverUrl,
            altCoverUrl: item.altCoverUrl,
            authors: item.authors,
            tags: item.tags,
            defaultMode: item.defaultMode,
            category: category.trim().isEmpty ? '默认' : category.trim(),
            addedAtMs: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }
    }
    _core.readLaterEntries.removeWhere((e) => targets.contains(e.bookKey));
    return List<ReadLaterEntry>.of(_core.readLaterEntries);
  }

  @override
  Future<List<SearchShortcut>> listSearchShortcuts() async =>
      List<SearchShortcut>.of(_core.searchShortcuts);

  @override
  Future<SearchShortcut> saveSearchShortcut(SearchShortcut draft) async {
    final normQuery = draft.query.trim().toLowerCase();
    _core.searchShortcuts.removeWhere(
      (e) =>
          (draft.id.isNotEmpty && e.id == draft.id) ||
          (e.kind == draft.kind &&
              e.query.trim().toLowerCase() == normQuery &&
              e.period == draft.period &&
              e.sourceId == draft.sourceId),
    );
    final saved = SearchShortcut(
      id: draft.id.isNotEmpty ? draft.id : 'sc-${++_shortcutSeq}',
      label: draft.label.trim().isNotEmpty
          ? draft.label.trim()
          : draft.query.trim(),
      kind: draft.kind,
      query: draft.query.trim(),
      period: draft.period,
      sourceId: draft.sourceId,
      createdAtMs: draft.createdAtMs > 0
          ? draft.createdAtMs
          : DateTime.now().millisecondsSinceEpoch,
    );
    _core.searchShortcuts.insert(0, saved);
    return saved;
  }

  @override
  Future<List<SearchShortcut>> deleteSearchShortcut(
    String id, {
    bool clearAll = false,
  }) async {
    if (clearAll) {
      _core.searchShortcuts.clear();
    } else {
      _core.searchShortcuts.removeWhere((e) => e.id == id);
    }
    return List<SearchShortcut>.of(_core.searchShortcuts);
  }

  @override
  Future<List<KeywordBlockRule>> listBlockRules() async =>
      List<KeywordBlockRule>.of(_core.blockRules);

  @override
  Future<KeywordBlockRule> saveBlockRule(KeywordBlockRule draft) async {
    final idx = draft.id.isNotEmpty
        ? _core.blockRules.indexWhere((e) => e.id == draft.id)
        : _core.blockRules.indexWhere(
            (e) =>
                e.pattern.trim().toLowerCase() ==
                    draft.pattern.trim().toLowerCase() &&
                e.matchType == draft.matchType &&
                e.scope == draft.scope,
          );
    final saved = KeywordBlockRule(
      id: idx >= 0
          ? _core.blockRules[idx].id
          : (draft.id.isNotEmpty ? draft.id : 'blk-${++_ruleSeq}'),
      pattern: draft.pattern.trim(),
      matchType: draft.matchType,
      scope: draft.scope,
      enabled: draft.enabled,
      createdAtMs: draft.createdAtMs > 0
          ? draft.createdAtMs
          : DateTime.now().millisecondsSinceEpoch,
    );
    if (idx >= 0) {
      _core.blockRules[idx] = saved;
    } else {
      _core.blockRules.insert(0, saved);
    }
    return saved;
  }

  @override
  Future<List<KeywordBlockRule>> deleteBlockRule(String id) async {
    _core.blockRules.removeWhere((e) => e.id == id);
    return List<KeywordBlockRule>.of(_core.blockRules);
  }
}

class _FakeSmartShelfApi implements SmartShelfApi {
  _FakeSmartShelfApi(this._core);

  final FakeCoreApi _core;

  @override
  Future<void> setCategories(
    String revision,
    List<String> bookKeys, {
    List<String> addCategories = const <String>[],
    List<String> removeCategories = const <String>[],
  }) async {
    final targetSet = bookKeys.toSet();
    final removeSet = removeCategories.map((c) => c.trim()).toSet();
    final addList = addCategories
        .map((c) => c.trim())
        .where((c) => c.isNotEmpty)
        .toList();

    for (var i = 0; i < _core._shelf.length; i++) {
      final entry = _core._shelf[i];
      if (!targetSet.contains(entry.bookKey)) continue;
      final merged = <String>[
        for (final c in entry.effectiveCategories)
          if (!removeSet.contains(c)) c,
      ];
      for (final c in addList) {
        if (!merged.contains(c)) merged.add(c);
      }
      final normalized = ShelfEntry.normalizeCategories(merged, fallback: '默认');
      _core._shelf[i] = entry.copyWith(
        category: normalized.first,
        categories: normalized,
      );
    }

    final sysCats = List<String>.of(_core._settings.shelfCategories);
    var sysChanged = false;
    for (final c in addList) {
      if (!sysCats.contains(c)) {
        sysCats.add(c);
        sysChanged = true;
      }
    }
    if (sysChanged) {
      _core._settings = _core._settings.copyWith(
        shelfCategories: sysCats,
        revision: _core._settings.revision + 1,
      );
    }
  }

  @override
  Future<void> setBookAutoDownload(
    String revision,
    List<String> bookKeys, {
    required bool enabled,
  }) async {
    final targetSet = bookKeys.toSet();
    for (var i = 0; i < _core._shelf.length; i++) {
      final entry = _core._shelf[i];
      if (targetSet.contains(entry.bookKey)) {
        _core._shelf[i] = entry.copyWith(autoDownload: enabled);
      }
    }
  }

  @override
  Future<List<String>> manageCategory(
    String revision, {
    required String mode,
    String name = '',
    String newName = '',
    List<String> order = const <String>[],
  }) async {
    final cleanName = name.trim();
    final cleanNew = newName.trim();
    var cats = List<String>.of(_core._settings.shelfCategories);
    if (!cats.contains('默认')) cats.insert(0, '默认');

    switch (mode) {
      case 'create':
        if (cleanName.isEmpty) throw ArgumentError('分类名不能为空');
        if (!cats.contains(cleanName)) cats.add(cleanName);
      case 'rename':
        if (cleanName.isEmpty || cleanName == '默认' || cleanNew.isEmpty) {
          throw ArgumentError('无效的分类重命名');
        }
        final updated = <String>[];
        for (final c in cats) {
          final mapped = c == cleanName ? cleanNew : c;
          if (!updated.contains(mapped)) updated.add(mapped);
        }
        cats = updated;
        for (var i = 0; i < _core._shelf.length; i++) {
          final e = _core._shelf[i];
          if (!e.effectiveCategories.contains(cleanName)) continue;
          final nextCats = ShelfEntry.normalizeCategories(
            e.effectiveCategories.map((c) => c == cleanName ? cleanNew : c),
          );
          _core._shelf[i] = e.copyWith(
            category: nextCats.first,
            categories: nextCats,
          );
        }
      case 'reorder':
        final nextOrder = <String>[];
        for (final item in order) {
          final clean = item.trim();
          if (clean.isNotEmpty &&
              cats.contains(clean) &&
              !nextOrder.contains(clean)) {
            nextOrder.add(clean);
          }
        }
        for (final rest in cats) {
          if (!nextOrder.contains(rest)) nextOrder.add(rest);
        }
        cats = nextOrder;
      case 'delete':
        if (cleanName.isEmpty || cleanName == '默认') {
          throw ArgumentError('默认分类不可删除');
        }
        cats.remove(cleanName);
        for (var i = 0; i < _core._shelf.length; i++) {
          final e = _core._shelf[i];
          if (!e.effectiveCategories.contains(cleanName)) continue;
          final nextCats = ShelfEntry.normalizeCategories(
            e.effectiveCategories.where((c) => c != cleanName),
            fallback: '默认',
          );
          _core._shelf[i] = e.copyWith(
            category: nextCats.first,
            categories: nextCats,
          );
        }
    }

    _core._settings = _core._settings.copyWith(
      shelfCategories: cats,
      revision: _core._settings.revision + 1,
    );
    return List<String>.unmodifiable(cats);
  }

  @override
  Future<({List<LibraryUpdate> items, int lastViewedAtMs, int unviewedCount})>
  listUpdatesInbox() async {
    final items = _core.fakeUpdates.map((u) {
      final dl =
          _core._downloadedChapters[u.bookKey]?.contains(u.chapterId) ??
          u.downloaded;
      final state =
          _core.chapterReadStates[u.bookKey]?[u.chapterId] ?? u.readState;
      final unviewed = u.addedAtMs > _core.lastViewedUpdatesAtMs;
      return LibraryUpdate(
        bookKey: u.bookKey,
        chapterKey: u.chapterKey,
        chapterId: u.chapterId,
        title: u.title,
        addedAtMs: u.addedAtMs,
        editionKey: u.editionKey,
        readState: state,
        downloaded: dl,
        unviewed: unviewed,
      );
    }).toList();
    return (
      items: items,
      lastViewedAtMs: _core.lastViewedUpdatesAtMs,
      unviewedCount: items.where((u) => u.unviewed).length,
    );
  }

  @override
  Future<int> ackUpdates({int seenThroughMs = 0}) async {
    var target = seenThroughMs;
    if (target <= 0) {
      for (final u in _core.fakeUpdates) {
        if (u.addedAtMs > target) target = u.addedAtMs;
      }
      if (target <= 0) target = DateTime.now().millisecondsSinceEpoch;
    }
    if (target > _core.lastViewedUpdatesAtMs) {
      _core.lastViewedUpdatesAtMs = target;
    }
    for (var i = 0; i < _core._shelf.length; i++) {
      final e = _core._shelf[i];
      final unviewedForBook = _core.fakeUpdates
          .where(
            (u) =>
                u.bookKey == e.bookKey &&
                u.addedAtMs > _core.lastViewedUpdatesAtMs,
          )
          .length;
      _core._shelf[i] = e.copyWith(unviewedAddedCount: unviewedForBook);
    }
    return _core.lastViewedUpdatesAtMs;
  }

  @override
  Future<RefreshReport> smartRefresh(
    List<String> bookKeys, {
    bool smart = true,
    bool force = false,
  }) async {
    final skipped = <String, String>{};
    var checked = 0;
    for (final key in bookKeys) {
      final entry = _core._shelf.where((e) => e.bookKey == key).firstOrNull;
      if (entry == null) continue;
      if (smart &&
          !force &&
          _core._settings.smartUpdateSkipUnread &&
          (entry.unreadCount ?? 0) > 0) {
        skipped[key] = '尚有未读章节';
        continue;
      }
      checked++;
    }
    return RefreshReport(checked: checked, added: 0, skipped: skipped);
  }

  @override
  Future<SmartEnqueueResult> smartEnqueue({
    required List<String> bookKeys,
    required String mode,
    int limit = 0,
    String editionKey = '',
  }) async {
    var enqueued = 0;
    var affected = 0;
    var skippedDl = 0;
    var skippedQueued = 0;
    var skippedDisabled = 0;

    for (final key in bookKeys) {
      final parts = key.split('::');
      if (parts.length != 2) continue;
      final sourceId = parts.first;
      final bookId = parts.last;
      final isDisabled = _core._sources.any(
        (s) => s.id == sourceId && !s.enabled,
      );
      if (isDisabled) {
        skippedDisabled++;
        continue;
      }
      final detail = await _core.getDetail(sourceId, bookId);
      final states = _core.chapterReadStates[key] ?? const <String, String>{};
      final bookmarks = _core.bookmarkedChapters[key] ?? const <String>{};
      final anchor = _core._anchors[key] ?? detail.anchor;

      var candidates = detail.chapters
          .where(
            (c) =>
                !c.missing &&
                (editionKey.isEmpty || c.editionKey == editionKey),
          )
          .toList();

      var startIdx = 0;
      if (mode == 'next_n') {
        if (anchor != null) {
          final aIdx = candidates.indexWhere((c) => c.id == anchor.chapterId);
          if (aIdx >= 0) {
            final aState =
                states[anchor.chapterId] ?? candidates[aIdx].readState;
            startIdx = aState == 'read' ? aIdx + 1 : aIdx;
          }
        } else {
          for (var i = 0; i < candidates.length; i++) {
            final st = states[candidates[i].id] ?? candidates[i].readState;
            if (st == 'read') startIdx = i + 1;
          }
        }
        candidates = candidates.skip(startIdx).toList();
      } else if (mode == 'all_unread') {
        candidates = candidates
            .where((c) => (states[c.id] ?? c.readState) != 'read')
            .toList();
      } else if (mode == 'all_bookmarked') {
        candidates = candidates
            .where((c) => bookmarks.contains(c.id) || c.bookmarked)
            .toList();
      }

      final toEnqueue = <ChapterSummary>[];
      for (final ch in candidates) {
        if (mode == 'next_n' && limit > 0 && toEnqueue.length >= limit) break;
        final alreadyDl =
            _core._downloadedChapters[key]?.contains(ch.id) ?? ch.downloaded;
        if (alreadyDl && !ch.damaged) {
          skippedDl++;
          continue;
        }
        final alreadyQ = _core._tasks.any(
          (t) =>
              t.bookKey == key &&
              t.chapterId == ch.id &&
              (t.status == 'queued' ||
                  t.status == 'downloading' ||
                  t.status == 'paused'),
        );
        if (alreadyQ) {
          skippedQueued++;
          continue;
        }
        toEnqueue.add(ch);
      }

      if (toEnqueue.isNotEmpty) {
        await _core.enqueueDownload(detail: detail, chapters: toEnqueue);
        enqueued += toEnqueue.length;
        affected++;
      }
    }

    return SmartEnqueueResult(
      enqueuedChapters: enqueued,
      affectedBooks: affected,
      skippedAlreadyDownloaded: skippedDl,
      skippedQueued: skippedQueued,
      skippedDisabledSource: skippedDisabled,
    );
  }

  @override
  Future<DownloadSummary> setDownloadNetworkState({
    bool? unmeteredWifi,
    bool? allowCellularOnce,
  }) async {
    if (unmeteredWifi != null) _core.unmeteredWifiState = unmeteredWifi;
    if (allowCellularOnce != null) {
      _core.allowCellularOnceState = allowCellularOnce;
    }
    if (_core.unmeteredWifiState) {
      _core.allowCellularOnceState = false;
    }
    _core._downloadRevision++;
    return _core.downloadSummary();
  }

  @override
  Future<ReadCleanupResult> cleanupReadChapters({
    bool dryRun = true,
    int keepRecentPerBook = 0,
    bool protectBookmarked = true,
    List<String> bookKeys = const <String>[],
  }) async {
    final filterSet = bookKeys.toSet();
    var candidateChapters = 0;
    var affectedBooks = 0;
    var freedBytes = 0;
    var protectedUnread = 0;
    var protectedBookmarked = 0;
    var protectedRecent = 0;
    final items = <ReadCleanupBookItem>[];

    for (final entry in _core._downloadedChapters.entries.toList()) {
      final key = entry.key;
      if (filterSet.isNotEmpty && !filterSet.contains(key)) continue;
      final dlIds = entry.value.toList()..sort();
      if (dlIds.isEmpty) continue;
      final states = _core.chapterReadStates[key] ?? const <String, String>{};
      final bookmarks = _core.bookmarkedChapters[key] ?? const <String>{};

      final readIds = <String>[];
      for (final chId in dlIds) {
        if (states[chId] != 'read') {
          protectedUnread++;
        } else {
          readIds.add(chId);
        }
      }
      final keepSet = keepRecentPerBook > 0 && readIds.isNotEmpty
          ? readIds
                .skip(
                  readIds.length > keepRecentPerBook
                      ? readIds.length - keepRecentPerBook
                      : 0,
                )
                .toSet()
          : const <String>{};

      final removable = <String>[];
      for (final chId in readIds) {
        if (keepSet.contains(chId)) {
          protectedRecent++;
          continue;
        }
        if (protectBookmarked && bookmarks.contains(chId)) {
          protectedBookmarked++;
          continue;
        }
        removable.add(chId);
      }

      if (removable.isNotEmpty) {
        final bytes = removable.length * 4096;
        candidateChapters += removable.length;
        affectedBooks++;
        freedBytes += bytes;
        final shelfMatch = _core._shelf
            .where((e) => e.bookKey == key)
            .firstOrNull;
        items.add(
          ReadCleanupBookItem(
            bookKey: key,
            bookTitle: shelfMatch?.title ?? key,
            chapterCount: removable.length,
            bytes: bytes,
          ),
        );
        if (!dryRun) {
          entry.value.removeAll(removable);
          _core._downloadRevision++;
        }
      }
    }

    return ReadCleanupResult(
      dryRun: dryRun,
      candidateChapters: candidateChapters,
      affectedBooks: affectedBooks,
      freedBytes: freedBytes,
      protectedUnread: protectedUnread,
      protectedBookmarked: protectedBookmarked,
      protectedRecent: protectedRecent,
      items: items,
    );
  }
}
