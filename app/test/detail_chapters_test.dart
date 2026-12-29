import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/detail_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _book = FakeCoreApi.sampleStripBook;

ChapterSummary _chapter(
  int n, {
  String edition = 'main',
  String state = 'unread',
  bool marked = false,
  bool downloaded = false,
  bool missing = false,
}) => ChapterSummary(
  id: '$edition-$n',
  chapterKey: '$edition:$n',
  editionKey: edition,
  index: n - 1,
  title: '第 $n 话 · $edition',
  readState: state,
  bookmarked: marked,
  downloaded: downloaded,
  offlinePages: downloaded ? 3 : 0,
  missing: missing,
);

ReadingAnchor _anchor(int n, {bool legacy = false}) => ReadingAnchor(
  bookKey: _book.bookKey,
  editionKey: legacy ? '' : 'main',
  chapterKey: legacy ? '' : 'main:$n',
  bookId: _book.bookId,
  sourceId: _book.sourceId,
  chapterId: 'main-$n',
  chapterTitle: '第 $n 话',
  imageId: 'image',
  imageIndex: 0,
  totalInChapter: 1,
  relativeOffset: .62,
  readingMode: _book.defaultMode,
  direction: ReadingDirection.vertical,
  updatedAtMs: 1,
);

MangaDetail _detail(
  List<ChapterSummary> chapters, {
  MangaSummary book = _book,
  ReadingAnchor? anchor,
  String revision = 'catalog-1',
  int state = 1,
  List<String> tags = const [],
  List<String> categories = const [],
}) => MangaDetail(
  sourceId: book.sourceId,
  bookId: book.bookId,
  bookKey: book.bookKey,
  title: book.title,
  coverUrl: '',
  defaultMode: book.defaultMode,
  catalogRevision: revision,
  stateRevision: state,
  chapters: chapters,
  anchor: anchor,
  tags: tags,
  categories: categories,
);

typedef _Command = ({
  String mode,
  String revision,
  List<String> keys,
  String before,
  Set<String> filters,
  bool all,
});

class _Library extends Fake implements LibraryApi {
  _Library(this.cached);
  MangaDetail? cached;
  int reads = 0;
  final commands = <_Command>[];
  bool conflict = false;

  @override
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId) async {
    reads++;
    return cached;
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
    commands.add((
      mode: mode,
      revision: detail.catalogRevision,
      keys: chapters.map((c) => c.chapterKey).toList(),
      before: beforeKey,
      filters: filters,
      all: allMatching,
    ));
    if (conflict) throw const LibraryConflict();
  }
}

class _Api extends FakeCoreApi {
  _Api(MangaDetail detail) : library = _Library(detail);
  @override
  final _Library library;
  Completer<MangaDetail>? pending;
  int requests = 0;
  int readsBeforeRefresh = 0;
  final downloaded = <String>[];

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async {
    requests++;
    readsBeforeRefresh = library.reads;
    return pending?.future ?? Future.value(library.cached!);
  }

  @override
  Future<List<DownloadTask>> enqueueDownload({
    required MangaDetail detail,
    required List<ChapterSummary> chapters,
  }) async {
    downloaded.addAll(chapters.map((c) => c.chapterKey));
    return [];
  }
}

class _Legacy extends FakeCoreApi {
  final release = Completer<void>();
  final ids = <String>[];

  @override
  Future<List<DownloadTask>> enqueueDownload({
    required MangaDetail detail,
    required List<ChapterSummary> chapters,
  }) async {
    ids.addAll(chapters.map((c) => c.id));
    await release.future;
    return [];
  }
}

class _Log {
  final opened = <String>[];
  final resumes = <ReadingAnchor?>[];
  final editions = <Set<String>>[];
  final ranges = <List<String>>[];
  final searches = <String>[];
  int libraryChanges = 0;
  int downloads = 0;
}

