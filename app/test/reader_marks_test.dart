import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:jovecomic_app/reader/reader_controls.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _viewport = Size(450, 800);
const _wait = Duration(milliseconds: 500);

class _Library extends Fake implements LibraryApi {
  final calls = <String>[];
  final revisions = <(String, String, String, int)>[];
  Completer<void>? progress;

  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  }) async {
    final chapter = chapters.single;
    calls.add('${chapter.id}:$mode');
    revisions.add((
      detail.catalogRevision,
      chapter.editionKey,
      chapter.chapterKey,
      chapter.markRevision,
    ));
    if (mode == 'autoProgress') await progress?.future;
  }
}

class _ReaderApi extends FakeCoreApi {
  final marks = _Library();
  bool supported = true;
  bool corrupt = false;
  bool wrongEdition = false;
  final pending = <String, Completer<Uint8List>>{};
  final manifestRequests = <(String, String, String)>[];
  final fetched = <String>[];
  final bytes = <Uint8List>[];
  late List<int> heights;

  @override
  LibraryApi? get library => supported ? marks : null;

  @override
  Future<ChapterManifest> getChapterManifest({
    required String sourceId,
    required String bookId,
    required String chapterId,
    required String chapterTitle,
    String editionKey = '',
    String chapterKey = '',
  }) async {
    manifestRequests.add((chapterId, editionKey, chapterKey));
    return ChapterManifest(
      sourceId: sourceId,
      bookId: bookId,
      bookKey: '$sourceId::$bookId',
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      editionKey: wrongEdition ? 'other' : editionKey,
      chapterKey: wrongEdition ? 'other-$chapterId' : chapterKey,
      revision: 'manifest',
      offline: true,
      pages: [
        for (var i = 0; i < heights.length; i++)
          PageEntry(
            imageId: 'page-$i',
            index: i,
            width: 100,
            height: heights[i],
            imageToken: '$chapterId/$i',
            offlineReady: true,
          ),
      ],
    );
  }

  @override
  Future<Uint8List> fetchImageBytes(String imageToken) async {
    fetched.add(imageToken);
    final index = int.parse(imageToken.split('/').last);
    if (corrupt && index == 0) return Uint8List.fromList([1, 2, 3]);
    if (pending[imageToken] case final wait?) return wait.future;
    return bytes[index];
  }
}

// 真实解码的 PNG，底部色带用于区分图底与容器留白；所有原图宽度都是 100。
Future<Uint8List> _png(int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawColor(const Color(0xff228844), ui.BlendMode.src);
  canvas.drawRect(
    Rect.fromLTWH(0, height - 10.0, 100, 10),
    ui.Paint()..color = const Color(0xff1155cc),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(100, height);
  picture.dispose();
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer
        .asUint8List();
  } finally {
    image.dispose();
  }
}

