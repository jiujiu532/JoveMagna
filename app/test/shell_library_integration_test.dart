import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/main.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _selected = ['ManhwaClub::1', 'MangaRead::1'];

LibrarySnapshot _shelf(
  String revision, {
  bool following = false,
  bool? secondFollowing,
  int? unread,
  String category = '默认',
}) => LibrarySnapshot(revision, [
  for (final source in ['ManhwaClub', 'MangaRead'])
    ShelfEntry.fromJson({
      'bookKey': '$source::1',
      'sourceId': source,
      'bookId': '1',
      'title': '航线',
      'defaultMode': 'paged',
      'category': category,
      'following': source == 'MangaRead'
          ? secondFollowing ?? following
          : following,
      if (source == 'MangaRead') 'unreadCount': unread,
    }),
  // 旧分类既不代表追更，也不能因同源被批量选中。
  ShelfEntry.fromJson({
    'bookKey': 'ManhwaClub::2',
    'sourceId': 'ManhwaClub',
    'bookId': '2',
    'title': '另一部作品',
    'category': '追更中',
  }),
]);

LibrarySnapshot _largeShelf() => LibrarySnapshot('s-large', [
  for (var i = 1; i <= 50; i++)
    ShelfEntry.fromJson({
      'bookKey': 'ManhwaClub::$i',
      'sourceId': 'ManhwaClub',
      'bookId': '$i',
      'title': '航线 $i',
      'addedAtMs': 100 - i,
      'following': i == 1 || i >= 49,
    }),
]);

const _bonus = LibraryUpdate(
  bookKey: 'MangaRead::1',
  chapterKey: 'raw:bonus',
  chapterId: 'raw-51',
  title: '番外',
  addedAtMs: 1700000000000,
);

const _detail = MangaDetail(
  sourceId: 'MangaRead',
  bookId: '1',
  bookKey: 'MangaRead::1',
  title: '航线',
  coverUrl: '',
  defaultMode: ReadingMode.paged,
  inShelf: true,
  catalogRevision: 'catalog-A',
  chapters: [
    ChapterSummary(
      id: 'cn-51',
      index: 0,
      title: '番外',
      editionKey: 'cn',
      chapterKey: 'cn:bonus',
    ),
    ChapterSummary(
      id: 'raw-50',
      index: 0,
      title: '前篇',
      editionKey: 'raw',
      chapterKey: 'raw:50',
    ),
    ChapterSummary(
      id: 'raw-51',
      index: 1,
      title: '番外',
      editionKey: 'raw',
      chapterKey: 'raw:bonus',
    ),
  ],
);

class _Api extends FakeCoreApi implements LibraryApi {
  @override
  LibraryApi get library => this;

  LibrarySnapshot current = _shelf('s-A');
  LibrarySnapshot? afterBatch;
  Future<LibrarySnapshot>? firstSummary;
  bool failSummary = false;
  int summaries = 0;
  final batches =
      <
        ({
          String revision,
          List<String> keys,
          String action,
          String category,
          bool? following,
        })
      >[];
  final checks = <List<String>>[];
  Map<String, String> failures = const {};
  final details = <String>[];
  final marks = <(String, String)>[];
  Completer<void>? markGate;
  Completer<void>? saveGate;
  final saveAttempts = <ReadingAnchor>[];
  int historyReads = 0;
  int localReads = 0;
  List<LibraryUpdate> records = const [];

  @override
  Future<BootstrapData> bootstrap() async => BootstrapData(
    capabilities: const {'libraryV2', 'downloadSummary', 'settingsPatch'},
    sources: await listSources(),
    settings: await getSettings(),
    shelfPreview: current.items.take(48).toList(),
    recent: const [],
    downloads: await downloadSummary(),
  );

  @override
  Future<LibrarySnapshot> summary() async {
    if (++summaries == 1 && firstSummary != null) return firstSummary!;
    if (failSummary) throw const FormatException();
    return current;
  }

  @override
  Future<void> batch(
    String revision,
    List<String> bookKeys, {
    required String action,
    String category = '',
    bool? following,
  }) async {
    batches.add((
      revision: revision,
      keys: List.of(bookKeys),
      action: action,
      category: category,
      following: following,
    ));
    if (revision != current.revision) throw const LibraryConflict();
    // 由用例给出下一次本机摘要，不在替身中重写批量操作的业务逻辑。
    current = afterBatch!;
    afterBatch = null;
  }

