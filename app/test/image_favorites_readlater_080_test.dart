import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/native_bridge.dart';
import 'package:jovecomic_app/main.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

Future<Uint8List> _buildSolidPng(
  int width,
  int height, {
  Color color = const Color(0xFF285CE6),
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawColor(color, ui.BlendMode.src);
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

Future<void> _precacheImages(
  WidgetTester tester,
  Iterable<Uint8List> images,
) async {
  final ctx = tester.element(find.byType(MaterialApp));
  await tester.runAsync(() async {
    for (final bytes in images) {
      await precacheImage(MemoryImage(bytes), ctx);
    }
  });
}

Future<void> _pumpReaderFrames(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 16)),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 420));
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 12)),
  );
  await tester.pumpAndSettle();
}

/// 同时追踪 `readerPro` / `discoverFav` / 在线 `getDetail` 调用计数的会话核心测试桩。
class _FavReadLaterSessionApi extends FakeCoreApi implements ReaderApi {
  _FavReadLaterSessionApi({
    required this.stripPageBytes,
    this.enableReaderSession = true,
  }) {
    fakeReaderPro = _TracingReaderPro(this, super.readerPro!);
    fakeDiscoverFav = _TracingDiscoverFav(this, super.discoverFav!);
  }

  final Uint8List stripPageBytes;
  final bool enableReaderSession;

  int listImageFavoritesCalls = 0;
  final List<String> fetchedFavoriteByteIds = <String>[];
  int listReadLaterCalls = 0;
  int moveReadLaterCalls = 0;
  int removeReadLaterCalls = 0;
  int onlineGetDetailCalls = 0;
  bool failWindowTarget = false;
  bool forceConfirmAnchorOnOpen = false;
  final List<bool> commitConfirmFlags = <bool>[];
  final List<String> sentSessionMarks = <String>[];
  final List<ReadingAnchor> committedSessionAnchors = <ReadingAnchor>[];
  final Map<String, ReadingAnchor> sessionAnchors = <String, ReadingAnchor>{};

  @override
  ReaderApi? get reader => enableReaderSession ? this : null;

  @override
  Future<BootstrapData?> bootstrap() async {
    final base = await super.bootstrap();
    return BootstrapData(
      capabilities: {
        ...base!.capabilities,
        if (enableReaderSession) 'readerWindow',
      },
      sources: base.sources,
      settings: base.settings,
      shelfPreview: base.shelfPreview,
      recent: base.recent,
      downloads: base.downloads,
      readLaterPreview: base.readLaterPreview,
      moreReadLater: base.moreReadLater,
    );
  }

  @override
  Future<MangaDetail> getDetail(String sourceId, String bookId) async {
    onlineGetDetailCalls++;
    return _buildSessionDetail(sourceId, bookId, fromOffline: false);
  }

  @override
  Future<MangaDetail?> offlineDetail(
    String sourceId,
    String bookId,
    String chapterId,
  ) async {
    final base = await super.offlineDetail(sourceId, bookId, chapterId);
    if (base == null) return null;
    return _buildSessionDetail(sourceId, bookId, fromOffline: true);
  }

  MangaDetail _buildSessionDetail(
    String sourceId,
    String bookId, {
    required bool fromOffline,
  }) {
    final key = '$sourceId::$bookId';
    final isJm = sourceId == 'JM';
    final chapters = <ChapterSummary>[
      const ChapterSummary(
        id: 'ch-1',
        index: 0,
        title: '第 1 话 · 启程',
        editionKey: 'zh',
        chapterKey: 'zh:ch-1',
        downloaded: true,
        offlinePages: 3,
      ),
      const ChapterSummary(
        id: 'ch-2',
        index: 1,
        title: '第 2 话 · 夜航',
        editionKey: 'zh',
        chapterKey: 'zh:ch-2',
        downloaded: true,
        offlinePages: 3,
      ),
    ];
    return MangaDetail(
      sourceId: sourceId,
      bookId: bookId,
      bookKey: key,
      title: isJm
          ? FakeCoreApi.samplePagedBook.title
          : FakeCoreApi.sampleStripBook.title,
      coverUrl: isJm
          ? FakeCoreApi.samplePagedBook.coverUrl
          : FakeCoreApi.sampleStripBook.coverUrl,
      defaultMode: isJm ? ReadingMode.paged : ReadingMode.webtoon,
      catalogRevision: 'cat-080',
      stateRevision: 1,
      fromOffline: fromOffline,
      chapters: chapters,
      anchor: sessionAnchors[key],
    );
  }

