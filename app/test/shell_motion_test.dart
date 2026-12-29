import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/main.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:jovecomic_app/ui/detail_page.dart';
import 'package:jovecomic_app/ui/discover_tab.dart';
import 'package:jovecomic_app/ui/motion_primitives.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

class _ShellApi extends FakeCoreApi {
  int discoveries = 0;
  int downloads = 0;
  int details = 0;
  int onlineCovers = 0;
  int localChecks = 0;
  int starts = 0;
  bool rejectFirstStart = false;
  bool legacy = false;
  bool failNextPatch = false;
  final searches = <String>[];
  final patches = <Map<String, Object?>>[];

  @override
  Future<BootstrapData?> bootstrap() async {
    if (++starts == 1 && rejectFirstStart) throw StateError('not ready');
    if (legacy) return null;
    return super.bootstrap();
  }

  @override
  Future<DiscoverResponse> discover({
    required String sourceId,
    required String kind,
    int page = 1,
  }) {
    discoveries++;
    return super.discover(sourceId: sourceId, kind: kind, page: page);
  }

  @override
  Future<SearchResponse> search({
    required String query,
    String sourceId = 'all',
    int page = 1,
  }) {
    searches.add(query);
    return super.search(query: query, sourceId: sourceId, page: page);
  }

  @override
  Future<DownloadsOverview> getDownloadsOverview() {
    downloads++;
    return super.getDownloadsOverview();
  }

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) {
    details++;
    return super.getDetail(sourceId, bookId);
  }

  @override
  Future<MangaDetail?> offlineDetail(
    String sourceId,
    String bookId,
    String chapterId,
  ) {
    localChecks++;
    return super.offlineDetail(sourceId, bookId, chapterId);
  }

  @override
  Future<AppSettings> patchSettings(
    int baseRevision,
    Map<String, Object?> changes,
  ) {
    patches.add(changes);
    if (failNextPatch) {
      failNextPatch = false;
      throw StateError('disk full');
    }
    return super.patchSettings(baseRevision, changes);
  }

  @override
  Future<Uint8List> fetchCoverBytes({
    required String sourceId,
    required String bookId,
    required String coverUrl,
    String altCoverUrl = '',
    bool localOnly = false,
  }) async {
    if (!localOnly) onlineCovers++;
    return kValidPngBytes;
  }
}

class _PendingDownloadApi extends _ShellApi {
  final releaseDownload = Completer<void>();
  final submittedChapters = <String>[];
  int summaryReads = 0;

  @override
  Future<List<DownloadTask>> enqueueDownload({
    required MangaDetail detail,
    required List<ChapterSummary> chapters,
  }) async {
    submittedChapters.addAll(chapters.map((chapter) => chapter.id));
    await releaseDownload.future;
    return super.enqueueDownload(detail: detail, chapters: chapters);
  }

  @override
  Future<DownloadSummary> downloadSummary({DownloadSummary? after}) {
    // 只计主动同步，不把带游标的后续等待算成新通知。
    if (after == null) summaryReads++;
    return super.downloadSummary(after: after);
  }
}

Finder _tab(String name) => find.byKey(Key('nav-tab-$name'));

Future<void> _open(WidgetTester tester, _ShellApi api) async {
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
}

