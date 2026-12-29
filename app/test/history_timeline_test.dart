import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/settings_writer.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/main.dart';
import 'package:jovecomic_app/ui/shelf_tab.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _TimelineReliabilityApi extends FakeCoreApi implements ReliabilityApi {
  _TimelineReliabilityApi() {
    fakeReliability = this;
  }

  final List<({String eventId, String bookKey, bool all})> clearHistoryCalls =
      <({String eventId, String bookKey, bool all})>[];
  int listSearchCalls = 0;
  final List<({String query, String kind, String sourceId})> recordSearchCalls =
      <({String query, String kind, String sourceId})>[];
  final List<({String query, String kind, String? sourceId, bool all})>
  deleteSearchCalls =
      <({String query, String kind, String? sourceId, bool all})>[];
  int discoverCalls = 0;
  final List<(String, String)> searchCalls = <(String, String)>[];

  @override
  Future<BootstrapData?> bootstrap() async {
    final base = await super.bootstrap();
    return BootstrapData(
      capabilities: {...base!.capabilities, 'reliabilityV1'},
      sources: base.sources,
      settings: base.settings,
      shelfPreview: base.shelfPreview,
      recent: base.recent,
      downloads: base.downloads,
    );
  }

  @override
  Future<DiscoverResponse> discover({
    required String sourceId,
    required String kind,
    int page = 1,
  }) {
    discoverCalls++;
    return super.discover(sourceId: sourceId, kind: kind, page: page);
  }

  @override
  Future<SearchResponse> search({
    required String query,
    String sourceId = 'all',
    int page = 1,
  }) {
    searchCalls.add((query, sourceId));
    return super.search(query: query, sourceId: sourceId, page: page);
  }

  @override
  Future<List<HistoryEntry>> clearHistory({
    String eventId = '',
    String bookKey = '',
    bool all = false,
  }) async {
    clearHistoryCalls.add((eventId: eventId, bookKey: bookKey, all: all));
    clearHistoryForTest(eventId: eventId, bookKey: bookKey, all: all);
    return listHistory();
  }

  @override
  Future<List<SearchHistoryItem>> listSearchHistory() async {
    listSearchCalls++;
    return List<SearchHistoryItem>.of(searchHistory);
  }

  @override
  Future<List<SearchHistoryItem>> recordSearchHistory({
    required String query,
    String kind = 'search',
    String sourceId = '',
  }) async {
    recordSearchCalls.add((query: query, kind: kind, sourceId: sourceId));
    final normalized = query.trim().toLowerCase();
    searchHistory
      ..removeWhere(
        (e) => e.query.trim().toLowerCase() == normalized && e.kind == kind,
      )
      ..insert(
        0,
        SearchHistoryItem(
          query: query.trim(),
          kind: kind,
          sourceId: sourceId,
          updatedAtMs: 1765890000000,
        ),
      );
    return List<SearchHistoryItem>.of(searchHistory);
  }

  @override
  Future<List<SearchHistoryItem>> deleteSearchHistory({
    String query = '',
    String kind = '',
    String? sourceId,
    bool all = false,
  }) async {
    deleteSearchCalls.add((
      query: query,
      kind: kind,
      sourceId: sourceId,
      all: all,
    ));
    if (all) {
      searchHistory.clear();
    } else {
      searchHistory.removeWhere(
        (e) =>
            e.query == query &&
            (kind.isEmpty || e.kind == kind) &&
            (sourceId == null || e.sourceId == sourceId),
      );
    }
    return List<SearchHistoryItem>.of(searchHistory);
  }

  @override
  Future<Uint8List> exportBackupBytes() => throw UnimplementedError();

  @override
  Future<BackupPreview> previewBackup(Uint8List bytes) =>
      throw UnimplementedError();

  @override
  Future<BackupApplyResult> applyBackup({
    required String previewId,
    required String digest,
    String mode = 'merge',
    bool includeSettings = true,
  }) => throw UnimplementedError();
}