  ChapterManifest _manifestFor(String bookKey, String chapterKey) {
    final parts = bookKey.split('::');
    final chId = chapterKey.split(':').last;
    final chTitle = chId == 'ch-1' ? '第 1 话 · 启程' : '第 2 话 · 夜航';
    return ChapterManifest(
      sourceId: parts.first,
      bookId: parts.last,
      bookKey: bookKey,
      chapterId: chId,
      chapterTitle: chTitle,
      editionKey: 'zh',
      chapterKey: chapterKey,
      revision: 'rev-080-$chId',
      offline: true,
      pages: List<PageEntry>.generate(
        3,
        (i) => PageEntry(
          imageId: '$chId-img-$i',
          index: i,
          width: 800,
          height: 1600,
          imageToken: '$bookKey::$chapterKey::$i',
          offlineReady: true,
        ),
      ),
    );
  }

  @override
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  }) async {
    final manifest = _manifestFor(detail.bookKey, chapter.chapterKey);
    final saved = sessionAnchors[detail.bookKey];
    final prev = chapter.chapterKey == 'zh:ch-2' ? 'zh:ch-1' : '';
    final next = chapter.chapterKey == 'zh:ch-1' ? 'zh:ch-2' : '';
    if (forceConfirmAnchorOnOpen && saved != null) {
      return ReaderResult(
        readerId: 'r-080-${detail.bookId}',
        windowSeq: 0,
        localOnly: localOnly,
        status: 'ok',
        anchorStatus: 'confirm',
        anchor: saved,
        manifest: manifest,
        previousKey: prev,
        nextKey: next,
      );
    }
    if (resume &&
        saved != null &&
        saved.chapterKey == chapter.chapterKey &&
        saved.editionKey == chapter.editionKey) {
      return ReaderResult(
        readerId: 'r-080-${detail.bookId}',
        windowSeq: 0,
        localOnly: localOnly,
        status: 'ok',
        anchorStatus: 'exact',
        anchor: saved,
        manifest: manifest,
        previousKey: prev,
        nextKey: next,
      );
    }
    return ReaderResult(
      readerId: 'r-080-${detail.bookId}',
      windowSeq: 0,
      localOnly: localOnly,
      status: 'ok',
      anchorStatus: 'none',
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
    var targetKey = target?.chapterKey ?? '';
    if (targetKey.isEmpty && direction != 0) {
      if (base.chapterKey == 'zh:ch-1' && direction > 0) {
        targetKey = 'zh:ch-2';
      } else if (base.chapterKey == 'zh:ch-2' && direction < 0) {
        targetKey = 'zh:ch-1';
      }
    }
    if (targetKey.isEmpty) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: false,
        status: 'end',
      );
    }
    if ((target != null || targetKey == 'zh:ch-2') && failWindowTarget) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: false,
        status: 'damaged',
      );
    }
    final manifest = _manifestFor(base.bookKey, targetKey);
    return ReaderResult(
      readerId: readerId,
      windowSeq: windowSeq,
      localOnly: false,
      status: 'ok',
      manifest: manifest,
      previousKey: targetKey == 'zh:ch-2' ? 'zh:ch-1' : '',
      nextKey: targetKey == 'zh:ch-1' ? 'zh:ch-2' : '',
    );
  }

  @override
  Future<Uint8List> image(
    String readerId,
    String imageToken, {
    bool prefetch = false,
    Future<void>? cancel,
  }) async => stripPageBytes;

  @override
  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  }) async {
    sessionAnchors[anchor.bookKey] = anchor;
    committedSessionAnchors.add(anchor);
    commitConfirmFlags.add(confirm);
    await super.saveProgress(
      anchor: anchor,
      title: FakeCoreApi.sampleStripBook.title,
      coverUrl: FakeCoreApi.sampleStripBook.coverUrl,
    );
  }

  @override
  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  ) async {
    sentSessionMarks.add('${chapter.chapterKey}:$mode');
  }

  @override
  Future<void> close(String readerId) async {}
}

class _TracingReaderPro implements ReaderProApi {
  _TracingReaderPro(this._host, this._delegate);

  final _FavReadLaterSessionApi _host;
  final ReaderProApi _delegate;

  @override
  Future<BookReaderPrefs?> getBookPrefs(String sourceId, String bookId) =>
      _delegate.getBookPrefs(sourceId, bookId);

  @override
  Future<BookReaderPrefs?> saveBookPrefs(
    String sourceId,
    String bookId,
    BookReaderPrefs prefs, {
    bool reset = false,
    bool clearCustomCover = false,
  }) => _delegate.saveBookPrefs(
    sourceId,
    bookId,
    prefs,
    reset: reset,
    clearCustomCover: clearCustomCover,
  );

  @override
  Future<BookReaderPrefs> setCustomCover(
    String sourceId,
    String bookId,
    Uint8List bytes,
  ) => _delegate.setCustomCover(sourceId, bookId, bytes);

  @override
  Future<BookReaderPrefs?> clearCustomCover(String sourceId, String bookId) =>
      _delegate.clearCustomCover(sourceId, bookId);

  @override
  Future<({List<ImageFavorite> items, int totalBytes})> listImageFavorites({
    String bookKey = '',
  }) {
    _host.listImageFavoritesCalls++;
    return _delegate.listImageFavorites(bookKey: bookKey);
  }

