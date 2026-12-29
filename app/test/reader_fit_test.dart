import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _viewport = Size(450, 800);
const _scene = Key('reader-fit-scene');
const _red = 0xff0000;
const _green = 0x00ff00;
const _blue = 0x0000ff;

class _FitApi extends FakeCoreApi {
  _FitApi(
    this.page,
    this.bytes, {
    this.pageCount = 1,
    this.secondBytes,
    this.pending,
  });

  final PageEntry page;
  final Uint8List bytes;
  final int pageCount;
  final Uint8List? secondBytes;
  final Completer<Uint8List>? pending;

  @override
  Future<ChapterManifest> getChapterManifest({
    required String sourceId,
    required String bookId,
    required String chapterId,
    required String chapterTitle,
    String editionKey = '',
    String chapterKey = '',
  }) async => ChapterManifest(
    sourceId: sourceId,
    bookId: bookId,
    bookKey: '$sourceId::$bookId',
    chapterId: chapterId,
    chapterTitle: chapterTitle,
    revision: 'fit-1',
    offline: page.offlineReady,
    pages: [
      page,
      for (int i = 1; i < pageCount; i++)
        PageEntry(
          imageId: 'img$i',
          index: i,
          width: 300,
          height: 4500,
          imageToken: 'token$i',
          offlineReady: true,
        ),
    ],
  );

  @override
  Future<Uint8List> fetchImageBytes(String imageToken) async {
    if (imageToken == page.imageToken) {
      if (failNextImageOnce) {
        failNextImageOnce = false;
        throw StateError('单图加载失败');
      }
      if (pending != null) return pending!.future;
      return bytes;
    }
    return secondBytes ?? bytes;
  }
}

// 长图首尾各一块正方形，普通页三等分；绿色正文用来区分上下裁剪与整体缩放。
Future<Uint8List> _sample(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final band = math.min(width.toDouble(), height / 3);
  canvas.drawColor(const Color(0xff000000 | _green), ui.BlendMode.src);
  for (final (y, rgb) in [(0.0, _red), (height - band, _blue)]) {
    canvas.drawRect(
      Rect.fromLTWH(0, y, width.toDouble(), band),
      ui.Paint()..color = Color(0xff000000 | rgb),
    );
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

Future<_FitApi> _openReader(
  WidgetTester tester,
  int width,
  int height, {
  bool knownSize = true,
  ReadingMode? restoredMode,
  double relativeOffset = 0,
  int pageCount = 1,
  int anchorIndex = 0,
  bool failFirst = false,
  Completer<Uint8List>? pending,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = _viewport;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final bytes = (await tester.runAsync(() => _sample(width, height)))!;
  final page = PageEntry(
    imageId: 'first',
    index: 0,
    width: knownSize ? width : 0,
    height: knownSize ? height : 0,
    imageToken: 'sample',
    offlineReady: knownSize,
  );
  final api = _FitApi(
    page,
    bytes,
    pageCount: pageCount,
    pending: pending,
    secondBytes: pageCount > 1 && height != 4500
        ? await tester.runAsync(() => _sample(300, 4500))
        : null,
  )..failNextImageOnce = failFirst;
  const book = FakeCoreApi.samplePagedBook;
  final detail = await api.getDetail(book.sourceId, book.bookId);
  final chapter = detail.chapters.first;
  expect(detail.defaultMode, ReadingMode.paged);
  final anchor = restoredMode != null
      ? ReadingAnchor(
          bookKey: detail.bookKey,
          sourceId: detail.sourceId,
          bookId: detail.bookId,
          chapterId: chapter.id,
          chapterTitle: chapter.title,
          imageId: anchorIndex == 0 ? page.imageId : 'img$anchorIndex',
          imageIndex: anchorIndex,
          totalInChapter: pageCount,
          relativeOffset: relativeOffset,
          readingMode: restoredMode,
          direction: restoredMode == ReadingMode.paged
              ? ReadingDirection.rtl
              : ReadingDirection.vertical,
          updatedAtMs: 1,
        )
      : null;
  await _mountReader(tester, api, detail, anchor);
  return api;
}

Future<void> _mountReader(
  WidgetTester tester,
  _FitApi api,
  MangaDetail detail,
  ReadingAnchor? anchor,
) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
      home: RepaintBoundary(
        key: _scene,
        child: LiveReaderPage(
          api: api,
          detail: detail,
          initialChapter: detail.chapters.first,
          initialAnchor: anchor,
          onToggleTheme: () {},
        ),
      ),
    ),
  );
  final context = tester.element(find.byKey(_scene));
  await tester.runAsync(() async {
    await precacheImage(MemoryImage(api.bytes), context);
    if (api.secondBytes != null) {
      await precacheImage(MemoryImage(api.secondBytes!), context);
    }
  });
  if (api.pending != null && !api.pending!.isCompleted) {
    await tester.pump();
    await tester.pump();
    return;
  }
  await tester.pumpAndSettle();
  _expectCanvas(anchor?.readingMode ?? detail.defaultMode);
  await _toggleChrome(tester);
}

