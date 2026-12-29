import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/native_bridge.dart';
import 'package:jovecomic_app/core/settings_writer.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/detail_page.dart';
import 'package:jovecomic_app/ui/shelf_tab.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _RealHttpOverrides extends HttpOverrides {}

class _SmartTestApi extends FakeCoreApi implements LibraryApi {
  _SmartTestApi();

  int revisionSeq = 1;
  int summaryCalls = 0;
  String? expectedWriteRevision;
  bool queueOnlyOnEnqueue = false;
  RefreshReport? customRefreshReport;
  Future<({List<LibraryUpdate> items, int lastViewedAtMs, int unviewedCount})>
  Function()?
  inboxOverride;
  final List<String> recordedWriteRevisions = <String>[];
  final Map<String, MangaDetail> customDetails = <String, MangaDetail>{};
  final List<({List<String> keys, bool smart, bool force})> smartRefreshCalls =
      <({List<String> keys, bool smart, bool force})>[];
  final List<({List<String> keys, String mode, int limit, String edition})>
  smartEnqueueCalls =
      <({List<String> keys, String mode, int limit, String edition})>[];
  int ackCalls = 0;
  int lastAckSeenThroughMs = 0;

  late final SmartShelfApi _baseSmart = super.smartShelf!;
  late final SmartShelfApi _instrumentedSmart = _InstrumentedSmartShelf(
    this,
    _baseSmart,
  );

  @override
  LibraryApi? get library => this;

  @override
  SmartShelfApi? get smartShelf =>
      smartShelfEnabled ? _instrumentedSmart : null;

  @override
  Future<LibrarySnapshot> summary() async {
    summaryCalls++;
    return LibrarySnapshot('rev-${revisionSeq++}', await listShelf());
  }

  @override
  Future<void> batch(
    String revision,
    List<String> bookKeys, {
    required String action,
    String category = '',
    bool? following,
  }) async {
    final current = await listShelf();
    final targets = bookKeys.toSet();
    for (final entry in current) {
      if (!targets.contains(entry.bookKey)) continue;
      switch (action) {
        case 'follow':
          await saveToShelf(
            entry.copyWith(following: following ?? entry.following),
          );
        case 'move':
          await saveToShelf(
            entry.copyWith(category: category, categories: <String>[category]),
          );
        case 'remove':
          await removeFromShelf(entry.bookKey);
      }
    }
  }

  @override
  Future<List<LibraryUpdate>> updates() async =>
      (await _baseSmart.listUpdatesInbox()).items;

  @override
  Future<RefreshReport> refresh(List<String> bookKeys) async =>
      customRefreshReport ?? RefreshReport(checked: bookKeys.length);

  @override
  Future<List<DownloadTask>> enqueueDownload({
    required MangaDetail detail,
    required List<ChapterSummary> chapters,
  }) async {
    if (!queueOnlyOnEnqueue) {
      return super.enqueueDownload(detail: detail, chapters: chapters);
    }
    return <DownloadTask>[
      for (final ch in chapters)
        DownloadTask(
          taskId: '${detail.bookKey}::${ch.id}',
          bookKey: detail.bookKey,
          sourceId: detail.sourceId,
          bookId: detail.bookId,
          bookTitle: detail.title,
          coverUrl: detail.coverUrl,
          chapterId: ch.id,
          chapterTitle: ch.title,
          status: 'queued',
          completedPages: 0,
          totalPages: 3,
          bytesWritten: 0,
        ),
    ];
  }

  @override
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId) async =>
      customDetails['$sourceId::$bookId'];

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async =>
      customDetails['$sourceId::$bookId'] ??
      await super.getDetail(sourceId, bookId);

  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  }) async {
    final states = chapterReadStates.putIfAbsent(
      detail.bookKey,
      () => <String, String>{},
    );
    final marks = bookmarkedChapters.putIfAbsent(
      detail.bookKey,
      () => <String>{},
    );
    for (final ch in chapters) {
      switch (mode) {
        case 'read':
          states[ch.id] = 'read';
        case 'unread':
          states[ch.id] = 'unread';
        case 'bookmark':
          marks.add(ch.id);
        case 'unbookmark':
          marks.remove(ch.id);
        case 'download':
          await enqueueDownload(detail: detail, chapters: <ChapterSummary>[ch]);
      }
    }
  }
}

class _InstrumentedSmartShelf implements SmartShelfApi {
  _InstrumentedSmartShelf(this._host, this._delegate);

  final _SmartTestApi _host;
  final SmartShelfApi _delegate;

  void _verifyRevision(String revision) {
    _host.recordedWriteRevisions.add(revision);
    if (_host.expectedWriteRevision != null &&
        revision != _host.expectedWriteRevision) {
      throw const LibraryConflict();
    }
  }

  @override
  Future<void> setCategories(
    String revision,
    List<String> bookKeys, {
    List<String> addCategories = const <String>[],
    List<String> removeCategories = const <String>[],
  }) async {
    _verifyRevision(revision);
    return _delegate.setCategories(
      revision,
      bookKeys,
      addCategories: addCategories,
      removeCategories: removeCategories,
    );
  }

  @override
  Future<void> setBookAutoDownload(
    String revision,
    List<String> bookKeys, {
    required bool enabled,
  }) async {
    _verifyRevision(revision);
    return _delegate.setBookAutoDownload(revision, bookKeys, enabled: enabled);
  }

  @override
  Future<List<String>> manageCategory(
    String revision, {
    required String mode,
    String name = '',
    String newName = '',
    List<String> order = const <String>[],
  }) async {
    _verifyRevision(revision);
    return _delegate.manageCategory(
      revision,
      mode: mode,
      name: name,
      newName: newName,
      order: order,
    );
  }

  @override
  Future<({List<LibraryUpdate> items, int lastViewedAtMs, int unviewedCount})>
  listUpdatesInbox() => _host.inboxOverride != null
      ? _host.inboxOverride!()
      : _delegate.listUpdatesInbox();

  @override
  Future<int> ackUpdates({int seenThroughMs = 0}) async {
    _host.ackCalls++;
    _host.lastAckSeenThroughMs = seenThroughMs;
    return _delegate.ackUpdates(seenThroughMs: seenThroughMs);
  }

  @override
  Future<RefreshReport> smartRefresh(
    List<String> bookKeys, {
    bool smart = true,
    bool force = false,
  }) {
    _host.smartRefreshCalls.add((
      keys: List<String>.of(bookKeys),
      smart: smart,
      force: force,
    ));
    return _delegate.smartRefresh(bookKeys, smart: smart, force: force);
  }

