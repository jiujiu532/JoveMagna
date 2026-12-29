import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _pagedViewport = Size(400, 800);
const _stripViewport = Size(450, 800);
const _sceneKey = Key('reader-061-scene');

const _tideHeights = <int>[3000, 3700, 6200, 2750, 3410];
const _tideWidth = 1080;

List<Uint8List>? _cachedTidePngs;
Uint8List? _cachedNormalPagedPng;
Uint8List? _cachedTallPagedPng;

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

Future<List<Uint8List>> _ensureTidePngs() async {
  if (_cachedTidePngs != null) return _cachedTidePngs!;
  final result = <Uint8List>[];
  for (var i = 0; i < _tideHeights.length; i++) {
    final h = _tideHeights[i];
    final bytes = await _makeMarkedPng(
      width: _tideWidth,
      height: h,
      bg: const Color(0xFF153A59),
      bands: const [(0.01, Color(0xFF2B6CB0)), (0.99, Color(0xFFFF6B35))],
    );
    result.add(bytes);
  }
  return _cachedTidePngs = result;
}

Future<void> _precacheBytes(
  WidgetTester tester,
  Iterable<Uint8List> pngs,
) async {
  final ctx = tester.element(find.byType(MaterialApp));
  await tester.runAsync(() async {
    for (final b in pngs) {
      await precacheImage(MemoryImage(b), ctx);
    }
  });
}

Future<int> _centerPixelRgba(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_sceneKey),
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

ScrollPosition _stripPosition(WidgetTester tester) =>
    tester.state<ScrollableState>(find.byType(Scrollable).first).position;

Future<void> _pumpFrames(WidgetTester tester, {int settleMs = 320}) async {
  await tester.pump();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 12)),
  );
  await tester.pump();
  await tester.pump(Duration(milliseconds: settleMs));
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 10)),
  );
  await tester.pump();
}

// ============================================================================
// 测试夹具 1：连续页漫《夜航线》会话核心
// ============================================================================

class _PagedMarkLibrary extends Fake implements LibraryApi {
  final List<String> marks = <String>[];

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

class _PagedSession implements ReaderApi {
  _PagedSession({required this.manifests, required this.images, this.library});

  final Map<String, ChapterManifest> manifests;
  final Map<String, Uint8List> images;
  final _PagedMarkLibrary? library;

  bool sessionLocalOnly = false;
  String activeReaderId = '';
  bool closed = false;
  final List<ReadingAnchor> commits = <ReadingAnchor>[];
  final List<String> autoMarks = <String>[];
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
    activeReaderId = 'r-061-paged';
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

    final m = manifests[targetKey]!;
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
    await Future<void>.value();
    return images[imageToken]!;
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

class _PagedCoreApi extends FakeCoreApi {
  _PagedCoreApi(this.session, this._lib);

  final _PagedSession session;
  final _PagedMarkLibrary _lib;

  @override
  ReaderApi? get reader => session;

  @override
  LibraryApi? get library => _lib;
}

// ============================================================================
// 测试夹具 2：《潮汐信箱》条漫/页漫通用会话核心（支持慢图、坏图、方向记忆、离线拦截）
// ============================================================================

ChapterSummary _tideChapter(int n, {bool downloaded = false}) => ChapterSummary(
  id: 'ch-$n',
  index: n - 1,
  title: '第 $n 话 · 潮信 $n',
  editionKey: 'zh',
  chapterKey: 'zh:c$n',
  downloaded: downloaded,
  offlinePages: downloaded ? 5 : 0,
  markRevision: 1,
);

MangaDetail _tideDetail({
  required List<ChapterSummary> chapters,
  ReadingAnchor? anchor,
  String bookId = 'tide-mailbox',
  ReadingMode defaultMode = ReadingMode.webtoon,
}) => MangaDetail(
  sourceId: 'ManhwaClub',
  bookId: bookId,
  bookKey: 'ManhwaClub::$bookId',
  title: '潮汐信箱',
  coverUrl: 'https://example.invalid/tide-cover.png',
  defaultMode: defaultMode,
  catalogRevision: 'cat-1',
  stateRevision: 1,
  chapters: chapters,
  inShelf: true,
  anchor: anchor,
);

class _TideSession implements LibraryApi {
  @override
  Future<LibrarySnapshot> summary() async => const LibrarySnapshot('lib-1', []);