  @override
  Future<List<LibraryUpdate>> updates() async => records;

  @override
  Future<RefreshReport> refresh(List<String> bookKeys) async {
    checks.add(List.of(bookKeys));
    return RefreshReport(checked: bookKeys.length, failures: failures);
  }

  @override
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId) async {
    localReads++;
    return _detail;
  }

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async {
    details.add('$sourceId::$bookId');
    return _detail;
  }

  @override
  Future<List<HistoryEntry>> listHistory() {
    historyReads++;
    return super.listHistory();
  }

  @override
  Future<void> saveProgress({
    required ReadingAnchor anchor,
    required String title,
    required String coverUrl,
    String altCoverUrl = '',
  }) async {
    saveAttempts.add(anchor);
    await saveGate?.future;
    await super.saveProgress(
      anchor: anchor,
      title: title,
      coverUrl: coverUrl,
      altCoverUrl: altCoverUrl,
    );
  }

  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  }) async {
    marks.addAll(chapters.map((chapter) => (chapter.chapterKey, mode)));
    await markGate?.future;
  }
}

Finder _key(String key) => find.byKey(Key(key));

Future<void> _open(WidgetTester tester, _Api api) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(JoveComicApp(injectedApi: api));
  final context = tester.element(find.byType(JoveComicApp));
  await tester.runAsync(
    () => precacheImage(MemoryImage(kValidPngBytes), context),
  );
  await tester.pumpAndSettle();
  expect(_key('shelf-card-${_selected.first}').hitTestable(), findsOneWidget);
}