  @override
  Future<SmartEnqueueResult> smartEnqueue({
    required List<String> bookKeys,
    required String mode,
    int limit = 0,
    String editionKey = '',
  }) {
    _host.smartEnqueueCalls.add((
      keys: List<String>.of(bookKeys),
      mode: mode,
      limit: limit,
      edition: editionKey,
    ));
    return _delegate.smartEnqueue(
      bookKeys: bookKeys,
      mode: mode,
      limit: limit,
      editionKey: editionKey,
    );
  }

  @override
  Future<DownloadSummary> setDownloadNetworkState({
    bool? unmeteredWifi,
    bool? allowCellularOnce,
  }) => _delegate.setDownloadNetworkState(
    unmeteredWifi: unmeteredWifi,
    allowCellularOnce: allowCellularOnce,
  );

  @override
  Future<ReadCleanupResult> cleanupReadChapters({
    bool dryRun = true,
    int keepRecentPerBook = 0,
    bool protectBookmarked = true,
    List<String> bookKeys = const <String>[],
  }) => _delegate.cleanupReadChapters(
    dryRun: dryRun,
    keepRecentPerBook: keepRecentPerBook,
    protectBookmarked: protectBookmarked,
    bookKeys: bookKeys,
  );
}

ShelfEntry _makeShelfBook(
  String sourceId,
  String bookId, {
  String? title,
  List<String> categories = const <String>['默认'],
  bool following = false,
  bool autoDownload = false,
  int? unreadCount,
  int newlyAddedCount = 0,
  int unviewedAddedCount = 0,
  int addedAtMs = 1000,
}) => ShelfEntry(
  bookKey: '$sourceId::$bookId',
  sourceId: sourceId,
  bookId: bookId,
  title: title ?? '漫画$bookId',
  coverUrl: '',
  defaultMode: ReadingMode.webtoon,
  category: categories.first,
  categories: categories,
  following: following,
  autoDownload: autoDownload,
  unreadCount: unreadCount,
  newlyAddedCount: newlyAddedCount,
  unviewedAddedCount: unviewedAddedCount,
  addedAtMs: addedAtMs,
);

ChapterSummary _makeChapter(
  int n, {
  String edition = 'main',
  String readState = 'unread',
  bool bookmarked = false,
  bool downloaded = false,
  bool missing = false,
}) => ChapterSummary(
  id: '$edition-ch-$n',
  chapterKey: '$edition:$n',
  editionKey: edition,
  index: n - 1,
  title: '第 $n 话 ($edition)',
  readState: readState,
  bookmarked: bookmarked,
  downloaded: downloaded,
  offlinePages: downloaded ? 3 : 0,
  missing: missing,
);

MangaDetail _makeDetail(
  String sourceId,
  String bookId, {
  required List<ChapterSummary> chapters,
  String title = '测试漫画',
  ReadingAnchor? anchor,
}) => MangaDetail(
  sourceId: sourceId,
  bookId: bookId,
  bookKey: '$sourceId::$bookId',
  title: title,
  coverUrl: '',
  defaultMode: ReadingMode.webtoon,
  inShelf: true,
  catalogRevision: 'cat-rev-1',
  stateRevision: 1,
  anchor: anchor,
  chapters: chapters,
);

class _ShelfHarness {
  _ShelfHarness({DateTime? fixedNow})
    : api = _SmartTestApi(),
      now = fixedNow ?? DateTime(2026, 12, 16, 18, 0);

  final _SmartTestApi api;
  final DateTime now;
  late ValueNotifier<List<ShelfEntry>> shelfNotifier;
  late SettingsWriter writer;
  int refreshCount = 0;

  Future<void> seedBooks(
    List<ShelfEntry> entries, {
    AppSettings initialSettings = const AppSettings(),
  }) async {
    await api.saveSettings(initialSettings);
    // 按倒序调用 saveToShelf，使最终列表顺序与 entries 一致。
    for (final entry in entries.reversed) {
      await api.saveToShelf(entry);
    }
  }