  @override
  Future<Uint8List> fetchImageFavoriteBytes(String id) {
    _host.fetchedFavoriteByteIds.add(id);
    return _delegate.fetchImageFavoriteBytes(id);
  }

  @override
  Future<ImageFavorite> addImageFavorite({
    required ImageFavorite draft,
    Uint8List? imageBytes,
  }) => _delegate.addImageFavorite(draft: draft, imageBytes: imageBytes);

  @override
  Future<void> deleteImageFavorite(String id) =>
      _delegate.deleteImageFavorite(id);
}

class _TracingDiscoverFav implements DiscoverFavApi {
  _TracingDiscoverFav(this._host, this._delegate);

  final _FavReadLaterSessionApi _host;
  final DiscoverFavApi _delegate;

  @override
  Future<List<ReadLaterEntry>> listReadLater() {
    _host.listReadLaterCalls++;
    return _delegate.listReadLater();
  }

  @override
  Future<List<ReadLaterEntry>> upsertReadLater(List<ReadLaterEntry> items) =>
      _delegate.upsertReadLater(items);

  @override
  Future<List<ReadLaterEntry>> removeReadLater(
    List<String> bookKeys, {
    bool clearAll = false,
  }) {
    _host.removeReadLaterCalls++;
    return _delegate.removeReadLater(bookKeys, clearAll: clearAll);
  }

  @override
  Future<List<ReadLaterEntry>> moveReadLaterToShelf(
    List<String> bookKeys, {
    String category = '默认',
  }) {
    _host.moveReadLaterCalls++;
    return _delegate.moveReadLaterToShelf(bookKeys, category: category);
  }

  @override
  Future<List<SearchShortcut>> listSearchShortcuts() =>
      _delegate.listSearchShortcuts();

  @override
  Future<SearchShortcut> saveSearchShortcut(SearchShortcut draft) =>
      _delegate.saveSearchShortcut(draft);

  @override
  Future<List<SearchShortcut>> deleteSearchShortcut(
    String id, {
    bool clearAll = false,
  }) => _delegate.deleteSearchShortcut(id, clearAll: clearAll);

  @override
  Future<List<KeywordBlockRule>> listBlockRules() => _delegate.listBlockRules();

  @override
  Future<KeywordBlockRule> saveBlockRule(KeywordBlockRule draft) =>
      _delegate.saveBlockRule(draft);

  @override
  Future<List<KeywordBlockRule>> deleteBlockRule(String id) =>
      _delegate.deleteBlockRule(id);
}

