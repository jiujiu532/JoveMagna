import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/main.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:jovecomic_app/ui/detail_page.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _tideHeights = <int>[3000, 3700, 6200, 2750, 3410];
const _tideWidth = 1080;
const _viewport = Size(450, 800);
const _sceneKey = Key('tide-reader-scene');
const _wait = Duration(milliseconds: 500);

List<Uint8List>? _cachedTidePngs;

/// 原创合成《潮汐信箱》测试 PNG（宽 1080，高 [3000, 3700, 6200, 2750, 3410]）：
/// 深海蓝底色，底部绘制色带用于核验图底；第 3 图（index=2, 1080×6200）在 62% 处绘制黄色浮标。
Future<List<Uint8List>> _ensureTidePngs() async {
  if (_cachedTidePngs != null) return _cachedTidePngs!;
  final result = <Uint8List>[];
  for (var i = 0; i < _tideHeights.length; i++) {
    final h = _tideHeights[i];
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawColor(const Color(0xFF153A59), ui.BlendMode.src);
    // 顶部与底部辅助识别带
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 1080, 24),
      ui.Paint()..color = const Color(0xFF2B6CB0),
    );
    canvas.drawRect(
      Rect.fromLTWH(0, h - 24.0, 1080, 24),
      ui.Paint()..color = const Color(0xFFFF6B35),
    );
    if (i == 2) {
      // 精确以 62%（3844px）为中心绘制高 32px 的亮黄色浮标
      final center = h * 0.62;
      canvas.drawRect(
        Rect.fromLTWH(0, center - 16.0, 1080, 32.0),
        ui.Paint()..color = const Color(0xFFFFE000),
      );
    }
    final picture = recorder.endRecording();
    final image = await picture.toImage(_tideWidth, h);
    picture.dispose();
    try {
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      result.add(byteData!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  }
  return _cachedTidePngs = result;
}

ChapterSummary _tideChapter(
  int n, {
  String edition = 'zh',
  bool downloaded = false,
  bool missing = false,
  String readState = 'unread',
}) => ChapterSummary(
  id: 'ch-$n',
  index: n - 1,
  title: '第 $n 话 · 潮信 $n',
  editionKey: edition,
  chapterKey: '$edition:c$n',
  downloaded: downloaded,
  offlinePages: downloaded ? 5 : 0,
  missing: missing,
  readState: readState,
  markRevision: 1,
);

MangaDetail _tideDetail({
  required List<ChapterSummary> chapters,
  ReadingAnchor? anchor,
  String catalogRevision = 'cat-1',
  bool fromOffline = false,
}) => MangaDetail(
  sourceId: 'ManhwaClub',
  bookId: 'tide-mailbox',
  bookKey: 'ManhwaClub::tide-mailbox',
  title: '潮汐信箱',
  coverUrl: 'https://example.invalid/tide-cover.png',
  defaultMode: ReadingMode.webtoon,
  catalogRevision: catalogRevision,
  stateRevision: 1,
  chapters: chapters,
  inShelf: true,
  fromOffline: fromOffline,
  anchor: anchor,
);

typedef WindowCall = ({
  String readerId,
  int seq,
  String baseKey,
  int first,
  int last,
  int direction,
  bool nearEdge,
  String? targetKey,
  bool allowOnline,
});

typedef CommitCall = ({
  String readerId,
  int seq,
  ReadingAnchor anchor,
  bool confirm,
});

typedef ImageCall = ({String readerId, String token, bool prefetch});

class _MemorySession {
  _MemorySession({required this.id, required this.localOnly});

  final String id;
  bool localOnly;
  bool closed = false;
}

class _FakeTideLibrary implements LibraryApi {
  _FakeTideLibrary(this.owner);

  final _FakeTideCoreApi owner;

  @override
  Future<LibrarySnapshot> summary() async => LibrarySnapshot('lib-1', [
    ShelfEntry(
      bookKey: owner.bookDetail.bookKey,
      sourceId: owner.bookDetail.sourceId,
      bookId: owner.bookDetail.bookId,
      title: owner.bookDetail.title,
      coverUrl: owner.bookDetail.coverUrl,
      defaultMode: owner.bookDetail.defaultMode,
      downloadedChapters: owner.bookDetail.chapters
          .where((c) => c.downloaded)
          .length,
      anchor: owner.storedAnchor ?? owner.bookDetail.anchor,
    ),
  ]);

  @override
  Future<MangaDetail?> cachedDetail(String sourceId, String bookId) async {
    owner.cachedDetailCalls++;
    return owner.bookDetail.copyWith(
      anchor: owner.storedAnchor ?? owner.bookDetail.anchor,
    );
  }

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
  }) async {
    throw UnsupportedError('会话模式自动读标必须走 ReaderApi.mark');
  }
}

class _FakeTideCoreApi extends FakeCoreApi implements ReaderApi {
  _FakeTideCoreApi({required this.bookDetail, required this.pageBytes}) {
    _lib = _FakeTideLibrary(this);
  }

  MangaDetail bookDetail;
  final List<Uint8List> pageBytes;
  late final _FakeTideLibrary _lib;

  @override
  ReaderApi? get reader => readerEnabled ? this : null;
  bool readerEnabled = true;

  @override
  LibraryApi? get library => libraryEnabled ? _lib : null;
  bool libraryEnabled = true;

  String openOverrideStatus = '';
  String anchorStatusOverride = '';
  ReadingAnchor? storedAnchor;
  String manifestRevision = 'rev-v1';

  // 控制哪些章节未知初始尺寸（模拟远程无宽高图片异步解码补高）
  final Set<String> unknownSizeChapters = <String>{};
  final Set<int> unknownSizePageIndices = <int>{};

  // 控制延迟与故障注入
  final Map<(String, int), Completer<void>> windowGates =
      <(String, int), Completer<void>>{};
  final Set<(String, int)> failWindowEdges = <(String, int)>{};
  final Map<String, Completer<Uint8List>> imageGates =
      <String, Completer<Uint8List>>{};
  final Set<String> failImageTokens = <String>{};
  bool failCommits = false;

  // 观测日志
  int sessionCounter = 0;
  final Map<String, _MemorySession> sessions = <String, _MemorySession>{};
  final List<({String chapterKey, bool resume, bool localOnly})> openCalls =
      <({String chapterKey, bool resume, bool localOnly})>[];
  final List<WindowCall> windowCalls = <WindowCall>[];
  final List<ImageCall> imageCalls = <ImageCall>[];
  final List<String> canceledPrefetches = <String>[];
  final List<CommitCall> commitCalls = <CommitCall>[];
  final List<(String, String, String)> sessionMarks =
      <(String, String, String)>[];
  final List<String> eventsOrder = <String>[];
  int onlineManifestLoads = 0;
  int onlineImageLoads = 0;
  int onlineDetailCalls = 0;
  int onlineCoverCalls = 0;
  int cachedDetailCalls = 0;
  int legacyGetManifestCalls = 0;
  int legacySaveProgressCalls = 0;