HistoryEntry _historyEntry({
  required String eventId,
  required String bookKey,
  required String sourceId,
  required String bookId,
  required String title,
  required String chapterId,
  required String chapterTitle,
  required DateTime readAt,
  ReadingMode mode = ReadingMode.webtoon,
  int pageIndex = 2,
  int totalPages = 18,
  double offset = 0.45,
}) {
  final ms = readAt.millisecondsSinceEpoch;
  return HistoryEntry(
    eventId: eventId,
    readAtMs: ms,
    bookKey: bookKey,
    sourceId: sourceId,
    bookId: bookId,
    title: title,
    coverUrl: '',
    defaultMode: mode,
    anchor: ReadingAnchor(
      bookKey: bookKey,
      sourceId: sourceId,
      bookId: bookId,
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      imageId: 'img-$pageIndex',
      imageIndex: pageIndex,
      totalInChapter: totalPages,
      relativeOffset: offset,
      readingMode: mode,
      direction: mode == ReadingMode.webtoon
          ? ReadingDirection.vertical
          : ReadingDirection.rtl,
      updatedAtMs: ms,
    ),
  );
}

void main() {
  testWidgets('书架最近阅读按 今天 / 昨天 / 本年M月D日 / 跨年YYYY年M月D日 分组并展示时间与进度', (
    tester,
  ) async {
    final api = _TimelineReliabilityApi();
    final fixedNow = DateTime(2026, 12, 16, 18, 20);
    final entries = <HistoryEntry>[
      _historyEntry(
        eventId: 'evt-today',
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        title: '夜行漫游录',
        chapterId: 'ch-8',
        chapterTitle: '第 8 话 · 灯塔',
        readAt: DateTime(2026, 12, 16, 14, 5),
        mode: ReadingMode.webtoon,
        pageIndex: 4,
        offset: 0.68,
      ),
      _historyEntry(
        eventId: 'evt-yesterday',
        bookKey: 'JM::422866',
        sourceId: 'JM',
        bookId: '422866',
        title: '海港画集',
        chapterId: 'ch-1',
        chapterTitle: '单行本全一卷',
        readAt: DateTime(2026, 12, 15, 22, 37),
        mode: ReadingMode.paged,
        pageIndex: 9,
        totalPages: 32,
      ),
      _historyEntry(
        eventId: 'evt-this-year',
        bookKey: 'MangaRead::wind',
        sourceId: 'MangaRead',
        bookId: 'wind',
        title: '风之谷纪行',
        chapterId: 'ch-3',
        chapterTitle: '第 3 话',
        readAt: DateTime(2026, 5, 9, 9, 12),
        mode: ReadingMode.paged,
        pageIndex: 1,
        totalPages: 20,
      ),
      _historyEntry(
        eventId: 'evt-last-year',
        bookKey: 'ManhwaClub::old',
        sourceId: 'ManhwaClub',
        bookId: 'old',
        title: '旧岁星图',
        chapterId: 'ch-1',
        chapterTitle: '序章',
        readAt: DateTime(2025, 11, 20, 8, 0),
        mode: ReadingMode.webtoon,
        pageIndex: 0,
        offset: 0.2,
      ),
    ];

    final writer = SettingsWriter(api, const AppSettings(), (_, _) {});
    addTearDown(writer.dispose);
    ShelfEntry? quickReadTarget;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(),
        home: Scaffold(
          body: ShelfTab(
            api: api,
            shelf: const [],
            history: entries,
            settings: const AppSettings(),
            loading: false,
            onRefresh: () async {},
            onOpenDetail: (_) {},
            onQuickRead: (entry) => quickReadTarget = entry,
            onToggleTheme: () {},
            onGoDiscover: () {},
            writer: writer,
            onBatchMoveCategory: (_, _) async {},
            onBatchRemove: (_) async {},
            nowProvider: () => fixedNow,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('shelf-filter-history')));
    await tester.pumpAndSettle();

    expect(find.text('今天'), findsOneWidget);
    expect(find.text('14:05'), findsOneWidget);
    expect(find.textContaining('第 5 张 · 图内 68%'), findsOneWidget);
    expect(find.text('昨天'), findsOneWidget);
    expect(find.text('22:37'), findsOneWidget);
    expect(find.textContaining('第 10/32 页'), findsOneWidget);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -280));
    await tester.pumpAndSettle();
    expect(find.text('5月9日'), findsOneWidget);
    expect(find.text('2025年11月20日'), findsOneWidget);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 280));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('history-row-evt-today')));
    await tester.pumpAndSettle();
    expect(quickReadTarget?.bookKey, 'ManhwaClub::solo-arc');
    expect(quickReadTarget?.anchor?.chapterId, 'ch-8');
  });

  testWidgets('主壳内单条删除与清空阅读历史确认框交互，保留书架漫画续读锚点', (tester) async {
    final api = _TimelineReliabilityApi();
    final now = DateTime.now();
    // 先通过 saveProgress 建立书架续读锚点，再塞入两条时间线事件
    final anchor = ReadingAnchor(
      bookKey: 'ManhwaClub::solo-arc',
      sourceId: 'ManhwaClub',
      bookId: 'solo-arc',
      chapterId: 'ch-2',
      chapterTitle: '第 2 话 · 夜航',
      imageId: 'ch-2-img-1',
      imageIndex: 1,
      totalInChapter: 3,
      relativeOffset: 0.5,
      readingMode: ReadingMode.webtoon,
      direction: ReadingDirection.vertical,
      updatedAtMs: now.millisecondsSinceEpoch,
    );
    await api.saveProgress(anchor: anchor, title: '夜行漫游录', coverUrl: '');
    await api.saveToShelf(
      ShelfEntry(
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        title: '夜行漫游录',
        coverUrl: '',
        defaultMode: ReadingMode.webtoon,
        anchor: anchor,
      ),
    );
    api.clearHistoryForTest(all: true);
    api.addHistoryForTest(
      _historyEntry(
        eventId: '',
        bookKey: 'JM::422866',
        sourceId: 'JM',
        bookId: '422866',
        title: '海港画集 422866',
        chapterId: 'ch-1',
        chapterTitle: '第 1 话',
        readAt: now.subtract(const Duration(days: 1)),
      ),
    );
    api.addHistoryForTest(
      _historyEntry(
        eventId: 'evt-101',
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        title: '夜行漫游录',
        chapterId: 'ch-2',
        chapterTitle: '第 2 话 · 夜航',
        readAt: now,
      ),
    );

    await tester.pumpWidget(JoveComicApp(injectedApi: api));
    final ctx = tester.element(find.byType(JoveComicApp));
    await tester.runAsync(
      () => precacheImage(MemoryImage(kValidPngBytes), ctx),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('shelf-filter-history')));
    await tester.pumpAndSettle();
    expect(find.text('夜行漫游录'), findsOneWidget);
    expect(find.text('海港画集 422866'), findsOneWidget);

    // 1. 单条删除（有 eventId 按 eventId 删除）
    await tester.tap(find.byKey(const Key('history-remove-evt-101')));
    await tester.pumpAndSettle();
    expect(api.clearHistoryCalls.last, (
      eventId: 'evt-101',
      bookKey: '',
      all: false,
    ));
    expect(find.byKey(const Key('history-row-evt-101')), findsNothing);
    expect(find.text('海港画集 422866'), findsOneWidget);

    // 2. 点击清空记录 -> 验证无损提示文案 -> 先取消不触发请求 -> 再确认清空
    await tester.tap(find.byKey(const Key('history-clear-all')));
    await tester.pumpAndSettle();
    expect(find.text('仅清除阅读历史时间线，不会删除各漫画的精确续读位置、已读状态与书签'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.clearHistoryCalls, hasLength(1));
    expect(find.text('海港画集 422866'), findsOneWidget);

    await tester.tap(find.byKey(const Key('history-clear-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('history-confirm-clear-all')));
    await tester.pumpAndSettle();

    expect(api.clearHistoryCalls.last, (eventId: '', bookKey: '', all: true));
    expect(find.text('暂无阅读记录'), findsOneWidget);

    // 3. 验证书架藏书及其精确续读锚点仍完好保留
    final shelfAfter = await api.listShelf();
    expect(shelfAfter.single.anchor?.chapterId, 'ch-2');
    expect(shelfAfter.single.anchor?.imageIndex, 1);
  });

  testWidgets('发现页持久化搜索历史：按需本机读取、提交记录、点击回填、单条删除与一键清空', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final api = _TimelineReliabilityApi()
      ..searchHistory.addAll(const [
        SearchHistoryItem(query: '迷宫饭', kind: 'search'),
        SearchHistoryItem(
          query: '奇幻冒险',
          kind: 'search',
          sourceId: 'ManhwaClub',
        ),
      ]);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
        child: JoveComicApp(injectedApi: api),
      ),
    );
    final ctx = tester.element(find.byType(JoveComicApp));
    await tester.runAsync(
      () => precacheImage(MemoryImage(kValidPngBytes), ctx),
    );
    await tester.pumpAndSettle();

    // 冷开停留在书架，不读取发现页搜索历史，也不发发现请求
    expect(api.listSearchCalls, 0);
    expect(api.discoverCalls, 0);

    // 首次进入发现页，读取一次本机搜索历史，不额外发起搜索请求
    await tester.tap(find.byKey(const Key('nav-tab-discover')));
    await tester.pumpAndSettle();
    expect(api.listSearchCalls, 1);
    expect(api.discoverCalls, 1);
    expect(api.searchCalls, isEmpty);
    expect(find.byKey(const Key('search-history-chip-迷宫饭')), findsOneWidget);
    expect(find.byKey(const Key('search-history-chip-奇幻冒险')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 主动提交新搜索词 -> 持久化记录并更新芯片
    await tester.enterText(
      find.byKey(const Key('discover-search-input')),
      '夜航纪事',
    );
    await tester.tap(find.byKey(const Key('discover-search-submit')));
    await tester.pumpAndSettle();

    expect(api.recordSearchCalls.last, (
      query: '夜航纪事',
      kind: 'search',
      sourceId: '',
    ));
    expect(find.byKey(const Key('search-history-chip-夜航纪事')), findsOneWidget);

    // 点击已有搜索历史芯片回填并触发对应来源搜索
    await tester.tap(find.byKey(const Key('search-history-chip-奇幻冒险')));
    await tester.pumpAndSettle();
    expect(api.searchCalls.last, ('奇幻冒险', 'ManhwaClub'));

    // 单条删除搜索历史芯片
    await tester.tap(find.byKey(const Key('search-history-delete-迷宫饭')));
    await tester.pumpAndSettle();
    expect(api.deleteSearchCalls.last, (
      query: '迷宫饭',
      kind: 'search',
      sourceId: '',
      all: false,
    ));
    expect(find.byKey(const Key('search-history-chip-迷宫饭')), findsNothing);

    // 一键清空全部搜索历史
    final clearAllBtn = find.byKey(const Key('discover-clear-search-history'));
    await tester.ensureVisible(clearAllBtn);
    await tester.pumpAndSettle();
    await tester.tap(clearAllBtn);
    await tester.pumpAndSettle();

    expect(api.deleteSearchCalls.last, (
      query: '',
      kind: '',
      sourceId: null,
      all: true,
    ));
    expect(find.byKey(const Key('search-history-chip-夜航纪事')), findsNothing);
    expect(
      find.byKey(const Key('discover-clear-search-history')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击阅读历史中的早期章节事件时精准打开该早期章节，不被最新续读锚点覆盖', (tester) async {
    final api = _TimelineReliabilityApi();
    final now = DateTime(2026, 12, 16, 20, 0);
    // 最新持久化续读位置在第 2 话
    final latestEntry = _historyEntry(
      eventId: 'ev-latest-ch2',
      bookKey: FakeCoreApi.sampleStripBook.bookKey,
      sourceId: FakeCoreApi.sampleStripBook.sourceId,
      bookId: FakeCoreApi.sampleStripBook.bookId,
      title: FakeCoreApi.sampleStripBook.title,
      chapterId: 'ch-2',
      chapterTitle: '第 2 话 · 夜航',
      readAt: now,
      pageIndex: 1,
      totalPages: 3,
      offset: 0.5,
    );
    await api.saveProgress(
      anchor: latestEntry.anchor,
      title: FakeCoreApi.sampleStripBook.title,
      coverUrl: '',
    );
    // 时间线中另保留较早的第 1 话历史记录
    api.addHistoryForTest(
      _historyEntry(
        eventId: 'ev-older-ch1',
        bookKey: FakeCoreApi.sampleStripBook.bookKey,
        sourceId: FakeCoreApi.sampleStripBook.sourceId,
        bookId: FakeCoreApi.sampleStripBook.bookId,
        title: FakeCoreApi.sampleStripBook.title,
        chapterId: 'ch-1',
        chapterTitle: '第 1 话 · 启程',
        readAt: now.subtract(const Duration(hours: 2)),
        pageIndex: 0,
        totalPages: 3,
        offset: 0.0,
      ),
    );

    await tester.pumpWidget(JoveComicApp(injectedApi: api));
    final ctx = tester.element(find.byType(JoveComicApp));
    await tester.runAsync(
      () => precacheImage(MemoryImage(kValidPngBytes), ctx),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('shelf-filter-history')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('history-row-ev-older-ch1')));
    await tester.pumpAndSettle();

    // 阅读器应打开早期事件所在的「第 1 话 · 启程」，而非被 detail.anchor 覆盖到第 2 话
    expect(find.textContaining('第 1 话 · 启程'), findsWidgets);
  });
}
