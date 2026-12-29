import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/reader/strip_window.dart';

// 沿用《潮汐信箱》的两话几何，原图由纯色正文与第三张 62% 的黄标代替。
const _tide = [3000, 3700, 6200, 2750, 3410];
const _scene = Key('strip-scene');

ChapterManifest _chapter(
  int number, {
  List<int> heights = _tide,
  String book = 'tide',
  String edition = 'zh',
  String revision = 'r1',
  String token = 'token',
}) => ChapterManifest(
  sourceId: 'local',
  bookId: book,
  bookKey: 'local::$book',
  chapterId: 'chapter$number',
  chapterTitle: '第 $number 话',
  editionKey: edition,
  chapterKey: edition.isEmpty ? '' : 'c$number',
  revision: revision,
  offline: false,
  pages: [
    for (var i = 0; i < heights.length; i++)
      PageEntry(
        imageId: 'p$i',
        index: i,
        width: heights[i] == 0 ? 0 : 1080,
        height: heights[i],
        imageToken: '$token-$number-$i',
        offlineReady: false,
      ),
  ],
);

void _attach(
  StripWindow window,
  ChapterManifest chapter, {
  bool before = false,
}) {
  expect(
    window.attach(
      chapter,
      from: before ? window.chapters.first : window.chapters.last,
      direction: before ? -1 : 1,
      expectedKey: chapter.chapterKey,
    ),
    isTrue,
  );
}

StripLayout _frame(StripWindow window) =>
    window.layout(width: 400, viewportHeight: 800);

Finder _tile(String chapter, int page) => find.byKey(Key('$chapter-$page'));

Future<void> _render(
  WidgetTester tester,
  StripScrollController controller,
  StripLayout layout, {
  StripTarget? target,
  double width = 400,
  Set<StripPageId>? built,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, layout.viewportHeight);
  controller.updateLayout(layout, target: target);
  await tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: RepaintBoundary(
        key: _scene,
        child: CustomScrollView(
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          controller: controller,
          slivers: [
            layout.sliver((context, span) {
              built?.add(span.id);
              return Stack(
                key: Key('${span.chapter.chapterKey}-${span.page.index}'),
                fit: StackFit.expand,
                children: [
                  ColoredBox(
                    color: span.measured
                        ? const Color(0xff153a59)
                        : const Color(0xff777777),
                  ),
                  if (span.page.index == 2 && span.measured)
                    Positioned(
                      top: span.height * .62 - 3,
                      height: 6,
                      left: 0,
                      right: 0,
                      child: const ColoredBox(color: Color(0xffffe000)),
                    ),
                ],
              );
            }),
          ],
        ),
      ),
    ),
  );
  expect(controller.layout, same(layout));
  expect(
    controller.position.maxScrollExtent,
    closeTo(layout.maxScrollExtent, 1e-6),
  );
}

StripScrollController _controller(WidgetTester tester) {
  final controller = StripScrollController();
  addTearDown(controller.dispose);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  return controller;
}

void _checkLine(
  WidgetTester tester,
  String chapter,
  int index,
  double fraction,
) {
  final tile = tester.getRect(_tile(chapter, index));
  final center = tester.getCenter(find.byKey(_scene));
  expect(tile.top + tile.height * fraction, closeTo(center.dy, 1));
}

Future<void> _checkMarker(WidgetTester tester) async {
  _checkLine(tester, 'c2', 2, .62);
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_scene),
  );
  final pixel = await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final i = (image.height ~/ 2 * image.width + image.width ~/ 2) * 4;
      return bytes!.getUint32(i);
    } finally {
      image.dispose();
    }
  });
  expect(pixel, 0xffe000ff);
}

