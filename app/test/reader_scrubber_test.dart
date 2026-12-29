import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/reader_controls.dart';
import 'package:material_ui/material_ui.dart';

Widget _wrapTestApp({
  required Widget child,
  Size size = const Size(400, 800),
  double textScale = 1.0,
  bool disableAnimations = false,
}) {
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildJoveTheme(),
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
          disableAnimations: disableAnimations,
        ),
        child: Scaffold(body: child),
      ),
    ),
  );
}

Offset _scrubberPointAt(
  WidgetTester tester,
  double ratio, {
  double dyOffset = 0,
}) {
  final rect = tester.getRect(find.byKey(const Key('reader-lens-scrubber')));
  final trackWidth = rect.width - 24.0;
  return Offset(
    rect.left + 12.0 + trackWidth * ratio,
    rect.center.dy + dyOffset,
  );
}

List<SemanticsData> _collectSemanticsData(WidgetTester tester) {
  final root =
      tester.binding.rootPipelineOwner.semanticsOwner?.rootSemanticsNode;
  if (root == null) return const <SemanticsData>[];
  final out = <SemanticsData>[];
  void visit(SemanticsNode node) {
    out.add(node.getSemanticsData());
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(root);
  return out;
}

void main() {
  group('M3-3 / A4 章内精确滑轨映射与冻结契约', () {
    testWidgets('单张长图精确图内定位：拖/点到 25% 与 62% 及图顶', (tester) async {
      final previews = <ReaderScrubTarget?>[];
      final commits = <ReaderScrubTarget>[];
      final legacyCommits = <int>[];
      var cancelCount = 0;

      await tester.pumpWidget(
        _wrapTestApp(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: ReaderPageSlider(
                currentIndex: 0,
                totalCount: 1,
                reversed: false,
                mode: ReadingMode.webtoon,
                chapterIdentity: 'ch-single-long',
                stripPages: const <ReaderStripPageMetric>[
                  (height: 6200, measured: true),
                ],
                onPreviewChanged: (_) {},
                onPreviewTargetChanged: previews.add,
                onCommit: legacyCommits.add,
                onCommitTarget: commits.add,
                onCancel: () => cancelCount++,
              ),
            ),
          ),
        ),
      );

      // 1. 按下图顶 -> 拖动到 25% -> 松手提交
      final g1 = await tester.startGesture(_scrubberPointAt(tester, 0.0));
      await tester.pump();
      expect(find.text('第 1/1 张 · 图顶'), findsOneWidget);
      expect(commits, isEmpty);

      await g1.moveTo(_scrubberPointAt(tester, 0.25));
      await tester.pump();
      expect(find.text('第 1/1 张 · 图内 25%'), findsOneWidget);
      expect(previews.last, isNotNull);
      expect(previews.last!.imageIndex, 0);
      expect(previews.last!.relativeOffset, closeTo(0.25, 0.01));
      expect(commits, isEmpty);

      await g1.up();
      await tester.pump();
      expect(find.byKey(const Key('reader-scrub-preview-pill')), findsNothing);
      expect(commits, hasLength(1));
      expect(commits.single.imageIndex, 0);
      expect(commits.single.relativeOffset, closeTo(0.25, 0.01));
      expect(legacyCommits, <int>[0]);
      expect(cancelCount, 0);

      // 2. 直接点按 / 拖到滑轨 62% -> 验证预览标签与提交值
      final g2 = await tester.startGesture(_scrubberPointAt(tester, 0.62));
      await tester.pump();
      expect(find.text('第 1/1 张 · 图内 62%'), findsOneWidget);
      await g2.up();
      await tester.pump();

      expect(commits, hasLength(2));
      expect(commits.last.imageIndex, 0);
      expect(commits.last.relativeOffset, closeTo(0.62, 0.01));
      expect(cancelCount, 0);
    });

    testWidgets('多图实测高度权重（排除间隙）与非拖动状态拇指反算', (tester) async {
      ReaderScrubTarget? lastPreview;
      final commits = <ReaderScrubTarget>[];

      Widget buildSlider({
        int currentIndex = 0,
        double currentRelativeOffset = 0.0,
      }) {
        return _wrapTestApp(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: ReaderPageSlider(
                currentIndex: currentIndex,
                currentRelativeOffset: currentRelativeOffset,
                totalCount: 2,
                reversed: false,
                mode: ReadingMode.webtoon,
                chapterIdentity: 'ch-weighted',
                stripPages: const <ReaderStripPageMetric>[
                  (height: 1000, measured: true),
                  (height: 3000, measured: true),
                ],
                onPreviewChanged: (_) {},
                onPreviewTargetChanged: (t) => lastPreview = t,
                onCommit: (_) {},
                onCommitTarget: commits.add,
                onCancel: () {},
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(buildSlider());

      // 滑轨 50% -> 总高 4000 的 2000 处 -> 第 2 张图 (index 1) 的 1000/3000 = 33.33%
      final g = await tester.startGesture(_scrubberPointAt(tester, 0.50));
      await tester.pump();
      expect(lastPreview, isNotNull);
      expect(lastPreview!.imageIndex, 1);
      expect(lastPreview!.relativeOffset, closeTo(1.0 / 3.0, 0.01));
      expect(find.text('第 2/2 张 · 图内 33%'), findsOneWidget);

      await g.up();
      await tester.pump();
      expect(commits, hasLength(1));
      expect(commits.single.imageIndex, 1);
      expect(commits.single.relativeOffset, closeTo(1.0 / 3.0, 0.01));

      // 非拖动状态下，传入 currentIndex: 1, currentRelativeOffset: 1/3，验证拇指中心精确落在轨道 50%
      await tester.pumpWidget(
        buildSlider(currentIndex: 1, currentRelativeOffset: 1.0 / 3.0),
      );
      await tester.pump();
      final trackRect = tester.getRect(
        find.byKey(const Key('reader-lens-scrubber')),
      );
      final thumbFinder = find.descendant(
        of: find.byKey(const Key('reader-lens-scrubber')),
        matching: find.byType(AnimatedContainer),
      );
      final thumbRect = tester.getRect(thumbFinder);
      expect(thumbRect.center.dx, closeTo(trackRect.center.dx, 0.5));
    });

    testWidgets('存在未知图高时按图序等分映射且绝不显示估算整章百分比', (tester) async {
      ReaderScrubTarget? lastPreview;
      final commits = <ReaderScrubTarget>[];

      await tester.pumpWidget(
        _wrapTestApp(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: ReaderPageSlider(
                currentIndex: 0,
                totalCount: 2,
                reversed: false,
                mode: ReadingMode.webtoon,
                chapterIdentity: 'ch-unmeasured',
                stripPages: const <ReaderStripPageMetric>[
                  (height: 1000, measured: true),
                  (height: 580, measured: false),
                ],
                onPreviewChanged: (_) {},
                onPreviewTargetChanged: (t) => lastPreview = t,
                onCommit: (_) {},
                onCommitTarget: commits.add,
                onCancel: () {},
              ),
            ),
          ),
        ),
      );

      // 等分 2 段：25% -> 第 1 张图内 50%
      final g = await tester.startGesture(_scrubberPointAt(tester, 0.25));
      await tester.pump();
      expect(lastPreview!.imageIndex, 0);
      expect(lastPreview!.relativeOffset, closeTo(0.50, 0.01));
      expect(find.text('第 1/2 张 · 图内 50%'), findsOneWidget);

      // 拖到 81% -> (0.81 * 2 = 1.62) -> 第 2 张图内 62%
      await g.moveTo(_scrubberPointAt(tester, 0.81));
      await tester.pump();
      expect(lastPreview!.imageIndex, 1);
      expect(lastPreview!.relativeOffset, closeTo(0.62, 0.01));
      final pillText = tester
          .widget<Text>(
            find.descendant(
              of: find.byKey(const Key('reader-scrub-preview-pill')),
              matching: find.byType(Text),
            ),
          )
          .data!;
      expect(pillText, '第 2/2 张 · 图内 62%');
      expect(pillText.contains('81%'), isFalse);

      await g.up();
      await tester.pump();
      expect(commits.single.imageIndex, 1);
      expect(commits.single.relativeOffset, closeTo(0.62, 0.01));
    });

    testWidgets('拖动中异步补高冻结：注入新测量高度不改变当前手势下的映射与目标', (tester) async {
      ReaderScrubTarget? activePreview;
      final commits = <ReaderScrubTarget>[];
      var pages = const <ReaderStripPageMetric>[
        (height: 1000, measured: true),
        (height: 3000, measured: true),
      ];

      late StateSetter hostSetState;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            hostSetState = setState;
            return _wrapTestApp(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: ReaderPageSlider(
                    currentIndex: 0,
                    totalCount: 2,
                    reversed: false,
                    mode: ReadingMode.webtoon,
                    chapterIdentity: 'ch-freeze',
                    stripPages: pages,
                    onPreviewChanged: (_) {},
                    onPreviewTargetChanged: (t) => activePreview = t,
                    onCommit: (_) {},
                    onCommitTarget: commits.add,
                    onCancel: () {},
                  ),
                ),
              ),
            );
          },
        ),
      );

      // 按下并拖到 50%：基于 [1000, 3000] 快照 -> (imageIndex: 1, relativeOffset: 1/3)
      final g = await tester.startGesture(_scrubberPointAt(tester, 0.50));
      await tester.pump();
      expect(activePreview!.imageIndex, 1);
      expect(activePreview!.relativeOffset, closeTo(1.0 / 3.0, 0.01));
      expect(find.text('第 2/2 张 · 图内 33%'), findsOneWidget);

      // 拖动中途注入全新高度 [5000, 1000]（若未冻结，50% 会跳变成第 1 张 3000/5000 = 60%！）
      hostSetState(() {
        pages = const <ReaderStripPageMetric>[
          (height: 5000, measured: true),
          (height: 1000, measured: true),
        ];
      });
      await tester.pump();

      // 手指未动：手下预览目标与标签严禁跳变
      expect(activePreview!.imageIndex, 1);
      expect(activePreview!.relativeOffset, closeTo(1.0 / 3.0, 0.01));
      expect(find.text('第 2/2 张 · 图内 33%'), findsOneWidget);

      // 同一手势继续拖到 75%：仍使用冻结的 [1000, 3000]（3000px -> 第 2 张 2000/3000 = 66.7%）
      await g.moveTo(_scrubberPointAt(tester, 0.75));
      await tester.pump();
      expect(activePreview!.imageIndex, 1);
      expect(activePreview!.relativeOffset, closeTo(2.0 / 3.0, 0.01));

      await g.up();
      await tester.pump();
      expect(commits, hasLength(1));
      expect(commits.single.imageIndex, 1);
      expect(commits.single.relativeOffset, closeTo(2.0 / 3.0, 0.01));

      // 松手后的新一次手势才采用最新 [5000, 1000]（50% -> 3000/5000 = 第 1 张 60%）
      final gNext = await tester.startGesture(_scrubberPointAt(tester, 0.50));
      await tester.pump();
      expect(activePreview!.imageIndex, 0);
      expect(activePreview!.relativeOffset, closeTo(0.60, 0.01));
      await gNext.up();
      await tester.pump();
    });
  });

  group('M3-3 / A4 多路径撤销与打断保护', () {
    testWidgets('纵向拖出 >56px、第二指介入、退后台、工具栏收起、切章均 0 提交并清空预览', (tester) async {
      ReaderScrubTarget? currentPreview;
      final commits = <ReaderScrubTarget>[];
      final legacyCommits = <int>[];
      var cancelCount = 0;
      var visible = true;
      var chapterIdentity = 'ch-1';
      var chapterTitle = '第 1 话 潮汐初信';
      var cancelToken = 0;

      late StateSetter hostSetState;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            hostSetState = setState;
            return _wrapTestApp(
              child: ReaderChromeOverlay(
                visible: visible,
                bookTitle: '潮汐信箱',
                chapterTitle: chapterTitle,
                chapterIdentity: chapterIdentity,
                offlineReady: true,
                downloadingChapter: false,
                currentIndex: 0,
                totalCount: 1,
                currentRelativeOffset: 0.0,
                stripPages: const <ReaderStripPageMetric>[
                  (height: 5000, measured: true),
                ],
                previewIndex: currentPreview?.imageIndex,
                previewTarget: currentPreview,
                scrubCancelToken: cancelToken,
                mode: ReadingMode.webtoon,
                direction: ReadingDirection.vertical,
                orientationLock: 'auto',
                autoScrolling: false,
                autoScrollSpeed: 1,
                canGoPrevChapter: true,
                canGoNextChapter: true,
                onBack: () {},
                onDownloadChapter: () {},
                onToggleTheme: () {},
                onOpenToc: () {},
                onToggleMode: () {},
                onToggleDirection: () {},
                onToggleAutoScroll: () {},
                onChangeAutoScrollSpeed: (_) {},
                onCycleOrientation: () {},
                onOpenSettings: () {},
                onPrevChapter: () {},
                onNextChapter: () {},
                onPreviewChanged: (_) {},
                onPreviewTargetChanged: (target) {
                  setState(() => currentPreview = target);
                },
                onCommitIndex: legacyCommits.add,
                onCommitTarget: commits.add,
                onCancelScrub: () => cancelCount++,
              ),
            );
          },
        ),
      );

      // A. 纵向拖出超过 56px 取消
      final gOut = await tester.startGesture(_scrubberPointAt(tester, 0.40));
      await tester.pump();
      expect(currentPreview, isNotNull);
      expect(find.text('第 1/1 张 · 图内 40%'), findsOneWidget);

      await gOut.moveTo(_scrubberPointAt(tester, 0.40, dyOffset: -62));
      await tester.pump();
      expect(currentPreview, isNull);
      expect(find.text('松手取消定位'), findsOneWidget);

      await gOut.up();
      await tester.pump();
      expect(find.text('松手取消定位'), findsNothing);
      expect(commits, isEmpty);
      expect(legacyCommits, isEmpty);
      expect(cancelCount, 1);

      // B. 第二指按下介入：立即撤销，且在全部手指抬起前绝不误提交
      final gFirst = await tester.startGesture(_scrubberPointAt(tester, 0.30));
      await tester.pump();
      expect(currentPreview, isNotNull);

      final gSecond = await tester.startGesture(_scrubberPointAt(tester, 0.70));
      await tester.pump();
      expect(currentPreview, isNull);
      expect(cancelCount, 2);

      await gFirst.moveTo(_scrubberPointAt(tester, 0.80));
      await tester.pump();
      await gSecond.up();
      await tester.pump();
      await gFirst.moveTo(_scrubberPointAt(tester, 0.90));
      await tester.pump();
      await gFirst.up();
      await tester.pump();
      expect(commits, isEmpty);
      expect(legacyCommits, isEmpty);
      expect(cancelCount, 2);

      // C. 拖动中退后台 AppLifecycleState.paused
      final gPaused = await tester.startGesture(_scrubberPointAt(tester, 0.55));
      await tester.pump();
      expect(currentPreview, isNotNull);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(currentPreview, isNull);
      expect(cancelCount, 3);

      await gPaused.moveTo(_scrubberPointAt(tester, 0.65));
      await gPaused.up();
      await tester.pump();
      expect(commits, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      // D. 拖动中 visible: false 收起工具栏
      final gHide = await tester.startGesture(_scrubberPointAt(tester, 0.45));
      await tester.pump();
      expect(currentPreview, isNotNull);

      hostSetState(() => visible = false);
      await tester.pump();
      expect(currentPreview, isNull);
      expect(cancelCount, 4);

      await gHide.up();
      await tester.pump();
      expect(commits, isEmpty);

      hostSetState(() => visible = true);
      await tester.pumpAndSettle();

      // E. 拖动中 chapterIdentity 切换 & scrubCancelToken 打断
      final gChapter = await tester.startGesture(
        _scrubberPointAt(tester, 0.50),
      );
      await tester.pump();
      expect(currentPreview, isNotNull);

      hostSetState(() {
        chapterIdentity = 'ch-2';
        chapterTitle = '第 2 话 远岸灯塔';
      });
      await tester.pump();
      expect(currentPreview, isNull);
      expect(cancelCount, 5);
      expect(find.text('第 2 话 远岸灯塔'), findsOneWidget);

      await gChapter.up();
      await tester.pump();
      expect(commits, isEmpty);

      final gToken = await tester.startGesture(_scrubberPointAt(tester, 0.35));
      await tester.pump();
      expect(currentPreview, isNotNull);
      hostSetState(() => cancelToken++);
      await tester.pump();
      expect(currentPreview, isNull);
      expect(cancelCount, 6);
      await gToken.up();
      await tester.pump();
      expect(commits, isEmpty);
    });
  });

  group('M3-3 / A4 隐藏层不拦手、语义焦点释放、目录与极端布局', () {
    testWidgets('工具栏收起第一帧（退场动画期间）即释放命中、焦点和语义，悬浮胶囊不改变几何', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        var visible = true;
        var canvasTaps = 0;
        var overlayBackTaps = 0;
        var overlayTocTaps = 0;
        final scrollCtrl = ScrollController();

        late StateSetter hostSetState;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return _wrapTestApp(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => canvasTaps++,
                      child: ListView.builder(
                        key: const Key('reader-mock-canvas'),
                        controller: scrollCtrl,
                        itemCount: 30,
                        itemBuilder: (_, i) =>
                            SizedBox(height: 120, child: Text('画布格 $i')),
                      ),
                    ),
                    ReaderChromeOverlay(
                      visible: visible,
                      bookTitle: '夜航线',
                      chapterTitle: '第 1 话',
                      chapterIdentity: 'ch-1',
                      offlineReady: false,
                      downloadingChapter: false,
                      currentIndex: 2,
                      totalCount: 8,
                      previewIndex: null,
                      mode: ReadingMode.paged,
                      direction: ReadingDirection.rtl,
                      orientationLock: 'auto',
                      autoScrolling: false,
                      autoScrollSpeed: 1,
                      canGoPrevChapter: true,
                      canGoNextChapter: true,
                      onBack: () => overlayBackTaps++,
                      onDownloadChapter: () {},
                      onToggleTheme: () {},
                      onOpenToc: () => overlayTocTaps++,
                      onToggleMode: () {},
                      onToggleDirection: () {},
                      onToggleAutoScroll: () {},
                      onChangeAutoScrollSpeed: (_) {},
                      onCycleOrientation: () {},
                      onOpenSettings: () {},
                      onPrevChapter: () {},
                      onNextChapter: () {},
                      onPreviewChanged: (_) {},
                      onCommitIndex: (_) {},
                      onCancelScrub: () {},
                    ),
                  ],
                ),
              );
            },
          ),
        );

        // 工具栏可见时记录按钮坐标与底栏几何，且语义树含工具栏按钮
        final backPos = tester.getCenter(
          find.byKey(const Key('reader-back-button')),
        );
        final tocPos = tester.getCenter(
          find.byKey(const Key('reader-toc-button')),
        );
        final dockRectBefore = tester.getRect(
          find.byKey(const ValueKey('reader-bottom-dock')),
        );
        final canvasRectBefore = tester.getRect(
          find.byKey(const Key('reader-mock-canvas')),
        );
        expect(find.semantics.byLabel('返回'), findsOne);
        expect(find.semantics.byLabel('目录'), findsOne);
        expect(find.semantics.byLabel('上一话'), findsOne);
        expect(find.semantics.byLabel('章节进度滑轨'), findsOne);

        // 页漫 RTL 拖动预览：悬浮胶囊显示「第 X / 8 页」且不挤动底栏或正文几何
        final gDrag = await tester.startGesture(_scrubberPointAt(tester, 0.0));
        await tester.pump();
        expect(find.text('第 8 / 8 页'), findsOneWidget);
        expect(
          tester.getRect(find.byKey(const ValueKey('reader-bottom-dock'))),
          dockRectBefore,
        );
        expect(
          tester.getRect(find.byKey(const Key('reader-mock-canvas'))),
          canvasRectBefore,
        );
        await gDrag.up();
        await tester.pump();

        // 让返回按钮内部的真实 Focus 节点先获得焦点
        final backIcon = find.descendant(
          of: find.byKey(const Key('reader-back-button')),
          matching: find.byType(Icon),
        );
        final backFocusNode = Focus.of(
          tester.element(backIcon),
          scopeOk: false,
        );
        backFocusNode.requestFocus();
        await tester.pump();
        expect(backFocusNode.hasPrimaryFocus, isTrue);

        // 收起工具栏，仅推进 40ms（仍处于 170ms 退场动画途中！）
        hostSetState(() => visible = false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 40));

        // 1. 语义节点已立即从真实读屏语义树移除（含顶栏、底栏与滑轨）
        expect(find.semantics.byLabel('返回'), findsNothing);
        expect(find.semantics.byLabel('目录'), findsNothing);
        expect(find.semantics.byLabel('上一话'), findsNothing);
        expect(find.semantics.byLabel('章节进度滑轨'), findsNothing);
        final hiddenNodes = _collectSemanticsData(tester);
        expect(hiddenNodes.any((d) => d.label.contains('返回')), isFalse);
        expect(hiddenNodes.any((d) => d.label.contains('目录')), isFalse);
        expect(hiddenNodes.any((d) => d.label.contains('章节进度滑轨')), isFalse);

        // 2. 焦点已在退场第一帧立即释放且不可再被聚焦
        expect(backFocusNode.hasFocus, isFalse);
        expect(backFocusNode.canRequestFocus, isFalse);

        // 3. 原返回键与原底栏按钮位置立即穿透到底层漫画画布，可点可滚
        await tester.tapAt(backPos);
        await tester.pump();
        await tester.tapAt(tocPos);
        await tester.pump();
        expect(overlayBackTaps, 0);
        expect(overlayTocTaps, 0);
        expect(canvasTaps, 2);

        await tester.dragFrom(tocPos, const Offset(0, -180));
        await tester.pump();
        expect(scrollCtrl.offset, greaterThan(100));
        scrollCtrl.dispose();
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('ReaderTocDrawer 优先按 currentChapterKey 匹配并对失效未下载章节禁用点击', (
      tester,
    ) async {
      final selected = <ChapterSummary>[];
      const chapters = <ChapterSummary>[
        ChapterSummary(
          id: '101',
          index: 0,
          title: '第 1 话 汉化甲版',
          chapterKey: 'ed-a:101',
        ),
        ChapterSummary(
          id: '101',
          index: 1,
          title: '第 1 话 汉化乙版',
          chapterKey: 'ed-b:101',
        ),
        ChapterSummary(
          id: '102',
          index: 2,
          title: '第 2 话 远端已删未缓存',
          chapterKey: 'ed-b:102',
          missing: true,
          downloaded: false,
        ),
        ChapterSummary(
          id: '103',
          index: 3,
          title: '第 3 话 远端已删但已离线',
          chapterKey: 'ed-b:103',
          missing: true,
          downloaded: true,
        ),
      ];

      await tester.pumpWidget(
        _wrapTestApp(
          child: ReaderTocDrawer(
            chapters: chapters,
            currentChapterId: '101',
            currentChapterKey: 'ed-b:101',
            onSelect: selected.add,
            onClose: () {},
          ),
        ),
      );

      // 优先按 chapterKey 精确选中乙版（w700），甲版虽同 id 但不误高亮（w500）
      final titleA = tester.widget<Text>(find.text('第 1 话 汉化甲版'));
      final titleB = tester.widget<Text>(find.text('第 1 话 汉化乙版'));
      expect(titleA.style?.fontWeight, FontWeight.w500);
      expect(titleB.style?.fontWeight, FontWeight.w700);

      // missing && !downloaded 展示「来源已移除」且点击禁用
      expect(find.text('来源已移除'), findsOneWidget);
      await tester.tap(find.text('第 2 话 远端已删未缓存'));
      await tester.pump();
      expect(selected, isEmpty);

      // missing && downloaded 仍允许正常点击阅读
      await tester.tap(find.text('第 3 话 远端已删但已离线'));
      await tester.pump();
      expect(selected, hasLength(1));
      expect(selected.single.id, '103');

      // currentChapterKey 为空时回退按 currentChapterId 匹配（向后兼容旧目录）
      await tester.pumpWidget(
        _wrapTestApp(
          child: ReaderTocDrawer(
            chapters: const <ChapterSummary>[
              ChapterSummary(id: '201', index: 0, title: '旧目录第 1 话'),
              ChapterSummary(id: '202', index: 1, title: '旧目录第 2 话'),
            ],
            currentChapterId: '202',
            onSelect: (_) {},
            onClose: () {},
          ),
        ),
      );
      expect(
        tester.widget<Text>(find.text('旧目录第 2 话')).style?.fontWeight,
        FontWeight.w700,
      );
    });

    testWidgets('极端窄屏大字 (320×640 @ 1.6x)、横屏 (800×390) 与减弱动效零溢出可操作', (
      tester,
    ) async {
      final profiles = <({Size size, double scale, bool reduceMotion})>[
        (size: const Size(320, 640), scale: 1.6, reduceMotion: false),
        (size: const Size(800, 390), scale: 1.2, reduceMotion: false),
        (size: const Size(320, 640), scale: 1.6, reduceMotion: true),
      ];

      for (final profile in profiles) {
        await tester.binding.setSurfaceSize(profile.size);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var showSettings = false;
        var showToc = false;
        var visible = true;
        var mode = ReadingMode.paged;
        var settings = const AppSettings();
        ReaderScrubTarget? committed;

        late StateSetter hostSetState;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              hostSetState = setState;
              return _wrapTestApp(
                size: profile.size,
                textScale: profile.scale,
                disableAnimations: profile.reduceMotion,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ReaderChromeOverlay(
                      visible: visible,
                      bookTitle: '超长书名测试：潮汐信箱与夜航线的跨海来信纪事',
                      chapterTitle: '第 128 话 窄屏大字号与横屏边界压力验证章节',
                      chapterIdentity: 'ch-128',
                      offlineReady: true,
                      downloadingChapter: false,
                      currentIndex: 0,
                      totalCount: 120,
                      previewIndex: null,
                      mode: mode,
                      direction: ReadingDirection.ltr,
                      orientationLock: 'portrait',
                      autoScrolling: true,
                      autoScrollSpeed: 2,
                      canGoPrevChapter: true,
                      canGoNextChapter: true,
                      onBack: () {},
                      onDownloadChapter: () {},
                      onToggleTheme: () {},
                      onOpenToc: () => setState(() => showToc = true),
                      onToggleMode: () => setState(() {
                        mode = mode == ReadingMode.paged
                            ? ReadingMode.webtoon
                            : ReadingMode.paged;
                      }),
                      onToggleDirection: () {},
                      onToggleAutoScroll: () {},
                      onChangeAutoScrollSpeed: (_) {},
                      onCycleOrientation: () {},
                      onOpenSettings: () => setState(() => showSettings = true),
                      onPrevChapter: () {},
                      onNextChapter: () {},
                      onPreviewChanged: (_) {},
                      onCommitIndex: (_) {},
                      onCommitTarget: (t) => committed = t,
                      onCancelScrub: () {},
                    ),
                    if (showSettings)
                      ReaderSettingsSheet(
                        mode: mode,
                        direction: ReadingDirection.ltr,
                        settings: settings,
                        onSelectModeAndDirection: (m, _, {gap}) {
                          setState(() => mode = m);
                        },
                        onSettingsChanged: (next) {
                          setState(() => settings = next);
                        },
                        onPreview: (next) {
                          setState(() => settings = next);
                        },
                        onClose: () => setState(() => showSettings = false),
                      ),
                    if (showToc)
                      ReaderTocDrawer(
                        chapters: const <ChapterSummary>[
                          ChapterSummary(
                            id: 'c1',
                            index: 0,
                            title: '第 1 话 极窄视口超长章节标题防溢出检查',
                            chapterKey: 'k1',
                            downloaded: true,
                          ),
                          ChapterSummary(
                            id: 'c2',
                            index: 99,
                            title: '第 100 话 已下架失效章节',
                            chapterKey: 'k2',
                            missing: true,
                            downloaded: false,
                          ),
                        ],
                        currentChapterId: 'c1',
                        currentChapterKey: 'k1',
                        onSelect: (_) => setState(() => showToc = false),
                        onClose: () => setState(() => showToc = false),
                      ),
                  ],
                ),
              );
            },
          ),
        );

        expect(tester.takeException(), isNull);

        // 切换为条漫并拖动滑轨定位，在减弱动效下单帧 pump 即可完成
        await tester.tap(find.byKey(const Key('reader-mode-button')));
        await tester.pump();
        expect(tester.takeException(), isNull);

        final g = await tester.startGesture(_scrubberPointAt(tester, 0.50));
        await tester.pump();
        expect(tester.takeException(), isNull);
        await g.up();
        await tester.pump();
        expect(committed, isNotNull);

        // 打开设置面板并遍历 3 个 Tab
        await tester.tap(find.byKey(const Key('reader-settings-button')));
        await tester.pump();
        expect(tester.takeException(), isNull);
        for (final tabIdx in <int>[1, 2, 0]) {
          await tester.tap(find.byKey(Key('reader-settings-tab-$tabIdx')));
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
        hostSetState(() => showSettings = false);
        await tester.pump();

        // 打开目录抽屉并操作排序与关闭
        await tester.tap(find.byKey(const Key('reader-toc-button')));
        await tester.pump();
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('正序'));
        await tester.pump();
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(const Key('reader-toc-close')));
        await tester.pump();
        expect(showToc, isFalse);

        // 减弱动效下收起工具栏单帧即刻到位
        hostSetState(() => visible = false);
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
    });
  });
}