  @override
  Future<BootstrapData?> bootstrap() async => BootstrapData(
    capabilities: const {
      'offlineDetail',
      'downloadSummary',
      'settingsPatch',
      'localCover',
      'libraryV2',
      'readerWindow',
    },
    sources: await listSources(),
    settings: await getSettings(),
    shelfPreview: [
      ShelfEntry(
        bookKey: bookDetail.bookKey,
        sourceId: bookDetail.sourceId,
        bookId: bookDetail.bookId,
        title: bookDetail.title,
        coverUrl: bookDetail.coverUrl,
        defaultMode: bookDetail.defaultMode,
        downloadedChapters: bookDetail.chapters
            .where((c) => c.downloaded)
            .length,
        anchor: storedAnchor ?? bookDetail.anchor,
      ),
    ],
    recent: const [],
    downloads: await downloadSummary(),
  );

  @override
  Future<DownloadsOverview> getDownloadsOverview() async {
    final offlineChs = bookDetail.chapters.where((c) => c.downloaded).toList();
    return DownloadsOverview(
      tasks: const [],
      offlineBooks: [
        if (offlineChs.isNotEmpty)
          OfflineBookSummary(
            bookKey: bookDetail.bookKey,
            sourceId: bookDetail.sourceId,
            bookId: bookDetail.bookId,
            title: bookDetail.title,
            coverUrl: bookDetail.coverUrl,
            defaultMode: bookDetail.defaultMode,
            chapters: offlineChs,
            totalBytes: 1024 * offlineChs.length,
            chapterCount: offlineChs.length,
          ),
      ],
      storage: StorageStats(
        offlineBytes: 1024 * offlineChs.length,
        cacheBytes: 0,
        offlineBooks: offlineChs.isEmpty ? 0 : 1,
      ),
    );
  }

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async {
    onlineDetailCalls++;
    return bookDetail.copyWith(anchor: storedAnchor ?? bookDetail.anchor);
  }

  @override
  Future<Uint8List> fetchCoverBytes({
    required String sourceId,
    required String bookId,
    required String coverUrl,
    String altCoverUrl = '',
    bool localOnly = false,
  }) async {
    if (!localOnly) onlineCoverCalls++;
    return kValidPngBytes;
  }

  @override
  Future<ChapterManifest> getChapterManifest({
    required String sourceId,
    required String bookId,
    required String chapterId,
    required String chapterTitle,
    String editionKey = '',
    String chapterKey = '',
  }) async {
    legacyGetManifestCalls++;
    return super.getChapterManifest(
      sourceId: sourceId,
      bookId: bookId,
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      editionKey: editionKey,
      chapterKey: chapterKey,
    );
  }

  @override
  Future<void> saveProgress({
    required ReadingAnchor anchor,
    required String title,
    required String coverUrl,
    String altCoverUrl = '',
  }) async {
    legacySaveProgressCalls++;
    return super.saveProgress(
      anchor: anchor,
      title: title,
      coverUrl: coverUrl,
      altCoverUrl: altCoverUrl,
    );
  }

  // ReaderApi 实现
  (String prev, String next) _neighborsOf(ChapterSummary chapter) {
    final sameEd = bookDetail.chapters
        .where((c) => c.editionKey == chapter.editionKey)
        .toList();
    final idx = sameEd.indexWhere((c) => c.chapterKey == chapter.chapterKey);
    if (idx < 0) return ('', '');
    String prev = '';
    if (idx > 0) {
      final p = sameEd[idx - 1];
      if (!p.missing || p.downloaded) prev = p.chapterKey;
    }
    String next = '';
    if (idx + 1 < sameEd.length) {
      final n = sameEd[idx + 1];
      if (!n.missing || n.downloaded) next = n.chapterKey;
    }
    return (prev, next);
  }

  ChapterManifest _manifestFor(ChapterSummary ch, {int? pageLimit}) {
    final count = pageLimit ?? pageBytes.length;
    final unknownAll = unknownSizeChapters.contains(ch.chapterKey);
    return ChapterManifest(
      sourceId: bookDetail.sourceId,
      bookId: bookDetail.bookId,
      bookKey: bookDetail.bookKey,
      chapterId: ch.id,
      chapterTitle: ch.title,
      editionKey: ch.editionKey,
      chapterKey: ch.chapterKey,
      revision: manifestRevision,
      offline: ch.downloaded,
      pages: [
        for (var i = 0; i < count; i++)
          PageEntry(
            imageId: 'p$i',
            index: i,
            width: (unknownAll || unknownSizePageIndices.contains(i))
                ? 0
                : _tideWidth,
            height: (unknownAll || unknownSizePageIndices.contains(i))
                ? 0
                : _tideHeights[i],
            imageToken: '${ch.chapterKey}/$i',
            offlineReady: ch.downloaded,
          ),
      ],
    );
  }

  int? customPageCount;

