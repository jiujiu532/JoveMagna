import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _viewport = Size(400, 800);
const _scene = Key('m3-e2e-scene');

Future<Uint8List> _makeMarkedPng({
  required int width,
  required int height,
  Color bg = const Color(0xFF1A2F4A),
  List<(double ratio, Color color)> bands = const [],
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawColor(bg, ui.BlendMode.src);
  for (final (ratio, color) in bands) {
    final bandHeight = (height * 0.012).clamp(6.0, 48.0);
    canvas.drawRect(
      Rect.fromLTWH(
        0,
        (height * ratio - bandHeight / 2).clamp(0.0, height - bandHeight),
        width.toDouble(),
        bandHeight,
      ),
      ui.Paint()..color = color,
    );
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer
        .asUint8List();
  } finally {
    image.dispose();
  }
}

class _E2ELibrary extends Fake implements LibraryApi {
  final marks = <String>[];
  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  }) async {
    marks.add('${chapters.single.id}:$mode');
  }
}

class _E2EReaderSession implements ReaderApi {
  _E2EReaderSession({
    required this.manifests,
    required this.images,
    this.library,
    this.onlineChapters = const <String>{},
  });

  final Map<String, ChapterManifest> manifests;
  final Map<String, Uint8List> images;
  final _E2ELibrary? library;
  final Set<String> onlineChapters;

  bool sessionLocalOnly = false;
  String activeReaderId = '';
  bool closed = false;
  int onlineRequests = 0;
  int activeInflightPeak = 0;
  int duplicateInflightCount = 0;
  int canceledPrefetchCount = 0;

  final Set<String> _inflightTokens = <String>{};
  final Map<String, Completer<Uint8List>> delayedImages =
      <String, Completer<Uint8List>>{};
  final List<ReadingAnchor> commits = <ReadingAnchor>[];
  final List<String> autoMarks = <String>[];
  final Map<String, int> tokenFetchCounts = <String, int>{};

  late List<ChapterSummary> _chapters;

  (String, String) _neighborsOf(String chapterKey) {
    final idx = _chapters.indexWhere((c) => c.chapterKey == chapterKey);
    if (idx < 0) return ('', '');
    final prev = idx > 0 ? _chapters[idx - 1].chapterKey : '';
    final next = idx + 1 < _chapters.length
        ? _chapters[idx + 1].chapterKey
        : '';
    return (prev, next);
  }