Future<void> _tap(WidgetTester tester, String key) async {
  final target = _key(key).hitTestable();
  expect(target, findsOneWidget, reason: key);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<_Api> _openReader(WidgetTester tester, {bool fromDetail = true}) async {
  final api = _Api()
    ..current = _shelf('s-A', following: true)
    ..records = const [_bonus];
  await _open(tester, api);
  if (fromDetail) {
    await _tap(tester, 'shelf-filter-updates');
    await _tap(tester, 'shelf-update-MangaRead::1-raw:bonus');
  } else {
    await _tap(tester, 'shelf-resume-MangaRead::1');
  }
  await tester.pump(const Duration(milliseconds: 500));
  expect(api.savedAnchorsLog.last.imageIndex, 0);
  return api;
}

Future<void> _turnPage(WidgetTester tester, int index) async {
  tester.widget<PageView>(find.byType(PageView)).controller!.jumpToPage(index);
  await tester.pump();
  await tester.pump();
}

Future<void> _selectPair(WidgetTester tester) async {
  await tester.longPress(_key('shelf-card-${_selected.first}'));
  await tester.pumpAndSettle();
  await _tap(tester, 'shelf-card-${_selected.last}');
  expect(find.text('已选 2 本'), findsOneWidget);
}

void main() {
  testWidgets('只看详情返回同步未读角标，不查更新、读历史或重拉在线目录', (tester) async {
    final api = _Api()..current = _shelf('s-A', following: true, unread: 1);
    await _open(tester, api);
    expect(find.text('未读 1 话'), findsOneWidget);
    final before = (api.summaries, api.historyReads);
    api.current = _shelf('s-A', following: true, unread: 2);
    await _tap(tester, 'shelf-card-MangaRead::1');
    await _tap(tester, 'detail-back-button');
    expect(find.text('未读 2 话'), findsOneWidget);
    expect((api.summaries, api.historyReads), (before.$1 + 1, before.$2));
    expect(api.details, [_bonus.bookKey]);
    expect(api.checks, isEmpty);
    expect(api.marks, isEmpty);
  });

  testWidgets('追更保存成功后摘要失败，不能拿旧集合检查或重复提交', (tester) async {
    final api = _Api()
      ..current = _shelf('s-A', following: true, secondFollowing: false);
    await _open(tester, api);
    await _selectPair(tester);
    api.afterBatch = _shelf('s-B', following: true);
    api.failSummary = true;
    await _tap(tester, 'shelf-batch-follow');
    expect(api.batches, hasLength(1));
    await _tap(tester, 'shelf-filter-updates');
    expect(_key('shelf-check-updates'), findsNothing);
    api.failSummary = false;
    await _tap(tester, 'shelf-reload-summary');
    expect(api.checks, isEmpty);
    expect(find.text('已追更 2 本'), findsOneWidget);
    await _tap(tester, 'shelf-check-updates');
    expect(api.checks.single, unorderedEquals(_selected));
    expect(api.batches, hasLength(1));
  });

  testWidgets('主壳冷开、切栏、移动分类和开关追更不自动检查，每次只提交一批并沿用新修订', (tester) async {
    final api = _Api()..current = _shelf('s-A', following: true);
    await _open(tester, api);
    expect(api.checks, isEmpty);
    await _tap(tester, 'nav-tab-discover');
    expect(_key('discover-search-input').hitTestable(), findsOneWidget);
    await _tap(tester, 'nav-tab-downloads');
    expect(_key('downloads-clear-cache').hitTestable(), findsOneWidget);
    await _tap(tester, 'nav-tab-shelf');

    await _selectPair(tester);
    await _tap(tester, 'shelf-batch-move');
    api.afterBatch = _shelf('s-K', following: true, category: '已完结');
    await tester.tap(find.text('已完结').hitTestable());
    await tester.pumpAndSettle();
    for (final key in _selected) {
      expect(_key('shelf-following-$key'), findsOneWidget);
    }

    await _selectPair(tester);
    api.afterBatch = _shelf('s-M', category: '已完结');
    await _tap(tester, 'shelf-batch-unfollow');
    for (final key in _selected) {
      expect(_key('shelf-following-$key'), findsNothing);
    }
    await _selectPair(tester);
    api.afterBatch = _shelf('s-X', following: true, category: '已完结');
    await _tap(tester, 'shelf-batch-follow');
    await _tap(tester, 'shelf-filter-updates');
    expect(find.text('已追更 2 本'), findsOneWidget);
    expect(api.checks, isEmpty);
    expect(
      api.batches.map((b) => (b.revision, b.action, b.category, b.following)),
      [
        ('s-A', 'move', '已完结', null),
        ('s-K', 'follow', '', false),
        ('s-M', 'follow', '', true),
      ],
    );
    for (final batch in api.batches) {
      expect(batch.keys, unorderedEquals(_selected));
    }
  });

  testWidgets('启动预览没有修订时拒绝写入，迟到的首份摘要不能覆盖已核对的修订', (tester) async {
    final delayed = Completer<LibrarySnapshot>();
    final api = _Api()..firstSummary = delayed.future;
    await _open(tester, api);
    await _selectPair(tester);
    await _tap(tester, 'shelf-batch-follow');
    expect(api.batches, isEmpty);
    expect(find.textContaining('书架已变更'), findsOneWidget);
    expect(find.text('已选 2 本'), findsOneWidget);
    delayed.complete(_shelf('stale'));
    await tester.pumpAndSettle();
    api.afterBatch = _shelf('s-B', following: true);
    await _tap(tester, 'shelf-batch-follow');
    expect(api.batches.single.revision, 's-A');
    expect(api.batches.single.keys, unorderedEquals(_selected));
    expect(find.text('已选 2 本'), findsNothing);
  });

  testWidgets('冷开 48 本预览不提交检查，完整书架含第 49、50 本，手动重试只查失败项', (tester) async {
    final delayed = Completer<LibrarySnapshot>();
    final api = _Api()
      ..current = _largeShelf()
      ..firstSummary = delayed.future;
    await _open(tester, api);
    await _tap(tester, 'shelf-filter-updates');
    await _tap(tester, 'shelf-check-updates');
    expect(api.checks, isEmpty);
    expect(api.summaries, 1);
    delayed.complete(api.current);
    await tester.pumpAndSettle();
    expect(find.text('已追更 3 本'), findsOneWidget);
    expect(api.checks, isEmpty);
    api.failures = const {'ManhwaClub::49': '连接超时'};
    await _tap(tester, 'shelf-check-updates');
    expect(api.checks.single, [
      'ManhwaClub::1',
      'ManhwaClub::49',
      'ManhwaClub::50',
    ]);
    api.failures = const {};
    await _tap(tester, 'shelf-retry-ManhwaClub');
    expect(api.checks, hasLength(2));
    expect(api.checks.last, ['ManhwaClub::49']);
  });

  testWidgets('完整摘要失败后保留预览，更新页重试只补本机书架，不自动检查', (tester) async {
    final delayed = Completer<LibrarySnapshot>();
    final api = _Api()
      ..current = _largeShelf()
      ..firstSummary = delayed.future;
    await _open(tester, api);
    delayed.completeError(const FormatException());
    await tester.pumpAndSettle();
    expect(_key('shelf-card-ManhwaClub::1').hitTestable(), findsOneWidget);
    await _tap(tester, 'shelf-filter-updates');
    await _tap(tester, 'shelf-reload-summary');
    expect(api.summaries, 2);
    expect(api.checks, isEmpty);
    expect(find.text('已追更 3 本'), findsOneWidget);
    await _tap(tester, 'shelf-check-updates');
    expect(api.checks.single, [
      'ManhwaClub::1',
      'ManhwaClub::49',
      'ManhwaClub::50',
    ]);
  });

  testWidgets('我的页面切换来源后，保活的更新页按最新开关检查，不沿用旧偏好快照', (tester) async {
    final api = _Api()..current = _shelf('s-A', following: true);
    await api.setSourceEnabled('MangaRead', false);
    await _open(tester, api);
    await _tap(tester, 'shelf-filter-updates');
    expect(find.text('已跳过 1 本，来源已停用。'), findsOneWidget);
    await _tap(tester, 'nav-tab-profile');
    await _tap(tester, 'source-switch-MangaRead');
    await _tap(tester, 'source-switch-ManhwaClub');
    await _tap(tester, 'nav-tab-shelf');
    expect(api.checks, isEmpty);
    await _tap(tester, 'shelf-check-updates');
    expect(api.checks.single, ['MangaRead::1']);
    await _tap(tester, 'nav-tab-profile');
    await _tap(tester, 'source-switch-ManhwaClub');
    await _tap(tester, 'nav-tab-shelf');
    expect(find.textContaining('来源已停用'), findsNothing);
    expect(api.checks, hasLength(1));
    await _tap(tester, 'shelf-check-updates');
    expect(api.checks, hasLength(2));
    expect(api.checks.last, unorderedEquals(_selected));
  });

  testWidgets('阅读器下载按当前章节双键提交一次命令，不降级或重查线上目录', (tester) async {
    final api = _Api()
      ..current = _shelf('s-A', following: true)
      ..records = const [_bonus];
    await _open(tester, api);
    await _tap(tester, 'shelf-filter-updates');
    await _tap(tester, 'shelf-update-MangaRead::1-raw:bonus');
    final before = api.localReads;
    await _tap(tester, 'reader-download-chapter');
    expect(api.marks.where((m) => m.$2 == 'download'), [
      ('raw:bonus', 'download'),
    ]);
    expect(api.localReads, before + 1);
    expect(api.details, [_bonus.bookKey]);
    await _tap(tester, 'reader-back-button');
  });

  testWidgets('返回后等前一笔和最终位置依次写完，成功才刷新本机目录、书架与历史', (tester) async {
    final api = await _openReader(tester);
    final before = (api.localReads, api.summaries, api.historyReads);
    final first = api.saveGate = Completer<void>();
    await _turnPage(tester, 1);
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.saveAttempts.last.imageIndex, 1);
    final last = api.saveGate = Completer<void>();
    await _turnPage(tester, 2);
    await _tap(tester, 'reader-back-button');
    expect(_key('detail-chapter-raw-51'), findsOneWidget);
    expect(api.saveAttempts.last.imageIndex, 1);
    expect(api.savedAnchorsLog.last.imageIndex, 0);
    expect((api.localReads, api.summaries, api.historyReads), before);
    first.complete();
    await tester.pumpAndSettle();
    expect(api.saveAttempts.last.imageIndex, 2);
    expect(api.savedAnchorsLog.last.imageIndex, 1);
    expect((api.localReads, api.summaries, api.historyReads), before);
    last.complete();
    await tester.pumpAndSettle();
    expect(api.savedAnchorsLog.last.imageIndex, 2);
    expect(
      (api.localReads, api.summaries, api.historyReads),
      (before.$1 + 1, before.$2 + 1, before.$3 + 1),
    );
    expect(find.textContaining('未能保存阅读位置'), findsNothing);
  });

  for (final fromDetail in [true, false]) {
    testWidgets('返回${fromDetail ? '详情' : '书架'}后最终位置写入失败：只提示一次，保留旧锚点', (
      tester,
    ) async {
      final api = await _openReader(tester, fromDetail: fromDetail);
      final before = (api.localReads, api.summaries, api.historyReads);
      final saved = api.savedAnchorsLog.last;
      final gate = api.saveGate = Completer<void>();
      await _turnPage(tester, 1);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_key('reader-back-button'), findsNothing);
      expect(
        _key(fromDetail ? 'detail-back-button' : 'shelf-card-MangaRead::1'),
        findsOneWidget,
      );
      expect(api.saveAttempts.last.imageIndex, 1);
      expect((api.localReads, api.summaries, api.historyReads), before);
      final notice = find.textContaining('未能保存阅读位置');
      expect(notice, findsNothing);
      gate.completeError(StateError('internal failure'));
      await tester.pumpAndSettle();
      expect(notice, findsOneWidget);
      expect(ModalRoute.of(tester.element(notice))?.isCurrent, isTrue);
      expect(find.textContaining('internal failure'), findsNothing);
      expect(find.textContaining('暂时无法打开本话'), findsNothing);
      expect(api.details, [_bonus.bookKey]);
      expect(api.localReads, before.$1 + (fromDetail ? 1 : 0));
      expect(api.historyReads, before.$3 + 1);
      expect(api.savedAnchorsLog.last, same(saved));
      expect((await api.listHistory()).single.anchor, same(saved));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(notice, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('系统返回不阻塞转场，等待已发读标写完才刷新本机目录与书架', (tester) async {
    final gate = Completer<void>();
    final api = _Api()
      ..current = _shelf('s-A', following: true)
      ..records = const [_bonus]
      ..markGate = gate;
    await _open(tester, api);
    await _tap(tester, 'shelf-filter-updates');
    await _tap(tester, 'shelf-update-MangaRead::1-raw:bonus');
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.marks, [('raw:bonus', 'autoProgress')]);
    final before = (api.localReads, api.summaries);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_key('reader-back-button'), findsNothing);
    expect((api.localReads, api.summaries), before);
    gate.complete();
    await tester.pumpAndSettle();
    expect(api.localReads, before.$1 + 1);
    expect(api.summaries, greaterThan(before.$2));
    expect(api.details, [_bonus.bookKey]);
    expect(
      api.savedAnchorsLog.map((a) => (a.editionKey, a.chapterKey)).toSet(),
      {('raw', 'raw:bonus')},
    );
  });

  testWidgets('更新记录经详情进入正确来源和版本的非首话，返回仍在更新页且不重新检查', (tester) async {
    final api = _Api()
      ..current = _shelf('s-A', following: true)
      ..records = const [_bonus];
    await _open(tester, api);
    await _tap(tester, 'shelf-filter-updates');
    expect(api.details, isEmpty);
    expect(api.marks, isEmpty);
    expect(api.savedAnchorsLog, isEmpty);
    const row = 'shelf-update-MangaRead::1-raw:bonus';
    await _tap(tester, row);
    await tester.pump(const Duration(milliseconds: 500));
    expect(_key('reader-paged-canvas-rtl'), findsOneWidget);
    expect(api.marks, [('raw:bonus', 'autoProgress')]);
    await _tap(tester, 'reader-back-button');
    expect(_key('detail-chapter-raw-51'), findsOneWidget);
    await _tap(tester, 'detail-back-button');
    expect(_key(row).hitTestable(), findsOneWidget);
    expect(api.details, [_bonus.bookKey]);
    expect(api.savedAnchorsLog.map((a) => (a.bookKey, a.chapterId)).toSet(), {
      (_bonus.bookKey, _bonus.chapterId),
    });
    expect(api.checks, isEmpty);
  });
}