void main() {
  tearDown(() {
    NativeCoreBridge.debugSaveImageOverride = null;
    NativeCoreBridge.debugShareImageOverride = null;
  });

  testWidgets('图片收藏夹：书架与我的页双入口、按作品归类与时间序切换、空间统计、无本地原图降级书签及灯箱保存分享删除', (
    tester,
  ) async {
    final pngBytes = await tester.runAsync(() => _buildSolidPng(80, 160));
    final api = _FavReadLaterSessionApi(stripPageBytes: pngBytes!);

    api.imageFavorites.addAll(const <ImageFavorite>[
      ImageFavorite(
        id: 'fav-local-1',
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        bookTitle: '夜行漫游录',
        chapterId: 'ch-1',
        chapterTitle: '第 1 话 · 启程',
        editionKey: 'zh',
        chapterKey: 'zh:ch-1',
        imageId: 'ch-1-img-2',
        imageIndex: 2,
        totalInChapter: 3,
        relativeOffset: 0.62,
        readingMode: 'webtoon',
        hasLocalImage: true,
        byteSize: 2 * 1024 * 1024, // 2.00 MB
        createdAtMs: 1765900003000,
      ),
      ImageFavorite(
        id: 'fav-bookmark-only',
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        bookTitle: '夜行漫游录',
        chapterId: 'ch-2',
        chapterTitle: '第 2 话 · 夜航',
        editionKey: 'zh',
        chapterKey: 'zh:ch-2',
        imageId: 'ch-2-img-1',
        imageIndex: 1,
        totalInChapter: 3,
        relativeOffset: 0.35,
        readingMode: 'webtoon',
        hasLocalImage: false,
        byteSize: 0,
        createdAtMs: 1765900002000,
      ),
      ImageFavorite(
        id: 'fav-local-2',
        bookKey: 'JM::422866',
        sourceId: 'JM',
        bookId: '422866',
        bookTitle: '海港画集 422866',
        chapterId: 'ch-1',
        chapterTitle: '单行本第 1 卷',
        imageId: 'ch-1-img-1',
        imageIndex: 1,
        totalInChapter: 3,
        relativeOffset: 0.0,
        readingMode: 'paged',
        hasLocalImage: true,
        byteSize: 512 * 1024, // 0.50 MB
        createdAtMs: 1765900001000,
      ),
    ]);
    api.imageFavoriteBytesMap['fav-local-1'] = pngBytes;
    api.imageFavoriteBytesMap['fav-local-2'] = pngBytes;

    var savedCount = 0;
    var sharedCount = 0;
    NativeCoreBridge.debugSaveImageOverride =
        ({required fileName, required mimeType, required bytes}) async {
          savedCount++;
          return true;
        };
    NativeCoreBridge.debugShareImageOverride =
        ({
          required fileName,
          required mimeType,
          required bytes,
          required title,
        }) async {
          sharedCount++;
          return true;
        };

    await tester.pumpWidget(JoveComicApp(injectedApi: api));
    await _precacheImages(tester, [kValidPngBytes, pngBytes]);
    await tester.pumpAndSettle();

    // 冷启动阶段绝不主动拉取图片收藏列表与稍后阅读列表
    expect(api.listImageFavoritesCalls, 0);
    expect(api.listReadLaterCalls, 0);

    // 1. 从书架顶栏快捷图标进入图片收藏夹
    await tester.tap(find.byKey(const Key('shelf-open-image-favorites')));
    await tester.pumpAndSettle();
    expect(api.listImageFavoritesCalls, 1);

    // 验证空间占用统计（2.00 + 0.50 = 2.50 MB，不含定位书签）
    expect(
      find.textContaining('共收藏 3 张名场面 · 本地原图副本占用 2.50 MB（不含定位书签）'),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('img-fav-group-ManhwaClub::solo-arc')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('img-fav-group-JM::422866')), findsOneWidget);
    expect(find.text('第 3/3 页 · 图内 62%'), findsOneWidget);
    expect(find.text('第 2/3 页 · 图内 35%'), findsOneWidget);

    // 验证无本地原图项优雅降级，且绝不向核心请求原图字节
    expect(
      find.byKey(const Key('img-fav-bookmark-only-fav-bookmark-only')),
      findsOneWidget,
    );
    expect(api.fetchedFavoriteByteIds, isNot(contains('fav-bookmark-only')));

    // 2. 切换到「全部时间序」视图再切回「按作品归类」
    await tester.tap(find.byKey(const Key('img-fav-view-timeline')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('img-fav-group-ManhwaClub::solo-arc')),
      findsNothing,
    );
    expect(find.byKey(const Key('img-fav-card-fav-local-1')), findsOneWidget);
    await tester.tap(find.byKey(const Key('img-fav-view-grouped')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('img-fav-group-ManhwaClub::solo-arc')),
      findsOneWidget,
    );

    // 3. 打开大图灯箱测试保存、分享与删除
    final card2 = find.byKey(const Key('img-fav-card-fav-local-2'));
    await tester.ensureVisible(card2);
    await tester.pumpAndSettle();
    await tester.tap(card2);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('img-fav-lightbox')), findsOneWidget);
    await tester.tap(find.byKey(const Key('img-fav-save')));
    await tester.pumpAndSettle();
    expect(savedCount, 1);

    await tester.tap(find.byKey(const Key('img-fav-share')));
    await tester.pumpAndSettle();
    expect(sharedCount, 1);

    await tester.tap(find.byKey(const Key('img-fav-delete')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('共收藏 2 张名场面 · 本地原图副本占用 2.00 MB（不含定位书签）'),
      findsOneWidget,
    );

    // 4. 返回主壳，从「我的」页验证图片收藏夹卡片与两个新增偏好开关
    await tester.tap(find.byKey(const Key('img-fav-back')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('nav-tab-profile')));
    await tester.pumpAndSettle();

    final profileList = find.byType(ListView);
    final openFavCard = find.byKey(const Key('profile-open-image-favorites'));
    await tester.dragUntilVisible(
      openFavCard,
      profileList,
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    await tester.tap(openFavCard);
    await tester.pumpAndSettle();
    expect(find.text('图片收藏夹'), findsOneWidget);
    expect(api.listImageFavoritesCalls, 2);

    await tester.tap(find.byKey(const Key('img-fav-back')));
    await tester.pumpAndSettle();

    final translateSwitch = find.byKey(
      const Key('profile-switch-translate-tags'),
    );
    final quickBarSwitch = find.byKey(
      const Key('profile-switch-shelf-quick-bar'),
    );
    await tester.dragUntilVisible(
      translateSwitch,
      profileList,
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    await tester.tap(translateSwitch);
    await tester.pumpAndSettle();
    expect((await api.getSettings()).translateTags, isFalse);

    await tester.dragUntilVisible(
      quickBarSwitch,
      profileList,
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    await tester.tap(quickBarSwitch);
    await tester.pumpAndSettle();
    expect((await api.getSettings()).showShelfQuickBar, isFalse);
  });

  testWidgets('回看收藏页精准定位条漫第 3 张 0.62 比例并保护原主线进度：直接退出不覆盖、回到原进度、从此处接续', (
    tester,
  ) async {
    // 固定视口 400x600：800x1600 条漫单张适宽高度 = 800px，3 张共 2400px。
    // 第 3 张（index 2）top = 1600，relativeOffset 0.62 -> 中线 1600 + 800 * 0.62 = 2096 -> scrollOffset = 1796.0（maxExtent = 1800.0）！
    // 原主线第 2 话第 2 张（index 1）top = 800，relativeOffset 0.50 -> 中线 800 + 800 * 0.50 = 1200 -> scrollOffset = 900.0！
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final stripPng = await tester.runAsync(() => _buildSolidPng(800, 1600));
    final api = _FavReadLaterSessionApi(stripPageBytes: stripPng!);

    const mainAnchor = ReadingAnchor(
      schemaVersion: 2,
      manifestRevision: 'rev-080-ch-2',
      bookKey: 'ManhwaClub::solo-arc',
      sourceId: 'ManhwaClub',
      bookId: 'solo-arc',
      chapterId: 'ch-2',
      chapterTitle: '第 2 话 · 夜航',
      editionKey: 'zh',
      chapterKey: 'zh:ch-2',
      imageId: 'ch-2-img-1',
      imageIndex: 1,
      totalInChapter: 3,
      relativeOffset: 0.50,
      readingMode: ReadingMode.webtoon,
      direction: ReadingDirection.vertical,
      updatedAtMs: 1765900000000,
    );
    api.sessionAnchors['ManhwaClub::solo-arc'] = mainAnchor;
    await api.saveProgress(
      anchor: mainAnchor,
      title: '夜行漫游录',
      coverUrl: FakeCoreApi.sampleStripBook.coverUrl,
    );
    api.savedAnchorsLog.clear();

    // 离线缓存两话
    final detail = await api.getDetail('ManhwaClub', 'solo-arc');
    await api.enqueueDownload(detail: detail, chapters: detail.chapters);

    // 收藏第 1 话第 3 张（index 2），relativeOffset: 0.62（且设为仅定位书签也能无损跳回！）
    api.imageFavorites.add(
      const ImageFavorite(
        id: 'fav-ch1-p3',
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        bookTitle: '夜行漫游录',
        chapterId: 'ch-1',
        chapterTitle: '第 1 话 · 启程',
        editionKey: 'zh',
        chapterKey: 'zh:ch-1',
        manifestRevision: 'rev-080-ch-1',
        imageId: 'ch-1-img-2',
        imageIndex: 2,
        totalInChapter: 3,
        relativeOffset: 0.62,
        readingMode: 'webtoon',
        hasLocalImage: false,
        createdAtMs: 1765900010000,
      ),
    );

    await tester.pumpWidget(JoveComicApp(injectedApi: api));
    await _precacheImages(tester, [kValidPngBytes, stripPng]);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('shelf-open-image-favorites')));
    await tester.pumpAndSettle();

    // 1. 打开灯箱点击「跳回原书此页」
    await tester.tap(find.byKey(const Key('img-fav-card-fav-ch1-p3')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('img-fav-jump-to-book')));
    await _pumpReaderFrames(tester);

    // 验证打开第 1 话并精准定位到第 3 张 0.62 比例处（1796.0 px）
    expect(find.textContaining('第 1 话 · 启程'), findsWidgets);
    final readerScrollFinder = find.descendant(
      of: find.byKey(const Key('reader-webtoon-canvas')),
      matching: find.byType(Scrollable),
    );
    final initialScrollable = tester.state<ScrollableState>(readerScrollFinder);
    expect(initialScrollable.position.pixels, closeTo(1796.0, 1.5));

    // 验证显示主线进度保护横幅
    expect(
      find.byKey(const Key('reader-return-origin-banner')),
      findsOneWidget,
    );
    expect(find.text('正在回看收藏页 · 原进度：第 2 话 · 夜航 第 2 页'), findsOneWidget);

    // 分支 A：在回看期间滚动浏览，然后未点「从此处接续」直接按返回退出 -> 绝不覆盖原主线锚点！
    await tester.drag(
      find.byKey(const Key('reader-webtoon-canvas')),
      const Offset(0, 260),
    );
    await _pumpReaderFrames(tester);
    expect(api.committedSessionAnchors, isEmpty);

    await tester.tap(find.byKey(const Key('reader-back-button')));
    await tester.pumpAndSettle();
    expect(api.committedSessionAnchors, isEmpty);
    expect(api.sessionAnchors['ManhwaClub::solo-arc']?.chapterKey, 'zh:ch-2');
    expect(api.sessionAnchors['ManhwaClub::solo-arc']?.imageIndex, 1);
    expect(
      api.sessionAnchors['ManhwaClub::solo-arc']?.relativeOffset,
      closeTo(0.50, 1e-3),
    );

    // 分支 B：再次通过卡片快捷按钮「跳回原书」进入回看，点击「回到原进度」精准回到第 2 话第 2 页 0.50！
    await tester.tap(find.byKey(const Key('img-fav-card-jump-fav-ch1-p3')));
    await _pumpReaderFrames(tester);
    expect(
      find.byKey(const Key('reader-return-origin-banner')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('reader-return-origin-jump')));
    await _pumpReaderFrames(tester);

    expect(find.byKey(const Key('reader-return-origin-banner')), findsNothing);
    expect(find.textContaining('第 2 话 · 夜航'), findsWidgets);
    final jumpedOriginScrollable = tester.state<ScrollableState>(
      readerScrollFinder,
    );
    // StripWindow 连续窗口上方保留邻章 ch-1（2400px），ch-2 第 2 张 0.50 中线位于 2400 + 800 + 400 - 300 = 3300.0px
    expect(jumpedOriginScrollable.position.pixels, closeTo(3300.0, 1.5));

    await tester.tap(find.byKey(const Key('reader-back-button')));
    await tester.pumpAndSettle();
    expect(api.sessionAnchors['ManhwaClub::solo-arc']?.chapterKey, 'zh:ch-2');

    // 分支 C：再次跳入第 1 话第 3 张 0.62，点击「从此处接续」-> 立即持久化更新主线锚点到第 1 话第 3 张 0.62！
    await tester.tap(find.byKey(const Key('img-fav-card-jump-fav-ch1-p3')));
    await _pumpReaderFrames(tester);
    expect(
      tester.state<ScrollableState>(readerScrollFinder).position.pixels,
      closeTo(1796.0, 1.5),
    );

    await tester.tap(find.byKey(const Key('reader-return-origin-adopt')));
    await _pumpReaderFrames(tester);

    expect(find.byKey(const Key('reader-return-origin-banner')), findsNothing);
    expect(api.committedSessionAnchors, isNotEmpty);
    final adopted = api.sessionAnchors['ManhwaClub::solo-arc']!;
    expect(adopted.chapterKey, 'zh:ch-1');
    expect(adopted.imageIndex, 2);
    expect(adopted.relativeOffset, closeTo(0.62, 0.02));
  });

  testWidgets(
    '书架顶部可折叠速览区 shelf-quick-hub：继续阅读 0 网络离线直达、折叠保留数据、稍后阅读一键转入书架与移除（含窄屏大字零溢出）',
    (tester) async {
      final stripPng = await tester.runAsync(() => _buildSolidPng(400, 800));
      final api = _FavReadLaterSessionApi(stripPageBytes: stripPng!);

      // 预置 1 本已离线缓存的最近阅读漫画
      final detail = await api.getDetail('ManhwaClub', 'solo-arc');
      await api.enqueueDownload(detail: detail, chapters: detail.chapters);
      const historyAnchor = ReadingAnchor(
        schemaVersion: 2,
        manifestRevision: 'rev-080-ch-1',
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        chapterId: 'ch-1',
        chapterTitle: '第 1 话 · 启程',
        editionKey: 'zh',
        chapterKey: 'zh:ch-1',
        imageId: 'ch-1-img-1',
        imageIndex: 1,
        totalInChapter: 3,
        relativeOffset: 0.4,
        readingMode: ReadingMode.webtoon,
        direction: ReadingDirection.vertical,
        updatedAtMs: 1765900050000,
      );
      api.sessionAnchors['ManhwaClub::solo-arc'] = historyAnchor;
      await api.saveProgress(
        anchor: historyAnchor,
        title: '夜行漫游录',
        coverUrl: FakeCoreApi.sampleStripBook.coverUrl,
      );
      await api.saveToShelf(
        ShelfEntry(
          bookKey: 'ManhwaClub::solo-arc',
          sourceId: 'ManhwaClub',
          bookId: 'solo-arc',
          title: '夜行漫游录',
          coverUrl: FakeCoreApi.sampleStripBook.coverUrl,
          defaultMode: ReadingMode.webtoon,
          downloadedChapters: 2,
          anchor: historyAnchor,
        ),
      );

      // 预置 2 本稍后阅读作品（由 BootstrapData.readLaterPreview 冷启动零请求带入）
      api.readLaterEntries.addAll(<ReadLaterEntry>[
        ReadLaterEntry.fromSummary(
          FakeCoreApi.samplePagedBook,
          addedAtMs: 1765900060000,
        ),
        const ReadLaterEntry(
          bookKey: 'MangaRead::wind-valley',
          sourceId: 'MangaRead',
          bookId: 'wind-valley',
          title: '风谷旅人手记',
          coverUrl: '',
          defaultMode: ReadingMode.paged,
          addedAtMs: 1765900055000,
        ),
      ]);
      api.onlineGetDetailCalls = 0;

      await tester.pumpWidget(JoveComicApp(injectedApi: api));
      await _precacheImages(tester, [kValidPngBytes, stripPng]);
      await tester.pumpAndSettle();

      // 冷启动直接由 BootstrapData.readLaterPreview 填充，0 次 listReadLater 请求
      expect(api.listReadLaterCalls, 0);
      expect(find.byKey(const Key('shelf-quick-hub')), findsOneWidget);
      expect(
        find.byKey(const Key('shelf-continue-reading-strip')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('shelf-read-later-strip')), findsOneWidget);
      expect(
        find.byKey(const Key('shelf-read-later-card-JM::422866')),
        findsOneWidget,
      );

      // 1. 折叠与展开速览区：折叠隐藏内容但绝不删除数据
      await tester.tap(find.byKey(const Key('shelf-quick-hub-toggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('shelf-read-later-strip')), findsNothing);
      expect(api.readLaterEntries, hasLength(2));

      await tester.tap(find.byKey(const Key('shelf-quick-hub-toggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('shelf-read-later-strip')), findsOneWidget);

      // 2. 点击「继续阅读」微卡：离线副本 0 次在线 getDetail 请求直达阅读器
      await tester.tap(
        find.byKey(const Key('shelf-quick-continue-ManhwaClub::solo-arc')),
      );
      await _pumpReaderFrames(tester);
      expect(api.onlineGetDetailCalls, 0);
      expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
      await tester.tap(find.byKey(const Key('reader-back-button')));
      await tester.pumpAndSettle();

      // 3. 一键将稍后阅读作品「转入书架」
      await tester.tap(
        find.byKey(const Key('shelf-read-later-to-shelf-JM::422866')),
      );
      await tester.pumpAndSettle();
      expect(api.moveReadLaterCalls, 1);
      expect(
        find.byKey(const Key('shelf-read-later-card-JM::422866')),
        findsNothing,
      );
      expect(find.byKey(const Key('shelf-card-JM::422866')), findsOneWidget);

      // 4. 移除剩余的稍后阅读项
      await tester.tap(
        find.byKey(const Key('shelf-read-later-remove-MangaRead::wind-valley')),
      );
      await tester.pumpAndSettle();
      expect(api.removeReadLaterCalls, 1);
      expect(find.byKey(const Key('shelf-read-later-strip')), findsNothing);

      // 5. 窄屏 320x640 @ 1.6x 大字与横屏 800x390 零溢出校验
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
          child: JoveComicApp(injectedApi: api),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      tester.view.physicalSize = const Size(800, 390);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('单章兼容核心（无 readerWindow）下回看收藏页与主线进度保护同样精准生效', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final stripPng = await tester.runAsync(() => _buildSolidPng(800, 1200));
    final api = _FavReadLaterSessionApi(
      stripPageBytes: stripPng!,
      enableReaderSession: false,
    );

    const mainAnchor = ReadingAnchor(
      bookKey: 'ManhwaClub::solo-arc',
      sourceId: 'ManhwaClub',
      bookId: 'solo-arc',
      chapterId: 'ch-2',
      chapterTitle: '第 2 话 · 夜航',
      editionKey: 'zh',
      chapterKey: 'zh:ch-2',
      imageId: 'ch-2-img-1',
      imageIndex: 1,
      totalInChapter: 3,
      relativeOffset: 0.5,
      readingMode: ReadingMode.webtoon,
      direction: ReadingDirection.vertical,
      updatedAtMs: 1765900000000,
    );
    api.sessionAnchors['ManhwaClub::solo-arc'] = mainAnchor;
    await api.saveProgress(
      anchor: mainAnchor,
      title: '夜行漫游录',
      coverUrl: FakeCoreApi.sampleStripBook.coverUrl,
    );
    api.savedAnchorsLog.clear();

    api.imageFavorites.add(
      const ImageFavorite(
        id: 'fav-legacy-ch1-p3',
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        bookTitle: '夜行漫游录',
        chapterId: 'ch-1',
        chapterTitle: '第 1 话 · 启程',
        editionKey: 'zh',
        chapterKey: 'zh:ch-1',
        imageId: 'ch-1-img-2',
        imageIndex: 2,
        totalInChapter: 3,
        relativeOffset: 0.62,
        readingMode: 'webtoon',
        hasLocalImage: false,
        createdAtMs: 1765900010000,
      ),
    );

    await tester.pumpWidget(JoveComicApp(injectedApi: api));
    await _precacheImages(tester, [kValidPngBytes, stripPng]);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('shelf-open-image-favorites')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('img-fav-card-jump-fav-legacy-ch1-p3')),
    );
    await _pumpReaderFrames(tester);

    expect(
      find.byKey(const Key('reader-return-origin-banner')),
      findsOneWidget,
    );
    expect(api.savedAnchorsLog, isEmpty);

    await tester.tap(find.byKey(const Key('reader-back-button')));
    await tester.pumpAndSettle();
    expect(api.savedAnchorsLog, isEmpty);
  });

  testWidgets(
    '回看收藏页跳回原章失败时不丢保护态不误标已读；confirm 旧锚点下仍准确定位收藏页并支持接续确认；超 48 条稍后读自动补齐且速览展示最新追更',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(400, 660);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final stripPng = await tester.runAsync(() => _buildSolidPng(800, 1200));
      final api = _FavReadLaterSessionApi(stripPageBytes: stripPng!);

      // 写入 50 条稍后阅读（>48）与 1 本带 newlyAddedCount 的追更书
      for (var i = 0; i < 50; i++) {
        api.readLaterEntries.add(
          ReadLaterEntry(
            bookKey: 'MangaRead::rl-$i',
            sourceId: 'MangaRead',
            bookId: 'rl-$i',
            title: '待读作品 $i',
            coverUrl: '',
            defaultMode: ReadingMode.webtoon,
            addedAtMs: 1765900000000 + i,
          ),
        );
      }
      await api.saveToShelf(
        const ShelfEntry(
          bookKey: 'ManhwaClub::solo-arc',
          sourceId: 'ManhwaClub',
          bookId: 'solo-arc',
          title: '夜行漫游录',
          coverUrl: '',
          defaultMode: ReadingMode.webtoon,
          following: true,
          newlyAddedCount: 3,
        ),
      );

      // 主进度在第 2 话，收藏在第 1 话；模拟跳回第 2 话时受损失败
      const mainAnchor = ReadingAnchor(
        bookKey: 'ManhwaClub::solo-arc',
        sourceId: 'ManhwaClub',
        bookId: 'solo-arc',
        chapterId: 'ch-2',
        chapterTitle: '第 2 话 · 夜航',
        editionKey: 'zh',
        chapterKey: 'zh:ch-2',
        imageId: 'ch-2-img-2',
        imageIndex: 2,
        totalInChapter: 3,
        relativeOffset: 0.4,
        readingMode: ReadingMode.webtoon,
        direction: ReadingDirection.vertical,
        updatedAtMs: 1765900050000,
      );
      api.sessionAnchors['ManhwaClub::solo-arc'] = mainAnchor;
      await api.saveProgress(
        anchor: mainAnchor,
        title: '夜行漫游录',
        coverUrl: FakeCoreApi.sampleStripBook.coverUrl,
      );
      api.savedAnchorsLog.clear();
      api.imageFavorites.add(
        const ImageFavorite(
          id: 'fav-guard-ch1',
          bookKey: 'ManhwaClub::solo-arc',
          sourceId: 'ManhwaClub',
          bookId: 'solo-arc',
          bookTitle: '夜行漫游录',
          chapterId: 'ch-1',
          chapterTitle: '第 1 话 · 启程',
          editionKey: 'zh',
          chapterKey: 'zh:ch-1',
          imageId: 'ch-1-img-1',
          imageIndex: 1,
          totalInChapter: 3,
          relativeOffset: 0.3,
          readingMode: 'webtoon',
          createdAtMs: 1765900060000,
        ),
      );

      await tester.pumpWidget(JoveComicApp(injectedApi: api));
      await _precacheImages(tester, [kValidPngBytes, stripPng]);
      await tester.pumpAndSettle();

      // 1. >48 条稍后读触发了首帧后补拉 listReadLater，且速览展示了「最新追更」分节
      expect(api.listReadLaterCalls, 1);
      expect(
        find.byKey(const Key('shelf-latest-updates-strip')),
        findsOneWidget,
      );
      expect(find.text('+3 话'), findsOneWidget);

      // 2. 打开收藏页，令切回第 2 话失败：横幅仍保留、零 commit、零 autoRead 误标
      api.failWindowTarget = true;
      await tester.tap(find.byKey(const Key('shelf-open-image-favorites')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('img-fav-card-jump-fav-guard-ch1')),
      );
      await _pumpReaderFrames(tester);

      expect(
        find.byKey(const Key('reader-return-origin-banner')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('reader-return-origin-jump')));
      await tester.pumpAndSettle();

      // 失败后横幅未消失，直接退出也绝不覆盖第 2 话主进度、绝不把第 1 话标为已读
      expect(
        find.byKey(const Key('reader-return-origin-banner')),
        findsOneWidget,
      );
      expect(api.committedSessionAnchors, isEmpty);
      expect(api.sentSessionMarks, isEmpty);

      await tester.tap(find.byKey(const Key('reader-back-button')));
      await tester.pumpAndSettle();
      expect(api.committedSessionAnchors, isEmpty);
      expect(api.sessionAnchors['ManhwaClub::solo-arc']?.chapterId, 'ch-2');

      // 3. 当服务端返回 confirm 状态时，打开收藏页仍定位到第 2 页且点「从此处接续」以 confirm:true 提交
      api.failWindowTarget = false;
      api.forceConfirmAnchorOnOpen = true;
      await tester.tap(
        find.byKey(const Key('img-fav-card-jump-fav-guard-ch1')),
      );
      await _pumpReaderFrames(tester);

      expect(
        find.byKey(const Key('reader-return-origin-banner')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('reader-return-origin-adopt')));
      await _pumpReaderFrames(tester);

      expect(
        find.byKey(const Key('reader-return-origin-banner')),
        findsNothing,
      );
      expect(api.commitConfirmFlags, contains(true));
      expect(api.committedSessionAnchors.last.chapterId, 'ch-1');
    },
  );
}