Future<_Log> _open(
  WidgetTester tester,
  CoreApi api, {
  MangaSummary book = _book,
  String? initial,
  Size size = const Size(390, 844),
  double scale = 1,
  bool jm = false,
  bool reduced = false,
  bool amoled = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final log = _Log();
  await tester.pumpWidget(
    MaterialApp(
      theme: buildJoveTheme(
        brightness: amoled ? Brightness.dark : Brightness.light,
        amoled: amoled,
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(scale),
          disableAnimations: reduced,
        ),
        child: child!,
      ),
      home: DetailPage(
        api: api,
        summary: book,
        initialChapterKey: initial,
        onOpenReader: (detail, chapter, {resumeAnchor}) async {
          log.opened.add(chapter.id);
          log.ranges.add(detail.chapters.map((c) => c.id).toList());
          log.editions.add(detail.chapters.map((c) => c.editionKey).toSet());
          log.resumes.add(resumeAnchor);
        },
        onShelfChanged: () => log.libraryChanges++,
        onDownloadsChanged: () => log.downloads++,
        onTagSearch: (tag) => log.searches.add('query:$tag'),
        onJMTagSearch: jm ? (tag) => log.searches.add('jm:$tag') : null,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return log;
}

Finder _key(String name) => find.byKey(Key('detail-$name'));

Future<void> _tap(WidgetTester tester, String name) async {
  final target = _key(name);
  expect(target.hitTestable(), findsOneWidget, reason: name);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _select(WidgetTester tester, int n) async {
  final target = _key('chapter-main-$n');
  expect(target.hitTestable(), findsOneWidget);
  await tester.longPress(target);
  await tester.pumpAndSettle();
}

Future<void> _action(WidgetTester tester, String mode) async {
  await _tap(tester, 'mark-menu');
  await _tap(tester, 'action-$mode');
}

void main() {
  test('旧位置区分后置译名，同址换版不能认领原位置', () {
    for (final (a, b) in [
      ('[汉化组：甲]', '[汉化组：乙]'),
      ('[译本A]', '[译本B]'),
      ('【翻譯組: 01】', '【翻譯組: 02】'),
    ]) {
      final anchor = ReadingAnchor.fromJson({
        ..._anchor(1, legacy: true).toJson(),
        'chapterTitle': '第1话 $a',
      });
      final original = ChapterSummary(id: 'main-1', index: 0, title: '第2话 $a');
      final other = ChapterSummary(id: 'main-1', index: 0, title: '第1话 $b');
      expect(anchor.resolveChapter(_detail([other])), isNull, reason: b);
      expect(anchor.resolveChapter(_detail([original, other])), same(original));
    }
  });

  test('旧位置保留数字译组，不把相邻话号拼进版本名', () {
    final anchor = ReadingAnchor.fromJson({
      ..._anchor(1, legacy: true).toJson(),
      'chapterTitle': '第1话 [01汉化组]',
    });
    ChapterSummary translated(String title) =>
        ChapterSummary(id: 'main-1', index: 0, title: title);
    final original = translated('第2话01汉化组');
    final other = translated('第1话 [02汉化组]');
    expect(anchor.resolveChapter(_detail([other])), isNull);
    expect(anchor.resolveChapter(_detail([original, other])), same(original));
  });

  test('同网址同标题：新锚点按双键，旧锚点拒绝歧义、版本变化和不可读书签', () {
    final current = _chapter(1);
    const old = ChapterSummary(
      id: 'main-1',
      index: 0,
      title: '第 1 话 · main',
      editionKey: 'prior',
      chapterKey: 'prior:1',
      missing: true,
      downloaded: true,
    );
    final detail = _detail([current, old]);
    final legacy = _anchor(1, legacy: true);
    ReadingAnchor anchor(Map<String, Object?> fields) =>
        ReadingAnchor.fromJson({...legacy.toJson(), ...fields});
    expect(legacy.resolveChapter(detail), isNull);
    expect(legacy.resolveChapter(_detail([current])), isNull);
    expect(
      legacy.resolveChapter(_detail([_chapter(1, downloaded: true)])),
      isNull,
    );
    final keyed = anchor({
      'editionKey': old.editionKey,
      'chapterKey': old.chapterKey,
    });
    expect(
      ReadingAnchor.fromJson(keyed.toJson()).resolveChapter(detail),
      same(old),
    );
    expect(keyed.resolveChapter(_detail([current])), isNull);
    expect(
      anchor({'editionKey': current.editionKey}).resolveChapter(detail),
      isNull,
    );
    expect(
      anchor({'chapterTitle': '第 1 话 Raw'}).resolveChapter(_detail([current])),
      isNull,
    );
    expect(
      anchor({'chapterTitle': '第 1 话 [甲汉化组]'})
          .resolveChapter(_detail([current])),
      isNull,
    );
    const unkeyed = ChapterSummary(id: 'main-1', index: 0, title: '第 1 话');
    const missing = ChapterSummary(
      id: 'main-1',
      index: 0,
      title: '第 1 话',
      bookmarked: true,
      missing: true,
    );
    expect(legacy.resolveChapter(_detail([missing, current])), isNull);
    expect(legacy.resolveChapter(_detail([missing, unkeyed])), same(unkeyed));
    expect(legacy.resolveChapter(_detail([unkeyed, unkeyed])), isNull);
  });

  test('损坏读标经分页合并后仍未知，不伪装成未读', () {
    final detail = MangaDetail.fromJson({
      'marksUnavailable': true,
      'chapters': [_chapter(1).toJson()],
    });
    final combined = detail.copyWith(chapters: [...detail.chapters]);
    expect(combined.marksUnavailable, isTrue);
    expect(combined.chapters.single.readState, isEmpty);
  });
  testWidgets('快照先显示，读完只补本地状态，不让迟到的详情覆盖锚点', (tester) async {
    final old = _detail([_chapter(1), _chapter(2)], anchor: _anchor(1));
    final api = _Api(old)..pending = Completer();
    final log = await _open(tester, api);
    expect(api.readsBeforeRefresh, 1);
    expect(find.textContaining('刷新中'), findsOneWidget);
    api.library.cached = _detail(
      [_chapter(1), _chapter(2, state: 'inProgress', marked: true)],
      anchor: _anchor(2),
      state: 2,
    );
    await _tap(tester, 'chapter-main-2');
    expect(log.opened, ['main-2']);
    expect(log.resumes, [null]);
    expect(log.libraryChanges, 1);
    api.pending!.complete(old);
    await tester.pumpAndSettle();
    expect(find.text('读至 第 2 话'), findsOneWidget);
    expect(find.text('上次阅读 · 在读'), findsOneWidget);
    expect(find.byIcon(Icons.bookmark_rounded), findsOneWidget);
    expect((api.requests, api.library.reads), (1, 2));
    await _tap(tester, 'read-button');
    expect(log.resumes.last?.relativeOffset, .62);
    expect(api.requests, 1);
  });

  testWidgets('刷新失败保留本地离线话；缺失的原章节不回退首话', (tester) async {
    final api = _Api(
      _detail([
        _chapter(1, downloaded: true),
        _chapter(2, missing: true),
      ], anchor: _anchor(2)),
    )..pending = Completer();
    final log = await _open(tester, api);
    api.pending!.completeError(StateError('private error'));
    await tester.pumpAndSettle();
    expect(find.text('刷新失败，已保留本机目录'), findsOneWidget);
    expect(find.textContaining('private error'), findsNothing);
    await _tap(tester, 'read-button');
    await _tap(tester, 'chapter-main-2');
    expect(log.opened, isEmpty);
    await _tap(tester, 'chapter-main-1');
    expect(log.opened, ['main-1']);
    expect(log.resumes, [null]);
    expect(api.requests, 1);
  });

  testWidgets('阅读返回补本机失败，再点重试仍只读本机，不查在线详情', (tester) async {
    final api = _Api(_detail([_chapter(1)]));
    await _open(tester, api);
    api.library.cached = null;
    await _tap(tester, 'read-button');
    expect(find.text('本机状态未能刷新，请重试'), findsOneWidget);
    api.library.cached = _detail([
      _chapter(1, state: 'read'),
    ], anchor: _anchor(1));
    await _tap(tester, 'retry');
    expect(find.text('上次阅读 · 已读'), findsOneWidget);
    expect(_key('retry'), findsNothing);
    expect((api.requests, api.library.reads), (1, 3));
  });

  testWidgets('更新按稳定键精确打开，阅读器不混入另一译本，返回不二次跳转', (tester) async {
    final api = _Api(_detail([_chapter(1)], anchor: _anchor(1)))
      ..pending = Completer();
    final log = await _open(tester, api, initial: 'raw:1');
    expect(log.opened, isEmpty);
    final fresh = _detail([
      _chapter(1),
      _chapter(1, edition: 'raw'),
      _chapter(2, edition: 'raw', missing: true, marked: true),
      _chapter(3, edition: 'raw', missing: true, downloaded: true),
    ], anchor: _anchor(1));
    api.library.cached = fresh;
    api.pending!.complete(fresh);
    await tester.pumpAndSettle();
    expect(log.opened, ['raw-1']);
    expect(log.resumes, [null]);
    expect(log.editions.single, {'raw'});
    expect(log.ranges.single, ['raw-1', 'raw-3']);
    expect(_key('chapter-raw-1'), findsOneWidget);
    expect(api.requests, 1);
  });

  testWidgets('更新键无匹配，不按标题或页序猜位置，可手动重选', (tester) async {
    final api = _Api(_detail([_chapter(1), _chapter(2)]));
    final log = await _open(tester, api, initial: 'older:1');
    expect(find.text('更新中的章节不可用，请从目录重新选章'), findsOneWidget);
    await _tap(tester, 'read-button');
    expect(log.opened, isEmpty);
    await _tap(tester, 'chapter-main-2');
    expect(log.opened, ['main-2']);
  });

  for (final descending in [false, true]) {
    testWidgets('${descending ? '倒序' : '正序'}定位第 50 话，标记此前只提交同版 1–49 话', (
      tester,
    ) async {
      final api = _Api(
        _detail([
          for (var i = 1; i <= 50; i++) ...[
            _chapter(i),
            _chapter(i, edition: 'raw'),
          ],
        ], anchor: _anchor(50)),
      );
      final log = await _open(tester, api, reduced: descending);
      if (descending) await _tap(tester, 'order');
      await _tap(tester, 'locate');
      await _select(tester, 50);
      await _action(tester, 'before');
      expect(find.textContaining('之前的 49 话'), findsOneWidget);
      expect(api.library.commands, isEmpty);
      await _tap(tester, 'confirm');
      final command = api.library.commands.single;
      expect(command.mode, 'read');
      expect(command.before, 'main:50');
      expect(command.keys, [for (var i = 1; i < 50; i++) 'main:$i']);
      expect(command.filters, isEmpty);
      expect(command.all, isFalse);
      expect(log.opened, isEmpty);
      expect(log.libraryChanges, 1);
    });
  }

  testWidgets('跨页全选只取同版本三个筛选条件的交集，单击切勾选不打开正文', (tester) async {
    final api = _Api(
      _detail([
        for (var i = 1; i <= 300; i++)
          _chapter(
            i,
            marked: i != 4,
            downloaded: i != 5,
            state: i == 1 || i == 4 || i == 5 || i == 300
                ? 'unread'
                : i == 2
                ? 'inProgress'
                : 'read',
          ),
        _chapter(1, edition: 'raw', marked: true, downloaded: true),
      ]),
    );
    final log = await _open(tester, api);
    for (final filter in ['unread', 'bookmarked', 'downloaded']) {
      await _tap(tester, 'filter-$filter');
    }
    expect(find.text('筛选出 2 话'), findsOneWidget);
    await _select(tester, 1);
    await _tap(tester, 'chapter-main-1');
    expect(_key('read-button'), findsNothing);
    await _tap(tester, 'select-all');
    await _action(tester, 'unbookmark');
    await _tap(tester, 'confirm');
    final command = api.library.commands.single;
    expect(command.keys, ['main:1', 'main:300']);
    expect(command.mode, 'unbookmark');
    expect(command.all, isTrue);
    expect(command.filters, {'unread', 'bookmarked', 'downloaded'});
    expect(log.opened, isEmpty);
  });

  testWidgets('确认期间同数量的命中集被替换，原确认作废，不能误写新命中项', (tester) async {
    final api = _Api(_detail([_chapter(1, downloaded: true), _chapter(2)]))
      ..pending = Completer();
    await _open(tester, api);
    await _tap(tester, 'filter-downloaded');
    await _select(tester, 1);
    await _tap(tester, 'select-all');
    await _tap(tester, 'select-all');
    await _action(tester, 'read');
    api.pending!.complete(
      _detail([_chapter(1), _chapter(2, downloaded: true)]),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'confirm');
    expect(api.library.commands, isEmpty);
    expect(find.textContaining('请重新选择并确认'), findsOneWidget);
    expect(_key('chapter-main-1'), findsNothing);
    expect(_key('chapter-main-2'), findsOneWidget);
  });

  testWidgets('下载校验冲突不入队，按新快照再次确认才校验并提交', (tester) async {
    final api = _Api(_detail([_chapter(1), _chapter(2)]));
    final log = await _open(tester, api);
    await _select(tester, 2);
    await _tap(tester, 'enqueue-download');
    api.library
      ..conflict = true
      ..cached = _detail([
        _chapter(1),
        _chapter(3),
        _chapter(2),
      ], revision: 'catalog-2');
    await _tap(tester, 'confirm');
    expect(api.downloaded, isEmpty);
    expect(log.downloads, 0);
    expect(api.library.commands.single.mode, 'download');
    expect(api.library.commands.single.revision, 'catalog-1');
    expect(find.textContaining('请重新选择并确认'), findsOneWidget);
    api.library.conflict = false;
    await _select(tester, 3);
    await _tap(tester, 'enqueue-download');
    await _tap(tester, 'confirm');
    expect(api.library.commands.last.revision, 'catalog-2');
    expect(api.library.commands.last.mode, 'download');
    expect(api.library.commands.last.keys, ['main:3']);
    expect(api.downloaded, isEmpty, reason: '新版不再另发一次无修订的下载请求');
    expect(log.downloads, 1);
    expect(api.requests, 1);
  });

  testWidgets('手动未读与书签独立写入，回读并重开仍保留续读锚点', (tester) async {
    final anchor = _anchor(1);
    final api = _Api(_detail([_chapter(1, state: 'read')], anchor: anchor));
    await _open(tester, api);
    await _select(tester, 1);
    await _action(tester, 'unread');
    api.library.cached = _detail([_chapter(1)], anchor: anchor, state: 2);
    await _tap(tester, 'confirm');
    expect(find.text('上次阅读 · 未读'), findsOneWidget);
    await _select(tester, 1);
    await _action(tester, 'bookmark');
    api.library.cached = _detail(
      [_chapter(1, marked: true)],
      anchor: anchor,
      state: 3,
    );
    await _tap(tester, 'confirm');
    expect(api.library.commands.map((c) => c.mode), ['unread', 'bookmark']);
    expect(api.requests, 1);
    expect(api.savedAnchorsLog, isEmpty);
    await tester.pumpWidget(const SizedBox());
    final log = await _open(tester, api);
    expect(find.byIcon(Icons.bookmark_rounded), findsOneWidget);
    await _tap(tester, 'read-button');
    expect(log.resumes.single, same(anchor));
  });

  testWidgets('切换版本取消原选区，继续阅读不误入另一版本，全选只标记当前版本', (tester) async {
    final api = _Api(
      _detail([_chapter(1), _chapter(1, edition: 'raw')], anchor: _anchor(1)),
    );
    final log = await _open(tester, api);
    await _select(tester, 1);
    await _tap(tester, 'edition');
    await tester.tap(find.text('版本 2 · 第 1 话 · raw').last);
    await tester.pumpAndSettle();
    expect(_key('mark-menu'), findsNothing);
    expect(_key('chapter-main-1'), findsNothing);
    expect(_key('chapter-raw-1'), findsOneWidget);
    await _tap(tester, 'read-button');
    expect(log.opened, isEmpty);
    await _tap(tester, 'download-mode-button');
    await _tap(tester, 'select-all');
    await _action(tester, 'read');
    await _tap(tester, 'confirm');
    expect(api.library.commands.single.keys, ['raw:1']);
    expect(api.library.commands.single.all, isTrue);
  });

  testWidgets('手动选章后才返回的更新目标不能抢导航', (tester) async {
    final api = _Api(_detail([_chapter(1)]))..pending = Completer();
    final log = await _open(tester, api, initial: 'main:2');
    await _select(tester, 1);
    api.pending!.complete(
      _detail([_chapter(1), _chapter(2)], revision: 'catalog-2'),
    );
    await tester.pumpAndSettle();
    expect(log.opened, isEmpty);
    expect(api.library.commands, isEmpty);
  });

  testWidgets('无有效目录修订时保留可读目录，不伪造读标或回退未校验下载', (tester) async {
    final api = _Api(_detail([_chapter(1)], revision: ''));
    final log = await _open(tester, api);
    expect(_key('download-mode-button'), findsNothing);
    expect(_key('download-main-1'), findsNothing);
    expect(_key('filter-unread'), findsNothing);
    await _tap(tester, 'chapter-main-1');
    expect(log.opened, ['main-1']);
    expect(api.library.commands, isEmpty);
  });

  testWidgets('旧内核保留下载入口和原测试键，销毁后成功回包仍通知主壳一次', (tester) async {
    final api = _Legacy();
    final log = await _open(tester, api, size: const Size(800, 600));
    await _tap(tester, 'shelf-button');
    await _tap(tester, 'download-mode-button');
    expect(_key('mark-menu'), findsNothing);
    await _tap(tester, 'chapter-ch-1');
    await _tap(tester, 'enqueue-download');
    expect(api.ids, ['ch-1']);
    await tester.pumpWidget(const SizedBox());
    api.release.complete();
    await tester.pumpAndSettle();
    expect(log.downloads, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('JM 标签独立浏览，分类和不支持结构化标签的旧入口明确按关键词搜索', (tester) async {
    const jm = FakeCoreApi.samplePagedBook;
    final api = _Api(
      _detail([_chapter(1)], book: jm, tags: ['星空'], categories: ['旅行']),
    );
    final log = await _open(tester, api, book: jm, jm: true);
    expect(find.text('JM 标签'), findsOneWidget);
    expect(find.text('分类 · 搜这个词'), findsOneWidget);
    await tester.tap(find.text('星空'));
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    expect(log.searches, ['jm:星空', 'query:旅行']);
    final old = await _open(tester, _Api(api.library.cached!), book: jm);
    expect(find.text('标签 · 搜这个词'), findsOneWidget);
    await tester.tap(find.text('星空'));
    await tester.pumpAndSettle();
    expect(old.searches, ['query:星空']);
  });

  testWidgets('窄屏大字号与横屏保留选章、取消确认和返回退出多选', (tester) async {
    final api = _Api(
      _detail(
        [_chapter(1), _chapter(2, edition: 'raw')],
        tags: ['很长的标签' * 8],
        anchor: _anchor(1),
      ),
    );
    final log = await _open(
      tester,
      api,
      size: const Size(280, 640),
      scale: 2,
      amoled: true,
      reduced: true,
    );
    await _tap(tester, 'download-mode-button');
    await _tap(tester, 'select-all');
    await _action(tester, 'bookmark');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(640, 280);
    await tester.pumpAndSettle();
    expect(_key('mark-menu').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_key('read-button').hitTestable(), findsOneWidget);
    expect(log.opened, isEmpty);
    expect(api.library.commands, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