void _expectCanvas(ReadingMode mode) {
  final key = mode == ReadingMode.webtoon
      ? const Key('reader-webtoon-canvas')
      : const Key('reader-paged-canvas-rtl');
  expect(find.byKey(key), findsOneWidget);
}

Future<void> _toggleChrome(WidgetTester tester) async {
  // 点按正中只切换工具条，不翻页、不缩放。等双击判定窗口结束。
  await tester.tapAt(tester.getCenter(find.byKey(_scene)));
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
}

Future<double> _swipeAndMeasure(WidgetTester tester) async {
  await tester.dragFrom(const Offset(225, 600), const Offset(0, -500));
  await tester.pumpAndSettle();
  return _visibleFraction(tester);
}

// 从最终变换后的真实图像反算，不假定页漫与条漫使用相同的手势组件。
double _visibleFraction(WidgetTester tester) {
  final image = tester.renderObject<RenderBox>(find.byType(RawImage).first);
  final center = tester.getCenter(find.byKey(_scene));
  return image.globalToLocal(center).dy / image.size.height;
}

// 用实际图像的全局坐标检验中线，只有图首尾不足半屏时才允许夹紧。
void _expectMidline(WidgetTester tester, double offset) {
  final viewport = tester.getRect(find.byKey(_scene));
  final image = find.byType(RawImage);
  final pixels = tester.widget<RawImage>(image).image!;
  final rect = tester.getRect(image);
  final height = viewport.width * pixels.height / pixels.width;
  expect(rect.size, Size(viewport.width, height));
  final half = viewport.height / 2;
  final y = (height * offset).clamp(half, height - half);
  expect(rect.top + y, closeTo(viewport.center.dy, 1));
}

// 从合成后的屏幕取中行和中列，避免把铺满屏幕的布局盒误认为是实际画宽。
Future<({int width, List<int> column})> _frame(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_scene),
  );
  final data = (await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      return await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    } finally {
      image.dispose();
    }
  }))!;
  final w = _viewport.width.toInt();
  final h = _viewport.height.toInt();
  int rgb(int x, int y) => data.getUint32((y * w + x) * 4) >>> 8;
  final row = List.generate(w, (x) => rgb(x, h ~/ 2));
  return (
    width: row.where(const {_red, _green, _blue}.contains).length,
    column: List.generate(h, (y) => rgb(w ~/ 2, y)),
  );
}