void main() {
  testWidgets('正式主壳：拖过但未确认不加载，快速连切保持唯一活动页', (tester) async {
    final api = _ShellApi();
    await _open(tester, api);
    final drag = await tester.startGesture(tester.getCenter(_tab('shelf')));
    await drag.moveTo(tester.getCenter(_tab('discover')));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byType(DiscoverTab, skipOffstage: false), findsNothing);
    await drag.moveTo(tester.getCenter(_tab('downloads')));
    await tester.pump(const Duration(milliseconds: 70));
    await drag.cancel();
    await tester.pumpAndSettle();
    expect((api.discoveries, api.downloads), (0, 0));
    final swipe = await tester.startGesture(tester.getCenter(_tab('shelf')));
    await swipe.moveTo(tester.getCenter(_tab('discover')));
    await swipe.moveTo(tester.getCenter(_tab('profile')));
    await swipe.up();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('profile-theme-dark')).hitTestable(),
      findsOneWidget,
    );
    expect((api.discoveries, api.downloads), (0, 0));
    for (final tab in [
      'shelf',
      'profile',
      'shelf',
      'discover',
      'downloads',
      'shelf',
    ]) {
      await tester.tap(_tab(tab));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
    }
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('shelf-filter-all')).hitTestable(),
      findsOneWidget,
    );
    expect(find.byType(DiscoverTab), findsNothing);
    expect(find.byType(DiscoverTab, skipOffstage: false), findsOneWidget);
    expect((api.starts, api.discoveries, api.downloads), (1, 1, 1));
  });

  testWidgets('冷开离线书直接续读同一章，亮度滑动只在松手时提交，主题与分类不变', (tester) async {
    final api = _ShellApi();
    const book = FakeCoreApi.sampleStripBook;
    final detail = await api.getDetail(book.sourceId, book.bookId);
    final chapter = detail.chapters.last;
    await api.saveToShelf(
      ShelfEntry(
        bookKey: book.bookKey,
        sourceId: book.sourceId,
        bookId: book.bookId,
        title: book.title,
        coverUrl: book.coverUrl,
        defaultMode: book.defaultMode,
      ),
    );
    await api.enqueueDownload(detail: detail, chapters: [chapter]);
    await api.saveProgress(
      anchor: ReadingAnchor(
        bookKey: book.bookKey,
        sourceId: book.sourceId,
        bookId: book.bookId,
        chapterId: chapter.id,
        chapterTitle: chapter.title,
        imageId: '${chapter.id}-img-1',
        imageIndex: 1,
        totalInChapter: 3,
        relativeOffset: .62,
        readingMode: ReadingMode.webtoon,
        direction: ReadingDirection.vertical,
        updatedAtMs: 10,
      ),
      title: book.title,
      coverUrl: book.coverUrl,
    );
    await api.saveSettings(
      const AppSettings(themeMode: 'amoled', shelfCategories: ['分类甲']),
    );
    await api.setSourceEnabled(book.sourceId, false);
    api.details = 0;
    await _open(tester, api);
    await tester.tap(find.byKey(Key('shelf-resume-${book.bookKey}')));
    await tester.pumpAndSettle();
    final reader = tester.widget<LiveReaderPage>(find.byType(LiveReaderPage));
    expect(reader.initialChapter.id, chapter.id);
    expect(reader.initialAnchor?.relativeOffset, .62);
    expect(find.text('离线'), findsOneWidget);
    expect(
      (
        api.discoveries,
        api.downloads,
        api.details,
        api.onlineCovers,
        api.localChecks,
      ),
      (0, 0, 0, 0, 1),
    );
    await tester.tap(find.byKey(const Key('reader-settings-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('reader-settings-tab-2')));
    await tester.pumpAndSettle();
    final slider = find.byType(Slider);
    final drag = await tester.startGesture(tester.getCenter(slider));
    await tester.pump();
    await drag.moveBy(const Offset(56, 0));
    await tester.pump();
    expect(tester.widget<Slider>(slider).value, greaterThan(0));
    expect(api.patches, isEmpty);
    await drag.up();
    await tester.pumpAndSettle();
    expect(api.patches.single.keys, ['dimOverlay']);
    final saved = await api.getSettings();
    expect(saved.themeMode, 'amoled');
    expect(saved.shelfCategories, ['分类甲']);
    expect(saved.disabledSources[book.sourceId], isTrue);
    expect(saved.dimOverlay, greaterThan(0));
  });

  testWidgets('旧内核缺能力且来源停用时，按下载清单读取已缓存章', (tester) async {
    final api = _ShellApi()..legacy = true;
    const book = FakeCoreApi.sampleStripBook;
    final detail = await api.getDetail(book.sourceId, book.bookId);
    await api.saveToShelf(
      ShelfEntry(
        bookKey: book.bookKey,
        sourceId: book.sourceId,
        bookId: book.bookId,
        title: book.title,
        coverUrl: book.coverUrl,
        defaultMode: book.defaultMode,
      ),
    );
    await api.enqueueDownload(
      detail: detail,
      chapters: [detail.chapters.first],
    );
    await api.setSourceEnabled(book.sourceId, false);
    api.details = 0;
    await _open(tester, api);
    expect(api.downloads, 0);
    await tester.tap(find.byKey(Key('shelf-resume-${book.bookKey}')));
    await tester.pumpAndSettle();
    expect(find.text('离线'), findsOneWidget);
    expect((api.details, api.localChecks, api.downloads), (0, 0, 1));
  });

  testWidgets('下载提交后退出详情，成功回包只通知主壳一次并更新书架离线角标', (tester) async {
    final api = _PendingDownloadApi();
    const book = FakeCoreApi.sampleStripBook;
    await api.saveToShelf(
      ShelfEntry(
        bookKey: book.bookKey,
        sourceId: book.sourceId,
        bookId: book.bookId,
        title: book.title,
        coverUrl: book.coverUrl,
        defaultMode: book.defaultMode,
      ),
    );
    await _open(tester, api);
    final card = find.byKey(Key('shelf-card-${book.bookKey}'));
    final badge = find.descendant(of: card, matching: find.text('离线 1 话'));
    await tester.tap(card);
    await tester.pumpAndSettle();
    final detail = tester.state(find.byType(DetailPage));
    final before = api.summaryReads;
    for (final key in [
      'detail-download-mode-button',
      'detail-chapter-ch-1',
      'detail-enqueue-download',
    ]) {
      await tester.tap(find.byKey(Key(key)));
      await tester.pumpAndSettle();
    }
    expect(api.submittedChapters, ['ch-1']);

    await tester.tap(find.byKey(const Key('detail-back-button')));
    await tester.pumpAndSettle();
    expect(detail.mounted, isFalse);
    expect(card, findsOneWidget);
    expect(badge, findsNothing);
    expect(api.summaryReads, before);

    api.releaseDownload.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(api.summaryReads, before + 1);
    expect(badge, findsOneWidget);
  });

  testWidgets('书架弹层写入失败后恢复旧选中态，同一列数可以重选', (tester) async {
    final api = _ShellApi()..failNextPatch = true;
    await _open(tester, api);
    await tester.tap(find.byKey(const Key('shelf-display-options')));
    await tester.pumpAndSettle();
    final chip = find.widgetWithText(ChoiceChip, '4 列');
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(chip).selected, isFalse);
    expect((await api.getSettings()).shelfColumns, 3);
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
    expect((await api.getSettings()).shelfColumns, 4);
    expect(api.patches, hasLength(2));
  });

  testWidgets('首次通过标签挂载发现只查标签，不附带热门请求', (tester) async {
    final api = _ShellApi();
    var consumed = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(),
        home: Scaffold(
          body: DiscoverTab(
            api: api,
            sources: await api.listSources(),
            externalQuery: '条漫',
            onExternalQueryHandled: () => consumed++,
            onOpenDetail: (_) {},
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => precacheImage(
        MemoryImage(kValidPngBytes),
        tester.element(find.byType(DiscoverTab)),
      ),
    );
    await tester.pumpAndSettle();
    expect(api.searches, ['条漫']);
    expect((api.discoveries, consumed), (0, 1));
  });

  testWidgets('失败后重试启动，切入纯黑再切回深炭', (tester) async {
    final api = _ShellApi()..rejectFirstStart = true;
    await _open(tester, api);
    await tester.tap(find.text('重新载入本机书库'));
    await tester.pumpAndSettle();
    await tester.tap(_tab('profile'));
    await tester.pumpAndSettle();
    for (final mode in ['amoled', 'dark']) {
      final button = find.byKey(Key('profile-theme-$mode'));
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(JoveColors.of(tester.element(button)).isAmoled, mode == 'amoled');
      expect((await api.getSettings()).themeMode, mode);
    }
    expect(api.starts, 2);
  });

  testWidgets('斜切首帧、中帧和末帧实绘；反向折返，转屏，保留列表位置与隐藏页约束', (tester) async {
    const boundary = Key('surface');
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    var index = 0;
    var reduced = false;
    var width = 320.0;
    var builds = 0;
    late StateSetter update;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: StatefulBuilder(
            builder: (context, set) {
              update = set;
              return MediaQuery(
                data: MediaQueryData(
                  disableAnimations: reduced,
                  size: Size(width, 360),
                ),
                child: SizedBox(
                  width: width,
                  height: 360,
                  child: RepaintBoundary(
                    key: boundary,
                    child: JovePaneStack(
                      index: index,
                      builder: (context, i) {
                        if (i == 0) {
                          builds++;
                          return ColoredBox(
                            color: const Color(0xffff0000),
                            child: ListView.builder(
                              controller: scroll,
                              itemCount: 80,
                              itemExtent: 40,
                              itemBuilder: (_, i) => const SizedBox(),
                            ),
                          );
                        }
                        return const ColoredBox(color: Color(0xff0000ff));
                      },
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    scroll.jumpTo(421);
    await tester.pump();
    update(() => index = 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 38));
    final pixels = await tester.runAsync(() async {
      final node = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(boundary),
      );
      final frame = await node.toImage();
      final bytes = (await frame.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      frame.dispose();
      return bytes;
    });
    int blue(int y) =>
        Iterable<int>.generate(320)
            .where((x) => pixels!.getUint8((y * 320 + x) * 4 + 2) > 200)
            .length;
    expect(blue(320), greaterThan(blue(30) + 60), reason: '同帧上下边缘应有斜切距离');
    expect(blue(320), lessThan(320));
    expect(builds, 1, reason: '转场不得重建旧页面');
    update(() => index = 0);
    await tester.pump();
    expect(
      find.byType(ListView).hitTestable(at: const Alignment(-.85, .75)),
      findsNothing,
      reason: '折返时不能点穿旧页面',
    );
    await tester.pumpAndSettle();
    expect(scroll.offset, 421);
    update(() => index = 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 421));
    expect(find.byType(ListView), findsNothing);
    update(() {
      width = 520;
      reduced = true;
    });
    await tester.pump();
    expect(
      tester.getSize(find.byType(ListView, skipOffstage: false)).width,
      320,
    );
    update(() => index = 0);
    await tester.pump();
    expect(tester.getSize(find.byType(ListView)).width, 520);
    expect(scroll.offset, 421);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