  @override
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  }) async {
    _chapters = detail.chapters;
    final m = manifests[chapter.chapterKey]!;
    sessionLocalOnly = localOnly || m.offline;
    if (sessionLocalOnly && onlineChapters.contains(chapter.chapterKey)) {
      return const ReaderResult(
        readerId: '',
        windowSeq: 0,
        localOnly: true,
        status: 'offlineRequired',
      );
    }
    if (onlineChapters.contains(chapter.chapterKey)) {
      onlineRequests++;
    }
    activeReaderId = 'r-e2e-1';
    closed = false;
    final (prev, next) = _neighborsOf(chapter.chapterKey);
    return ReaderResult(
      readerId: activeReaderId,
      windowSeq: 0,
      localOnly: sessionLocalOnly,
      status: 'ok',
      anchorStatus: 'none',
      manifest: m,
      previousKey: prev,
      nextKey: next,
    );
  }

  @override
  Future<ReaderResult> window(
    String readerId,
    int windowSeq,
    ChapterManifest base, {
    required int first,
    required int last,
    int direction = 0,
    bool? nearEdge,
    ChapterSummary? target,
    bool allowOnline = false,
  }) async {
    final edge = nearEdge ?? (direction != 0);
    String targetKey = '';
    if (target != null) {
      targetKey = target.chapterKey;
    } else if (edge && direction != 0) {
      final (prev, next) = _neighborsOf(base.chapterKey);
      targetKey = direction < 0 ? prev : next;
      if (targetKey.isEmpty) {
        return ReaderResult(
          readerId: readerId,
          windowSeq: windowSeq,
          localOnly: sessionLocalOnly,
          status: 'end',
        );
      }
    } else {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: sessionLocalOnly,
        status: 'ok',
      );
    }

    final isOnlineTarget = onlineChapters.contains(targetKey);
    if (isOnlineTarget && sessionLocalOnly && !allowOnline) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: true,
        status: 'offlineRequired',
      );
    }
    if (isOnlineTarget) {
      sessionLocalOnly = false;
      onlineRequests++;
    }
    final m = manifests[targetKey];
    if (m == null) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: sessionLocalOnly,
        status: 'unavailable',
      );
    }
    final (prev, next) = _neighborsOf(targetKey);
    return ReaderResult(
      readerId: readerId,
      windowSeq: windowSeq,
      localOnly: sessionLocalOnly,
      status: 'ok',
      manifest: m,
      previousKey: prev,
      nextKey: next,
    );
  }

  @override
  Future<Uint8List> image(
    String readerId,
    String imageToken, {
    bool prefetch = false,
    Future<void>? cancel,
  }) async {
    if (!_inflightTokens.add(imageToken)) {
      duplicateInflightCount++;
    }
    if (_inflightTokens.length > activeInflightPeak) {
      activeInflightPeak = _inflightTokens.length;
    }
    tokenFetchCounts[imageToken] = (tokenFetchCounts[imageToken] ?? 0) + 1;

    var canceled = false;
    unawaited(
      cancel?.then((_) {
        canceled = true;
        if (prefetch) canceledPrefetchCount++;
      }),
    );

    try {
      if (delayedImages[imageToken] case final gate?) {
        final res = await Future.any<Uint8List?>([
          gate.future,
          if (cancel != null) cancel.then((_) => null),
        ]);
        if (res == null || canceled) {
          throw StateError('canceled');
        }
        return res;
      }
      await Future<void>.value();
      if (canceled) throw StateError('canceled');
      return images[imageToken]!;
    } finally {
      _inflightTokens.remove(imageToken);
    }
  }

  @override
  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  }) async {
    commits.add(anchor);
  }

  @override
  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  ) async {
    autoMarks.add('${chapter.id}:$mode');
    await library?.mark(detail, [chapter], mode);
  }

  @override
  Future<void> close(String readerId) async {
    if (readerId == activeReaderId) closed = true;
  }
}

class _E2ECoreApi extends FakeCoreApi {
  _E2ECoreApi(this.session, this._lib);
  final _E2EReaderSession session;
  final _E2ELibrary _lib;

  @override
  ReaderApi? get reader => session;

  @override
  LibraryApi? get library => _lib;
}

Future<int> _centerPixelRgba(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_scene),
  );
  return (await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final idx = (image.height ~/ 2 * image.width + image.width ~/ 2) * 4;
      return data!.getUint32(idx);
    } finally {
      image.dispose();
    }
  }))!;
}

Offset _scrubberAt(WidgetTester tester, double ratio) {
  final rect = tester.getRect(find.byKey(const Key('reader-lens-scrubber')));
  return Offset(rect.left + 12.0 + (rect.width - 24.0) * ratio, rect.center.dy);
}

Future<void> _pumpFrames(WidgetTester tester, {int settleMs = 320}) async {
  await tester.pump();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 15)),
  );
  await tester.pump();
  await tester.pump(Duration(milliseconds: settleMs));
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 10)),
  );
  await tester.pump();
}