  @override
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId) async =>
      null;

  @override
  Future<void> batch(
    String revision,
    List<String> bookKeys, {
    required String action,
    String category = '',
    bool? following,
  }) async {}

  @override
  Future<List<LibraryUpdate>> updates() async => const [];

  @override
  Future<RefreshReport> refresh(List<String> bookKeys) async =>
      const RefreshReport();

  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  }) async {}
}

class _TideCoreApi extends FakeCoreApi implements ReaderApi {
  _TideCoreApi({required this.bookDetail, required this.pageBytes});

  MangaDetail bookDetail;
  final List<Uint8List> pageBytes;
  final LibraryApi _lib = _TideSession();

  @override
  ReaderApi? get reader => this;

  @override
  LibraryApi? get library => _lib;

  ReadingAnchor? storedAnchor;
  int sessionCounter = 0;
  final Map<String, ({bool localOnly, bool closed})> sessions =
      <String, ({bool localOnly, bool closed})>{};
  final Map<String, Completer<Uint8List>> imageGates =
      <String, Completer<Uint8List>>{};
  final Set<String> failImageTokens = <String>{};
  final List<ReadingAnchor> commits = <ReadingAnchor>[];
  final List<(String, String)> sessionMarks = <(String, String)>[];

  (String, String) _neighbors(MangaDetail detail, ChapterSummary ch) {
    final list = detail.chapters
        .where((c) => c.editionKey == ch.editionKey)
        .toList();
    final idx = list.indexWhere((c) => c.chapterKey == ch.chapterKey);
    if (idx < 0) return ('', '');
    final prev = idx > 0 ? list[idx - 1].chapterKey : '';
    final next = idx + 1 < list.length ? list[idx + 1].chapterKey : '';
    return (prev, next);
  }

  ChapterManifest _manifestFor(MangaDetail detail, ChapterSummary ch) =>
      ChapterManifest(
        sourceId: detail.sourceId,
        bookId: detail.bookId,
        bookKey: detail.bookKey,
        chapterId: ch.id,
        chapterTitle: ch.title,
        editionKey: ch.editionKey,
        chapterKey: ch.chapterKey,
        revision: 'rev-v1',
        offline: ch.downloaded,
        pages: [
          for (var i = 0; i < pageBytes.length; i++)
            PageEntry(
              imageId: 'p$i',
              index: i,
              width: _tideWidth,
              height: _tideHeights[i],
              imageToken: '${ch.chapterKey}/$i',
              offlineReady: ch.downloaded,
            ),
        ],
      );