  Future<void> mount(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double textScale = 1.0,
    bool amoled = false,
  }) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final settings = await api.getSettings();
    writer = SettingsWriter(api, settings, (_, _) {});
    addTearDown(writer.dispose);
    shelfNotifier = ValueNotifier<List<ShelfEntry>>(await api.listShelf());
    addTearDown(shelfNotifier.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(
          brightness: amoled ? Brightness.dark : Brightness.light,
          amoled: amoled,
        ),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: Listenable.merge(<Listenable>[writer, shelfNotifier]),
            builder: (context, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(textScale),
                disableAnimations: true,
              ),
              child: ShelfTab(
                api: api,
                shelf: shelfNotifier.value,
                history: const <HistoryEntry>[],
                settings: writer.value,
                loading: false,
                writer: writer,
                nowProvider: () => now,
                onRefresh: () async {
                  refreshCount++;
                  shelfNotifier.value = await api.listShelf();
                },
                onOpenDetail: (_) {},
                onQuickRead: (_) {},
                onToggleTheme: () {},
                onGoDiscover: () {},
                onBatchMoveCategory: (entries, category) async {
                  await api.batch(
                    'rev',
                    entries.map((e) => e.bookKey).toList(),
                    action: 'move',
                    category: category,
                  );
                  shelfNotifier.value = await api.listShelf();
                },
                onBatchRemove: (keys) async {
                  await api.batch('rev', keys, action: 'remove');
                  shelfNotifier.value = await api.listShelf();
                },
                onBatchFollow: (keys, enabled) async {
                  await api.batch(
                    'rev',
                    keys,
                    action: 'follow',
                    following: enabled,
                  );
                  shelfNotifier.value = await api.listShelf();
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

Finder _k(String key) => find.byKey(Key(key));

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = _k(key);
  if (finder.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
  }
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  group('0.9.0+10 多分类书架管理与三态差量分配', () {
    testWidgets('多分类归属筛选、新建/重命名/上下移排序/安全删除且默认分类锁定', (tester) async {
      final h = _ShelfHarness();
      await h.seedBooks(
        <ShelfEntry>[
          _makeShelfBook(
            'ManhwaClub',
            'b1',
            title: '双栖神作',
            categories: const <String>['热血', '韩漫'],
            addedAtMs: 3000,
          ),
          _makeShelfBook(
            'ManhwaClub',
            'b2',
            title: '纯韩漫',
            categories: const <String>['韩漫'],
            addedAtMs: 2000,
          ),
        ],
        initialSettings: const AppSettings(
          shelfCategories: <String>['默认', '热血', '韩漫'],
        ),
      );
      await h.mount(tester);

      // 一本漫画同时属于「热血」与「韩漫」，两个分类下均能筛选命中。
      await _tapKey(tester, 'shelf-filter-cat-热血');
      expect(_k('shelf-card-ManhwaClub::b1'), findsOneWidget);
      expect(_k('shelf-card-ManhwaClub::b2'), findsNothing);

      await _tapKey(tester, 'shelf-filter-cat-韩漫');
      expect(_k('shelf-card-ManhwaClub::b1'), findsOneWidget);
      expect(_k('shelf-card-ManhwaClub::b2'), findsOneWidget);

      // 分类管理按钮触控区 >= 44x44。
      final manageSize = tester.getSize(_k('shelf-manage-categories'));
      expect(manageSize.width, greaterThanOrEqualTo(44));
      expect(manageSize.height, greaterThanOrEqualTo(44));

      await _tapKey(tester, 'shelf-manage-categories');
      expect(_k('category-manage-sheet'), findsOneWidget);

      // 「默认」分类显示锁定不可删。
      expect(_k('category-locked-默认'), findsOneWidget);
      expect(_k('category-delete-默认'), findsNothing);

      // 新建分类「科幻」。
      await tester.enterText(_k('category-create-input'), '科幻');
      await _tapKey(tester, 'category-create-submit');
      expect(_k('category-manage-row-科幻'), findsOneWidget);

      // 上移「科幻」到「韩漫」之前。
      await _tapKey(tester, 'category-up-科幻');
      expect((await h.api.getSettings()).shelfCategories, <String>[
        '默认',
        '热血',
        '科幻',
        '韩漫',
      ]);

      // 重命名「热血」为「燃向」，关联作品自动保留多分类并更新标签。
      await _tapKey(tester, 'category-rename-热血');
      await tester.enterText(_k('category-rename-input'), '燃向');
      await _tapKey(tester, 'category-rename-confirm');
      expect(_k('category-manage-row-燃向'), findsOneWidget);
      final afterRename = await h.api.listShelf();
      expect(
        afterRename
            .firstWhere((e) => e.bookKey == 'ManhwaClub::b1')
            .effectiveCategories,
        <String>['燃向', '韩漫'],
      );

      // 删除「韩漫」：验证明确安全提示，b1 保留「燃向」，仅属于「韩漫」的 b2 自动归入「默认」。
      await _tapKey(tester, 'category-delete-韩漫');
      expect(find.text('仅移除该分类标签，不会删除漫画或离线章节，无其他分类的漫画将自动归入默认'), findsOneWidget);
      await _tapKey(tester, 'category-delete-confirm');

      final afterDelete = await h.api.listShelf();
      expect(afterDelete, hasLength(2));
      expect(
        afterDelete
            .firstWhere((e) => e.bookKey == 'ManhwaClub::b1')
            .effectiveCategories,
        <String>['燃向'],
      );
      expect(
        afterDelete
            .firstWhere((e) => e.bookKey == 'ManhwaClub::b2')
            .effectiveCategories,
        <String>['默认'],
      );
    });

    testWidgets('三态分类分配保持未触碰半选不变，支持抽屉内新建分类与追更自动下载开关', (tester) async {
      final h = _ShelfHarness();
      await h.seedBooks(
        <ShelfEntry>[
          _makeShelfBook(
            'ManhwaClub',
            'b1',
            title: '作品甲',
            categories: const <String>['A', 'B'],
            addedAtMs: 3000,
          ),
          _makeShelfBook(
            'ManhwaClub',
            'b2',
            title: '作品乙',
            categories: const <String>['B', 'C'],
            addedAtMs: 2000,
          ),
        ],
        initialSettings: const AppSettings(
          shelfViewMode: 'list',
          shelfCategories: <String>['默认', 'A', 'B', 'C', 'D'],
        ),
      );
      await h.mount(tester);

      // 选中两本书。
      await tester.longPress(_k('shelf-card-ManhwaClub::b1'));
      await tester.pumpAndSettle();
      await _tapKey(tester, 'shelf-card-ManhwaClub::b2');
      expect(find.text('已选 2 本'), findsOneWidget);

      // 打开三态分类抽屉。
      await _tapKey(tester, 'shelf-batch-categories');
      expect(_k('category-assign-sheet'), findsOneWidget);

      // 核对初始三态：B 全包含(true)，A 与 C 部分包含(null)，D 全不含(false)。
      expect(tester.widget<Checkbox>(_k('assign-checkbox-B')).value, isTrue);
      expect(tester.widget<Checkbox>(_k('assign-checkbox-A')).value, isNull);
      expect(tester.widget<Checkbox>(_k('assign-checkbox-C')).value, isNull);
      expect(tester.widget<Checkbox>(_k('assign-checkbox-D')).value, isFalse);

      // 不触碰 A 和 C，仅勾选 D，并在抽屉内直接新建分类 E。
      await _tapKey(tester, 'assign-category-D');
      expect(tester.widget<Checkbox>(_k('assign-checkbox-D')).value, isTrue);

      await tester.enterText(_k('assign-create-input'), 'E');
      await _tapKey(tester, 'assign-create-submit');
      expect(tester.widget<Checkbox>(_k('assign-checkbox-E')).value, isTrue);

      await _tapKey(tester, 'assign-categories-submit');

      final updated = await h.api.listShelf();
      final b1 = updated.firstWhere((e) => e.bookKey == 'ManhwaClub::b1');
      final b2 = updated.firstWhere((e) => e.bookKey == 'ManhwaClub::b2');
      expect(b1.effectiveCategories, <String>['A', 'B', 'D', 'E']);
      expect(b2.effectiveCategories, <String>['B', 'C', 'D', 'E']);

      // 多选一键开启与关闭「追更自动下载」。
      await tester.longPress(_k('shelf-card-ManhwaClub::b1'));
      await tester.pumpAndSettle();
      await _tapKey(tester, 'shelf-batch-auto-download');
      expect(_k('shelf-auto-dl-ManhwaClub::b1'), findsOneWidget);
      expect(
        (await h.api.listShelf())
            .firstWhere((e) => e.bookKey == 'ManhwaClub::b1')
            .autoDownload,
        isTrue,
      );
    });
  });

  group('0.9.0+10 长按范围连选、全选与反选', () {
    testWidgets('书架多选态长按连续选中锚点区间，支持全选与反选', (tester) async {
      final h = _ShelfHarness();
      await h.seedBooks(<ShelfEntry>[
        for (var i = 1; i <= 5; i++)
          _makeShelfBook(
            'ManhwaClub',
            'r$i',
            title: '连选作品 $i',
            addedAtMs: (6 - i) * 1000,
          ),
      ], initialSettings: const AppSettings(shelfViewMode: 'list'));
      await h.mount(tester);

      // 长按第 1 本进入多选（锚点 r1），再长按第 4 本自动连选 r1..r4 共 4 本。
      await tester.longPress(_k('shelf-card-ManhwaClub::r1'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 本'), findsOneWidget);

      await tester.longPress(_k('shelf-card-ManhwaClub::r4'));
      await tester.pumpAndSettle();
      expect(find.text('已选 4 本'), findsOneWidget);

      // 反选后仅剩 r5（1 本）。
      await _tapKey(tester, 'shelf-select-invert');
      expect(find.text('已选 1 本'), findsOneWidget);

      // 全选后选中全部 5 本。
      await _tapKey(tester, 'shelf-select-all');
      expect(find.text('已选 5 本'), findsOneWidget);
    });

    testWidgets('详情页章节多选态长按区间连选自动跳过缺失未下载章节，支持反选', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final api = _SmartTestApi();
      api.customDetails['ManhwaClub::solo-arc'] = _makeDetail(
        'ManhwaClub',
        'solo-arc',
        chapters: <ChapterSummary>[
          _makeChapter(1),
          _makeChapter(2),
          _makeChapter(3),
          _makeChapter(4, missing: true, downloaded: false),
          _makeChapter(5),
          _makeChapter(6),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: DetailPage(
            api: api,
            summary: FakeCoreApi.sampleStripBook,
            onOpenReader: (_, _, {resumeAnchor}) async {},
            onShelfChanged: () {},
            onDownloadsChanged: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 长按第 2 话进入选章，再长按第 5 话：应选中 2、3、5（跳过 missing 的第 4 话）。
      await tester.scrollUntilVisible(
        _k('detail-chapter-main-ch-5'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.longPress(_k('detail-chapter-main-ch-2'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 话'), findsOneWidget);

      await tester.longPress(_k('detail-chapter-main-ch-5'));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 话'), findsOneWidget);

      // 点击反选：应切换为第 1、6 话（第 4 话依然被排除），共 2 话。
      await _tapKey(tester, 'detail-select-invert');
      expect(find.text('已选 2 话'), findsOneWidget);
    });
  });

  group('0.9.0+10 智能批量下载菜单', () {
    testWidgets('书架多选与详情页当前版本均可唤起 6 项智能下载面板并准确入队反馈', (tester) async {
      final h = _ShelfHarness();
      final chapters = <ChapterSummary>[
        for (var i = 1; i <= 8; i++)
          _makeChapter(
            i,
            edition: 'cn',
            readState: i <= 2 ? 'read' : 'unread',
            bookmarked: i == 7,
            downloaded: i == 3,
          ),
        _makeChapter(1, edition: 'raw', bookmarked: true),
      ];
      h.api.customDetails['ManhwaClub::dl1'] = _makeDetail(
        'ManhwaClub',
        'dl1',
        title: '离线测试书',
        chapters: chapters,
      );
      await h.seedBooks(<ShelfEntry>[
        _makeShelfBook('ManhwaClub', 'dl1', title: '离线测试书'),
      ]);
      await h.mount(tester);

      // 1. 从书架多选唤起智能下载面板，核对 6 个预设动作项并选「接下来 5 话」。
      await tester.longPress(_k('shelf-card-ManhwaClub::dl1'));
      await tester.pumpAndSettle();
      await _tapKey(tester, 'shelf-batch-smart-download');
      expect(_k('smart-download-sheet'), findsOneWidget);
      for (final key in const <String>[
        'smart-dl-next-1',
        'smart-dl-next-5',
        'smart-dl-next-10',
        'smart-dl-next-25',
        'smart-dl-all-unread',
        'smart-dl-all-bookmarked',
      ]) {
        expect(_k(key), findsOneWidget);
        expect(tester.getSize(_k(key)).height, greaterThanOrEqualTo(44));
      }

      // 1-2 话已读，第 3 话已下载，接下来 5 话会扫描 3..8 话：跳过第 3 话并入队 4..8 共 5 话。
      await _tapKey(tester, 'smart-dl-next-5');
      expect(h.api.smartEnqueueCalls.single.mode, 'next_n');
      expect(h.api.smartEnqueueCalls.single.limit, 5);
      expect(find.textContaining('已入队 5 话'), findsOneWidget);
      expect(find.textContaining('跳过已下载 1 话'), findsOneWidget);

      // 2. 在详情页切换到 raw 版本后点「批量下章」，选择「全部书签章节」。
      var downloadNotified = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: DetailPage(
            api: h.api,
            summary: const MangaSummary(
              sourceId: 'ManhwaClub',
              bookId: 'dl1',
              bookKey: 'ManhwaClub::dl1',
              title: '离线测试书',
              coverUrl: '',
              defaultMode: ReadingMode.webtoon,
            ),
            onOpenReader: (_, _, {resumeAnchor}) async {},
            onShelfChanged: () {},
            onDownloadsChanged: () => downloadNotified++,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _tapKey(tester, 'detail-edition');
      await tester.tap(find.textContaining('raw').last);
      await tester.pumpAndSettle();

      await _tapKey(tester, 'detail-smart-download-button');
      expect(_k('smart-download-sheet'), findsOneWidget);
      await _tapKey(tester, 'smart-dl-all-bookmarked');

      expect(h.api.smartEnqueueCalls.last.mode, 'all_bookmarked');
      expect(h.api.smartEnqueueCalls.last.edition, 'raw');
      expect(downloadNotified, 1);
      expect(find.textContaining('已入队 1 话'), findsOneWidget);
    });
  });

  group('0.9.0+10 三态更新收件箱、日期分组、智能追更与跨书下载', () {
    testWidgets('首帧自动 ack 清零未查看角标并保留三态胶囊，支持日期分组、筛选、智能跳过/强制全查与跨书下载', (
      tester,
    ) async {
      final fixedNow = DateTime(2026, 12, 16, 18, 0);
      final h = _ShelfHarness(fixedNow: fixedNow);
      await h.seedBooks(<ShelfEntry>[
        _makeShelfBook(
          'ManhwaClub',
          'u1',
          title: '追更作品一',
          following: true,
          unreadCount: 3,
          newlyAddedCount: 2,
          unviewedAddedCount: 2,
          addedAtMs: 2000,
        ),
        _makeShelfBook(
          'MangaRead',
          'u2',
          title: '追更作品二',
          following: true,
          unreadCount: 0,
          newlyAddedCount: 2,
          unviewedAddedCount: 1,
          addedAtMs: 1000,
        ),
      ], initialSettings: const AppSettings(smartUpdateSkipUnread: true));

      final todayMs = DateTime(2026, 12, 16, 10, 30).millisecondsSinceEpoch;
      final yesterdayMs = DateTime(2026, 12, 15, 20, 15).millisecondsSinceEpoch;
      final thisYearMs = DateTime(2026, 12, 5, 9, 0).millisecondsSinceEpoch;
      final lastYearMs = DateTime(2025, 11, 20, 8, 0).millisecondsSinceEpoch;

      h.api.lastViewedUpdatesAtMs = thisYearMs;
      h.api.fakeUpdates.addAll(<LibraryUpdate>[
        LibraryUpdate(
          bookKey: 'ManhwaClub::u1',
          chapterKey: 'main:10',
          chapterId: 'ch-1',
          title: '今日新章',
          addedAtMs: todayMs,
          readState: 'unread',
          downloaded: false,
        ),
        LibraryUpdate(
          bookKey: 'MangaRead::u2',
          chapterKey: 'main:9',
          chapterId: 'ch-2',
          title: '昨日在读章',
          addedAtMs: yesterdayMs,
          readState: 'inProgress',
          downloaded: false,
        ),
        LibraryUpdate(
          bookKey: 'ManhwaClub::u1',
          chapterKey: 'main:8',
          chapterId: 'ch-8',
          title: '月初已读离线章',
          addedAtMs: thisYearMs,
          readState: 'read',
          downloaded: true,
        ),
        LibraryUpdate(
          bookKey: 'MangaRead::u2',
          chapterKey: 'main:1',
          chapterId: 'ch-old',
          title: '去年序章',
          addedAtMs: lastYearMs,
          readState: 'read',
          downloaded: true,
        ),
      ]);

      await h.mount(tester);

      // 初始未进入更新页：顶部「更新」胶囊角标为 unviewedAddedCount 汇总 (2 + 1 = 3)。
      expect(
        find.descendant(
          of: _k('shelf-filter-updates'),
          matching: find.text('3'),
        ),
        findsOneWidget,
      );

      // 进入更新收件箱：首帧自动调用 ackUpdates 清零顶部未查看角标，同时保留全部读标与下载胶囊。
      await _tapKey(tester, 'shelf-filter-updates');
      expect(h.api.ackCalls, 1);
      expect(h.api.lastAckSeenThroughMs, todayMs);
      expect(
        find.descendant(
          of: _k('shelf-filter-updates'),
          matching: find.text('3'),
        ),
        findsNothing,
      );

      // 日期分组标题准确渲染。
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('昨天'), findsOneWidget);
      expect(find.text('12月05日'), findsOneWidget);
      expect(find.text('2025年11月20日'), findsOneWidget);

      // 三态胶囊（未读 / 在读 / 已读 / 已下载）完好保留。
      expect(find.text('未读'), findsAtLeastNWidgets(1));
      expect(find.text('在读'), findsOneWidget);
      expect(find.text('已读'), findsAtLeastNWidgets(1));
      expect(find.text('已下载'), findsAtLeastNWidgets(1));

      // 筛选胶囊：切「未读」隐藏已读章，切「未下载」仅显示未下载章，切回「全部」。
      await _tapKey(tester, 'updates-filter-unread');
      expect(find.text('今日新章'), findsOneWidget);
      expect(find.text('昨日在读章'), findsOneWidget);
      expect(find.text('月初已读离线章'), findsNothing);

      await _tapKey(tester, 'updates-filter-undownloaded');
      expect(find.text('今日新章'), findsOneWidget);
      expect(find.text('昨日在读章'), findsOneWidget);
      expect(find.text('去年序章'), findsNothing);

      await _tapKey(tester, 'updates-filter-all');

      // 智能检查更新：默认跳过 unreadCount > 0 的 u1，展示跳过数与「强制全查」按钮。
      await _tapKey(tester, 'shelf-check-updates');
      expect(h.api.smartRefreshCalls.single.smart, isTrue);
      expect(h.api.smartRefreshCalls.single.force, isFalse);
      expect(find.text('本次检查 1 本，新增 0 话（智能跳过 1 本）'), findsOneWidget);
      expect(_k('shelf-force-check-updates'), findsOneWidget);

      // 点击「强制全查」：以 smart: false, force: true 检查全部 2 本。
      await _tapKey(tester, 'shelf-force-check-updates');
      expect(h.api.smartRefreshCalls.last.smart, isFalse);
      expect(h.api.smartRefreshCalls.last.force, isTrue);
      expect(find.text('本次检查 2 本，新增 0 话'), findsOneWidget);

      // 跨书批量下载所选更新章节。
      await _tapKey(tester, 'updates-toggle-select');
      await _tapKey(tester, 'shelf-update-ManhwaClub::u1-main:10');
      await _tapKey(tester, 'shelf-update-MangaRead::u2-main:9');
      await _tapKey(tester, 'updates-batch-download');

      final overview = await h.api.getDownloadsOverview();
      expect(
        overview.offlineBooks.map((b) => b.bookKey).toSet(),
        containsAll(<String>{'ManhwaClub::u1', 'MangaRead::u2'}),
      );
      expect(find.text('已入队 2 话下载任务'), findsOneWidget);
    });
  });

  group('0.9.0+10 窄屏 280x640 @ 2.0x、横屏 640x280 与 AMOLED 纯黑无障碍契约', () {
    testWidgets('窄屏双倍字号、横屏与 AMOLED 纯黑下分类面板、多选栏、更新收件箱零布局溢出', (tester) async {
      final h = _ShelfHarness();
      await h.seedBooks(
        <ShelfEntry>[
          _makeShelfBook(
            'ManhwaClub',
            'a1',
            title: '超长书名测试在窄屏双倍字号与横屏下的自适应排版表现',
            categories: const <String>['热血长标签分类', '追更中'],
            following: true,
            autoDownload: true,
            unreadCount: 12,
            newlyAddedCount: 1,
            unviewedAddedCount: 1,
          ),
          _makeShelfBook(
            'MangaRead',
            'a2',
            title: '第二部测试作品',
            categories: const <String>['已完结'],
            following: true,
          ),
        ],
        initialSettings: const AppSettings(
          shelfCategories: <String>['默认', '热血长标签分类', '追更中', '已完结'],
          smartUpdateSkipUnread: true,
        ),
      );
      h.api.fakeUpdates.add(
        LibraryUpdate(
          bookKey: 'ManhwaClub::a1',
          chapterKey: 'main:1',
          chapterId: 'ch-1',
          title: '窄屏更新章节标题测试',
          addedAtMs: DateTime(2026, 12, 16, 12, 0).millisecondsSinceEpoch,
          readState: 'unread',
        ),
      );

      // 280x640 @ 2.0x + AMOLED 纯黑主题
      await h.mount(
        tester,
        size: const Size(280, 640),
        textScale: 2.0,
        amoled: true,
      );
      expect(tester.takeException(), isNull);

      // 打开分类管理面板并关闭
      await _tapKey(tester, 'shelf-manage-categories');
      expect(_k('category-manage-sheet'), findsOneWidget);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(_k('category-manage-sheet'))).pop();
      await tester.pumpAndSettle();

      // 进入书架多选态 -> 打开三态分类分配抽屉 -> 打开智能下载面板
      await tester.longPress(_k('shelf-card-ManhwaClub::a1'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await _tapKey(tester, 'shelf-batch-categories');
      expect(_k('category-assign-sheet'), findsOneWidget);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(_k('category-assign-sheet'))).pop();
      await tester.pumpAndSettle();

      await _tapKey(tester, 'shelf-batch-smart-download');
      expect(_k('smart-download-sheet'), findsOneWidget);
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(_k('smart-download-sheet'))).pop();
      await tester.pumpAndSettle();

      // 切换 640x280 横屏并检查更新收件箱
      tester.view.physicalSize = const Size(640, 280);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 退出多选并切到更新收件箱
      await tester.tap(find.byTooltip('取消选择'));
      await tester.pumpAndSettle();
      await _tapKey(tester, 'shelf-filter-updates');
      expect(tester.takeException(), isNull);
    });

    testWidgets('筛选与分类胶囊触控高度 >= 44dp、AMOLED 移动分类底栏与详情页选章留白 144dp', (
      tester,
    ) async {
      final h = _ShelfHarness();
      await h.seedBooks(
        <ShelfEntry>[
          _makeShelfBook(
            'ManhwaClub',
            'b1',
            title: '胶囊与弹窗测试',
            categories: const <String>['A'],
            autoDownload: true,
          ),
        ],
        initialSettings: const AppSettings(
          shelfCategories: <String>['默认', 'A'],
        ),
      );
      await h.mount(tester, amoled: true);

      for (final key in const <String>[
        'shelf-filter-all',
        'shelf-filter-updates',
        'shelf-filter-offline',
        'shelf-filter-history',
        'shelf-filter-cat-A',
      ]) {
        final chipSize = tester.getSize(_k(key));
        expect(chipSize.width, greaterThanOrEqualTo(44));
        expect(chipSize.height, greaterThanOrEqualTo(44));
      }

      // 选中漫画检查自动下载按钮前景色与移动分类弹窗 AMOLED 边框/底色。
      await tester.longPress(_k('shelf-card-ManhwaClub::b1'));
      await tester.pumpAndSettle();

      final colors = JoveColors.of(
        tester.element(_k('shelf-batch-auto-download')),
      );
      final autoBtn = tester.widget<OutlinedButton>(
        _k('shelf-batch-auto-download'),
      );
      expect(
        autoBtn.style?.foregroundColor?.resolve(const <WidgetState>{}),
        colors.accent,
      );

      await _tapKey(tester, 'shelf-batch-move');
      final sheetMaterials = tester
          .widgetList<Material>(find.byType(Material))
          .where(
            (m) =>
                m.color == colors.raised &&
                m.shape is RoundedRectangleBorder &&
                (m.shape! as RoundedRectangleBorder).side.width == 0.8,
          )
          .toList();
      expect(sheetMaterials, isNotEmpty);
      Navigator.of(tester.element(find.text('移动 1 本漫画到分类'))).pop();
      await tester.pumpAndSettle();

      // 详情页章节列表在选章模式开启前后底部留白从 96 提升至 144。
      h.api.customDetails['ManhwaClub::solo-arc'] = _makeDetail(
        'ManhwaClub',
        'solo-arc',
        chapters: <ChapterSummary>[_makeChapter(1), _makeChapter(2)],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(brightness: Brightness.dark, amoled: true),
          home: DetailPage(
            api: h.api,
            summary: FakeCoreApi.sampleStripBook,
            onOpenReader: (_, _, {resumeAnchor}) async {},
            onShelfChanged: () {},
            onDownloadsChanged: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      SliverPadding chapterSliverPadding() => tester
          .widgetList<SliverPadding>(find.byType(SliverPadding))
          .firstWhere((p) => p.child is SliverFixedExtentList);

      expect((chapterSliverPadding().padding as EdgeInsets).bottom, 96);
      await _tapKey(tester, 'detail-download-mode-button');
      expect((chapterSliverPadding().padding as EdgeInsets).bottom, 144);
    });
  });

  group('0.9.0+10 审查闭环回归契约', () {
    test(
      'LoopbackCoreApi: smartRefresh 与 library.refresh 优先级、请求合并、丢回执重发及终态完整性校验',
      () async {
        const limit = Duration(seconds: 5);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        // 绕过 TestWidgetsFlutterBinding 的全局 400 Mock HttpOverrides，创建真实回环客户端。
        final client = HttpOverrides.runWithHttpOverrides(
          () => HttpClient()..findProxy = (_) => 'DIRECT',
          _RealHttpOverrides(),
        );
        final api = HttpOverrides.runZoned(
          () => LoopbackCoreApi(
            endpoint: CoreEndpoint(
              addr: '127.0.0.1:${server.port}',
              token: 'fixture',
            ),
          ),
          createHttpClient: (_) => client,
        );
        addTearDown(() async {
          api.dispose();
          await server.close(force: true).timeout(limit);
        });

        final posts = <Map<String, Object?>>[];
        var getCount = 0;
        var mode = 'smart';

        Future<void> writeJson(
          HttpRequest req,
          Object body, {
          int status = 200,
        }) async {
          req.response
            ..statusCode = status
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(body));
          await req.response.close();
        }

        server.listen((req) async {
          if (req.uri.path == '/v1/bootstrap') {
            return writeJson(req, {
              'capabilities': ['libraryV2', 'smartShelfV1'],
              'settings': {},
              'sources': [],
              'shelfPreview': [],
              'recent': [],
            });
          }
          if (req.method == 'POST' && req.uri.path == '/v1/library/refresh') {
            final bodyText = await utf8.decoder.bind(req).join().timeout(limit);
            posts.add(jsonDecode(bodyText) as Map<String, Object?>);
            if (mode == 'smart' && posts.length == 1) {
              // 模拟首次 POST 丢回执（截断 JSON）
              req.response.write('{"taskId":');
              await req.response.close();
              return;
            }
            return writeJson(req, {'taskId': 'task-$mode'});
          }
          if (req.method == 'GET' && req.uri.path == '/v1/library/refresh') {
            getCount++;
            if (mode == 'smart') {
              if (getCount == 1) {
                // checked 缺失为 null，skipped 有 1 项：验证 ?? 与 + 运算符优先级修复
                return writeJson(req, {
                  'taskId': 'task-smart',
                  'done': false,
                  'skipped': {'s::b': '尚有未读'},
                });
              }
              if (getCount == 2) {
                // 终态越界键：skipped 含非本轮书键，必须抛 FormatException 且保留原任务重读
                return writeJson(req, {
                  'taskId': 'task-smart',
                  'done': true,
                  'checked': 1,
                  'added': 2,
                  'skipped': {'other::x': '越界'},
                });
              }
              return writeJson(req, {
                'taskId': 'task-smart',
                'done': true,
                'checked': 1,
                'added': 2,
                'skipped': {'s::b': '尚有未读'},
                'autoEnqueued': 2,
              });
            }
            // library.refresh 路径：验证解析 skipped 与 autoEnqueued 并通过终态总数校验
            return writeJson(req, {
              'taskId': 'task-lib',
              'done': true,
              'checked': 1,
              'added': 3,
              'skipped': {'s::b': '冷却期内'},
              'autoEnqueued': 3,
            });
          }
        });

        await api.bootstrap().timeout(limit);

        // 1. 首次 POST 丢回执抛 FormatException；随后乱序并发重试应复用同一 operationId 与首次书键顺序，且只发 1 次新 POST
        await expectLater(
          api.smartShelf!.smartRefresh(['s::b', 's::a']).timeout(limit),
          throwsA(isA<FormatException>()),
        );
        // 第 2 次调用触发 GET #1 (done: false) -> GET #2 (越界 skipped -> FormatException)
        await expectLater(
          api.smartShelf!.smartRefresh(['s::a', 's::b']).timeout(limit),
          throwsA(isA<FormatException>()),
        );
        expect(posts, hasLength(2));
        expect(posts[1]['operationId'], posts[0]['operationId']);
        expect(posts[1]['bookKeys'], ['s::b', 's::a']);

        // 并发同参调用合并同一在途 Future，不再重发 POST，GET #3 返回完整合法终态
        final results = await Future.wait([
          api.smartShelf!.smartRefresh(['s::a', 's::b']),
          api.smartShelf!.smartRefresh(['s::b', 's::a']),
        ]).timeout(limit);
        expect(posts, hasLength(2));
        expect(results.first.checked, 1);
        expect(results.first.added, 2);
        expect(results.first.skipped, {'s::b': '尚有未读'});
        expect(results.first.autoEnqueued, 2);

        // 2. LibraryApi.refresh 同样准确解析 skipped 与 autoEnqueued
        mode = 'lib';
        final libReport = await api.library!
            .refresh(['s::a', 's::b'])
            .timeout(limit);
        expect(libReport.checked, 1);
        expect(libReport.added, 3);
        expect(libReport.skipped, {'s::b': '冷却期内'});
        expect(libReport.autoEnqueued, 3);
      },
    );

    test('SettingsWriter.adoptExternal 严格拦截旧 revision 防止版本回退', () {
      final api = FakeCoreApi();
      final writer = SettingsWriter(
        api,
        const AppSettings(revision: 5, shelfCategories: <String>['默认', '新分类']),
        (_, _) {},
      );
      addTearDown(writer.dispose);

      // 迟到的旧快照（revision 4 < 5）必须被忽略
      writer.adoptExternal(
        const AppSettings(revision: 4, shelfCategories: <String>['默认']),
      );
      expect(writer.value.revision, 5);
      expect(writer.value.shelfCategories, <String>['默认', '新分类']);

      // 新快照（revision 6 >= 5）正常采纳
      writer.adoptExternal(
        const AppSettings(
          revision: 6,
          shelfCategories: <String>['默认', '新分类', '进阶'],
        ),
      );
      expect(writer.value.revision, 6);
      expect(writer.value.shelfCategories, <String>['默认', '新分类', '进阶']);
    });

    testWidgets('enforceLibraryRevision 严格透传乐观锁基线修订，空修订与冲突拒绝绕过现拉并触发刷新提示', (
      tester,
    ) async {
      final api = _SmartTestApi()..expectedWriteRevision = 'rev-server-2';
      await api.saveSettings(
        const AppSettings(
          shelfViewMode: 'list',
          shelfCategories: <String>['默认', '热血'],
        ),
      );
      await api.saveToShelf(
        _makeShelfBook('ManhwaClub', 'lock1', title: '乐观锁作品'),
      );

      final writer = SettingsWriter(api, await api.getSettings(), (_, _) {});
      addTearDown(writer.dispose);

      final revisionNotifier = ValueNotifier<String>('');
      addTearDown(revisionNotifier.dispose);
      final shelfNotifier = ValueNotifier<List<ShelfEntry>>(
        await api.listShelf(),
      );
      addTearDown(shelfNotifier.dispose);
      var refreshCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: Listenable.merge(<Listenable>[
                writer,
                revisionNotifier,
                shelfNotifier,
              ]),
              builder: (context, _) => ShelfTab(
                api: api,
                shelf: shelfNotifier.value,
                history: const <HistoryEntry>[],
                settings: writer.value,
                writer: writer,
                libraryRevision: revisionNotifier.value,
                enforceLibraryRevision: true,
                onRefresh: () async {
                  refreshCalls++;
                  // 模拟刷新拿到服务端最新修订 rev-server-2
                  revisionNotifier.value = 'rev-server-2';
                  shelfNotifier.value = await api.listShelf();
                },
                onOpenDetail: (_) {},
                onQuickRead: (_) {},
                onToggleTheme: () {},
                onGoDiscover: () {},
                onBatchMoveCategory: (_, _) async {},
                onBatchRemove: (_) async {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 初始 libraryRevision 为空：点击快捷新建分类直接抛 LibraryConflict，严禁调用 summary() 绕过，且自动触发 onRefresh
      await _tapKey(tester, 'shelf-quick-add-category');
      await tester.enterText(find.byType(TextField).last, '奇幻');
      await tester.tap(find.text('添加'));
      await tester.pumpAndSettle();

      expect(api.summaryCalls, 0);
      expect(api.recordedWriteRevisions, isEmpty);
      expect(refreshCalls, 1);
      expect(find.text('书架状态已变更，已刷新请重试'), findsOneWidget);
      expect(revisionNotifier.value, 'rev-server-2');

      // 2. 模拟界面持有旧修订 rev-stale-1，打开分类管理面板新建分类：应直接传 rev-stale-1 触发冲突并自动刷新到 rev-server-2
      revisionNotifier.value = 'rev-stale-1';
      await tester.pumpAndSettle();

      await _tapKey(tester, 'shelf-manage-categories');
      await tester.enterText(_k('category-create-input'), '奇幻');
      await _tapKey(tester, 'category-create-submit');

      expect(api.summaryCalls, 0);
      expect(api.recordedWriteRevisions, <String>['rev-stale-1']);
      expect(refreshCalls, 2);
      expect(
        find.descendant(
          of: _k('category-manage-sheet'),
          matching: find.text('书架状态已变更，已刷新请重试'),
        ),
        findsOneWidget,
      );

      // 面板内无需关闭直接重试：已通过 ValueListenable 收到最新 rev-server-2，成功保存
      await _tapKey(tester, 'category-create-submit');
      expect(api.summaryCalls, 0);
      expect(api.recordedWriteRevisions.last, 'rev-server-2');
      expect(_k('category-manage-row-奇幻'), findsOneWidget);
      Navigator.of(tester.element(_k('category-manage-sheet'))).pop();
      await tester.pumpAndSettle();

      // 3. 多选开启自动下载同样透传界面修订 rev-server-2，零 summary() 现拉
      await tester.longPress(_k('shelf-card-ManhwaClub::lock1'));
      await tester.pumpAndSettle();
      await _tapKey(tester, 'shelf-batch-auto-download');
      expect(api.summaryCalls, 0);
      expect(api.recordedWriteRevisions.last, 'rev-server-2');
      expect((await api.listShelf()).single.autoDownload, isTrue);
    });

    testWidgets(
      '更新收件箱：入队未落盘禁伪造已下载、LibraryApi.refresh autoEnqueued 触发下载同步、首帧早退不锁死 ack 且读完/下完自动重拉',
      (tester) async {
        final fixedNow = DateTime(2026, 12, 16, 18, 0);
        final todayMs = DateTime(2026, 12, 16, 12, 0).millisecondsSinceEpoch;
        final api = _SmartTestApi()..queueOnlyOnEnqueue = true;
        await api.saveSettings(const AppSettings());
        await api.saveToShelf(
          _makeShelfBook(
            'ManhwaClub',
            'u1',
            title: '闭环追更书',
            following: true,
            unreadCount: 2,
            newlyAddedCount: 1,
            unviewedAddedCount: 1,
          ),
        );
        api.fakeUpdates.add(
          LibraryUpdate(
            bookKey: 'ManhwaClub::u1',
            chapterKey: 'main:1',
            chapterId: 'ch-1',
            title: '第 1 话 · 新章',
            addedAtMs: todayMs,
            readState: 'unread',
            downloaded: false,
          ),
        );

        // 拦截首次 listUpdatesInbox 使其可控完成，用于验证 ackUpdates 首帧早退防锁死
        final firstInbox =
            Completer<
              ({
                List<LibraryUpdate> items,
                int lastViewedAtMs,
                int unviewedCount,
              })
            >();
        api.inboxOverride = () => firstInbox.future;

        final writer = SettingsWriter(api, await api.getSettings(), (_, _) {});
        addTearDown(writer.dispose);
        final shelfNotifier = ValueNotifier<List<ShelfEntry>>(
          await api.listShelf(),
        );
        addTearDown(shelfNotifier.dispose);
        var downloadsChangedCalls = 0;

        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme(),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: Listenable.merge(<Listenable>[
                  writer,
                  shelfNotifier,
                ]),
                builder: (context, _) => ShelfTab(
                  api: api,
                  shelf: shelfNotifier.value,
                  history: const <HistoryEntry>[],
                  settings: writer.value,
                  loading: false,
                  writer: writer,
                  nowProvider: () => fixedNow,
                  onDownloadsChanged: () => downloadsChangedCalls++,
                  onRefresh: () async {
                    shelfNotifier.value = await api.listShelf();
                  },
                  onOpenDetail: (_) {},
                  onQuickRead: (_) {},
                  onToggleTheme: () {},
                  onGoDiscover: () {},
                  onBatchMoveCategory: (_, _) async {},
                  onBatchRemove: (_) async {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. 切入更新收件箱触发首次加载，在加载完成同帧回调执行前立刻切回「全部书架」
        await tester.tap(_k('shelf-filter-updates'));
        await tester.pump();

        api.inboxOverride = null;
        final realInbox = await api.smartShelf!.listUpdatesInbox();
        firstInbox.complete(realInbox);
        // 仅冲刷 FakeAsync 微任务队列（禁止用 Future.delayed，其依赖 Timer），让 _load() 注册 postFrameCallback 后同帧切离更新页
        while (tester.binding.microtaskCount > 0) {
          await Future<void>.microtask(() {});
        }
        await tester.tap(_k('shelf-filter-all'));
        await tester.pumpAndSettle();

        expect(api.ackCalls, 0, reason: '切离更新页后 postFrameCallback 早退不应发送 ack');

        // 再次切回更新页：因早退未锁死 _ackedThroughMs，本次应正常发送 ackUpdates！
        await _tapKey(tester, 'shelf-filter-updates');
        expect(api.ackCalls, 1);
        expect(api.lastAckSeenThroughMs, todayMs);

        // 2. 普通 LibraryApi.refresh（未启用智能跳过）返回 autoEnqueued > 0 时触发 onDownloadsChanged
        api.customRefreshReport = const RefreshReport(
          checked: 1,
          added: 1,
          autoEnqueued: 2,
        );
        await _tapKey(tester, 'shelf-check-updates');
        expect(downloadsChangedCalls, 1);

        // 3. 批量下载入队瞬间核心尚未落盘（queueOnlyOnEnqueue = true）：严禁伪造「已下载」徽章！
        await _tapKey(tester, 'updates-toggle-select');
        await _tapKey(tester, 'shelf-update-ManhwaClub::u1-main:1');
        await _tapKey(tester, 'updates-batch-download');
        expect(find.text('已入队 1 话下载任务'), findsOneWidget);
        expect(downloadsChangedCalls, 2);
        expect(find.text('已下载'), findsNothing);

        // 4. 模拟后台下载真正落盘且用户读完返回（downloadedChapters 与 unreadCount 变化）：收件箱自动重拉刷新胶囊且不死循环重复 ack
        api.queueOnlyOnEnqueue = false;
        final detail = await api.getDetail('ManhwaClub', 'u1');
        await api.enqueueDownload(
          detail: detail,
          chapters: <ChapterSummary>[detail.chapters.first],
        );
        api.chapterReadStates['ManhwaClub::u1'] = <String, String>{
          'ch-1': 'read',
        };
        await api.saveToShelf(
          _makeShelfBook(
            'ManhwaClub',
            'u1',
            title: '闭环追更书',
            following: true,
            unreadCount: 1,
            newlyAddedCount: 1,
            unviewedAddedCount: 0,
          ),
        );
        shelfNotifier.value = await api.listShelf();
        await tester.pumpAndSettle();

        expect(find.text('已下载'), findsOneWidget);
        expect(find.text('已读'), findsOneWidget);
        expect(api.ackCalls, 1, reason: '状态重拉不得引发 ack 死循环');
      },
    );
  });
}