  @override
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  }) async {
    openCalls.add((
      chapterKey: chapter.chapterKey,
      resume: resume,
      localOnly: localOnly,
    ));
    eventsOrder.add('open:${chapter.chapterKey}:localOnly=$localOnly');

    if (openOverrideStatus.isNotEmpty) {
      return ReaderResult(
        readerId: '',
        windowSeq: 0,
        localOnly: localOnly,
        status: openOverrideStatus,
      );
    }

    final found = bookDetail.chapters
        .where(
          (c) =>
              c.chapterKey == chapter.chapterKey &&
              c.editionKey == chapter.editionKey,
        )
        .singleOrNull;
    if (found == null || (found.missing && !found.downloaded)) {
      return ReaderResult(
        readerId: '',
        windowSeq: 0,
        localOnly: localOnly,
        status: 'unavailable',
      );
    }
    final sources = await listSources();
    final sourceDisabled = sources.any(
      (s) => s.id == detail.sourceId && !s.enabled,
    );
    if (!found.downloaded) {
      if (sourceDisabled) {
        return ReaderResult(
          readerId: '',
          windowSeq: 0,
          localOnly: localOnly,
          status: 'disabled',
        );
      }
      if (localOnly) {
        return const ReaderResult(
          readerId: '',
          windowSeq: 0,
          localOnly: true,
          status: 'offlineRequired',
        );
      }
      onlineManifestLoads++;
    }

    final id = 'reader-${++sessionCounter}';
    sessions[id] = _MemorySession(id: id, localOnly: localOnly);
    final manifest = _manifestFor(found, pageLimit: customPageCount);
    final (prev, next) = _neighborsOf(found);

    String anchorStatus = anchorStatusOverride;
    ReadingAnchor? returnAnchor;
    final candidate = storedAnchor ?? detail.anchor;

    if (anchorStatus.isEmpty) {
      if (resume &&
          candidate != null &&
          candidate.chapterKey == found.chapterKey &&
          candidate.editionKey == found.editionKey) {
        if (candidate.schemaVersion == 2 &&
            candidate.manifestRevision == manifest.revision &&
            candidate.totalInChapter == manifest.pages.length &&
            candidate.imageIndex >= 0 &&
            candidate.imageIndex < manifest.pages.length &&
            candidate.imageId == manifest.pages[candidate.imageIndex].imageId) {
          anchorStatus = 'exact';
          returnAnchor = candidate;
        } else {
          anchorStatus = 'confirm';
          returnAnchor = candidate;
        }
      } else {
        anchorStatus = 'none';
      }
    } else if (anchorStatus == 'exact' || anchorStatus == 'confirm') {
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
    final session = sessions[readerId]!;
    final effectiveNear = nearEdge ?? (target == null && direction != 0);
    windowCalls.add((
      readerId: readerId,
      seq: windowSeq,
      baseKey: base.chapterKey,
      first: first,
      last: last,
      direction: target != null ? 0 : direction,
      nearEdge: effectiveNear,
      targetKey: target?.chapterKey,
      allowOnline: allowOnline,
    ));

    if (windowGates[(base.chapterKey, direction)] case final gate?) {
      await gate.future;
    }
    if (failWindowEdges.contains((base.chapterKey, direction))) {
      throw StateError('simulated neighbor network failure');
    }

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
      final sameEd = bookDetail.chapters
          .where((c) => c.editionKey == base.editionKey)
          .toList();
      final idx = sameEd.indexWhere((c) => c.chapterKey == base.chapterKey);
      final nextIdx = idx + direction;
      if (idx < 0 || nextIdx < 0 || nextIdx >= sameEd.length) {
        return ReaderResult(
          readerId: readerId,
          windowSeq: windowSeq,
          localOnly: session.localOnly,
          status: 'end',
        );
      }
      dest = sameEd[nextIdx];
    }

    if (dest == null || (dest.missing && !dest.downloaded)) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: session.localOnly,
        status: 'unavailable',
      );
    }

    final sources = await listSources();
    final sourceDisabled = sources.any(
      (s) => s.id == bookDetail.sourceId && !s.enabled,
    );

    if (allowOnline && !sourceDisabled) {
      session.localOnly = false;
    }

    if (!dest.downloaded) {
      if (sourceDisabled) {
        return ReaderResult(
          readerId: readerId,
          windowSeq: windowSeq,
          localOnly: session.localOnly,
          status: 'disabled',
        );
      }
      if (session.localOnly) {
        return ReaderResult(
          readerId: readerId,
          windowSeq: windowSeq,
          localOnly: true,
          status: 'offlineRequired',
        );
      }
      onlineManifestLoads++;
    }

    final manifest = _manifestFor(dest, pageLimit: customPageCount);
    final (prev, next) = _neighborsOf(dest);
    return ReaderResult(
      readerId: readerId,
      windowSeq: windowSeq,
      localOnly: session.localOnly,
      status: 'ok',
      manifest: manifest,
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
    imageCalls.add((readerId: readerId, token: imageToken, prefetch: prefetch));
    final parts = imageToken.split('/');
    final chapterKey = parts.first;
    final pageIdx = int.parse(parts.last);
    final ch = bookDetail.chapters.firstWhere(
      (c) => c.chapterKey == chapterKey,
    );
    if (!ch.downloaded) {
      final session = sessions[readerId]!;
      if (session.localOnly) {
        throw StateError('offline session blocked online image');
      }
      onlineImageLoads++;
    }
    if (failImageTokens.contains(imageToken)) {
      throw StateError('simulated page load error: $imageToken');
    }

    var canceled = false;
    unawaited(
      cancel?.then((_) {
        canceled = true;
        if (prefetch) canceledPrefetches.add(imageToken);
      }),
    );

    if (imageGates[imageToken] case final gate?) {
      final res = await Future.any<Uint8List?>([
        gate.future,
        if (cancel != null) cancel.then((_) => null),
      ]);
      if (canceled || res == null) {
        throw StateError('image request canceled');
      }
      return res;
    }
    if (canceled) throw StateError('image request canceled');
    return pageBytes[pageIdx % pageBytes.length];
  }

  @override
  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  }) async {
    eventsOrder.add(
      'commit:$readerId:$seq:${anchor.chapterKey}:${anchor.imageIndex}:confirm=$confirm',
    );
    if (sessions[readerId]?.closed ?? true) {
      throw StateError('cannot commit after session closed');
    }
    commitCalls.add((
      readerId: readerId,
      seq: seq,
      anchor: anchor,
      confirm: confirm,
    ));
    if (failCommits) throw StateError('simulated commit failure');
    storedAnchor = anchor;
  }

  @override
  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  ) async {
    eventsOrder.add('mark:$readerId:${chapter.chapterKey}:$mode');
    if (sessions[readerId]?.closed ?? true) {
      throw StateError('cannot mark after session closed');
    }
    sessionMarks.add((readerId, chapter.chapterKey, mode));
  }

  @override
  Future<void> close(String readerId) async {
    eventsOrder.add('close:$readerId');
    sessions[readerId]?.closed = true;
  }
}

Future<void> _precacheTide(WidgetTester tester, List<Uint8List> pngs) async {
  final ctx = tester.element(find.byType(MaterialApp));
  await tester.runAsync(() async {
    for (final b in pngs) {
      await precacheImage(MemoryImage(b), ctx);
    }
  });
}

ScrollPosition _stripPosition(WidgetTester tester) =>
    tester.state<ScrollableState>(find.byType(Scrollable).first).position;