void main() {
  testWidgets('M3-3 / A4 整页联调：单张长图滑轨精确定位 25% 与 62% 像素落点，慢跳转未出帧不覆盖原位置且跨话同步滑轨', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = _viewport;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    // 540×3100 等比 1080×6200 单张长图：25% 青色特征带，62% 黄色浮标
    final tallPng = (await tester.runAsync(
      () => _makeMarkedPng(
        width: 540,
        height: 3100,
        bands: const [(0.25, Color(0xFF00E5FF)), (0.62, Color(0xFFFFE000))],
      ),
    ))!;
    final normalPng = (await tester.runAsync(
      () => _makeMarkedPng(width: 540, height: 1200),
    ))!;

    const ch1 = ChapterSummary(
      id: 'c1',
      index: 0,
      title: '第 1 话 · 单张长卷',
      editionKey: 'ed',
      chapterKey: 'k1',
      downloaded: true,
      offlinePages: 1,
      markRevision: 1,
    );
    const ch2 = ChapterSummary(
      id: 'c2',
      index: 1,
      title: '第 2 话 · 双图短章',
      editionKey: 'ed',
      chapterKey: 'k2',
      downloaded: true,
      offlinePages: 2,
      markRevision: 1,
    );
    const detail = MangaDetail(
      sourceId: 'src',
      bookId: 'b1',
      bookKey: 'src::b1',
      title: '长卷测试书',
      coverUrl: '',
      defaultMode: ReadingMode.webtoon,
      catalogRevision: 'cat-1',
      stateRevision: 1,
      chapters: [ch1, ch2],
    );

    final m1 = const ChapterManifest(
      sourceId: 'src',
      bookId: 'b1',
      bookKey: 'src::b1',
      chapterId: 'c1',
      chapterTitle: '第 1 话 · 单张长卷',
      editionKey: 'ed',
      chapterKey: 'k1',
      revision: 'rev-1',
      offline: true,
      pages: [
        PageEntry(
          imageId: 'p1',
          index: 0,
          width: 1080,
          height: 6200,
          imageToken: 'tok-c1-0',
          offlineReady: true,
        ),
      ],
    );
    final m2 = const ChapterManifest(
      sourceId: 'src',
      bookId: 'b1',
      bookKey: 'src::b1',
      chapterId: 'c2',
      chapterTitle: '第 2 话 · 双图短章',
      editionKey: 'ed',
      chapterKey: 'k2',
      revision: 'rev-2',
      offline: true,
      pages: [
        PageEntry(
          imageId: 'p1',
          index: 0,
          width: 1080,
          height: 2400,
          imageToken: 'tok-c2-0',
          offlineReady: true,
        ),
        PageEntry(
          imageId: 'p2',
          index: 1,
          width: 1080,
          height: 2400,
          imageToken: 'tok-c2-1',
          offlineReady: true,
        ),
      ],
    );

    final lib = _E2ELibrary();
    final session = _E2EReaderSession(
      manifests: {'k1': m1, 'k2': m2},
      images: {
        'tok-c1-0': tallPng,
        'tok-c2-0': normalPng,
        'tok-c2-1': normalPng,
      },
      library: lib,
    );
    final slowPage2 = Completer<Uint8List>();
    session.delayedImages['tok-c2-1'] = slowPage2;
    final api = _E2ECoreApi(session, lib);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(),
        home: RepaintBoundary(
          key: _scene,
          child: LiveReaderPage(
            api: api,
            detail: detail,
            initialChapter: ch1,
            localOnly: true,
            onToggleTheme: () {},
          ),
        ),
      ),
    );
    await _pumpFrames(tester, settleMs: 450);

    // 1. 拖动滑轨到 25% -> 视口中线命中青色特征带 (0x00E5FFFF)，提交 0.25
    final g25 = await tester.startGesture(_scrubberAt(tester, 0.25));
    await tester.pump();
    expect(find.text('第 1/1 张 · 图内 25%'), findsOneWidget);
    await g25.up();
    await _pumpFrames(tester, settleMs: 450);
    expect(await _centerPixelRgba(tester), 0x00e5ffff);
    expect(session.commits.last.chapterKey, 'k1');
    expect(session.commits.last.relativeOffset, closeTo(0.25, 0.01));

    // 2. 拖动滑轨到 62% -> 视口中线命中黄色浮标 (0xFFE000FF)，提交 0.62
    final g62 = await tester.startGesture(_scrubberAt(tester, 0.62));
    await tester.pump();
    expect(find.text('第 1/1 张 · 图内 62%'), findsOneWidget);
    await g62.up();
    await _pumpFrames(tester, settleMs: 450);
    expect(await _centerPixelRgba(tester), 0xffe000ff);
    expect(session.commits.last.relativeOffset, closeTo(0.62, 0.01));

    // 3. 自然滑入第 2 话：顶栏话名与滑轨总张数同步切换为第 2 话（2 张）
    await tester.drag(
      find.byKey(const Key('reader-webtoon-canvas')),
      const Offset(0, -1400),
    );
    await _pumpFrames(tester, settleMs: 450);
    expect(find.text('第 2 话 · 双图短章'), findsWidgets);

    final committedOnCh2Page0 = session.commits.last;
    expect(committedOnCh2Page0.chapterKey, 'k2');
    expect(committedOnCh2Page0.imageIndex, 0);

    // 4. 慢跳转保护：拖滑轨到尚未加载完成的第 2 张图内 50%，出帧前不得覆盖第 1 张已保存进度
    final commitsBeforeSlow = session.commits.length;
    final gSlow = await tester.startGesture(_scrubberAt(tester, 0.75));
    await tester.pump();
    expect(find.text('第 2/2 张 · 图内 50%'), findsOneWidget);
    await gSlow.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(session.commits.length, commitsBeforeSlow);
    expect(session.commits.last.imageIndex, 0);

    // 慢跳转期间立刻重选回第 1 张 40%（已出帧）-> 立即落定更新，之后慢图到达不抢位置
    final gReselect = await tester.startGesture(_scrubberAt(tester, 0.20));
    await tester.pump();
    await gReselect.up();
    await _pumpFrames(tester, settleMs: 450);
    expect(session.commits.last.chapterKey, 'k2');
    expect(session.commits.last.imageIndex, 0);
    expect(session.commits.last.relativeOffset, closeTo(0.40, 0.01));

    slowPage2.complete(normalPng);
    await _pumpFrames(tester, settleMs: 450);
    expect(session.commits.last.imageIndex, 0);
    expect(session.commits.last.relativeOffset, closeTo(0.40, 0.01));
  });

  testWidgets('M3-4 / A3 整页联调：页漫模式下跨话 8→1→8 无缝连读、离线第 3 话边界拦截与单次确认解锁', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = _viewport;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final pagePng = (await tester.runAsync(
      () => _makeMarkedPng(width: 360, height: 480),
    ))!;

    final chapters = <ChapterSummary>[
      for (var c = 1; c <= 3; c++)
        ChapterSummary(
          id: 'nf-$c',
          index: c - 1,
          title: '夜航线 第 $c 话',
          editionKey: 'ed',
          chapterKey: 'nf-k$c',
          downloaded: c <= 2,
          offlinePages: c <= 2 ? 8 : 0,
          markRevision: 1,
        ),
    ];
    final detail = MangaDetail(
      sourceId: 'src',
      bookId: 'nf',
      bookKey: 'src::nf',
      title: '夜航线',
      coverUrl: '',
      defaultMode: ReadingMode.paged,
      catalogRevision: 'cat-nf',
      stateRevision: 1,
      chapters: chapters,
    );

    final manifests = <String, ChapterManifest>{};
    final images = <String, Uint8List>{};
    for (var c = 1; c <= 3; c++) {
      final key = 'nf-k$c';
      final pages = <PageEntry>[];
      for (var p = 0; p < 8; p++) {
        final tok = 'nf-$c-$p';
        images[tok] = pagePng;
        pages.add(
          PageEntry(
            imageId: 'p$p',
            index: p,
            width: 1440,
            height: 1920,
            imageToken: tok,
            offlineReady: c <= 2,
          ),
        );
      }
      manifests[key] = ChapterManifest(
        sourceId: 'src',
        bookId: 'nf',
        bookKey: 'src::nf',
        chapterId: 'nf-$c',
        chapterTitle: '夜航线 第 $c 话',
        editionKey: 'ed',
        chapterKey: key,
        revision: 'rev-$c',
        offline: c <= 2,
        pages: pages,
      );
    }

    final lib = _E2ELibrary();
    final session = _E2EReaderSession(
      manifests: manifests,
      images: images,
      library: lib,
      onlineChapters: const {'nf-k3'},
    );
    final api = _E2ECoreApi(session, lib);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(),
        home: LiveReaderPage(
          api: api,
          detail: detail,
          initialChapter: chapters.first,
          localOnly: true,
          onToggleTheme: () {},
        ),
      ),
    );
    await _pumpFrames(tester, settleMs: 450);

    // 先收起工具栏，通过右起（RTL）点击左侧翻页区从第 1 页翻到第 8 页 (index 7)
    Future<void> tapPagedZone(Offset pos) async {
      await tester.tapAt(pos);
      // 跨过 DoubleTapGestureRecognizer 的 300ms 判定窗口触发单点 onTap
      await tester.pump(const Duration(milliseconds: 320));
      // 推进 260ms 翻页动画并等待落帧解码
      await _pumpFrames(tester, settleMs: 320);
    }

    await tapPagedZone(const Offset(200, 400));

    for (var step = 0; step < 7; step++) {
      await tapPagedZone(const Offset(40, 400)); // RTL 左区 = 下一页
    }
    await tester.pump(const Duration(milliseconds: 450));
    expect(session.commits.last.chapterKey, 'nf-k1');
    expect(session.commits.last.imageIndex, 7);

    // 第 1 话第 8 页继续前翻 -> 无缝进入第 2 话第 1 页 (index 0)
    await tapPagedZone(const Offset(40, 400));
    await tester.pump(const Duration(milliseconds: 450));
    expect(session.commits.last.chapterKey, 'nf-k2');
    expect(session.commits.last.imageIndex, 0);
    expect(session.autoMarks, contains('nf-1:autoRead'));

    // 从第 2 话第 1 页反向回翻（RTL 右区 = 上一页）-> 精确回到第 1 话第 8 页 (index 7)！
    await tapPagedZone(const Offset(360, 400));
    await tester.pump(const Duration(milliseconds: 450));
    expect(session.commits.last.chapterKey, 'nf-k1');
    expect(session.commits.last.imageIndex, 7);

    // 再次前翻回第 2 话第 1 页，并直达第 2 话第 8 页
    for (var step = 0; step < 8; step++) {
      await tapPagedZone(const Offset(40, 400));
    }
    await tester.pump(const Duration(milliseconds: 450));
    expect(session.commits.last.chapterKey, 'nf-k2');
    expect(session.commits.last.imageIndex, 7);

    // 第 3 话未离线：到达第 2 话末页时在线请求为 0，浮现「继续在线阅读」
    expect(session.onlineRequests, 0);
    expect(find.byKey(const Key('reader-continue-online')), findsOneWidget);

    // 用户显式点按「继续在线阅读」后解锁本会话并翻入第 3 话第 1 页
    await tester.tap(find.byKey(const Key('reader-continue-online')));
    await _pumpFrames(tester, settleMs: 260);
    expect(session.onlineRequests, 1);

    await tapPagedZone(const Offset(40, 400));
    await tester.pump(const Duration(milliseconds: 450));
    expect(session.commits.last.chapterKey, 'nf-k3');
    expect(session.commits.last.imageIndex, 0);
  });

  testWidgets('M3-5 / 调度：300 页混排长章多轮往返阅读，Dart/解码缓存有界不持续增长、在途重复请求为 0、退出释放会话', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = _viewport;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    // 三类合成样图：普通页 (180x240)、横跨页 (360x240)、1:15 长图 (120x1800)
    final normalBytes = (await tester.runAsync(
      () => _makeMarkedPng(width: 180, height: 240),
    ))!;
    final spreadBytes = (await tester.runAsync(
      () => _makeMarkedPng(width: 360, height: 240),
    ))!;
    final stripBytes = (await tester.runAsync(
      () => _makeMarkedPng(width: 120, height: 1800),
    ))!;

    const ch = ChapterSummary(
      id: 'long-300',
      index: 0,
      title: '300 页压测章',
      editionKey: 'ed',
      chapterKey: 'k-300',
      downloaded: false,
      markRevision: 1,
    );
    const detail = MangaDetail(
      sourceId: 'src',
      bookId: 'long',
      bookKey: 'src::long',
      title: '长章调度夹具',
      coverUrl: '',
      defaultMode: ReadingMode.webtoon,
      catalogRevision: 'cat-300',
      stateRevision: 1,
      chapters: [ch],
    );

    final pages = <PageEntry>[];
    final images = <String, Uint8List>{};
    for (var i = 0; i < 300; i++) {
      final tok = 'long-tok-$i';
      final mod = i % 10;
      if (mod == 3) {
        images[tok] = spreadBytes;
        pages.add(
          PageEntry(
            imageId: 'p$i',
            index: i,
            width: 1440,
            height: 960,
            imageToken: tok,
            offlineReady: false,
          ),
        );
      } else if (mod == 7) {
        images[tok] = stripBytes;
        pages.add(
          PageEntry(
            imageId: 'p$i',
            index: i,
            width: 720,
            height: 10800,
            imageToken: tok,
            offlineReady: false,
          ),
        );
      } else {
        images[tok] = normalBytes;
        pages.add(
          PageEntry(
            imageId: 'p$i',
            index: i,
            width: 1080,
            height: 1440,
            imageToken: tok,
            offlineReady: false,
          ),
        );
      }
    }

    final manifest = ChapterManifest(
      sourceId: 'src',
      bookId: 'long',
      bookKey: 'src::long',
      chapterId: 'long-300',
      chapterTitle: '300 页压测章',
      editionKey: 'ed',
      chapterKey: 'k-300',
      revision: 'rev-300',
      offline: false,
      pages: pages,
    );

    final lib = _E2ELibrary();
    final session = _E2EReaderSession(
      manifests: {'k-300': manifest},
      images: images,
      library: lib,
    );
    final api = _E2ECoreApi(session, lib);

    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();

    Future<bool>? closingFuture;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildJoveTheme(),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: TextButton(
              key: const Key('enter-300'),
              onPressed: () => Navigator.of(ctx).push(
                MaterialPageRoute<void>(
                  builder: (_) => LiveReaderPage(
                    api: api,
                    detail: detail,
                    initialChapter: ch,
                    onClosing: (f) => closingFuture = f,
                    onToggleTheme: () {},
                  ),
                ),
              ),
              child: const Text('进入阅读'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('enter-300')));
    await _pumpFrames(tester, settleMs: 500);

    final scroll = tester
        .widget<CustomScrollView>(find.byType(CustomScrollView))
        .controller!;
    final maxExtent = scroll.position.maxScrollExtent;
    final passDecodedBytes = <int>[];

    // 正向 -> 反向 -> 正向 三轮往返穿越 300 页
    for (var pass = 0; pass < 3; pass++) {
      const steps = 25;
      for (var s = 0; s <= steps; s++) {
        final frac = pass.isEven ? (s / steps) : (1.0 - s / steps);
        scroll.jumpTo(maxExtent * frac);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
      }
      await _pumpFrames(tester, settleMs: 200);
      passDecodedBytes.add(
        PaintingBinding.instance.imageCache.currentSizeBytes,
      );
    }

    // 1. 同资源在途重复请求必须为 0
    expect(session.duplicateInflightCount, 0);
    // 2. 首页在滚到末页后早已被淘汰，第 2 轮回滚到首页再第 3 轮去末页时曾重新按需加载，证明 Dart 28 图缓存淘汰生效
    expect(session.tokenFetchCounts['long-tok-0']!, greaterThanOrEqualTo(2));
    // 3. Flutter 解码图像缓存不随往返轮数无界单调膨胀（第 3 轮与第 1 轮同一量级）
    expect(
      passDecodedBytes[2],
      lessThanOrEqualTo((passDecodedBytes[0] * 1.25).ceil() + 1024 * 1024),
    );

    // 4. 退出阅读器后会话优雅关闭
    await tester.binding.handlePopRoute();
    await _pumpFrames(tester, settleMs: 500);
    if (closingFuture != null) {
      expect(await closingFuture, isTrue);
    }
    expect(session.closed, isTrue);
  });
}