void main() {
  for (final (label, ratio, known, restore) in [
    ('默认页漫，未知宽高解码后', 15, false, null),
    ('默认页漫，已知宽高', 9, true, null),
    ('旧页漫右起锚点，未知宽高解码后', 15, false, ReadingMode.paged),
    ('旧页漫右起锚点，已知宽高', 9, true, ReadingMode.paged),
    ('条漫对照，已知宽高', 15, true, ReadingMode.webtoon),
    ('条漫对照，未知宽高解码后', 15, false, ReadingMode.webtoon),
  ]) {
    testWidgets('$label：1:$ratio 长图从顶部等比满宽，可竖滑至图尾', (tester) async {
      await _openReader(
        tester,
        300,
        300 * ratio,
        knownSize: known,
        restoredMode: restore,
      );
      final first = await _frame(tester);
      expect(first.width, closeTo(_viewport.width, 1), reason: '长图实际画宽');
      expect(first.column.indexOf(_red), 0, reason: '从图顶开始，不从图中间裁切');
      expect(
        first.column.lastIndexOf(_red) + 1,
        closeTo(_viewport.width, 2),
        reason: '顶部正方形不变形',
      );
      expect(first.column.last, _green);

      for (var i = 0; i < ratio; i++) {
        await tester.dragFrom(const Offset(225, 600), const Offset(0, -500));
        await tester.pumpAndSettle();
      }
      final last = await _frame(tester);
      expect(last.column, isNot(contains(_red)));
      expect(
        last.column.where((rgb) => rgb == _blue).length,
        closeTo(_viewport.width, 2),
        reason: '能滑到完整的图尾正方形',
      );
    });
  }

  for (final (offset, color) in [(0.01, _red), (0.99, _blue)]) {
    testWidgets('页漫长图：锚点 $offset 不足半屏时夹紧到图边', (tester) async {
      await _openReader(
        tester,
        300,
        4500,
        restoredMode: ReadingMode.paged,
        relativeOffset: offset,
      );
      _expectMidline(tester, offset);
      final frame = await _frame(tester);
      expect(frame.column[frame.column.length ~/ 2], color);
    });
  }

  testWidgets('页漫未知尺寸长图：非零锚点定位，竖滑保存后重开回到停稳处', (tester) async {
    const start = 0.1;
    final api = await _openReader(
      tester,
      300,
      4500,
      knownSize: false,
      restoredMode: ReadingMode.paged,
      relativeOffset: start,
    );
    _expectMidline(tester, start);
    final before = api.savedAnchorsLog.length;
    final offset = await _swipeAndMeasure(tester);
    await tester.pump(const Duration(milliseconds: 500));
    expect(offset, greaterThan(start));
    _expectMidline(tester, offset);
    expect(api.savedAnchorsLog.length, greaterThan(before));
    final saved = api.savedAnchorsLog.last;
    expect(saved.imageId, api.page.imageId);
    expect(saved.readingMode, ReadingMode.paged);
    expect(saved.direction, ReadingDirection.rtl);
    expect(saved.viewportAnchor, 0.5);
    expect(saved.relativeOffset, closeTo(offset, 1 / (_viewport.width * 15)));

    await tester.pumpWidget(const SizedBox.shrink());
    const book = FakeCoreApi.samplePagedBook;
    final detail = await api.getDetail(book.sourceId, book.bookId);
    expect(detail.anchor?.chapterId, detail.chapters.first.id);
    expect(detail.anchor?.readingMode, ReadingMode.paged);
    await _mountReader(tester, api, detail, detail.anchor);
    _expectMidline(tester, offset);
  });

  testWidgets('长图：页漫旋转、切条漫再切回页漫，图内中线保持不变', (tester) async {
    const start = 0.62;
    final api = await _openReader(
      tester,
      300,
      4500,
      restoredMode: ReadingMode.paged,
      relativeOffset: start,
    );
    _expectMidline(tester, start);
    final offset = await _swipeAndMeasure(tester);
    expect(offset, greaterThan(start), reason: '旋转应保持新位置，不能退回初始锚点');
    final landscape = _viewport.flipped;
    tester.view.physicalSize = landscape;
    await tester.pumpAndSettle();
    _expectMidline(tester, offset);
    await _toggleChrome(tester);
    for (final mode in [ReadingMode.webtoon, ReadingMode.paged]) {
      await tester.tap(find.byKey(const Key('reader-mode-button')));
      await tester.pumpAndSettle();
      _expectCanvas(mode);
      _expectMidline(tester, offset);
      final saved = api.savedAnchorsLog.last;
      expect(saved.readingMode, mode);
      expect(saved.relativeOffset, closeTo(offset, 1 / (landscape.width * 15)));
    }
  });

  testWidgets('条漫慢图：滑动占位图不写进度，图片到达后不跳到正文中段', (tester) async {
    final pending = Completer<Uint8List>();
    final api = await _openReader(
      tester,
      300,
      4500,
      knownSize: false,
      restoredMode: ReadingMode.webtoon,
      pageCount: 2,
      pending: pending,
    );
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(20);
    await tester.pump(const Duration(milliseconds: 500));
    final premature = api.savedAnchorsLog.toList();
    pending.complete(api.bytes);
    await tester.pumpAndSettle();
    expect(position.pixels, closeTo(20, 1));
    expect(premature, isEmpty);
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      api.savedAnchorsLog.last.relativeOffset,
      closeTo(420 / 6750, 1 / 6750),
    );
  });

  testWidgets('条漫混合高度：第二图锚点不受首屏平均图高限制', (tester) async {
    final api = await _openReader(
      tester,
      300,
      1200,
      pageCount: 2,
      anchorIndex: 1,
      restoredMode: ReadingMode.webtoon,
      relativeOffset: 0.6,
    );
    _expectMidline(tester, 0.6);
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.savedAnchorsLog.last.imageIndex, 1);
  });

  testWidgets('条漫上方慢图回填时继续滚动，保持当前图片与新滑动距离', (tester) async {
    final pending = Completer<Uint8List>();
    final api = await _openReader(
      tester,
      300,
      4500,
      knownSize: false,
      restoredMode: ReadingMode.webtoon,
      pageCount: 2,
      pending: pending,
    );
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(1500);
    await tester.pump();
    pending.complete(api.bytes);
    // 图片测量和下一次滚动通知落在同一帧，通知使用的仍是旧布局坐标。
    await tester.idle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.idle();
    position.jumpTo(1520);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.savedAnchorsLog.last.imageIndex, 1);
    expect(position.pixels, closeTo(1520 + 6750 - 450 * 1.45, 1));
  });

  testWidgets('长章节滑轨：淘汰后重载首图失败，不把历史首帧当作本次成功', (tester) async {
    final api = await _openReader(tester, 300, 4500, pageCount: 35);
    await _toggleChrome(tester);
    final rail = tester.getRect(find.byKey(const Key('reader-lens-scrubber')));
    Future<void> seek(int index) async {
      final x = rail.right - 12 - (rail.width - 24) * index / 34;
      await tester.tapAt(Offset(x, rail.center.dy));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 500));
    }

    for (int i = 4; i <= 32; i += 4) {
      await seek(i);
    }
    expect(api.savedAnchorsLog.last.imageIndex, 32);
    api.failNextImageOnce = true;
    await seek(0);
    expect(
      find.byKey(const Key('reader-image-retry-0')).hitTestable(),
      findsOneWidget,
    );
    expect(api.savedAnchorsLog.last.imageIndex, 32);
  });

  for (final mode in ReadingMode.values) {
    testWidgets('已知尺寸长图 $mode：首屏可重试，成功显示前不覆盖进度', (tester) async {
      final api = await _openReader(
        tester,
        300,
        4500,
        restoredMode: mode,
        failFirst: true,
      );
      final retry = find.byKey(const Key('reader-image-retry-0'));
      expect(retry.hitTestable(), findsOneWidget);
      expect(api.savedAnchorsLog, isEmpty);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 500));
      expect(retry, findsNothing);
      expect(api.savedAnchorsLog.last.imageId, 'first');
      _expectMidline(tester, 0);
    });
  }

  testWidgets('长图读到一半：横滑越过半页后撤回，不重置图内位置', (tester) async {
    final api = await _openReader(
      tester,
      300,
      4500,
      restoredMode: ReadingMode.paged,
      relativeOffset: 0.6,
      pageCount: 2,
    );
    final gesture = await tester.startGesture(const Offset(40, 400));
    await gesture.moveBy(const Offset(25, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(270, 0));
    await tester.pump(const Duration(milliseconds: 500));
    final controller = tester
        .widget<PageView>(find.byType(PageView))
        .controller!;
    expect(controller.page, greaterThan(0.5));
    await gesture.moveBy(const Offset(-265, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.page, closeTo(0, 0.01));
    expect(api.savedAnchorsLog.every((a) => a.imageIndex == 0), isTrue);
    expect(api.savedAnchorsLog.last.relativeOffset, closeTo(0.6, 1 / 6750));
    _expectMidline(tester, 0.6);
  });

  testWidgets('页漫长图放大后能继续向下读，缩回适宽保留新位置', (tester) async {
    final api = await _openReader(tester, 300, 4500, pageCount: 2);
    Future<void> zoom() async {
      await tester.tapAt(const Offset(225, 400));
      await tester.pump(const Duration(milliseconds: 90));
      await tester.tapAt(const Offset(225, 400));
      await tester.pumpAndSettle();
    }

    await zoom();
    expect(
      tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer))
          .transformationController!
          .value
          .getMaxScaleOnAxis(),
      greaterThan(1),
    );
    for (var i = 0; i < 5; i++) {
      await _swipeAndMeasure(tester);
    }
    final offset = _visibleFraction(tester);
    expect(offset * 6750, greaterThan(_viewport.height));
    await zoom();
    _expectMidline(tester, offset);
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.savedAnchorsLog.last.relativeOffset, closeTo(offset, 1 / 6750));
  });

  for (final (label, width, height) in [('普通页', 600, 900), ('横跨页', 900, 600)]) {
    testWidgets('$label：默认页漫等比显示完整构图', (tester) async {
      await _openReader(tester, width, height);
      final frame = await _frame(tester);
      expect(frame.width, closeTo(_viewport.width, 1));
      final top = frame.column.indexOf(_red);
      final bottom = frame.column.lastIndexOf(_blue);
      expect(top, isNonNegative);
      expect(bottom, greaterThan(top));
      expect(bottom - top + 1, closeTo(frame.width * height / width, 2));
    });
  }
}