/// 读取屏幕中心像素 RGBA（验证黄色浮标 0xFFE000FF 是否真实落在屏幕中线）。
Future<int> _readCenterPixel(WidgetTester tester) async {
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

void main() {
  group('1 · M3-1 / A1 《潮汐信箱》连续条漫单视口、补高零跳动与局部重试', () {
    testWidgets('从第 1 话末尾滑入第 2 话再滑回第 1 话：不清屏、无占高标题、顶栏话名同步', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = _viewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detail = _tideDetail(chapters: [_tideChapter(1), _tideChapter(2)]);
      final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
          home: RepaintBoundary(
            key: _sceneKey,
            child: LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: detail.chapters.first,
              onToggleTheme: () {},
            ),
          ),
        ),
      );
      await _precacheTide(tester, pngs);
      await tester.pumpAndSettle();

      expect(api.legacyGetManifestCalls, 0);
      expect(find.text('第 1 话 · 潮信 1'), findsOneWidget);
      // 连续会话条漫不渲染旧单章占高尾栏
      expect(find.textContaining('本话完'), findsNothing);

      final pos = _stripPosition(tester);
      // 第 1 话总适宽高度 = (3000+3700+6200+2750+3410) * 450 / 1080 = 7941.6667
      const ch1TotalHeight =
          (3000 + 3700 + 6200 + 2750 + 3410) * 450.0 / 1080.0;
      expect(pos.maxScrollExtent, closeTo(ch1TotalHeight - 800.0, 0.5));

      // 滑近第 1 话末尾，触发 window 接入第 2 话
      pos.jumpTo(ch1TotalHeight - 900.0);
      await tester.pump();
      await tester.pumpAndSettle();

      // 验证两话无缝拼接，总高精确等于两话图片总高之和（0 占高章节标题头！）
      expect(pos.maxScrollExtent, closeTo(ch1TotalHeight * 2 - 800.0, 0.5));

      // 跨章同屏交界处：第 1 话末图仍在屏内，第 2 话首图同时同屏显示（绝未清屏！）
      pos.jumpTo(ch1TotalHeight - 450.0);
      await tester.pump();
      await tester.pump();
      expect(find.byType(RawImage), findsAtLeastNWidgets(2));

      // 继续向下滑过章界进入第 2 话正文中线
      await tester.dragFrom(const Offset(225, 620), const Offset(0, -320));
      await tester.pumpAndSettle();

      // 顶栏话名已同步为第 2 话，并浮现非占高悬浮章名胶囊
      expect(find.text('第 2 话 · 潮信 2'), findsAtLeastNWidgets(1));
      expect(
        find.byKey(const Key('reader-floating-chapter-pill')),
        findsOneWidget,
      );

      // 反向滑回第 1 话，无需重新请求清单，顶栏同步切回第 1 话
      await tester.dragFrom(const Offset(225, 220), const Offset(0, 500));
      await tester.pumpAndSettle();
      expect(find.text('第 1 话 · 潮信 1'), findsAtLeastNWidgets(1));
      expect(api.openCalls, hasLength(1));
    });

    testWidgets('前章延迟到达 + 上方未知尺寸图片异步补高期间继续滑动，当前可见格跳动 <= 1px', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = _viewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detail = _tideDetail(chapters: [_tideChapter(1), _tideChapter(2)]);
      final prevWindowGate = Completer<void>();
      final ch2p0Gate = Completer<Uint8List>();
      final ch2p1Gate = Completer<Uint8List>();

      final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
        ..unknownSizePageIndices.addAll([0, 1])
        ..windowGates[('zh:c2', -1)] = prevWindowGate
        ..imageGates['zh:c2/0'] = ch2p0Gate
        ..imageGates['zh:c2/1'] = ch2p1Gate
        ..storedAnchor = ReadingAnchor(
          schemaVersion: 2,
          manifestRevision: 'rev-v1',
          bookKey: detail.bookKey,
          sourceId: detail.sourceId,
          bookId: detail.bookId,
          chapterId: 'ch-2',
          chapterTitle: '第 2 话 · 潮信 2',
          editionKey: 'zh',
          chapterKey: 'zh:c2',
          imageId: 'p2',
          imageIndex: 2,
          totalInChapter: 5,
          relativeOffset: 0.40,
          readingMode: ReadingMode.webtoon,
          direction: ReadingDirection.vertical,
          updatedAtMs: 100,
        );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
          home: RepaintBoundary(
            key: _sceneKey,
            child: LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: detail.chapters[1],
              resume: true,
              onToggleTheme: () {},
            ),
          ),
        ),
      );
      await _precacheTide(tester, pngs);
      await tester.pump();
      await tester.pump();

      // 向上滑近第 2 话前部，触发 direction = -1 的前章请求（被 prevWindowGate 扣住）
      final pos = _stripPosition(tester);
      pos.jumpTo(1200.0);
      await tester.pump();
      expect(
        api.windowCalls.any((w) => w.baseKey == 'zh:c2' && w.direction == -1),
        isTrue,
      );

      // 用户正在第 2 话第 3 图（p2）上继续手动滑动
      final gesture = await tester.startGesture(const Offset(225, 550));
      await gesture.moveBy(const Offset(0, -140));
      await tester.pump();

      final targetTileFinder = find.byKey(
        const ValueKey((
          'session-strip',
          (
            bookKey: 'ManhwaClub::tide-mailbox',
            editionKey: 'zh',
            chapterKey: 'zh:c2',
            revision: 'rev-v1',
            imageId: 'p2',
          ),
        )),
      );
      expect(targetTileFinder, findsOneWidget);
      final topBeforeArrival = tester.getTopLeft(targetTileFinder).dy;

      // 同时放行前章（第 1 话近 8000px 前插）与上方两张未知宽高图片（p0, p1 异步解码补高）！
      prevWindowGate.complete();
      ch2p0Gate.complete(pngs[0]);
      ch2p1Gate.complete(pngs[1]);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      await tester.pump();

      final topAfterArrival = tester.getTopLeft(targetTileFinder).dy;
      expect(
        (topAfterArrival - topBeforeArrival).abs(),
        lessThanOrEqualTo(1.0),
        reason: '前章到达与上方异步补高后，读者正在看的格子屏幕坐标跳动须 <= 1px',
      );

      // 手指继续拖动仍完全跟手
      await gesture.moveBy(const Offset(0, -60));
      await tester.pump();
      expect(
        tester.getTopLeft(targetTileFinder).dy,
        closeTo(topAfterArrival - 60.0, 1.0),
      );
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('邻章失败、单图失败与中间缺章：仅局部重试，绝不越过缺章拼接', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = _viewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      // 第 1、2 话正常，第 3 话 missing（未下载），第 4 话正常
      final detail = _tideDetail(
        chapters: [
          _tideChapter(1),
          _tideChapter(2),
          _tideChapter(3, missing: true),
          _tideChapter(4),
        ],
      );
      final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
        ..failWindowEdges.add(('zh:c1', 1))
        ..failImageTokens.add('zh:c1/4');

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
      await _precacheTide(tester, pngs);
      await tester.pumpAndSettle();

      // 滑到第 1 话底部：第 5 图（index=4）加载失败 + 第 2 话邻章请求失败
      final pos = _stripPosition(tester);
      pos.jumpTo(pos.maxScrollExtent);
      await tester.pump();
      await tester.pumpAndSettle();

      // 单图重试与邻章边界重试同时局部就绪，原第 1 话已加载画面不清空
      final imgRetry = find.byKey(const Key('reader-image-retry-4'));
      final neighborRetry = find.byKey(const Key('reader-retry-neighbor'));
      expect(imgRetry.hitTestable(), findsOneWidget);
      expect(neighborRetry.hitTestable(), findsOneWidget);

      // 末图失败期间停稳也不误标第 1 话已读
      await tester.pump(_wait);
      expect(
        api.sessionMarks.where((m) => m.$2 == 'zh:c1' && m.$3 == 'autoRead'),
        isEmpty,
      );

      // 修复单图与邻章后分别局部重试
      api.failImageTokens.remove('zh:c1/4');
      await tester.tap(imgRetry);
      await tester.pumpAndSettle();
      await tester.pump(_wait);
      expect(
        api.sessionMarks.where((m) => m.$2 == 'zh:c1' && m.$3 == 'autoRead'),
        hasLength(1),
      );

      api.failWindowEdges.remove(('zh:c1', 1));
      await tester.tap(neighborRetry);
      await tester.pumpAndSettle();

      // 第 2 话成功接入，繼續滑到第 2 话末尾：因第 3 话 missing，绝不能跳过第 3 话把第 4 话拼上来！
      pos.jumpTo(pos.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(
        api.imageCalls.any((c) => c.token.startsWith('zh:c4/')),
        isFalse,
        reason: '绝不允许越过缺失的第 3 话拼接第 4 话',
      );
    });
  });

  group('2 · M3-1 离线起读与在线边界确认纪律', () {
    testWidgets(
      '第 1、2 话离线，第 3 话未下载，第 4 话离线：连读 1→2，2→3 边界 0 在线请求且不跳接 4，自动滚动不越界，点一次解锁本会话，退出重开恢复受限',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = _viewport;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final pngs = (await tester.runAsync(_ensureTidePngs))!;
        final detail = _tideDetail(
          chapters: [
            _tideChapter(1, downloaded: true),
            _tideChapter(2, downloaded: true),
            _tideChapter(3, downloaded: false),
            _tideChapter(4, downloaded: true),
            _tideChapter(5, downloaded: false),
          ],
        );
        final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs);

        Future<void> mountSession(ChapterSummary start) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: buildJoveTheme().copyWith(
                platform: TargetPlatform.android,
              ),
              home: LiveReaderPage(
                api: api,
                detail: detail,
                initialChapter: start,
                onToggleTheme: () {},
              ),
            ),
          );
          await _precacheTide(tester, pngs);
          await tester.pumpAndSettle();
        }

        await mountSession(detail.chapters.first);
        expect(api.openCalls.last.localOnly, isTrue);

        // 1. 滑近第 1 话末尾：离线第 2 话直接无缝连读，0 在线请求
        var pos = _stripPosition(tester);
        const chHeight = (3000 + 3700 + 6200 + 2750 + 3410) * 450.0 / 1080.0;
        pos.jumpTo(chHeight - 900.0);
        await tester.pumpAndSettle();
        expect(pos.maxScrollExtent, closeTo(chHeight * 2 - 800.0, 0.5));
        expect(api.onlineManifestLoads, 0);
        expect(api.onlineImageLoads, 0);

        // 2. 滑近第 2→3 话边界前（距章末 600px，尚未贴近边界提示区）：0 在线请求，不提前弹窗打扰
        pos.jumpTo(chHeight * 2 - 800.0 - 600.0);
        await tester.pumpAndSettle();
        expect(api.onlineManifestLoads, 0);
        expect(api.onlineImageLoads, 0);
        expect(find.byKey(const Key('reader-continue-online')), findsNothing);
        // 所有滚动触发的 window 调用必须 allowOnline == false
        expect(api.windowCalls.every((w) => !w.allowOnline), isTrue);

        // 3. 开启自动滚动与惯性飞滑撞向第 2→3 话边界：绝不触发在线请求，也绝不跳接第 4 话！
        await tester.tap(find.byKey(const Key('reader-autoscroll-button')));
        await tester.pump(const Duration(seconds: 2));
        await tester.flingFrom(
          const Offset(225, 650),
          const Offset(0, -1200),
          2400,
        );
        await tester.pumpAndSettle();

        expect(api.onlineManifestLoads, 0);
        expect(api.onlineImageLoads, 0);
        expect(api.windowCalls.every((w) => !w.allowOnline), isTrue);
        expect(
          api.imageCalls.any((c) => c.token.startsWith('zh:c4/')),
          isFalse,
          reason: '未下载的第 3 话挡在中间，绝不能越过第 3 话接入已离线的第 4 话',
        );

        // 停在章界时浮现非占高的「继续在线阅读」按钮
        final continueBtn = find.byKey(const Key('reader-continue-online'));
        expect(continueBtn.hitTestable(), findsOneWidget);

        // 4. 用户明确点击一次「继续在线阅读」：接入第 3 话，且本会话后续第 4、5 话不再重复询问
        await tester.tap(continueBtn);
        await tester.pumpAndSettle();
        expect(api.onlineManifestLoads, 1);
        expect(api.windowCalls.where((w) => w.allowOnline), hasLength(1));

        // 继续滚过第 3 话、第 4 话直至接入在线第 5 话（无需再次点击确认！）
        pos = _stripPosition(tester);
        pos.jumpTo(pos.maxScrollExtent);
        await tester.pumpAndSettle();
        pos = _stripPosition(tester);
        pos.jumpTo(pos.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(
          api.onlineManifestLoads,
          2,
          reason: '第 4 话走离线副本，第 5 话直接在线连读不再重复询问',
        );
        expect(find.byKey(const Key('reader-continue-online')), findsNothing);
        // 滚到第 4/5 话时，早已离屏的第 1 话已被 retainVisible 裁撤
        pos.jumpTo(pos.maxScrollExtent);
        await tester.pumpAndSettle();

        // 5. 退出并重新从离线第 1 话打开：不保存成永久偏好，重新恢复 localOnly 受限！
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final onlineBeforeReopen = api.onlineManifestLoads;
        await mountSession(detail.chapters[1]); // 从已离线的第 2 话重开
        expect(api.openCalls.last.localOnly, isTrue);
        pos = _stripPosition(tester);
        pos.jumpTo(pos.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(api.onlineManifestLoads, onlineBeforeReopen);
        expect(
          find.byKey(const Key('reader-continue-online')).hitTestable(),
          findsOneWidget,
        );
      },
    );

    testWidgets('离线详情入口（Downloads -> DetailPage localOnly）与快速续读 0 在线偷跑', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detail = _tideDetail(
        chapters: [
          _tideChapter(1, downloaded: true),
          _tideChapter(2, downloaded: false),
        ],
      );
      final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
        ..storedAnchor = ReadingAnchor(
          schemaVersion: 2,
          manifestRevision: 'rev-v1',
          bookKey: detail.bookKey,
          sourceId: detail.sourceId,
          bookId: detail.bookId,
          chapterId: 'ch-1',
          chapterTitle: '第 1 话 · 潮信 1',
          editionKey: 'zh',
          chapterKey: 'zh:c1',
          imageId: 'p2',
          imageIndex: 2,
          totalInChapter: 5,
          relativeOffset: 0.62,
          readingMode: ReadingMode.webtoon,
          direction: ReadingDirection.vertical,
          updatedAtMs: 10,
        );

      await tester.pumpWidget(JoveComicApp(injectedApi: api));
      await _precacheTide(tester, pngs);
      await tester.pumpAndSettle();

      // 1. 书架快速续读已下载目标章：走 cachedDetail + localOnly open，0 次 getDetail！
      await tester.tap(
        find.byKey(Key('shelf-resume-${detail.bookKey}')).hitTestable(),
      );
      await tester.pumpAndSettle();
      expect(api.onlineDetailCalls, 0);
      expect(api.openCalls.single.localOnly, isTrue);

      // 返回书架，验证退出顺序：commit(若有) -> close
      await tester.tap(
        find.byKey(const Key('reader-back-button')).hitTestable(),
      );
      await tester.pumpAndSettle();
      expect(api.sessions.values.single.closed, isTrue);

      // 2. 切到「下载」栏点开离线书籍进入 DetailPage(localOnly: true)：0 次 getDetail、0 次在线封面！
      await tester.tap(
        find.byKey(const Key('nav-tab-downloads')).hitTestable(),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('潮汐信箱').hitTestable());
      await tester.pumpAndSettle();
      expect(find.byType(DetailPage), findsOneWidget);
      expect(api.onlineDetailCalls, 0);
      expect(api.onlineCoverCalls, 0);

      // 用户主动点击刷新按钮才发 getDetail
      await tester.tap(
        find.byKey(const Key('detail-refresh-online-button')).hitTestable(),
      );
      await tester.pumpAndSettle();
      expect(api.onlineDetailCalls, 1);
    });
  });

  group('3 · M3-2 / A2 精确续读、主动回翻与旧记录试读/只读保护', () {
    testWidgets(
      '第 3 图 1080×6200 黄色浮标在 62% 居中恢复、旋转屏幕、切页漫再切回条漫、退出重开误差均 <= 1px，且支持主动回翻保存',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = _viewport;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final pngs = (await tester.runAsync(_ensureTidePngs))!;
        final detail = _tideDetail(chapters: [_tideChapter(1)]);
        final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
          ..storedAnchor = ReadingAnchor(
            schemaVersion: 2,
            manifestRevision: 'rev-v1',
            bookKey: detail.bookKey,
            sourceId: detail.sourceId,
            bookId: detail.bookId,
            chapterId: 'ch-1',
            chapterTitle: '第 1 话 · 潮信 1',
            editionKey: 'zh',
            chapterKey: 'zh:c1',
            imageId: 'p2',
            imageIndex: 2,
            totalInChapter: 5,
            relativeOffset: 0.62,
            readingMode: ReadingMode.webtoon,
            direction: ReadingDirection.vertical,
            updatedAtMs: 50,
          );

        void verifyThirdImage62Centered(Size currentViewport) {
          final rawImages = find.byType(RawImage);
          Rect? thirdRect;
          for (final element in rawImages.evaluate()) {
            final raw = element.widget as RawImage;
            if (raw.image?.height == 6200) {
              thirdRect = tester.getRect(find.byWidget(raw));
              break;
            }
          }
          expect(thirdRect, isNotNull, reason: '第 3 图 1080×6200 必须在视口中渲染');
          final expectedHeight = currentViewport.width * 6200.0 / 1080.0;
          expect(thirdRect!.height, closeTo(expectedHeight, 0.5));
          final markerScreenY = thirdRect.top + thirdRect.height * 0.62;
          expect(
            (markerScreenY - currentViewport.height / 2).abs(),
            lessThanOrEqualTo(1.0),
            reason: '黄色浮标 62% 中线与视口正中心误差须 <= 1 逻辑像素',
          );
        }

        Future<void> mountReader() async {
          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: buildJoveTheme().copyWith(
                platform: TargetPlatform.android,
              ),
              home: RepaintBoundary(
                key: _sceneKey,
                child: LiveReaderPage(
                  api: api,
                  detail: detail,
                  initialChapter: detail.chapters.first,
                  resume: true,
                  onToggleTheme: () {},
                ),
              ),
            ),
          );
          await _precacheTide(tester, pngs);
          await tester.pumpAndSettle();
        }

        // 1. 首次恢复到 62%：隐藏工具栏采样屏幕中心真实像素为黄色浮标 0xFFE000FF
        await mountReader();
        await tester.tapAt(const Offset(225, 400));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();
        verifyThirdImage62Centered(_viewport);
        expect(await _readCenterPixel(tester), 0xFFE000FF);

        // 2. 旋转屏幕为横屏 800×450
        final landscape = _viewport.flipped;
        tester.view.physicalSize = landscape;
        await tester.pumpAndSettle();
        verifyThirdImage62Centered(landscape);
        expect(await _readCenterPixel(tester), 0xFFE000FF);

        // 恢复竖屏
        tester.view.physicalSize = _viewport;
        await tester.pumpAndSettle();
        verifyThirdImage62Centered(_viewport);

        // 3. 唤出工具栏：切换到页漫 -> 核对 62% -> 再切回条漫 -> 核对 62%
        await tester.tapAt(const Offset(225, 400));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('reader-mode-button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('reader-paged-canvas-rtl')),
          findsOneWidget,
        );
        verifyThirdImage62Centered(_viewport);

        await tester.tap(find.byKey(const Key('reader-mode-button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
        verifyThirdImage62Centered(_viewport);

        // 4. 退出重开：仍精确回到第 3 图 62%
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await mountReader();
        verifyThirdImage62Centered(_viewport);

        // 5. 主动滑到第 5 图（index=4），再主动回翻到第 2 图（index=1）保存新位置
        var pos = _stripPosition(tester);
        pos.jumpTo(pos.maxScrollExtent - 50);
        await tester.pumpAndSettle();
        await tester.pump(_wait);
        expect(api.storedAnchor!.imageIndex, 4);

        // 回翻到第 2 图中间（第 1 图高 1250，第 2 图高 1541.67，中点约 2020，offset = 1620）
        pos.jumpTo(1620.0);
        await tester.pumpAndSettle();
        await tester.pump(_wait);
        expect(api.storedAnchor!.schemaVersion, 2);
        expect(api.storedAnchor!.manifestRevision, 'rev-v1');
        expect(api.storedAnchor!.imageIndex, 1);
        expect(api.storedAnchor!.imageId, 'p1');
        expect(api.legacySaveProgressCalls, 0);
      },
    );

    testWidgets(
      'anchorStatus=confirm：试读、重定位、退出均 0 次 commit 与 0 次 mark；点确认且出帧才发 confirm=true；越界不提供越界试读、不跳末页；protected 全程只读',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = _viewport;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final pngs = (await tester.runAsync(_ensureTidePngs))!;
        final detail = _tideDetail(chapters: [_tideChapter(1)]);

        // --- 子场景 A：旧记录缺 manifestRevision（schemaVersion: 1），原位置第 3 张 62% 在范围内 ---
        final legacyAnchor = ReadingAnchor(
          schemaVersion: 1,
          bookKey: detail.bookKey,
          sourceId: detail.sourceId,
          bookId: detail.bookId,
          chapterId: 'ch-1',
          chapterTitle: '第 1 话 · 潮信 1',
          editionKey: 'zh',
          chapterKey: 'zh:c1',
          imageId: 'old-p2',
          imageIndex: 2,
          totalInChapter: 5,
          relativeOffset: 0.62,
          readingMode: ReadingMode.webtoon,
          direction: ReadingDirection.vertical,
          updatedAtMs: 10,
        );
        final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
          ..storedAnchor = legacyAnchor;

        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
            home: RepaintBoundary(
              key: _sceneKey,
              child: LiveReaderPage(
                api: api,
                detail: detail,
                initialChapter: detail.chapters.first,
                resume: true,
                onToggleTheme: () {},
              ),
            ),
          ),
        );
        await _precacheTide(tester, pngs);
        await tester.pumpAndSettle();
        await tester.pump(_wait);

        // 初始停在本话顶部（offset == 0），展示原位置提示条，0 次 commit、0 次 mark
        expect(_stripPosition(tester).pixels, closeTo(0.0, 0.01));
        expect(find.textContaining('上次读到第 3 张 · 图内 62%'), findsOneWidget);
        expect(
          find.byKey(const Key('reader-trial-old-anchor')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('reader-relocate-anchor')), findsOneWidget);
        expect(find.byKey(const Key('reader-confirm-anchor')), findsOneWidget);
        expect(api.commitCalls, isEmpty);
        expect(api.sessionMarks, isEmpty);

        // 点击「按旧位置试读」：跳到第 3 图 62%，但仍保持 confirm 状态，0 commit、0 mark！
        await tester.tap(find.byKey(const Key('reader-trial-old-anchor')));
        await tester.pumpAndSettle();
        await tester.pump(_wait);
        expect(_stripPosition(tester).pixels, greaterThan(3500.0));
        expect(api.commitCalls, isEmpty);
        expect(api.sessionMarks, isEmpty);

        // 未确认直接退出：依然 0 commit、0 mark，旧记录丝毫未改写！
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expect(api.commitCalls, isEmpty);
        expect(api.sessionMarks, isEmpty);
        expect(api.storedAnchor, same(legacyAnchor));

        // 重新进入，试读并点击「确认当前位置」（目标页已真实出帧）：发送 confirm: true 的 v2 commit！
        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
            home: LiveReaderPage(
              api: api,
              detail: detail,
              initialChapter: detail.chapters.first,
              resume: true,
              onToggleTheme: () {},
            ),
          ),
        );
        await _precacheTide(tester, pngs);
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('reader-trial-old-anchor')));
        await tester.pumpAndSettle();
        expect(api.commitCalls, isEmpty);

        await tester.tap(find.byKey(const Key('reader-confirm-anchor')));
        await tester.pumpAndSettle();

        expect(api.commitCalls, hasLength(1));
        final confirmedCommit = api.commitCalls.single;
        expect(confirmedCommit.confirm, isTrue);
        expect(confirmedCommit.anchor.schemaVersion, 2);
        expect(confirmedCommit.anchor.manifestRevision, 'rev-v1');
        expect(confirmedCommit.anchor.imageIndex, 2);
        expect(confirmedCommit.anchor.relativeOffset, closeTo(0.62, 0.01));
        // 确认提示条已收起，且从此刻重新开始取证
        expect(find.byKey(const Key('reader-confirm-banner')), findsNothing);
        await tester.pump(_wait);
        expect(api.sessionMarks.map((m) => m.$3), ['autoProgress']);

        // --- 子场景 B：原页号越界（原第 9 张 index=8，当前总页数 5） ---
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final outOfRangeApi =
            _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
              ..storedAnchor = ReadingAnchor(
                schemaVersion: 1,
                bookKey: detail.bookKey,
                sourceId: detail.sourceId,
                bookId: detail.bookId,
                chapterId: 'ch-1',
                chapterTitle: '第 1 话 · 潮信 1',
                editionKey: 'zh',
                chapterKey: 'zh:c1',
                imageId: 'p8',
                imageIndex: 8,
                totalInChapter: 10,
                relativeOffset: 0.5,
                readingMode: ReadingMode.webtoon,
                direction: ReadingDirection.vertical,
                updatedAtMs: 20,
              );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
            home: LiveReaderPage(
              api: outOfRangeApi,
              detail: detail,
              initialChapter: detail.chapters.first,
              resume: true,
              onToggleTheme: () {},
            ),
          ),
        );
        await _precacheTide(tester, pngs);
        await tester.pumpAndSettle();
        await tester.pump(_wait);

        // 安全停在顶部（不跳末页！），注明超出当前总页数，且不提供越界试读按钮
        expect(_stripPosition(tester).pixels, closeTo(0.0, 0.01));
        expect(find.textContaining('超出当前总页数'), findsOneWidget);
        expect(find.byKey(const Key('reader-trial-old-anchor')), findsNothing);
        expect(find.byKey(const Key('reader-relocate-anchor')), findsOneWidget);
        expect(outOfRangeApi.commitCalls, isEmpty);

        // --- 子场景 C：protected 只读保护状态 ---
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final protectedApi = _FakeTideCoreApi(
          bookDetail: detail,
          pageBytes: pngs,
        )..anchorStatusOverride = 'protected';

        await tester.pumpWidget(
          MaterialApp(
            theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
            home: LiveReaderPage(
              api: protectedApi,
              detail: detail,
              initialChapter: detail.chapters.first,
              resume: true,
              onToggleTheme: () {},
            ),
          ),
        );
        await _precacheTide(tester, pngs);
        await tester.pumpAndSettle();

        expect(find.text('原阅读记录受保护，本次阅读不覆盖原位置'), findsOneWidget);
        final pPos = _stripPosition(tester);
        pPos.jumpTo(pPos.maxScrollExtent);
        await tester.pumpAndSettle();
        await tester.pump(_wait);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        expect(protectedApi.commitCalls, isEmpty);
        expect(protectedApi.sessionMarks, isEmpty);
        expect(protectedApi.legacySaveProgressCalls, 0);
      },
    );

    testWidgets('预取反向撤回、damaged 坏副本拒不静默联网、commit 失败不降级调旧 saveProgress', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = _viewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pngs = (await tester.runAsync(_ensureTidePngs))!;
      final detail = _tideDetail(chapters: [_tideChapter(1)]);

      // 1. damaged 坏副本：明确展示损坏提示，0 在线请求，不回退旧接口
      final damagedApi = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
        ..openOverrideStatus = 'damaged';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme().copyWith(platform: TargetPlatform.android),
          home: LiveReaderPage(
            api: damagedApi,
            detail: detail,
            initialChapter: detail.chapters.first,
            localOnly: true,
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('离线副本已损坏'), findsOneWidget);
      expect(damagedApi.legacyGetManifestCalls, 0);
      expect(damagedApi.onlineManifestLoads, 0);

      // 2. 邻图预取反向滚走时立即触发 cancel，且 commit 失败绝不回退 saveProgress
      await tester.pumpWidget(const SizedBox.shrink());
      final prefetchGate = Completer<Uint8List>();
      final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
        ..imageGates['zh:c1/3'] = prefetchGate
        ..failCommits = true;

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
      await _precacheTide(tester, pngs);
      await tester.pump();
      await tester.pump();

      // 向下滚使 p3 进入向后预取，再向下到 p2 后反向滚回顶部 p0 使远端在途预取被立即撤回
      final pos = _stripPosition(tester);
      pos.jumpTo(1400.0);
      await tester.pump();
      expect(
        api.imageCalls.any((c) => c.token == 'zh:c1/3' && c.prefetch),
        isTrue,
      );
      pos.jumpTo(50.0);
      await tester.pump();
      expect(api.canceledPrefetches, contains('zh:c1/3'));

      await tester.pump(_wait);
      expect(api.commitCalls, isNotEmpty);
      expect(
        api.legacySaveProgressCalls,
        0,
        reason: '新会话 commit 失败时严禁降级调用旧 saveProgress',
      );
    });

    testWidgets(
      '显式选章离线确认、跨章同屏不借下话首图作证、退出 commit/mark->close 顺序及 quickRead 边界保护',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = _viewport;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final pngs = (await tester.runAsync(_ensureTidePngs))!;
        final detail = _tideDetail(
          chapters: [
            _tideChapter(1, downloaded: true),
            _tideChapter(2, downloaded: false),
          ],
        );
        // 第 1 话末图（index=4）初始失败，验证下一话首图不能替第 1 话作证
        final api = _FakeTideCoreApi(bookDetail: detail, pageBytes: pngs)
          ..failImageTokens.add('zh:c1/4');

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
        await _precacheTide(tester, pngs);
        await tester.pumpAndSettle();

        // 1. 在 localOnly 会话中点「下一话」选未下载的第 2 话：先 allowOnline=false 识别 offlineRequired，保留原画面
        await tester.tap(find.byKey(const Key('reader-next-chapter')));
        await tester.pumpAndSettle();
        expect(api.windowCalls.last.targetKey, 'zh:c2');
        expect(api.windowCalls.last.allowOnline, isFalse);
        expect(api.onlineManifestLoads, 0);
        expect(
          find.byKey(const Key('reader-explicit-online-prompt')),
          findsOneWidget,
        );

        // 点击「取消」，原第 1 话画面毫发无损，0 在线请求
        await tester.tap(find.byKey(const Key('reader-cancel-online')));
        await tester.pumpAndSettle();
        expect(find.text('第 1 话 · 潮信 1'), findsOneWidget);
        expect(api.onlineManifestLoads, 0);

        // 2. 滑到第 1 话底部并点「继续在线阅读」接入第 2 话：此时第 1 话末图失败，第 2 话首图同屏已出帧
        final pos = _stripPosition(tester);
        pos.jumpTo(pos.maxScrollExtent);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('reader-continue-online')));
        await tester.pumpAndSettle();
        // 向下微移使第 1 话末图失败占位与第 2 话已出帧首图同屏共现
        pos.jumpTo(pos.pixels + 350.0);
        await tester.pumpAndSettle();
        await tester.pump(_wait);

        expect(
          api.sessionMarks.where((m) => m.$2 == 'zh:c1' && m.$3 == 'autoRead'),
          isEmpty,
          reason: '绝不能用下一话首图替末图失败的上一话作证标已读',
        );

        // 修复第 1 话末图重试出帧并停稳 400ms -> 才对第 1 话发 autoRead
        api.failImageTokens.remove('zh:c1/4');
        await tester.tap(find.byKey(const Key('reader-image-retry-4')));
        await tester.pumpAndSettle();
        await tester.pump(_wait);
        expect(
          api.sessionMarks.where((m) => m.$2 == 'zh:c1' && m.$3 == 'autoRead'),
          hasLength(1),
        );

        // 3. 移动位置后退出会话，校验所有 commit / mark 均发生在 close(readerId) 之前
        pos.jumpTo(pos.pixels + 120.0);
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final closeIdx = api.eventsOrder.indexWhere(
          (e) => e.startsWith('close:reader-1'),
        );
        final lastCommitIdx = api.eventsOrder.lastIndexWhere(
          (e) => e.startsWith('commit:reader-1:'),
        );
        final lastMarkIdx = api.eventsOrder.lastIndexWhere(
          (e) => e.startsWith('mark:reader-1:'),
        );
        expect(closeIdx, greaterThan(lastCommitIdx));
        expect(closeIdx, greaterThan(lastMarkIdx));

        // 4. ShellPage._quickRead 异常保护：停用源未离线提示、锚点失效不静默跳首话
        tester.view.physicalSize = const Size(390, 844);
        final uncachedDetail = _tideDetail(
          chapters: [_tideChapter(1, downloaded: false)],
        );
        final shellApi = _FakeTideCoreApi(
          bookDetail: uncachedDetail,
          pageBytes: pngs,
        );
        await shellApi.setSourceEnabled('ManhwaClub', false);
        await tester.pumpWidget(JoveComicApp(injectedApi: shellApi));
        await tester.pumpAndSettle();

        await tester.tap(
          find
              .byKey(Key('shelf-resume-${uncachedDetail.bookKey}'))
              .hitTestable(),
        );
        await tester.pumpAndSettle();
        expect(find.text('本话未完整下载，来源已停用'), findsOneWidget);
        expect(shellApi.openCalls, isEmpty);

        // 恢复来源，但锚点指向已失效章节：提示重选，绝不静默打开第 1 话
        await tester.pumpWidget(const SizedBox.shrink());
        final staleAnchorApi =
            _FakeTideCoreApi(bookDetail: uncachedDetail, pageBytes: pngs)
              ..storedAnchor = ReadingAnchor(
                schemaVersion: 2,
                manifestRevision: 'rev-v1',
                bookKey: uncachedDetail.bookKey,
                sourceId: uncachedDetail.sourceId,
                bookId: uncachedDetail.bookId,
                chapterId: 'ch-99',
                chapterTitle: '第 99 话',
                editionKey: 'zh',
                chapterKey: 'zh:c99',
                imageId: 'p0',
                imageIndex: 0,
                totalInChapter: 5,
                relativeOffset: 0,
                readingMode: ReadingMode.webtoon,
                direction: ReadingDirection.vertical,
                updatedAtMs: 99,
              );
        await tester.pumpWidget(JoveComicApp(injectedApi: staleAnchorApi));
        await tester.pumpAndSettle();
        await tester.tap(
          find
              .byKey(Key('shelf-resume-${uncachedDetail.bookKey}'))
              .hitTestable(),
        );
        await tester.pumpAndSettle();
        expect(find.text('找不到原来的阅读位置，请从目录选择章节'), findsOneWidget);
        expect(staleAnchorApi.openCalls, isEmpty);
      },
    );
  });
}