void main() {
  test('按书、译本、章键、清单修订和原图定位，不用临时句柄或同号页越界认领', () {
    final chapter = _chapter(2);
    final window = StripWindow(chapter);
    final layout = _frame(window);
    final span = layout.spans[2];
    final signed = _chapter(2, token: 'new');
    expect(layout.byId(stripPageId(signed, signed.pages[2])), same(span));
    for (final other in [
      _chapter(1),
      _chapter(2, edition: 'raw'),
      _chapter(2, book: 'other'),
      _chapter(2, revision: 'r2'),
    ]) {
      expect(layout.byId(stripPageId(other, other.pages[2])), isNull);
    }
    for (final fraction in [double.nan, double.infinity, -.01, 1.01]) {
      expect(layout.locate(span.target(fraction)), isNull);
    }
    expect(layout.locate(span.target())!.pixels, span.top);
    expect(
      layout.locate(span.target(.62))!.pixels,
      closeTo((6700 + 6200 * .62) * 400 / 1080 - 400, 1e-6),
    );
    expect(layout.locate(layout.spans.first.target(.01)), (
      pixels: 0.0,
      pending: false,
    ));
    expect(
      layout.locate(layout.spans.last.target(1))!.pixels,
      layout.maxScrollExtent,
    );
  });

  test('孤立旧副本、缺话、异版、空表、旧回包与重复接入均不改变窗口', () {
    final first = _chapter(1);
    final window = StripWindow(first);
    for (final invalid in [
      _chapter(3),
      _chapter(2, edition: 'raw'),
      _chapter(2, book: 'other'),
      _chapter(2, heights: []),
      _chapter(2, revision: ''),
    ]) {
      expect(
        window.attach(invalid, from: first, direction: 1, expectedKey: 'c2'),
        isFalse,
      );
    }
    final next = _chapter(2);
    expect(
      window.attach(next, from: _chapter(1), direction: 1, expectedKey: 'c2'),
      isFalse,
    );
    expect(window.chapters, [first]);
    _attach(window, next);
    expect(
      window.attach(next, from: first, direction: 1, expectedKey: 'c2'),
      isFalse,
    );
    expect(
      window.attach(_chapter(3), from: next, direction: 1, expectedKey: 'c3'),
      isFalse,
    );
    final end = _frame(window);
    window.retainVisible(end.visible(end.maxScrollExtent));
    expect(
      window.attach(
        _chapter(1, revision: 'r2'),
        from: next,
        direction: 1,
        expectedKey: 'c1',
      ),
      isFalse,
    );
    expect(window.chapters, [first, next]);
    final legacy = _chapter(1, edition: '');
    final single = StripWindow(legacy);
    expect(_frame(single).spans, hasLength(5));
    expect(
      single.attach(next, from: legacy, direction: 1, expectedKey: 'c2'),
      isFalse,
    );
  });

  test('长流两端轮流接入：每轮保留可见章与回看邻章，不递归扩展或累积', () {
    final window = StripWindow(_chapter(1));
    for (final direction in [1, -1, 1, -1]) {
      for (var i = 2; i <= 60; i++) {
        final before = direction < 0;
        final number = before ? 61 - i : i;
        if (!window.chapters.any((c) => c.chapterKey == 'c$number')) {
          _attach(window, _chapter(number), before: before);
        }
        expect(window.chapters.length, lessThanOrEqualTo(3));
        final layout = _frame(window);
        final offset = before ? 0.0 : layout.maxScrollExtent;
        final visible = layout.visible(offset);
        expect(visible.first.chapter.chapterKey, 'c$number');
        window.retainVisible(visible);
        expect(window.chapters.length, 2);
      }
    }
  });

  test('间隙不算正文，接缝左闭右开，未测量页不抢话也不产生正式位置', () {
    final window = StripWindow(_chapter(1, heights: [1080, 1080, 0]));
    final layout = window.layout(width: 400, viewportHeight: 100, gap: 8);
    expect(layout.extent, closeTo(400 * 3.45 + 16, 1e-8));
    expect(layout.visible(308).single.page.index, 0);
    expect(layout.visible(400).single.page.index, 1);
    expect(layout.center(350), isNull);
    expect(layout.center(357), isNull);
    expect(layout.center(358)!.page.index, 1);
    expect(layout.center(800), isNull);
    expect(layout.locate(layout.spans.last.target(.62))!.pending, isTrue);
    expect(_frame(window).center(0)!.page.index, 1);
  });

  testWidgets('前章慢到时仍能拖动，插入和上方两图同帧补高后不顶走刚读的那一格', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(_chapter(2, heights: [0, 0, 6200, 2750, 3410]));
    final first = _frame(window);
    await _render(tester, controller, first, target: first.spans[2].target(.4));
    final gesture = await tester.startGesture(const Offset(200, 600));
    await gesture.moveBy(const Offset(0, -150));
    await tester.pump();
    final top = tester.getTopLeft(_tile('c2', 2)).dy;
    final newest = controller.anchor!.relativeOffset;
    expect(newest, greaterThan(.4));
    final element = tester.element(_tile('c2', 2));
    _attach(window, _chapter(1), before: true);
    final next = window.layout(
      width: 400,
      viewportHeight: 800,
      gap: 8,
      aspectOf: (page) => _tide[page.index] / 1080,
    );
    var notifications = 0;
    controller.addListener(() => notifications++);
    await _render(tester, controller, next);
    expect(notifications, 0);
    expect(tester.element(_tile('c2', 2)), same(element));
    expect(tester.getTopLeft(_tile('c2', 2)).dy, closeTo(top, 1));
    _checkLine(tester, 'c2', 2, newest);
    await gesture.moveBy(const Offset(0, -70));
    await tester.pump();
    expect(tester.getTopLeft(_tile('c2', 2)).dy, closeTo(top - 70, 1));
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('图内 62% 实际像素：主动滚动后横竖旋转、裁撤上方章节及重开', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(_chapter(1));
    _attach(window, _chapter(2));
    final portrait = _frame(window);
    await _render(tester, controller, portrait);
    final target = portrait.spans[7].target(.62);
    controller.jumpTo(portrait.locate(target)!.pixels);
    await tester.pump();
    await _checkMarker(tester);
    expect(controller.anchor!.relativeOffset, closeTo(.62, 1e-8));
    window.retainVisible(portrait.visible(controller.offset));
    _attach(window, _chapter(3));
    final landscape = window.layout(width: 800, viewportHeight: 400, gap: 8);
    await _render(tester, controller, landscape, width: 800);
    await _checkMarker(tester);
    await _render(tester, controller, _frame(window));
    await _checkMarker(tester);
    final saved = controller.anchor!;
    final next = controller.layout!.spans[12].target(.62);
    controller.jumpTo(controller.layout!.locate(next)!.pixels);
    await tester.pump();
    final before = tester.getRect(_tile('c3', 2));
    expect(
      window.retainVisible(controller.layout!.visible(controller.offset)),
      isTrue,
    );
    await _render(tester, controller, _frame(window));
    expect(window.chapters.map((c) => c.chapterKey), ['c2', 'c3']);
    expect(tester.getRect(_tile('c3', 2)).top, closeTo(before.top, 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await _render(
      tester,
      _controller(tester),
      _frame(StripWindow(_chapter(2))),
      target: saved,
    );
    await _checkMarker(tester);
  });

  testWidgets('同屏多短话全保留，明确选话不被中线抢走，用户滑动后恢复中线归属', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(_chapter(1, heights: [405]));
    for (var i = 2; i <= 7; i++) {
      _attach(window, _chapter(i, heights: [405]));
      final frame = _frame(window);
      window.retainVisible(frame.visible(0));
    }
    final layout = _frame(window);
    await _render(
      tester,
      controller,
      layout,
      target: layout.spans.first.target(),
    );
    expect(layout.visible(0).length, 6);
    expect(layout.center(0)!.chapter.chapterKey, 'c3');
    expect(controller.current!.chapter.chapterKey, 'c1');
    expect(controller.anchor!.relativeOffset, 0);
    for (var i = 1; i <= 6; i++) {
      expect(tester.getRect(_tile('c$i', 0)).height, 150);
    }
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -150));
    await tester.pumpAndSettle();
    expect(controller.current!.chapter.chapterKey, 'c4');
    expect(window.retainVisible(layout.visible(controller.offset)), isFalse);
    expect(window.chapters, hasLength(7));
  });

  testWidgets('布局目标属于旧修订时不返回首张位置，重选有效目标才恢复', (tester) async {
    final controller = _controller(tester);
    final old = _frame(StripWindow(_chapter(1)));
    final next = _frame(StripWindow(_chapter(1, revision: 'r2')));
    expect(
      controller.updateLayout(next, target: old.spans[2].target(.62)),
      isFalse,
    );
    await _render(tester, controller, next);
    expect(controller.current, isNull);
    expect(controller.anchor, isNull);
    final selected = next.spans[2].target(.25);
    await _render(tester, controller, next, target: selected);
    expect(controller.anchor, selected);
    _checkLine(tester, 'c1', 2, .25);
  });

  testWidgets('同一布局可重新选图内目标，用户接管后间隙不写，接缝不与图顶混用', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(_chapter(2, heights: [16200, 16200]));
    final layout = _frame(window);
    for (final fraction in [.25, .62]) {
      final target = layout.spans.first.target(fraction);
      await _render(tester, controller, layout, target: target);
      expect(controller.anchor, target);
      _checkLine(tester, 'c2', 0, fraction);
    }
    controller.jumpTo(5600);
    await tester.pump();
    expect(controller.current!.page.index, 1);
    expect(layout.locate(controller.anchor!)!.pixels, closeTo(5600, 1));
    final spaced = window.layout(width: 400, viewportHeight: 800, gap: 8);
    controller.updateLayout(spaced);
    expect(controller.anchor, isNull);
    await _render(tester, controller, spaced);
    controller.jumpTo(5604);
    await tester.pump();
    expect(controller.current, isNull);
    expect(controller.anchor, isNull);
  });

  testWidgets('自然滚动后旋转撞上临时章界，保留原位置到前话实际接入', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(_chapter(2));
    final landscape = window.layout(
      width: 800,
      viewportHeight: 400,
      hasPrevious: true,
    );
    await _render(tester, controller, landscape, width: 800);
    controller.jumpTo(landscape.spans.first.height * .15 - 200);
    await tester.pump();
    expect(controller.anchor!.relativeOffset, closeTo(.15, 1e-8));
    await _render(
      tester,
      controller,
      window.layout(width: 400, viewportHeight: 800, hasPrevious: true),
    );
    expect(controller.offset, 0);
    expect(controller.anchor, isNull);
    _attach(window, _chapter(1), before: true);
    await _render(tester, controller, _frame(window));
    _checkLine(tester, 'c2', 0, .15);
    expect(controller.anchor!.relativeOffset, closeTo(.15, 1e-8));
  });

  testWidgets('双向临时章界：90% 与 10% 先夹紧不写，邻话补齐后重新对准中线', (tester) async {
    for (final previous in [false, true]) {
      final controller = _controller(tester);
      final window = StripWindow(_chapter(previous ? 2 : 1));
      final first = window.layout(
        width: 400,
        viewportHeight: 800,
        hasPrevious: previous,
        hasNext: !previous,
      );
      final target = previous
          ? first.spans.first.target(.10)
          : first.spans.last.target(.90);
      await _render(tester, controller, first, target: target);
      expect(controller.anchor, isNull);
      _attach(window, _chapter(previous ? 1 : 2), before: previous);
      await _render(tester, controller, _frame(window));
      expect(controller.anchor, target);
      _checkLine(
        tester,
        target.id.chapterKey,
        previous ? 0 : 4,
        target.relativeOffset,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('占位仅存图内像素，主动拖动撤回待定位，真高回来不再重放旧百分比', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(_chapter(2, heights: [1080, 0, 3000]));
    final first = _frame(window);
    await _render(
      tester,
      controller,
      first,
      target: first.spans[1].target(.62),
    );
    expect(controller.anchor, isNull);
    expect(controller.current, isNull);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -100));
    await tester.pumpAndSettle();
    final local = 400 - tester.getTopLeft(_tile('c2', 1)).dy;
    await _render(
      tester,
      controller,
      window.layout(width: 400, viewportHeight: 800, aspectOf: (_) => 15),
    );
    expect(controller.anchor!.relativeOffset, closeTo(local / 6000, 1e-8));
    expect(tester.getTopLeft(_tile('c2', 1)).dy, closeTo(400 - local, 1));
  });

  testWidgets('总高不变仍校正，前插保留惯性，测试后续自然滑进下一话再反向回看', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(_chapter(2, heights: [0, 6200, 0]));
    StripLayout mixed(double a) => window.layout(
      width: 400,
      viewportHeight: 800,
      aspectOf: (page) => page.index == 0 ? a : 6 - a,
    );
    final first = mixed(2);
    await _render(tester, controller, first, target: first.spans[1].target(.4));
    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, -150),
      1200,
    );
    await tester.pump(const Duration(milliseconds: 16));
    expect(controller.position.isScrollingNotifier.value, isTrue);
    final top = tester.getTopLeft(_tile('c2', 1)).dy;
    await _render(tester, controller, mixed(4));
    expect(tester.getTopLeft(_tile('c2', 1)).dy, closeTo(top, 1));
    _attach(window, _chapter(1), before: true);
    await _render(tester, controller, mixed(4));
    expect(tester.getTopLeft(_tile('c2', 1)).dy, closeTo(top, 1));
    expect(controller.position.isScrollingNotifier.value, isTrue);
    await tester.pump(const Duration(milliseconds: 90));
    expect(tester.getTopLeft(_tile('c2', 1)).dy, lessThan(top - 10));
    await tester.pumpAndSettle();
    final seam = controller.layout!.spans[5].top;
    controller.jumpTo(seam - 650);
    await tester.pump();
    expect(controller.current!.chapter.chapterKey, 'c1');
    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, -160),
      900,
    );
    await tester.pumpAndSettle();
    expect(controller.current!.chapter.chapterKey, 'c2');
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 590));
    await tester.pumpAndSettle();
    expect(controller.current!.chapter.chapterKey, 'c1');
  });

  testWidgets('300 页混排与 1:15 长图：往返不预建整章，精确总高和可见范围不漂移', (tester) async {
    final controller = _controller(tester);
    final window = StripWindow(
      _chapter(
        1,
        heights: List.generate(300, (i) => [1440, 720, 16200][i % 3]),
      ),
    );
    final layout = window.layout(width: 400, viewportHeight: 800, gap: 8);
    final built = <StripPageId>{};
    await _render(tester, controller, layout, built: built);
    expect(layout.extent, closeTo(680000 + 299 * 8, 1e-6));
    for (final page in [299, 2, 152, 299, 2, 152, 299]) {
      built.clear();
      final target = layout.spans[page].target(.62);
      controller.jumpTo(layout.locate(target)!.pixels);
      await tester.pump();
      expect(layout.visible(controller.offset).single.page.index, page);
      expect(controller.current!.id, target.id);
      _checkLine(tester, 'c1', page, .62);
      expect(tester.getSize(_tile('c1', page)), const Size(400, 6000));
      expect(built.length, lessThan(10));
    }
  });
}