  @override
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  }) async {
    bookDetail = detail;
    if (!chapter.downloaded && localOnly) {
      return const ReaderResult(
        readerId: '',
        windowSeq: 0,
        localOnly: true,
        status: 'offlineRequired',
      );
    }
    final id = 'tide-${++sessionCounter}';
    sessions[id] = (localOnly: localOnly, closed: false);
    final manifest = _manifestFor(detail, chapter);
    final (prev, next) = _neighbors(detail, chapter);
    final candidate = storedAnchor ?? detail.anchor;
    String anchorStatus = 'none';
    ReadingAnchor? returnAnchor;
    if (resume &&
        candidate != null &&
        candidate.bookKey == detail.bookKey &&
        candidate.chapterKey == chapter.chapterKey &&
        candidate.editionKey == chapter.editionKey) {
      anchorStatus = 'exact';
      returnAnchor = candidate;
    }
    return ReaderResult(
      readerId: id,
      windowSeq: 0,
      localOnly: localOnly,
      status: 'ok',
      anchorStatus: anchorStatus,
      anchor: returnAnchor,
      manifest: manifest,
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
    var session = sessions[readerId]!;
    ChapterSummary? dest;
    if (target != null) {
      dest = bookDetail.chapters
          .where(
            (c) =>
                c.chapterKey == target.chapterKey &&
                c.editionKey == target.editionKey,
          )
          .singleOrNull;
    } else {
      final list = bookDetail.chapters
          .where((c) => c.editionKey == base.editionKey)
          .toList();
      final idx = list.indexWhere((c) => c.chapterKey == base.chapterKey);
      final nextIdx = idx + direction;
      if (idx < 0 || nextIdx < 0 || nextIdx >= list.length) {
        return ReaderResult(
          readerId: readerId,
          windowSeq: windowSeq,
          localOnly: session.localOnly,
          status: 'end',
        );
      }
      dest = list[nextIdx];
    }
    if (dest == null) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: session.localOnly,
        status: 'unavailable',
      );
    }
    if (allowOnline) {
      session = (localOnly: false, closed: session.closed);
      sessions[readerId] = session;
    }
    if (!dest.downloaded && session.localOnly) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: true,
        status: 'offlineRequired',
      );
    }
    final (prev, next) = _neighbors(bookDetail, dest);
    return ReaderResult(
      readerId: readerId,
      windowSeq: windowSeq,
      localOnly: session.localOnly,
      status: 'ok',
      manifest: _manifestFor(bookDetail, dest),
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
    if (failImageTokens.contains(imageToken)) {
      throw StateError('simulated image failure: $imageToken');
    }
    var canceled = false;
    unawaited(cancel?.then((_) => canceled = true));
    if (imageGates[imageToken] case final gate?) {
      final res = await Future.any<Uint8List?>([
        gate.future,
        if (cancel != null) cancel.then((_) => null),
      ]);
      if (canceled || res == null) throw StateError('canceled');
      return res;
    }
    if (canceled) throw StateError('canceled');
    final pageIdx = int.parse(imageToken.split('/').last);
    return pageBytes[pageIdx % pageBytes.length];
  }

  @override
  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  }) async {
    commits.add(anchor);
    storedAnchor = anchor;
  }

  @override
  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  ) async {
    sessionMarks.add((chapter.chapterKey, mode));
  }

  @override
  Future<void> close(String readerId) async {
    final prev = sessions[readerId];
    if (prev != null) {
      sessions[readerId] = (localOnly: prev.localOnly, closed: true);
    }
  }
}