Future<_ReaderApi> _open(
  WidgetTester tester,
  List<int> heights, {
  _ReaderApi? api,
  ReadingMode mode = ReadingMode.paged,
  String catalog = 'catalog',
  bool keyed = true,
  ChapterSummary? initial,
  String readState = 'unread',
  bool marksUnavailable = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = _viewport;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final core = api ?? _ReaderApi();
  core.heights = heights;
  for (final height in heights) {
    core.bytes.add((await tester.runAsync(() => _png(height)))!);
  }
  final detail = MangaDetail(
    sourceId: 'local',
    bookId: 'book',
    bookKey: 'local::book',
    title: '原创测试册',
    coverUrl: '',
    defaultMode: mode,
    catalogRevision: catalog,
    marksUnavailable: marksUnavailable,
    chapters: [
      for (final id in ['a', 'b'])
        ChapterSummary(
          id: id,
          index: id == 'a' ? 0 : 1,
          title: '章节 $id',
          chapterKey: keyed ? 'key-$id' : '',
          editionKey: 'edition',
          markRevision: 7,
          readState: readState,
        ),
    ],
  );
  await tester.pumpWidget(
    MaterialApp(
      theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
      home: LiveReaderPage(
        api: core,
        detail: detail,
        initialChapter: initial ?? detail.chapters.first,
        onToggleTheme: () {},
      ),
    ),
  );
  final context = tester.element(find.byType(LiveReaderPage));
  await tester.runAsync(() async {
    for (final bytes in core.bytes) {
      await precacheImage(MemoryImage(bytes), context);
    }
  });
  await tester.pump();
  await tester.pump();
  return core;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.pump(_wait);
}

PageController _pages(WidgetTester tester) =>
    tester.widget<PageView>(find.byType(PageView)).controller!;

ScrollPosition _strip(WidgetTester tester) =>
    tester.state<ScrollableState>(find.byType(Scrollable).first).position;

void main() {
  testWidgets('单张页漫长图：顶部只在读，放大后按真实图底而不是 1/1 读完', (tester) async {
    final api = await _open(tester, [400]);
    await _settle(tester);
    final image = find.byType(RawImage);
    expect(tester.getRect(image).bottom, 1800);
    expect(api.marks.calls, ['a:autoProgress']);
    expect(api.savedAnchorsLog.last.relativeOffset, 0);

    await tester.tapAt(const Offset(225, 400));
    await tester.pump(const Duration(milliseconds: 90));
    await tester.tapAt(const Offset(225, 400));
    await _settle(tester);
    final transform = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    expect(transform.value.getMaxScaleOnAxis(), greaterThan(1));
    for (var i = 0; i < 8 && tester.getRect(image).bottom > 800.1; i++) {
      expect(api.marks.calls, ['a:autoProgress']);
      await tester.dragFrom(const Offset(225, 600), const Offset(0, -500));
      await _settle(tester);
    }
    expect(tester.getRect(image).bottom, closeTo(800, 0.1));
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
    final saved = api.savedAnchorsLog.last;
    expect(
      saved.relativeOffset,
      closeTo(
        (400 - tester.getRect(image).top) / tester.getRect(image).height,
        0.001,
      ),
    );
    expect(saved.viewportAnchor, 0.5);
  });

  testWidgets('普通页放大：图底移入视口才读完，不把画布留白算作正文', (tester) async {
    final api = await _open(tester, [100]);
    final transform = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    // 方形正文在 450×800 画布内居中，底边是 625，放大两倍后移至 950。
    transform.value = Matrix4.translationValues(0, -300, 0)
      ..scaleByDouble(2, 2, 1, 1);
    await _settle(tester);
    expect(api.marks.calls, ['a:autoProgress']);
    transform.value = Matrix4.translationValues(0, -450, 0)
      ..scaleByDouble(2, 2, 1, 1);
    await _settle(tester);
    expect(tester.getRect(find.byType(RawImage)).bottom, greaterThan(800));
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
  });

  testWidgets('条漫末图短于半屏：中线在前图，慢到的末图出帧后才读完', (tester) async {
    final pending = Completer<Uint8List>();
    final api = await _open(
      tester,
      [400, 40],
      mode: ReadingMode.webtoon,
      api: _ReaderApi()..pending['a/1'] = pending,
    );
    final position = _strip(tester);
    position.jumpTo(1180);
    await tester.pump();
    await tester.pump(_wait);
    expect(find.byType(RawImage), findsOneWidget);
    expect(api.marks.calls, ['a:autoProgress']);
    pending.complete(api.bytes.last);
    await _settle(tester);
    final last = tester.getRect(find.byType(RawImage).last);
    expect(last.bottom, closeTo(800, 0.01));
    expect(last.top, greaterThan(400));
    expect(position.extentAfter, greaterThan(0));
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
    expect(api.savedAnchorsLog.last.imageIndex, 0);
  });

  testWidgets('同屏三图：中间图失败或重试未出帧不读完，补齐并停稳只标一次', (tester) async {
    final pending = Completer<Uint8List>();
    final api = await _open(
      tester,
      [100, 40, 30],
      mode: ReadingMode.webtoon,
      api: _ReaderApi()..pending['a/1'] = pending,
    );
    final images = find.byType(RawImage);
    expect(images, findsNWidgets(2));
    expect(tester.getRect(images.first).bottom, 450);
    expect(tester.getRect(images.last).bottom, 765);
    pending.completeError(const FormatException());
    await tester.pump();
    await tester.pump(_wait);
    final retry = find.byKey(const Key('reader-image-retry-1'));
    expect(retry.hitTestable(), findsOneWidget);
    expect(api.marks.calls, ['a:autoProgress']);
    expect(api.savedAnchorsLog.last.imageIndex, 0);

    final delayed = api.pending['a/1'] = Completer<Uint8List>();
    await tester.tap(retry);
    await tester.pump();
    await tester.pump(_wait);
    expect(images, findsNWidgets(2));
    expect(api.marks.calls, ['a:autoProgress']);
    delayed.complete(api.bytes[1]);
    await tester.pump();
    await tester.pump();
    expect(images, findsNWidgets(3));
    await tester.pump(const Duration(milliseconds: 399));
    expect(api.marks.calls, ['a:autoProgress']);
    await _settle(tester);
    await _settle(tester);
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
  });

  testWidgets('同屏三图：中间图还没出帧时主动下一话，不补标上一话读完', (tester) async {
    final pending = Completer<Uint8List>();
    final api = await _open(
      tester,
      [100, 40, 30],
      mode: ReadingMode.webtoon,
      api: _ReaderApi()..pending['a/1'] = pending,
    );
    expect(find.byType(RawImage), findsNWidgets(2));
    expect(api.marks.calls, isEmpty);
    await tester.tap(find.byKey(const Key('reader-next-chapter')));
    await tester.pump();
    expect(api.manifestRequests.last.$1, 'b');
    pending.complete(api.bytes[1]);
    await _settle(tester);
    expect(api.marks.calls, ['b:autoRead']);
  });

  testWidgets('条漫同屏取证也检查中线上方，完全滚出屏幕的占位不拦截', (tester) async {
    final pending = Completer<Uint8List>();
    final api = await _open(
      tester,
      [100, 40, 100, 60],
      mode: ReadingMode.webtoon,
      api: _ReaderApi()..pending['a/1'] = pending,
    );
    final position = _strip(tester)..jumpTo(550);
    await tester.pump();
    await tester.pump();
    expect(tester.getRect(find.byType(RawImage).last).bottom, 800);
    await tester.pump(_wait);
    expect(api.savedAnchorsLog.last.imageIndex, 2);
    expect(api.marks.calls, ['a:autoProgress']);
    position.jumpTo(630);
    await tester.pump();
    await tester.pump(_wait);
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
    pending.complete(api.bytes[1]);
    await _settle(tester);
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
  });

  testWidgets('条漫单长图：飞滑经过图底、手指按住及离开图底都不读完', (tester) async {
    final api = await _open(tester, [400], mode: ReadingMode.webtoon);
    await _settle(tester);
    final position = _strip(tester);
    final flight = position.animateTo(
      position.maxScrollExtent,
      duration: const Duration(seconds: 4),
      curve: Curves.easeOut,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(_wait);
    expect(position.isScrollingNotifier.value, isTrue);
    expect(tester.getRect(find.byType(RawImage)).bottom, lessThan(800));
    final hold = await tester.startGesture(const Offset(225, 400));
    await tester.pump(_wait);
    expect(api.marks.calls, ['a:autoProgress']);
    await hold.moveBy(const Offset(0, 30));
    await hold.moveBy(const Offset(0, 300));
    await hold.up();
    await flight;
    await _settle(tester);
    expect(tester.getRect(find.byType(RawImage)).bottom, greaterThan(800));
    expect(api.marks.calls, ['a:autoProgress']);
    position.jumpTo(1000);
    await _settle(tester);
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
  });

  testWidgets('预取、横拖过半撤回、滑轨预览都不算落在末页', (tester) async {
    final api = await _open(tester, [150, 150]);
    await _settle(tester);
    expect(api.fetched, contains('a/1'));
    final controller = _pages(tester);
    final drag = await tester.startGesture(const Offset(40, 400));
    await drag.moveBy(const Offset(25, 0));
    await tester.pump();
    await drag.moveBy(const Offset(270, 0));
    await tester.pump();
    await tester.pump(_wait);
    expect(controller.page, greaterThan(0.5));
    expect(find.byType(RawImage), findsNWidgets(2));
    await drag.moveBy(const Offset(-265, 0));
    await tester.pump();
    await drag.up();
    await _settle(tester);
    expect(controller.page, closeTo(0, 0.01));
    final rail = tester.getRect(find.byKey(const Key('reader-lens-scrubber')));
    final scrub = await tester.startGesture(
      rail.centerRight - const Offset(12, 0),
    );
    await scrub.moveBy(const Offset(-30, 0));
    await scrub.moveTo(rail.centerLeft + const Offset(12, 0));
    await tester.pump(_wait);
    expect(api.marks.calls, ['a:autoProgress']);
    await scrub.moveBy(const Offset(0, -100));
    await scrub.up();
    await _settle(tester);
    expect(
      api.savedAnchorsLog.every((anchor) => anchor.imageIndex == 0),
      isTrue,
    );
    expect(api.marks.calls, ['a:autoProgress']);
    controller.jumpToPage(1);
    await _settle(tester);
    expect(api.marks.calls, ['a:autoProgress', 'a:autoRead']);
  });

  testWidgets('末页已出帧但正在预览：不提交，撤销后按实际停留页读完', (tester) async {
    final api = await _open(tester, [150, 150]);
    final controller = _pages(tester)..jumpToPage(1);
    await tester.pump();
    await tester.pump();
    final rail = tester.getRect(find.byKey(const Key('reader-lens-scrubber')));
    final scrub = await tester.startGesture(
      rail.centerLeft + const Offset(12, 0),
    );
    await scrub.moveBy(const Offset(30, 0));
    await scrub.moveTo(rail.centerRight - const Offset(12, 0));
    await _settle(tester);
    expect(
      tester
          .widget<ReaderChromeOverlay>(find.byType(ReaderChromeOverlay))
          .previewIndex,
      0,
    );
    expect(controller.page, 1);
    expect(api.marks.calls, isEmpty);
    await scrub.moveBy(const Offset(0, -100));
    await scrub.up();
    await _settle(tester);
    expect(controller.page, 1);
    expect(api.marks.calls, ['a:autoRead']);
  });

  testWidgets('切到下一话后旧图迟到：只有当前话实际显示的首帧生效', (tester) async {
    final pending = Completer<Uint8List>();
    final api = await _open(tester, [
      150,
    ], api: _ReaderApi()..pending['a/0'] = pending);
    expect(find.byType(RawImage), findsNothing);
    await tester.tap(find.byKey(const Key('reader-prev-chapter')));
    await tester.pump();
    pending.complete(api.bytes.single);
    await _settle(tester);
    expect(api.marks.calls, ['b:autoRead']);
    expect(api.savedAnchorsLog.last.chapterId, 'b');
  });

  testWidgets('失焦时不判读完，恢复后以新布局的正文为准', (tester) async {
    final api = await _open(tester, [150]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await _settle(tester);
    expect(api.marks.calls, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.tap(find.byKey(const Key('reader-mode-button')));
    await _settle(tester);
    expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
    expect(api.marks.calls, ['a:autoRead']);
  });

  for (final mode in ReadingMode.values) {
    testWidgets('$mode 当前图解码失败不写，单图重试出帧后再读完', (tester) async {
      final strip = mode == ReadingMode.webtoon;
      final api = await _open(
        tester,
        strip ? [120, 50] : [150],
        mode: mode,
        api: _ReaderApi()..corrupt = true,
      );
      final retry = find.byKey(const Key('reader-image-retry-0'));
      for (var i = 0; i < 10 && retry.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pump(_wait);
      expect(retry.hitTestable(), findsOneWidget);
      expect(api.marks.calls, isEmpty);
      expect(api.savedAnchorsLog, isEmpty);
      api.corrupt = false;
      await tester.tap(retry);
      await _settle(tester);
      expect(api.marks.calls, ['a:autoRead']);
    });
  }

  for (final conflict in [false, true]) {
    testWidgets('同章按序只发一次，迟到的在读${conflict ? '冲突时放弃排队的读完' : '成功后再发读完'}', (
      tester,
    ) async {
      final api = _ReaderApi();
      final progress = api.marks.progress = Completer<void>();
      await _open(tester, [150, 150], api: api);
      await _settle(tester);
      final controller = _pages(tester);
      controller.jumpToPage(1);
      await _settle(tester);
      expect(api.marks.calls, ['a:autoProgress']);
      if (conflict) {
        progress.completeError(const LibraryConflict());
      } else {
        progress.complete();
      }
      await tester.pump();
      for (final index in [0, 1]) {
        controller.jumpToPage(index);
        await _settle(tester);
      }
      expect(api.marks.calls, ['a:autoProgress', if (!conflict) 'a:autoRead']);
      expect(
        api.marks.revisions,
        everyElement(('catalog', 'edition', 'key-a', 7)),
      );
      expect(api.savedAnchorsLog.last.imageIndex, 1);
    });
  }

  for (final atBottom in [false, true]) {
    testWidgets('停稳前主动进入下一话，${atBottom ? '图底已可见才读完' : '从长图顶部跳过不读完'}', (
      tester,
    ) async {
      final api = await _open(tester, [atBottom ? 150 : 400]);
      expect(find.byType(RawImage), findsOneWidget);
      expect(api.marks.calls, isEmpty);
      // 默认页漫右起，左边的按钮对应下一话。
      await tester.tap(find.byKey(const Key('reader-prev-chapter')));
      await tester.pump();
      expect(api.marks.calls, [if (atBottom) 'a:autoRead']);
      await _settle(tester);
      expect(
        api.marks.calls,
        atBottom ? ['a:autoRead', 'b:autoRead'] : ['b:autoProgress'],
      );
      await tester.tap(find.byKey(const Key('reader-next-chapter')));
      await _settle(tester);
      expect(
        api.marks.calls,
        atBottom
            ? ['a:autoRead', 'b:autoRead']
            : ['b:autoProgress', 'a:autoProgress'],
      );
    });
  }

  for (final stale in [true, false]) {
    testWidgets('${stale ? '原章节已失效' : '清单返回同址异版'}：只允许返回目录，不打开首话或写入状态', (
      tester,
    ) async {
      final api = await _open(
        tester,
        [150],
        api: _ReaderApi()..wrongEdition = !stale,
        initial: stale
            ? const ChapterSummary(
                id: 'a',
                title: '章节 a',
                index: 0,
                editionKey: 'old',
                chapterKey: 'old-a',
              )
            : null,
      );
      await _settle(tester);
      expect(find.text('返回目录').hitTestable(), findsOneWidget);
      expect(find.byKey(const Key('reader-manifest-retry')), findsNothing);
      expect(find.byType(ReaderChromeOverlay), findsNothing);
      expect(api.manifestRequests, hasLength(stale ? 0 : 1));
      expect(api.fetched, isEmpty);
      expect(api.marks.calls, isEmpty);
      expect(api.savedAnchorsLog, isEmpty);
    });
  }

  testWidgets('清单与保存位置都使用打开章节的两把稳定键', (tester) async {
    final api = await _open(tester, [400]);
    await _settle(tester);
    expect(api.manifestRequests.single, ('a', 'edition', 'key-a'));
    final anchor = api.savedAnchorsLog.last;
    expect((
      anchor.chapterId,
      anchor.editionKey,
      anchor.chapterKey,
    ), api.manifestRequests.single);
  });

  for (final reason in ['旧核心', '旧目录', '无章节键', '已读', '读标不可用']) {
    testWidgets('$reason：不提交章节状态，旧锚点仍独立保存', (tester) async {
      final api = await _open(
        tester,
        [400],
        api: _ReaderApi()..supported = reason != '旧核心',
        catalog: reason == '旧目录' ? '' : 'catalog',
        keyed: reason != '无章节键',
        marksUnavailable: reason == '读标不可用',
        readState: reason == '已读' ? 'read' : 'unread',
      );
      await _settle(tester);
      expect(api.marks.calls, isEmpty);
      expect(api.savedAnchorsLog.last.imageId, 'page-0');
    });
  }
}