void main() {
  group('1. 长图末页跨话读标可靠性', () {
    Future<(_PagedSession, MangaDetail, List<ChapterSummary>)> mountNightFlight(
      WidgetTester tester, {
      required bool tallLastPage,
    }) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = _pagedViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final normalPng = _cachedNormalPagedPng ??= (await tester.runAsync(
        () => _makeMarkedPng(width: 360, height: 480),
      ))!;
      final tallPng = _cachedTallPagedPng ??= (await tester.runAsync(
        () => _makeMarkedPng(
          width: 360,
          height: 5400,
          bands: const [
            (1 / 15, Color(0xFFEAC215)),
            (14 / 15, Color(0xFF14D563)),
          ],
        ),
      ))!;

      final chapters = <ChapterSummary>[
        for (var c = 1; c <= 2; c++)
          ChapterSummary(
            id: 'nf-$c',
            index: c - 1,
            title: '夜航线 第 $c 话',
            editionKey: 'ed',
            chapterKey: 'nf-k$c',
            downloaded: true,
            offlinePages: 8,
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
      for (var c = 1; c <= 2; c++) {
        final key = 'nf-k$c';
        final pages = <PageEntry>[];
        for (var p = 0; p < 8; p++) {
          final tok = 'nf-$c-$p';
          final isTall = c == 1 && p == 7 && tallLastPage;
          images[tok] = isTall ? tallPng : normalPng;
          pages.add(
            PageEntry(
              imageId: 'p$p',
              index: p,
              width: 1440,
              height: isTall ? 21600 : 1920,
              imageToken: tok,
              offlineReady: true,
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
          offline: true,
          pages: pages,
        );
      }

      final lib = _PagedMarkLibrary();
      final session = _PagedSession(
        manifests: manifests,
        images: images,
        library: lib,
      );
      final api = _PagedCoreApi(session, lib);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: RepaintBoundary(
            key: _sceneKey,
            child: LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: chapters.first,
              localOnly: true,
              onToggleTheme: () {},
            ),
          ),
        ),
      );
      await _precacheBytes(tester, [normalPng, if (tallLastPage) tallPng]);
      await _pumpFrames(tester, settleMs: 450);

      Future<void> tapZone(Offset pos) async {
        await tester.tapAt(pos);
        await tester.pump(const Duration(milliseconds: 320));
        await _pumpFrames(tester, settleMs: 320);
      }

      // 收起工具栏后按 RTL 点击左区翻到第 1 话末页（index 7）
      await tapZone(const Offset(200, 400));
      for (var step = 0; step < 7; step++) {
        await tapZone(const Offset(40, 400));
      }
      await tester.pump(const Duration(milliseconds: 450));
      expect(session.commits.last.chapterKey, 'nf-k1');
      expect(session.commits.last.imageIndex, 7);
      return (session, detail, chapters);
    }

    testWidgets('连续页漫普通比例末页完整显示后跨话正常发 autoRead', (tester) async {
      final (session, _, _) = await mountNightFlight(
        tester,
        tallLastPage: false,
      );
      // 从第 1 话第 8 页翻入第 2 话第 1 页
      await tester.tapAt(const Offset(40, 400));
      await tester.pump(const Duration(milliseconds: 320));
      await _pumpFrames(tester, settleMs: 320);
      await tester.pump(const Duration(milliseconds: 450));

      expect(session.commits.last.chapterKey, 'nf-k2');
      expect(session.commits.last.imageIndex, 0);
      expect(session.autoMarks, contains('nf-1:autoRead'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    for (final bySwipe in [false, true]) {
      testWidgets(
        '1:15 超长末页仅看顶部${bySwipe ? "横滑" : "点按"}跨话绝不发 autoRead（仅 autoProgress）',
        (tester) async {
          final (session, _, _) = await mountNightFlight(
            tester,
            tallLastPage: true,
          );
          await _pumpFrames(tester, settleMs: 420);
          final topPixel = await _centerPixelRgba(tester);
          expect(topPixel, 0xEAC215FF, reason: '长图顶部黄色标记位于屏幕正中');
          expect(session.commits.last.relativeOffset, 0.0);
          expect(session.autoMarks, contains('nf-1:autoProgress'));
          expect(session.autoMarks, isNot(contains('nf-1:autoRead')));

          if (bySwipe) {
            await tester.dragFrom(const Offset(65, 400), const Offset(300, 0));
            await tester.pumpAndSettle();
          } else {
            await tester.tapAt(const Offset(40, 400));
            await tester.pump(const Duration(milliseconds: 320));
            await _pumpFrames(tester, settleMs: 320);
          }
          for (var step = 0; step < 4; step++) {
            await _pumpFrames(tester, settleMs: 300);
          }

          expect(session.commits.last.chapterKey, 'nf-k2');
          expect(session.commits.last.imageIndex, 0);
          expect(session.autoMarks.where((m) => m.startsWith('nf-1:')), [
            'nf-1:autoProgress',
          ], reason: '${bySwipe ? "横滑" : "点按"}跳过未读到底的长末页不得补发 autoRead');

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
        },
      );
    }

    testWidgets('1:15 超长末页纵向滚到底部后立即跨话正常发 autoRead', (tester) async {
      final (session, _, _) = await mountNightFlight(
        tester,
        tallLastPage: true,
      );
      expect(session.autoMarks, isNot(contains('nf-1:autoRead')));

      // 将 400×6000 长图直接平移至图底（ty = 800 - 6000 = -5200），不等 400ms 停稳定时器立即横滑跨话
      final viewer = tester.widget<InteractiveViewer>(
        find.byType(InteractiveViewer).first,
      );
      viewer.transformationController!.value = Matrix4.translationValues(
        0,
        -5200,
        0,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final bottomPixel = await _centerPixelRgba(tester);
      expect(bottomPixel, 0x14D563FF, reason: '长图底部绿色标记已滚入屏幕中央');

      await tester.dragFrom(const Offset(65, 400), const Offset(300, 0));
      await tester.pumpAndSettle();
      for (var step = 0; step < 4; step++) {
        await _pumpFrames(tester, settleMs: 300);
      }

      expect(session.commits.last.chapterKey, 'nf-k2');
      expect(session.commits.last.imageIndex, 0);
      expect(session.autoMarks, contains('nf-1:autoRead'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('2. 自动阅读智能暂停与首触停读', () {
    testWidgets('条漫自动阅读：正常推进、隐藏工具栏首触仅停读、设置/目录/后台 paused 12s 零位移不补滚', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = _stripViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detail = _tideDetail(chapters: [_tideChapter(1)]);
      final api = _TideCoreApi(bookDetail: detail, pageBytes: pngs);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
          home: LiveReaderPage(
            api: api,
            detail: detail,
            initialChapter: detail.chapters.first,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheBytes(tester, pngs);

      Future<void> advance(int frames) async {
        for (var i = 0; i < frames; i++) {
          await tester.pump(const Duration(milliseconds: 24));
        }
      }

      await advance(30);
      final pos = _stripPosition(tester);
      expect(pos.pixels, 0.0);

      // 1) 正常态开启自动滚屏：100 帧 (2.4s) 精确推进 300px
      await tester.tap(find.byKey(const Key('reader-autoscroll-button')));
      await tester.pump();
      final startPx = pos.pixels;
      await advance(100);
      expect(pos.pixels - startPx, closeTo(300.0, 6.0));

      // 2) 打开设置面板：推进 500 帧 (12s) 位移严格为 0.0，关闭后单步继续不补滚
      await tester.tap(find.byKey(const Key('reader-settings-button')));
      await advance(10);
      expect(find.byKey(const Key('reader-settings-sheet')), findsOneWidget);
      final beforeSettings = pos.pixels;
      await advance(500);
      expect(pos.pixels, beforeSettings);
      await tester.tap(find.byKey(const Key('reader-settings-scrim')));
      await advance(1);
      expect(pos.pixels - beforeSettings, lessThanOrEqualTo(6.0));
      // 等待底栏滑入动画完成后再打开目录抽屉
      await advance(14);

      // 3) 打开目录抽屉：推进 500 帧 (12s) 位移严格为 0.0
      await tester.tap(find.byKey(const Key('reader-toc-button')));
      await advance(10);
      expect(find.byKey(const Key('reader-toc-drawer')), findsOneWidget);
      final beforeToc = pos.pixels;
      await advance(500);
      expect(pos.pixels, beforeToc);
      await tester.tap(find.byKey(const Key('reader-toc-close')));
      await advance(10);
      expect(pos.pixels, greaterThan(beforeToc));

      // 4) 退后台 paused + 12s：位移严格为 0.0，恢复前台不追赶补滚
      final beforePaused = pos.pixels;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 12));
      expect(pos.pixels, beforePaused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 24));
      expect(pos.pixels - beforePaused, lessThanOrEqualTo(6.0));

      // 5) 手指按住屏幕期间自动阅读暂停推进，抬手后自然恢复
      final holdGesture = await tester.startGesture(const Offset(225, 320));
      await tester.pump();
      final beforeHold = pos.pixels;
      await advance(100);
      expect(pos.pixels, beforeHold);
      await holdGesture.cancel();
      await advance(10);
      expect(pos.pixels, greaterThan(beforeHold));

      // 6) 隐藏顶底菜单后，点击下方翻页区：首次点击仅停止自动阅读，不触发 0.72 屏误翻页
      await tester.tapAt(const Offset(225, 400)); // 收起菜单
      await tester.pump();
      final beforeFirstTap = pos.pixels;
      await tester.tapAt(const Offset(225, 720)); // 下方翻页区 (yRatio > 0.75)
      await tester.pump();
      expect(find.text('已暂停自动阅读'), findsOneWidget);
      await advance(50);
      expect(pos.pixels, beforeFirstTap);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    for (final badKind in ['failed', 'loading']) {
      testWidgets('条漫第 2 张图 $badKind 时自动阅读位移为 0 且绝不越过第 2 张保存第 3 张', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = _stripViewport;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final pngs = (await tester.runAsync(_ensureTidePngs))!;
        final detail = _tideDetail(chapters: [_tideChapter(1)]);
        final api = _TideCoreApi(bookDetail: detail, pageBytes: pngs);
        final slowGate = Completer<Uint8List>();
        if (badKind == 'failed') {
          api.failImageTokens.add('zh:c1/1');
        } else {
          api.imageGates['zh:c1/1'] = slowGate;
        }

        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
            home: LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: detail.chapters.first,
              onToggleTheme: () {},
            ),
          ),
        );
        await _precacheBytes(tester, pngs);

        Future<void> advance(int frames) async {
          for (var i = 0; i < frames; i++) {
            await tester.pump(const Duration(milliseconds: 24));
          }
        }

        await advance(30);
        final pos = _stripPosition(tester);
        // 1) 从第 1 张图 (offset=300) 自动滚向第 2 张坏图/慢图：刚触及第 2 张图 (offset>=450) 即停下，绝不滑入第 3 张图 (top=2791.7)
        pos.jumpTo(300);
        await advance(20);
        await tester.tap(find.byKey(const Key('reader-autoscroll-button')));
        await tester.pump();
        await advance(600);
        expect(
          pos.pixels,
          lessThan(600.0),
          reason: '触及未就绪的第 2 张图后必须立即暂停推进，不得越过第 2 张图',
        );
        expect(
          api.commits.every((a) => a.imageIndex == 0),
          isTrue,
          reason: '绝不能越过第 2 张坏图/慢图提交第 3 张锚点',
        );

        // 2) 直接处于第 2 张图区间 (1250..2791.67) 内的 1550px：12s 位移必须严格为 0.0
        pos.jumpTo(1550);
        await advance(25);
        if (badKind == 'failed') {
          expect(
            find.byKey(const Key('reader-image-retry-1')).hitTestable(),
            findsOneWidget,
          );
        }
        final before = pos.pixels;
        final commitsBefore = api.commits.length;
        await advance(500);
        expect(pos.pixels, before);
        expect(api.commits.length, commitsBefore);
        expect(
          api.commits.every((a) => a.imageIndex < 1),
          isTrue,
          reason: '绝不能越过第 2 张坏图/慢图提交第 3 张锚点',
        );

        if (badKind == 'loading') {
          // 慢图到达解码出帧后自动恢复推进
          slowGate.complete(pngs[1]);
          await _pumpFrames(tester, settleMs: 120);
          await advance(60);
          expect(pos.pixels, greaterThan(before + 100));
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('页漫自动翻页在浮层开启时暂停且不补翻，隐藏工具栏点翻页区首触仅停读', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = _stripViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detail = _tideDetail(
        chapters: [_tideChapter(1)],
        defaultMode: ReadingMode.paged,
      );
      final api = _TideCoreApi(bookDetail: detail, pageBytes: pngs);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
          home: LiveReaderPage(
            api: api,
            detail: detail,
            initialChapter: detail.chapters.first,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheBytes(tester, pngs);
      await _pumpFrames(tester, settleMs: 450);
      expect(api.commits.last.imageIndex, 0);

      // 开启页漫自动阅读（中速 4s/页）并立即打开设置面板保持 9s
      await tester.tap(find.byKey(const Key('reader-autoscroll-button')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('reader-settings-button')));
      await tester.pump();

      for (var i = 0; i < 90; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(api.commits.last.imageIndex, 0, reason: '设置打开 9 秒内页漫不得自动翻页');

      // 关闭设置面板：刚过 1s 时绝不补翻，满 4s 有效阅读时间才翻到第 2 页
      await tester.tap(find.byKey(const Key('reader-settings-scrim')));
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(api.commits.last.imageIndex, 0);

      for (var i = 0; i < 32; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await _pumpFrames(tester, settleMs: 360);
      await tester.pump(const Duration(milliseconds: 450));
      expect(api.commits.last.imageIndex, 1);

      // 收起工具栏后点击左侧翻页区：消费首次点击用于停止自动阅读，不误翻到第 3 页
      await tester.tapAt(const Offset(225, 400));
      await tester.pump(const Duration(milliseconds: 320));
      await tester.pump();

      await tester.tapAt(const Offset(40, 400));
      await tester.pump(const Duration(milliseconds: 320));
      await _pumpFrames(tester, settleMs: 360);
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.text('已暂停自动阅读'), findsOneWidget);
      expect(api.commits.last.imageIndex, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('3. ReaderSettingsSheet 切换标签零跳位与防误关', () {
    testWidgets('切换三个标签顶部 Tab 栏 Y 坐标差值严格等于 0.0，原坐标回点不误关面板', (tester) async {
      final profiles = <({Size size, double dpr, double textScale})>[
        (size: const Size(450, 800), dpr: 1.0, textScale: 1.0),
        (size: const Size(900, 1600), dpr: 2.0, textScale: 1.0),
        (size: const Size(320, 640), dpr: 1.0, textScale: 1.6),
        (size: const Size(800, 390), dpr: 1.0, textScale: 1.2),
      ];

      final pngs = (await tester.runAsync(_ensureTidePngs))!;

      for (final p in profiles) {
        tester.view.devicePixelRatio = p.dpr;
        tester.view.physicalSize = Size(
          p.size.width * p.dpr,
          p.size.height * p.dpr,
        );
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final detail = _tideDetail(chapters: [_tideChapter(1)]);
        final api = _TideCoreApi(bookDetail: detail, pageBytes: pngs);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(p.textScale)),
              child: child!,
            ),
            home: LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: detail.chapters.first,
              onToggleTheme: () {},
            ),
          ),
        );
        await _precacheBytes(tester, pngs);
        await _pumpFrames(tester, settleMs: 320);

        await tester.tap(find.byKey(const Key('reader-settings-button')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final tab0Finder = find.byKey(const Key('reader-settings-tab-0'));
        final tab1Finder = find.byKey(const Key('reader-settings-tab-1'));
        final tab2Finder = find.byKey(const Key('reader-settings-tab-2'));

        final tab0OriginTopLeft = tester.getTopLeft(tab0Finder);
        final tab0OriginCenter = tester.getCenter(tab0Finder);

        // 切换到「通用」
        await tester.tap(tab1Finder);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final tab0AtGeneral = tester.getTopLeft(tab0Finder);
        expect(tab0AtGeneral.dy - tab0OriginTopLeft.dy, 0.0);

        // 切换到「亮度与滤镜」（验证遮罩 alpha == 0.0 实时预览底图保留，且 Tab Y 坐标偏移严格 0.0）
        await tester.tap(tab2Finder);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final tab0AtFilter = tester.getTopLeft(tab0Finder);
        expect(tab0AtFilter.dy - tab0OriginTopLeft.dy, 0.0);

        final scrimContainer = tester.widget<AnimatedContainer>(
          find.descendant(
            of: find.byKey(const Key('reader-settings-scrim')),
            matching: find.byType(AnimatedContainer),
          ),
        );
        final scrimColor = (scrimContainer.decoration as BoxDecoration?)?.color;
        expect(scrimColor?.a, 0.0);

        // 直接点击最初记录的「阅读模式」屏幕坐标：必须切回 Tab 0 而绝不点到遮罩误关面板！
        await tester.tapAt(tab0OriginCenter);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('reader-settings-sheet')),
          findsOneWidget,
        );
        expect(find.text('阅读器模式'), findsOneWidget);
        expect(tester.getTopLeft(tab0Finder).dy - tab0OriginTopLeft.dy, 0.0);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      }
    });
  });

  group('4. 单书页漫左右起方向独立记忆', () {
    testWidgets('左起页漫 → 切条漫 → 退出重开 → 切回页漫仍保持 ReadingDirection.ltr 且不串书', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = _stripViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detailA = _tideDetail(
        chapters: [_tideChapter(1)],
        bookId: 'book-a',
      );
      final detailB = _tideDetail(
        chapters: [_tideChapter(1)],
        bookId: 'book-b',
        defaultMode: ReadingMode.paged,
      );
      final api = _TideCoreApi(bookDetail: detailA, pageBytes: pngs);

      Future<void> mountBook(
        MangaDetail detail, {
        ReadingAnchor? anchor,
      }) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
            home: LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: detail.chapters.first,
              initialAnchor: anchor,
              resume: anchor != null,
              onToggleTheme: () {},
            ),
          ),
        );
        await _precacheBytes(tester, pngs);
        await _pumpFrames(tester, settleMs: 420);
      }

      // 1) 打开书 A，切换为「左起页漫」
      await mountBook(detailA);
      await tester.tap(find.byKey(const Key('reader-settings-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('左起页漫'));
      await _pumpFrames(tester, settleMs: 420);
      await tester.tap(find.byKey(const Key('reader-settings-scrim')));
      await tester.pumpAndSettle();

      expect(api.commits.last.readingMode, ReadingMode.paged);
      expect(api.commits.last.direction, ReadingDirection.ltr);

      // 2) 切换为条漫：提交的条漫锚点严格遵守 Go 契约 direction == vertical
      await tester.tap(find.byKey(const Key('reader-mode-button')));
      await _pumpFrames(tester, settleMs: 420);
      final webtoonAnchor = api.commits.last;
      expect(webtoonAnchor.readingMode, ReadingMode.webtoon);
      expect(webtoonAnchor.direction, ReadingDirection.vertical);

      // 3) 退出销毁阅读器，携带 webtoon/vertical 锚点重新打开书 A，再切回页漫
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));

      api.storedAnchor = webtoonAnchor;
      await mountBook(detailA, anchor: webtoonAnchor);
      await tester.tap(find.byKey(const Key('reader-mode-button')));
      await _pumpFrames(tester, settleMs: 420);

      expect(api.commits.last.readingMode, ReadingMode.paged);
      expect(
        api.commits.last.direction,
        ReadingDirection.ltr,
        reason: '切条漫退出重开后再切回页漫，必须恢复该书上次选择的左起方向',
      );
      expect(find.text('左起'), findsOneWidget);

      // 4) 同一 CoreApi 打开另一本书 B：不受书 A 左起记忆污染，保持默认右起 rtl
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      api.storedAnchor = null;
      await mountBook(detailB);
      expect(api.commits.last.readingMode, ReadingMode.paged);
      expect(api.commits.last.direction, ReadingDirection.rtl);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('5. 系统返回键分层收起抽屉与面板', () {
    testWidgets('带上层路由时系统返回先依次收起设置、目录与离线确认，最后一次才退出阅读器', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = _stripViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detail = _tideDetail(
        chapters: [
          _tideChapter(1, downloaded: true),
          _tideChapter(2, downloaded: false),
        ],
      );
      final api = _TideCoreApi(bookDetail: detail, pageBytes: pngs);
      final navKey = GlobalKey<NavigatorState>();
      Future<bool>? closingFuture;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
          home: const Scaffold(body: Text('UPPER_DETAIL_PAGE')),
        ),
      );

      unawaited(
        navKey.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: detail.chapters.first,
              localOnly: true,
              onClosing: (f) => closingFuture = f,
              onToggleTheme: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await _precacheBytes(tester, pngs);
      await _pumpFrames(tester, settleMs: 420);
      expect(find.byType(LiveReaderPage), findsOneWidget);

      // 1) 打开设置面板 -> handlePopRoute 仅关设置面板，留在阅读器
      await tester.tap(find.byKey(const Key('reader-settings-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('reader-settings-sheet')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('reader-settings-sheet')), findsNothing);
      expect(find.byType(LiveReaderPage), findsOneWidget);
      expect(closingFuture, isNull);

      // 2) 打开目录抽屉 -> handlePopRoute 仅关目录抽屉，留在阅读器
      await tester.tap(find.byKey(const Key('reader-toc-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('reader-toc-drawer')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('reader-toc-drawer')), findsNothing);
      expect(find.byType(LiveReaderPage), findsOneWidget);
      expect(closingFuture, isNull);

      // 3) 离线会话点下一话触发显式在线确认浮层 -> handlePopRoute 仅关确认浮层
      await tester.tap(find.byKey(const Key('reader-next-chapter')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('reader-explicit-online-prompt')),
        findsOneWidget,
      );

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('reader-explicit-online-prompt')),
        findsNothing,
      );
      expect(find.byType(LiveReaderPage), findsOneWidget);
      expect(closingFuture, isNull);

      // 4) 所有浮层均已关闭，再次 handlePopRoute 正常退出阅读器回到上层页面并关闭会话
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(LiveReaderPage), findsNothing);
      expect(find.text('UPPER_DETAIL_PAGE'), findsOneWidget);
      expect(closingFuture, isNotNull);
      expect(await closingFuture!, isTrue);
      expect(api.sessions.values.single.closed, isTrue);
    });
  });
}
