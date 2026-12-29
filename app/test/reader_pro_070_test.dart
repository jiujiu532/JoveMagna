import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/native_bridge.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:jovecomic_app/reader/reader_image_sheet.dart';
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

Future<void> _precacheList(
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

Future<void> _pumpReader(WidgetTester tester, {int settleMs = 360}) async {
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

Offset _scrubberAt(WidgetTester tester, double ratio) {
  final rect = tester.getRect(find.byKey(const Key('reader-lens-scrubber')));
  final trackWidth = rect.width - 24.0;
  return Offset(rect.left + 12.0 + trackWidth * ratio, rect.center.dy);
}

/// 支持多书、自定义页面尺寸、自定义图片字节、图片请求计数与跨实例共享持久化的会话核心桩。
class _ProTestStore {
  AppSettings settings = const AppSettings();
  final Map<String, BookReaderPrefs> bookPrefs = <String, BookReaderPrefs>{};
  final Map<String, Uint8List> customCovers = <String, Uint8List>{};
  final List<ImageFavorite> favorites = <ImageFavorite>[];
  final Map<String, Uint8List> favoriteBytes = <String, Uint8List>{};
  final Map<String, ReadingAnchor> anchors = <String, ReadingAnchor>{};
}

class _ProCoreApi extends FakeCoreApi implements ReaderApi {
  _ProCoreApi({
    required this.store,
    required this.manifestsByChapterKey,
    required this.imagesByToken,
    this.failTokens = const <String>{},
  }) {
    bookPrefsMap.addAll(store.bookPrefs);
  }

  final _ProTestStore store;
  final Map<String, ChapterManifest> manifestsByChapterKey;
  final Map<String, Uint8List> imagesByToken;
  final Set<String> failTokens;
  final List<String> requestedImageTokens = <String>[];

  @override
  ReaderApi? get reader => this;

  @override
  Future<AppSettings> getSettings() async => store.settings;

  @override
  Future<AppSettings> saveSettings(AppSettings settings) async {
    store.settings = settings.copyWith(revision: store.settings.revision + 1);
    return store.settings;
  }

  @override
  Future<AppSettings> patchSettings(
    int baseRevision,
    Map<String, Object?> changes,
  ) async {
    store.settings = store.settings
        .merge(changes)
        .copyWith(revision: store.settings.revision + 1);
    return store.settings;
  }

  void syncStoreFromLocal() {
    store.bookPrefs
      ..clear()
      ..addAll(bookPrefsMap);
    store.customCovers
      ..clear()
      ..addAll(customCoverBytesMap);
    store.favorites
      ..clear()
      ..addAll(imageFavorites);
    store.favoriteBytes
      ..clear()
      ..addAll(imageFavoriteBytesMap);
  }

  (String, String) _neighbors(List<ChapterSummary> chapters, String chKey) {
    final idx = chapters.indexWhere((c) => c.chapterKey == chKey);
    if (idx < 0) return ('', '');
    final prev = idx > 0 ? chapters[idx - 1].chapterKey : '';
    final next = idx + 1 < chapters.length ? chapters[idx + 1].chapterKey : '';
    return (prev, next);
  }

  late List<ChapterSummary> _activeBookChapters;

  @override
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  }) async {
    _activeBookChapters = detail.chapters;
    final manifest = manifestsByChapterKey[chapter.chapterKey]!;
    final (prev, next) = _neighbors(_activeBookChapters, chapter.chapterKey);
    final saved = store.anchors[detail.bookKey];
    if (resume &&
        saved != null &&
        saved.chapterKey == chapter.chapterKey &&
        saved.editionKey == chapter.editionKey) {
      return ReaderResult(
        readerId: 'pro-r-${detail.bookId}',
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
      readerId: 'pro-r-${detail.bookId}',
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
    String targetKey = target?.chapterKey ?? '';
    if (targetKey.isEmpty && direction != 0) {
      final (prev, next) = _neighbors(_activeBookChapters, base.chapterKey);
      targetKey = direction < 0 ? prev : next;
      if (targetKey.isEmpty) {
        return ReaderResult(
          readerId: readerId,
          windowSeq: windowSeq,
          localOnly: false,
          status: 'end',
        );
      }
    }
    final manifest = manifestsByChapterKey[targetKey];
    if (manifest == null) {
      return ReaderResult(
        readerId: readerId,
        windowSeq: windowSeq,
        localOnly: false,
        status: 'end',
      );
    }
    final (prev, next) = _neighbors(_activeBookChapters, targetKey);
    return ReaderResult(
      readerId: readerId,
      windowSeq: windowSeq,
      localOnly: false,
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
    requestedImageTokens.add(imageToken);
    if (failTokens.contains(imageToken)) {
      throw StateError('bad image: $imageToken');
    }
    await Future<void>.value();
    return imagesByToken[imageToken] ?? kValidPngBytes;
  }

  @override
  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  }) async {
    store.anchors[anchor.bookKey] = anchor;
  }

  @override
  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  ) async {}

  @override
  Future<void> close(String readerId) async {
    syncStoreFromLocal();
  }
}

ChapterSummary _mkChapter(String id, int index, String title) => ChapterSummary(
  id: id,
  index: index,
  title: title,
  editionKey: 'zh',
  chapterKey: 'zh:$id',
  downloaded: false,
  markRevision: 1,
);

MangaDetail _mkDetail({
  required String bookId,
  required String title,
  required ReadingMode defaultMode,
  required List<ChapterSummary> chapters,
  ReadingAnchor? anchor,
  BookReaderPrefs? readerPrefs,
}) => MangaDetail(
  sourceId: 'Src',
  bookId: bookId,
  bookKey: 'Src::$bookId',
  title: title,
  coverUrl: 'https://example.invalid/$bookId.png',
  defaultMode: defaultMode,
  catalogRevision: 'cat-070',
  stateRevision: 1,
  chapters: chapters,
  anchor: anchor,
  readerPrefs: readerPrefs,
);

void main() {
  tearDown(() {
    NativeCoreBridge.debugSaveImageOverride = null;
    NativeCoreBridge.debugShareImageOverride = null;
    NativeCoreBridge.debugKeepScreenOn = false;
    NativeCoreBridge.debugVolumeInterceptEnabled = false;
  });

  group('0. 0.7.0 模型与 readerProV1 回环协议契约', () {
    test('AppSettings 四项新字段默认值、changesTo、相等性与哈希一致', () {
      const base = AppSettings();
      expect(base.keepScreenOn, isTrue);
      expect(base.volumeKeyPaging, isFalse);
      expect(base.autoDetectLayout, isTrue);
      expect(base.autoReadSkipBadSec, 0);

      final edited = base.copyWith(
        keepScreenOn: false,
        volumeKeyPaging: true,
        autoDetectLayout: false,
        autoReadSkipBadSec: 5,
      );
      expect(base.changesTo(edited), <String, Object?>{
        'keepScreenOn': false,
        'volumeKeyPaging': true,
        'autoDetectLayout': false,
        'autoReadSkipBadSec': 5,
      });

      final roundTrip = AppSettings.fromJson(edited.toJson());
      expect(roundTrip, equals(edited));
      expect(roundTrip.hashCode, equals(edited.hashCode));
    });

    test('LoopbackCoreApi readerProV1 能力协商与全量接口回环', () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final api = LoopbackCoreApi(
        endpoint: CoreEndpoint(
          addr: '127.0.0.1:${server.port}',
          token: 'tok-070',
        ),
      );
      addTearDown(() async {
        api.dispose();
        await server.close(force: true);
        HttpOverrides.global = prevHttpOverrides;
      });

      var proEnabled = false;
      Uint8List? uploadedCover;
      String? lastFavBase64;

      server.listen((req) async {
        expect(req.headers.value('X-Jove-Token'), 'tok-070');
        final res = req.response;
        switch (req.uri.path) {
          case '/v1/bootstrap':
            res.headers.contentType = ContentType.json;
            res.write(
              jsonEncode({
                'capabilities': [if (proEnabled) 'readerProV1'],
                'settings': {'revision': 1},
                'shelfPreview': [],
                'recent': [],
                'sources': [],
              }),
            );
          case '/v1/books/prefs':
            res.headers.contentType = ContentType.json;
            if (req.method == 'GET') {
              res.write(
                jsonEncode({
                  'prefs': {
                    'bookKey': 'Src::b1',
                    'readingMode': 'paged',
                    'pagedDirection': 'ltr',
                    'webtoonPadding': 8,
                  },
                }),
              );
            } else {
              final body = jsonDecode(
                await utf8.decoder.bind(req).join(),
              ) as Map<String, Object?>;
              if (body['reset'] == true) {
                res.write(jsonEncode({'prefs': null}));
              } else {
                res.write(jsonEncode({'prefs': body['prefs']}));
              }
            }
          case '/v1/books/custom-cover':
            res.headers.contentType = ContentType.json;
            if (req.method == 'POST') {
              final builder = BytesBuilder();
              await for (final chunk in req) {
                builder.add(chunk);
              }
              uploadedCover = builder.takeBytes();
              res.write(
                jsonEncode({
                  'bookKey': 'Src::b1',
                  'customCoverUrl': 'local://cover/b1',
                }),
              );
            } else {
              res.write(jsonEncode({'prefs': null}));
            }
          case '/v1/image-favorites':
            res.headers.contentType = ContentType.json;
            if (req.method == 'GET') {
              res.write(
                jsonEncode({
                  'totalBytes': kValidPngBytes.length,
                  'items': [
                    {
                      'id': 'fav-1',
                      'bookKey': 'Src::b1',
                      'sourceId': 'Src',
                      'bookId': 'b1',
                      'chapterId': 'c1',
                      'chapterTitle': '第 1 话',
                      'imageId': 'p0',
                      'imageIndex': 0,
                      'totalInChapter': 5,
                      'relativeOffset': 0.42,
                      'byteSize': kValidPngBytes.length,
                    },
                  ],
                }),
              );
            } else if (req.method == 'POST') {
              final body = jsonDecode(
                await utf8.decoder.bind(req).join(),
              ) as Map<String, Object?>;
              lastFavBase64 = body['imageBase64'] as String?;
              res.write(jsonEncode({...body, 'id': 'fav-new'}));
            } else if (req.method == 'DELETE') {
              expect(req.uri.queryParameters['id'], 'fav-new');
              res.write(jsonEncode({'ok': true}));
            }
          case '/v1/image-favorites/raw':
            res.headers.contentType = ContentType.parse('image/png');
            res.add(kValidPngBytes);
          default:
            res.statusCode = 404;
        }
        await res.close();
      });

      await api.bootstrap();
      expect(api.readerPro, isNull);

      proEnabled = true;
      await api.bootstrap();
      final pro = api.readerPro!;

      final prefs = await pro.getBookPrefs('Src', 'b1');
      expect(prefs?.hasOverrides, isTrue);
      expect(prefs?.readingMode, 'paged');
      expect(prefs?.pagedDirection, 'ltr');

      final saved = await pro.saveBookPrefs('Src', 'b1', prefs!);
      expect(saved?.webtoonPadding, 8);
      expect(await pro.saveBookPrefs('Src', 'b1', prefs, reset: true), isNull);

      final coverPrefs = await pro.setCustomCover('Src', 'b1', kValidPngBytes);
      expect(uploadedCover, equals(kValidPngBytes));
      expect(coverPrefs.customCoverUrl, 'local://cover/b1');
      expect(await pro.clearCustomCover('Src', 'b1'), isNull);

      final added = await pro.addImageFavorite(
        draft: const ImageFavorite(
          bookKey: 'Src::b1',
          sourceId: 'Src',
          bookId: 'b1',
          chapterId: 'c1',
          chapterTitle: '第 1 话',
          imageId: 'p1',
          imageIndex: 1,
          totalInChapter: 5,
          relativeOffset: 0.35,
        ),
        imageBytes: kValidPngBytes,
      );
      expect(added.id, 'fav-new');
      expect(lastFavBase64, base64Encode(kValidPngBytes));

      final listed = await pro.listImageFavorites(bookKey: 'Src::b1');
      expect(listed.items, hasLength(1));
      expect(listed.totalBytes, kValidPngBytes.length);

      final raw = await pro.fetchImageFavoriteBytes('fav-1');
      expect(raw, equals(kValidPngBytes));
      await pro.deleteImageFavorite('fav-new');
    });
  });

  group('1. 单书独立偏好跨重开、换书不串设置与恢复默认', () {
    testWidgets('模式、页漫左起与条漫边距跨进程冷启动重开生效，换书零串扰，恢复默认即回全局', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(450, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final pagePng = (await tester.runAsync(() => _buildSolidPng(450, 900)))!;
      final store = _ProTestStore();
      final chA = _mkChapter('a1', 0, '书A 第1话');
      final chB = _mkChapter('b1', 0, '书B 第1话');

      ChapterManifest buildManifest(String bookId, ChapterSummary ch) =>
          ChapterManifest(
            sourceId: 'Src',
            bookId: bookId,
            bookKey: 'Src::$bookId',
            chapterId: ch.id,
            chapterTitle: ch.title,
            editionKey: ch.editionKey,
            chapterKey: ch.chapterKey,
            revision: 'rev-1',
            offline: false,
            pages: [
              for (var i = 0; i < 3; i++)
                PageEntry(
                  imageId: 'p$i',
                  index: i,
                  width: 450,
                  height: 900,
                  imageToken: '$bookId/$i',
                  offlineReady: false,
                ),
            ],
          );

      final manifests = <String, ChapterManifest>{
        chA.chapterKey: buildManifest('bookA', chA),
        chB.chapterKey: buildManifest('bookB', chB),
      };
      final images = <String, Uint8List>{
        for (var i = 0; i < 3; i++) ...{
          'bookA/$i': pagePng,
          'bookB/$i': pagePng,
        },
      };

      // 第 1 次会话（冷开书 A，默认条漫）
      final api1 = _ProCoreApi(
        store: store,
        manifestsByChapterKey: manifests,
        imagesByToken: images,
      );
      final detailA1 = _mkDetail(
        bookId: 'bookA',
        title: '星海长卷 A',
        defaultMode: ReadingMode.webtoon,
        chapters: [chA],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api1,
            detail: detailA1,
            initialChapter: chA,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [pagePng]);
      await _pumpReader(tester);

      expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
      expect(
        tester.getSize(find.byType(RawImage).first).width,
        closeTo(450.0, 0.5),
      );

      // 打开设置面板：将条漫左右留白设为 12%（点击滑块 60% 位置 -> 12%），并切换为「左起页漫」
      await tester.tap(find.byKey(const Key('reader-settings-button')));
      await tester.pumpAndSettle();
      final sliderRect = tester.getRect(
        find.byKey(const Key('reader-webtoon-padding-slider')),
      );
      await tester.tapAt(
        Offset(sliderRect.left + sliderRect.width * 0.60, sliderRect.center.dy),
      );
      await tester.pumpAndSettle();
      expect(api1.bookPrefsMap['Src::bookA']?.webtoonPadding, greaterThan(0));
      final savedPad = api1.bookPrefsMap['Src::bookA']!.webtoonPadding!;

      await tester.tap(find.text('左起页漫'));
      await _pumpReader(tester);
      expect(find.byKey(const Key('reader-paged-canvas-ltr')), findsOneWidget);
      api1.syncStoreFromLocal();

      // 彻底销毁阅读器并创建全新的 CoreApi 实例（模拟跨进程冷启动，无任何进程内 Expando 残留）
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));

      final api2 = _ProCoreApi(
        store: store,
        manifestsByChapterKey: manifests,
        imagesByToken: images,
      );
      final detailA2 = _mkDetail(
        bookId: 'bookA',
        title: '星海长卷 A',
        defaultMode: ReadingMode.webtoon,
        chapters: [chA],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api2,
            detail: detailA2,
            initialChapter: chA,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [pagePng]);
      await _pumpReader(tester);

      // 跨进程重开后仍保持左起页漫！切到条漫后边距保持 savedPad，再切回页漫仍保持左起！
      expect(find.byKey(const Key('reader-paged-canvas-ltr')), findsOneWidget);
      await tester.tap(find.byKey(const Key('reader-mode-button')));
      await _pumpReader(tester);
      expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
      final expectedImgWidth = 450.0 * (1.0 - 2 * (savedPad / 100.0));
      expect(
        tester.getSize(find.byType(RawImage).first).width,
        closeTo(expectedImgWidth, 1.0),
      );
      await tester.tap(find.byKey(const Key('reader-mode-button')));
      await _pumpReader(tester);
      expect(find.byKey(const Key('reader-paged-canvas-ltr')), findsOneWidget);

      // 换另一本书 B：保持默认右起页漫与 0% 条漫边距，不串设置
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      final detailB = _mkDetail(
        bookId: 'bookB',
        title: '月影短篇 B',
        defaultMode: ReadingMode.paged,
        chapters: [chB],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api2,
            detail: detailB,
            initialChapter: chB,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [pagePng]);
      await _pumpReader(tester);
      expect(find.byKey(const Key('reader-paged-canvas-rtl')), findsOneWidget);

      // 再回到书 A，点击「恢复默认」：立即恢复书 A 默认条漫 + 0% 满宽
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api2,
            detail: detailA2,
            initialChapter: chA,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [pagePng]);
      await _pumpReader(tester);
      expect(find.byKey(const Key('reader-paged-canvas-ltr')), findsOneWidget);

      await tester.tap(find.byKey(const Key('reader-settings-button')));
      await tester.pumpAndSettle();
      expect(find.text('本书独立设置已生效'), findsOneWidget);
      await tester.tap(find.byKey(const Key('reader-book-prefs-reset')));
      await _pumpReader(tester);
      await tester.tap(find.byKey(const Key('reader-settings-scrim')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
      expect(
        tester.getSize(find.byType(RawImage).first).width,
        closeTo(450.0, 0.5),
      );
      expect(api2.bookPrefsMap['Src::bookA'], isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('2. 智能版式识别建议（手选优先、不自动跳变、滚动即收起）', () {
    testWidgets('页漫加载长条图浮出建议胶囊且不自动强切，点胶囊可切条漫；条漫滚动后立即收起建议', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final coverPng = (await tester.runAsync(() => _buildSolidPng(400, 560)))!;
      final tallPng = (await tester.runAsync(() => _buildSolidPng(400, 1600)))!;
      final store = _ProTestStore();
      final ch = _mkChapter('c1', 0, '第1话');
      final manifestTall = ChapterManifest(
        sourceId: 'Src',
        bookId: 'tallBook',
        bookKey: 'Src::tallBook',
        chapterId: ch.id,
        chapterTitle: ch.title,
        editionKey: ch.editionKey,
        chapterKey: ch.chapterKey,
        revision: 'r1',
        offline: false,
        pages: [
          PageEntry(
            imageId: 'cover',
            index: 0,
            width: 400,
            height: 560, // 首图封面普通比例，必须跳过首图
            imageToken: 'tall/0',
            offlineReady: false,
          ),
          for (var i = 1; i <= 4; i++)
            PageEntry(
              imageId: 'p$i',
              index: i,
              width: 400,
              height: 1600, // height/width = 4.0 >= 2.1
              imageToken: 'tall/$i',
              offlineReady: false,
            ),
        ],
      );

      final api = _ProCoreApi(
        store: store,
        manifestsByChapterKey: {ch.chapterKey: manifestTall},
        imagesByToken: {
          'tall/0': coverPng,
          for (var i = 1; i <= 4; i++) 'tall/$i': tallPng,
        },
      );
      final detail = _mkDetail(
        bookId: 'tallBook',
        title: '长条作品',
        defaultMode: ReadingMode.paged,
        chapters: [ch],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api,
            detail: detail,
            initialChapter: ch,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [coverPng, tallPng]);
      await _pumpReader(tester);

      // 1) 绝不强行自动切走当前页漫画布，但顶部浮出建议胶囊并记录 detectedMode
      expect(find.byKey(const Key('reader-paged-canvas-rtl')), findsOneWidget);
      expect(
        find.byKey(const Key('reader-layout-suggestion-pill')),
        findsOneWidget,
      );
      expect(api.bookPrefsMap['Src::tallBook']?.detectedMode, 'webtoon');

      // 2) 点击胶囊主动采纳切换 -> 立即切为条漫且胶囊收起
      await tester.tap(
        find.byKey(const Key('reader-layout-suggestion-accept')),
      );
      await _pumpReader(tester);
      expect(find.byKey(const Key('reader-webtoon-canvas')), findsOneWidget);
      expect(
        find.byKey(const Key('reader-layout-suggestion-pill')),
        findsNothing,
      );
      expect(api.bookPrefsMap['Src::tallBook']?.readingMode, 'webtoon');

      // 3) 另一本默认条漫但全是 1.4 比例页漫图：出现建议胶囊后用户直接向上滚屏 -> 立即收起不打扰
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));

      final ch2 = _mkChapter('c2', 0, '单行本第1话');
      final manifestNormal = ChapterManifest(
        sourceId: 'Src',
        bookId: 'pagedBook',
        bookKey: 'Src::pagedBook',
        chapterId: ch2.id,
        chapterTitle: ch2.title,
        editionKey: ch2.editionKey,
        chapterKey: ch2.chapterKey,
        revision: 'r1',
        offline: false,
        pages: [
          for (var i = 0; i < 5; i++)
            PageEntry(
              imageId: 'n$i',
              index: i,
              width: 400,
              height: 560, // 1.4 <= 1.65，共 5 页
              imageToken: 'norm/$i',
              offlineReady: false,
            ),
        ],
      );
      final apiNorm = _ProCoreApi(
        store: _ProTestStore(),
        manifestsByChapterKey: {ch2.chapterKey: manifestNormal},
        imagesByToken: {for (var i = 0; i < 5; i++) 'norm/$i': coverPng},
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: apiNorm,
            detail: _mkDetail(
              bookId: 'pagedBook',
              title: '页漫作品',
              defaultMode: ReadingMode.webtoon,
              chapters: [ch2],
            ),
            initialChapter: ch2,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [coverPng]);
      await _pumpReader(tester);

      expect(
        find.byKey(const Key('reader-layout-suggestion-pill')),
        findsOneWidget,
      );
      expect(find.textContaining('切换页漫'), findsOneWidget);

      await tester.drag(
        find.byKey(const Key('reader-webtoon-canvas')),
        const Offset(0, -160),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('reader-layout-suggestion-pill')),
        findsNothing,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('3. 防误触悬浮小锁（Reader Menu Lock）', () {
    testWidgets('锁定时屏蔽中央菜单与边缘点按翻页、保留滑动翻页、拖动松手贴边吸附、3秒淡化与单击解锁', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final png = (await tester.runAsync(() => _buildSolidPng(400, 600)))!;
      final store = _ProTestStore();
      final ch = _mkChapter('lock-1', 0, '第1话');
      final manifest = ChapterManifest(
        sourceId: 'Src',
        bookId: 'lockBook',
        bookKey: 'Src::lockBook',
        chapterId: ch.id,
        chapterTitle: ch.title,
        editionKey: ch.editionKey,
        chapterKey: ch.chapterKey,
        revision: 'r1',
        offline: false,
        pages: [
          for (var i = 0; i < 4; i++)
            PageEntry(
              imageId: 'p$i',
              index: i,
              width: 400,
              height: 600,
              imageToken: 'lk/$i',
              offlineReady: false,
            ),
        ],
      );
      final api = _ProCoreApi(
        store: store,
        manifestsByChapterKey: {ch.chapterKey: manifest},
        imagesByToken: {for (var i = 0; i < 4; i++) 'lk/$i': png},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api,
            detail: _mkDetail(
              bookId: 'lockBook',
              title: '防误触测试',
              defaultMode: ReadingMode.paged,
              chapters: [ch],
            ),
            initialChapter: ch,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [png]);
      await _pumpReader(tester);

      // 开启菜单锁定
      await tester.tap(find.byKey(const Key('reader-lock-menu-button')));
      await tester.pumpAndSettle();

      final lockFinder = find.byKey(const Key('reader-floating-lock'));
      expect(lockFinder, findsOneWidget);
      expect(
        find.byKey(const Key('reader-settings-button')).hitTestable(),
        findsNothing,
      );

      // 初始停靠在右边缘 (400 - 10 - 48 = 342)
      expect(tester.getTopLeft(lockFinder).dx, closeTo(342.0, 1.0));

      // 锁定时点中央不弹菜单，点左侧边缘不翻页
      await tester.tapAt(const Offset(200, 400));
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        find.byKey(const Key('reader-settings-button')).hitTestable(),
        findsNothing,
      );

      await tester.tapAt(const Offset(36, 400));
      await tester.pump(const Duration(milliseconds: 450));
      expect(store.anchors['Src::lockBook']?.imageIndex ?? 0, 0);

      // 但手指左右滑动翻页完全正常（RTL 向右滑进入下一页 index 1）
      await tester.dragFrom(const Offset(60, 400), const Offset(280, 0));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 450));
      expect(store.anchors['Src::lockBook']?.imageIndex, 1);

      // 拖动小锁到屏幕左上方 (x=80, y=180) 松手 -> 平滑吸附至左边缘 (left=10.0)
      final startCenter = tester.getCenter(lockFinder);
      await tester.dragFrom(
        startCenter,
        Offset(80.0 - startCenter.dx, 180.0 - startCenter.dy),
      );
      await tester.pumpAndSettle();
      final portraitLeftRect = tester.getRect(lockFinder);
      expect(portraitLeftRect.left, closeTo(10.0, 1.0));

      // 横屏旋转：横屏拥有独立记忆（默认仍在右边缘），切回竖屏恢复左边缘记忆
      tester.view.physicalSize = const Size(800, 400);
      await tester.pumpAndSettle();
      expect(
        tester.getRect(lockFinder).left,
        closeTo(800.0 - 10.0 - 48.0, 1.0),
      );

      tester.view.physicalSize = const Size(400, 800);
      await tester.pumpAndSettle();
      expect(tester.getRect(lockFinder).left, closeTo(10.0, 1.0));

      // 闲置 3 秒后透明度降至 0.32
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 300));
      final animatedOpacity = tester.widget<AnimatedOpacity>(
        find
            .ancestor(of: lockFinder, matching: find.byType(AnimatedOpacity))
            .first,
      );
      expect(animatedOpacity.opacity, closeTo(0.32, 0.01));

      // 单击悬浮小锁解锁 -> 小锁消失，再点屏幕中央正常弹出顶底菜单
      await tester.tap(lockFinder);
      await tester.pumpAndSettle();
      expect(lockFinder, findsNothing);

      await tester.tapAt(const Offset(200, 400));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('reader-settings-button')).hitTestable(),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('4. 屏幕常亮、音量键翻页/滚屏与自动阅读坏图超时跳过', () {
    testWidgets('常亮与音量键状态随抽屉/后台/退出严密切换，坏图超时自动跳过', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final png = (await tester.runAsync(() => _buildSolidPng(400, 900)))!;
      final store = _ProTestStore();
      final ch = _mkChapter('vol-1', 0, '第1话');
      final manifest = ChapterManifest(
        sourceId: 'Src',
        bookId: 'volBook',
        bookKey: 'Src::volBook',
        chapterId: ch.id,
        chapterTitle: ch.title,
        editionKey: ch.editionKey,
        chapterKey: ch.chapterKey,
        revision: 'r1',
        offline: false,
        pages: [
          for (var i = 0; i < 4; i++)
            PageEntry(
              imageId: 'p$i',
              index: i,
              width: 400,
              height: 900,
              imageToken: 'vol/$i',
              offlineReady: false,
            ),
        ],
      );
      // 第 2 页 (index 1) 设为坏图，后续验证坏图超时跳过
      final api = _ProCoreApi(
        store: store,
        manifestsByChapterKey: {ch.chapterKey: manifest},
        imagesByToken: {for (var i = 0; i < 4; i++) 'vol/$i': png},
        failTokens: {'vol/2'},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api,
            detail: _mkDetail(
              bookId: 'volBook',
              title: '原生交互测试',
              defaultMode: ReadingMode.paged,
              chapters: [ch],
            ),
            initialChapter: ch,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [png]);
      await _pumpReader(tester);

      // 默认 keepScreenOn == true, volumeKeyPaging == false
      expect(NativeCoreBridge.debugKeepScreenOn, isTrue);
      expect(NativeCoreBridge.debugVolumeInterceptEnabled, isFalse);

      // 打开设置抽屉 -> 通用 Tab -> 开启音量键翻页与坏图 3 秒跳过
      await tester.tap(find.byKey(const Key('reader-settings-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reader-settings-tab-1')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('reader-setting-volume-paging')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('reader-skip-bad-3')));
      await tester.tap(find.byKey(const Key('reader-skip-bad-3')));
      await tester.pumpAndSettle();

      // 设置抽屉仍处于打开状态，音量键拦截必须保持 false！
      expect(NativeCoreBridge.debugVolumeInterceptEnabled, isFalse);

      // 关闭设置抽屉后，音量键拦截立即激活为 true！
      await tester.tap(find.byKey(const Key('reader-settings-scrim')));
      await tester.pumpAndSettle();
      expect(NativeCoreBridge.debugVolumeInterceptEnabled, isTrue);

      // 模拟音量- (+1) 翻到下一页 index 1
      expect(NativeCoreBridge.debugSimulateVolumeKey(1), isTrue);
      await _pumpReader(tester);
      await tester.pump(const Duration(milliseconds: 450));
      expect(store.anchors['Src::volBook']?.imageIndex, 1);

      // 再按音量- (+1) 翻到坏图页 index 2，开启自动阅读：满 3 秒后自动跳过坏图进入 index 3！
      expect(NativeCoreBridge.debugSimulateVolumeKey(1), isTrue);
      await _pumpReader(tester);
      await tester.tap(find.byKey(const Key('reader-autoscroll-button')));
      await tester.pump();
      for (var i = 0; i < 32; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await _pumpReader(tester);
      await tester.pump(const Duration(milliseconds: 450));
      expect(store.anchors['Src::volBook']?.imageIndex, 3);
      // 停掉自动阅读
      await tester.tap(find.byKey(const Key('reader-autoscroll-button')));
      await tester.pump();

      // 切换到条漫测试音量键滚屏 72% 视口高 (800 * 0.72 = 576)
      await tester.tap(find.byKey(const Key('reader-mode-button')));
      await _pumpReader(tester);
      final scrollPos = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      scrollPos.jumpTo(0);
      await tester.pump();
      expect(NativeCoreBridge.debugSimulateVolumeKey(1), isTrue);
      await tester.pumpAndSettle();
      expect(scrollPos.pixels, closeTo(800.0 * 0.72, 2.0));

      // 退后台两者均归 false，回前台恢复 true
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(NativeCoreBridge.debugKeepScreenOn, isFalse);
      expect(NativeCoreBridge.debugVolumeInterceptEnabled, isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(NativeCoreBridge.debugKeepScreenOn, isTrue);
      expect(NativeCoreBridge.debugVolumeInterceptEnabled, isTrue);

      // 退出销毁阅读器后两者必须归 false
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      expect(NativeCoreBridge.debugKeepScreenOn, isFalse);
      expect(NativeCoreBridge.debugVolumeInterceptEnabled, isFalse);
    });
  });

  group('5. 滑轨拖动已缓存缩略图预览（未缓存页零额外请求）', () {
    testWidgets('命中内存缓存页渲染 76x106 缩略图，拖至未缓存远端页不发任何网络请求', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final png = (await tester.runAsync(() => _buildSolidPng(400, 600)))!;
      final store = _ProTestStore();
      final ch = _mkChapter('scrub-1', 0, '长章节');
      final manifest = ChapterManifest(
        sourceId: 'Src',
        bookId: 'scrubBook',
        bookKey: 'Src::scrubBook',
        chapterId: ch.id,
        chapterTitle: ch.title,
        editionKey: ch.editionKey,
        chapterKey: ch.chapterKey,
        revision: 'r1',
        offline: false,
        pages: [
          for (var i = 0; i < 20; i++)
            PageEntry(
              imageId: 'p$i',
              index: i,
              width: 400,
              height: 600,
              imageToken: 'sc/$i',
              offlineReady: false,
            ),
        ],
      );
      // 使用 LTR 页漫以便滑轨从左 0.0 -> 右 1.0 直观对应 page 0 -> page 19
      store.bookPrefs['Src::scrubBook'] = const BookReaderPrefs(
        bookKey: 'Src::scrubBook',
        readingMode: 'paged',
        pagedDirection: 'ltr',
      );
      final api = _ProCoreApi(
        store: store,
        manifestsByChapterKey: {ch.chapterKey: manifest},
        imagesByToken: {for (var i = 0; i < 20; i++) 'sc/$i': png},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api,
            detail: _mkDetail(
              bookId: 'scrubBook',
              title: '滑轨预览测试',
              defaultMode: ReadingMode.paged,
              chapters: [ch],
            ),
            initialChapter: ch,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [png]);
      await _pumpReader(tester);

      // 首屏仅加载/预取了 0..3 页，第 16 页尚未请求
      expect(api.requestedImageTokens, contains('sc/1'));
      expect(api.requestedImageTokens, isNot(contains('sc/16')));
      final countBeforeScrub = api.requestedImageTokens.length;

      // 1) 按住滑轨在第 1 页位置 (1 / 19 ≈ 0.0526)：已缓存，显示 76x106 缩略图
      final gesture = await tester.startGesture(_scrubberAt(tester, 1 / 19));
      await tester.pump();
      final thumbFinder = find.byKey(const Key('reader-scrub-thumbnail'));
      expect(thumbFinder, findsOneWidget);
      expect(tester.getSize(thumbFinder), const Size(76, 106));

      // 2) 不松手拖到未缓存的第 16 页位置 (16 / 19 ≈ 0.842)：不显示缩略图且零新增网络请求！
      await gesture.moveTo(_scrubberAt(tester, 16 / 19));
      await tester.pump();
      expect(thumbFinder, findsNothing);
      expect(api.requestedImageTokens.length, countBeforeScrub);
      expect(api.requestedImageTokens, isNot(contains('sc/16')));

      // 上滑超过阈值取消本次拖动，全程对 sc/16 零请求
      await gesture.moveBy(const Offset(0, -80));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(api.requestedImageTokens, isNot(contains('sc/16')));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('6. 长按单图操作菜单（跨话命中、防误触、返回分层与四项动作闭环）', () {
    test('detectReaderImageFormat 准确识别 PNG / JPEG / WebP 魔数头', () {
      expect(detectReaderImageFormat(kValidPngBytes), (
        ext: 'png',
        mimeType: 'image/png',
      ));
      expect(
        detectReaderImageFormat(
          Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]),
        ),
        (ext: 'jpg', mimeType: 'image/jpeg'),
      );
      expect(
        detectReaderImageFormat(
          Uint8List.fromList(<int>[
            0x52, 0x49, 0x46, 0x46, // RIFF
            0x24, 0x00, 0x00, 0x00,
            0x57, 0x45, 0x42, 0x50, // WEBP
          ]),
        ),
        (ext: 'webp', mimeType: 'image/webp'),
      );
    });

    testWidgets('跨话同屏精准命中第2话图片，双指/位移取消，返回键先关菜单，收藏/保存/分享/设封面闭环', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(450, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      // 每张短图 450x320：第 1 话 2 张共 640px 高，屏幕下半部 y=640..800 同屏展示第 2 话第 1 张图！
      final pngCh1 = (await tester.runAsync(
        () => _buildSolidPng(450, 320, color: const Color(0xFF285CE6)),
      ))!;
      final pngCh2 = (await tester.runAsync(
        () => _buildSolidPng(450, 320, color: const Color(0xFF186C40)),
      ))!;

      final store = _ProTestStore();
      final ch1 = _mkChapter('m1', 0, '第 1 话 · 序章');
      final ch2 = _mkChapter('m2', 1, '第 2 话 · 破晓');

      ChapterManifest mkShortManifest(ChapterSummary ch, String prefix) =>
          ChapterManifest(
            sourceId: 'Src',
            bookId: 'sheetBook',
            bookKey: 'Src::sheetBook',
            chapterId: ch.id,
            chapterTitle: ch.title,
            editionKey: ch.editionKey,
            chapterKey: ch.chapterKey,
            revision: 'r1',
            offline: false,
            pages: [
              for (var i = 0; i < 2; i++)
                PageEntry(
                  imageId: '$prefix-p$i',
                  index: i,
                  width: 450,
                  height: 320,
                  imageToken: '$prefix/$i',
                  offlineReady: false,
                ),
            ],
          );

      final api = _ProCoreApi(
        store: store,
        manifestsByChapterKey: {
          ch1.chapterKey: mkShortManifest(ch1, 'c1'),
          ch2.chapterKey: mkShortManifest(ch2, 'c2'),
        },
        imagesByToken: {
          'c1/0': pngCh1,
          'c1/1': pngCh1,
          'c2/0': pngCh2,
          'c2/1': pngCh2,
        },
      );

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: buildJoveTheme(),
          home: const Scaffold(body: Text('DETAIL_HOST')),
        ),
      );
      unawaited(
        navKey.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => LiveReaderPage(
              api: api,
              detail: _mkDetail(
                bookId: 'sheetBook',
                title: '破晓画集',
                defaultMode: ReadingMode.webtoon,
                chapters: [ch1, ch2],
              ),
              initialChapter: ch1,
              onToggleTheme: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await _precacheList(tester, [pngCh1, pngCh2]);
      await _pumpReader(tester, settleMs: 420);
      // 再补一轮帧让首屏底部自动拼接上第 2 话并完成图片出帧
      await _pumpReader(tester, settleMs: 420);

      // 先轻点中央收起顶底工具栏，露出全屏跨话同屏画面
      await tester.tapAt(const Offset(225, 400));
      await tester.pumpAndSettle();

      final sheetFinder = find.byKey(const Key('reader-image-action-sheet'));

      // 1) 单指按下后移动 > 12px：立即取消长按，不弹菜单
      final moveGesture = await tester.startGesture(const Offset(225, 200));
      await tester.pump(const Duration(milliseconds: 100));
      await moveGesture.moveBy(const Offset(24, 0));
      await tester.pump(const Duration(milliseconds: 500));
      expect(sheetFinder, findsNothing);
      await moveGesture.up();
      await tester.pumpAndSettle();

      // 2) 双指按下（缩放手势）：立即取消长按，不弹菜单
      final g1 = await tester.startGesture(const Offset(180, 300));
      await tester.pump(const Duration(milliseconds: 80));
      final g2 = await tester.startGesture(const Offset(270, 300));
      await tester.pump(const Duration(milliseconds: 520));
      expect(sheetFinder, findsNothing);
      await g1.up();
      await g2.up();
      await tester.pumpAndSettle();

      // 3) 在屏幕下半部分 y=720（第 1 话高 640px，720 落在第 2 话第 1 张图的 (720-640)/320 = 0.25 处）单指长按
      final lp = await tester.startGesture(const Offset(225, 720));
      await tester.pump(const Duration(milliseconds: 520));
      await lp.up();
      await tester.pumpAndSettle();

      expect(sheetFinder, findsOneWidget);
      expect(
        find.descendant(of: sheetFinder, matching: find.text('第 2 话 · 破晓')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.textContaining('第 1 / 2 页'),
        ),
        findsOneWidget,
      );

      // 4) 系统返回键优先关闭单图菜单，不退出阅读器
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(sheetFinder, findsNothing);
      expect(find.byType(LiveReaderPage), findsOneWidget);

      Future<void> openSheetOnCh2FirstPage() async {
        final hold = await tester.startGesture(const Offset(225, 720));
        await tester.pump(const Duration(milliseconds: 520));
        await hold.up();
        await tester.pumpAndSettle();
        expect(sheetFinder, findsOneWidget);
      }

      // 5) 动作一：收藏此页
      await openSheetOnCh2FirstPage();
      await tester.tap(find.byKey(const Key('reader-img-action-favorite')));
      await tester.pumpAndSettle();
      expect(sheetFinder, findsNothing);
      expect(find.text('已加入图片收藏夹'), findsOneWidget);
      expect(api.imageFavorites, hasLength(1));
      expect(api.imageFavorites.single.chapterId, 'm2');
      expect(api.imageFavorites.single.chapterTitle, '第 2 话 · 破晓');
      expect(api.imageFavorites.single.imageIndex, 0);
      expect(api.imageFavorites.single.relativeOffset, closeTo(0.25, 0.03));

      // 6) 动作二：保存原图
      String? savedName;
      String? savedMime;
      Uint8List? savedBytes;
      NativeCoreBridge.debugSaveImageOverride =
          ({required fileName, required mimeType, required bytes}) async {
            savedName = fileName;
            savedMime = mimeType;
            savedBytes = bytes;
            return true;
          };
      await openSheetOnCh2FirstPage();
      await tester.tap(find.byKey(const Key('reader-img-action-save')));
      await tester.pumpAndSettle();
      expect(savedMime, 'image/png');
      expect(savedName, endsWith('.png'));
      expect(savedBytes, equals(pngCh2));

      // 7) 动作三：分享图片
      String? sharedName;
      String? sharedTitle;
      NativeCoreBridge.debugShareImageOverride =
          ({
            required fileName,
            required mimeType,
            required bytes,
            required title,
          }) async {
            sharedName = fileName;
            sharedTitle = title;
            return true;
          };
      await openSheetOnCh2FirstPage();
      await tester.tap(find.byKey(const Key('reader-img-action-share')));
      await tester.pumpAndSettle();
      expect(sharedName, endsWith('.png'));
      expect(sharedTitle, contains('第 2 话 · 破晓'));

      // 8) 动作四：设为本书封面
      await openSheetOnCh2FirstPage();
      await tester.tap(find.byKey(const Key('reader-img-action-cover')));
      await tester.pumpAndSettle();
      expect(find.text('已设为本书封面'), findsOneWidget);
      expect(api.customCoverBytesMap['Src::sheetBook'], equals(pngCh2));
      expect(api.bookPrefsMap['Src::sheetBook']?.customCoverUrl, isNotEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('7. 章末停顿、横竖屏独立锁位、三套主题对比度与极端视口零溢出', () {
    double relativeLuminance(Color c) {
      double lin(double s) =>
          s <= 0.03928 ? s / 12.92 : _pow24((s + 0.055) / 1.055);
      return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
    }

    double contrastRatio(Color a, Color b) {
      final l1 = relativeLuminance(a);
      final l2 = relativeLuminance(b);
      final lighter = l1 > l2 ? l1 : l2;
      final darker = l1 > l2 ? l2 : l1;
      return (lighter + 0.05) / (darker + 0.05);
    }

    test('浅色纸墨、深炭、AMOLED 纯黑三套主题正文与主色对比度均 >= 4.5:1', () {
      for (final theme in <ThemeData>[
        buildJoveTheme(brightness: Brightness.light),
        buildJoveTheme(brightness: Brightness.dark),
        buildJoveTheme(brightness: Brightness.dark, amoled: true),
      ]) {
        final c = theme.extension<JoveColors>()!;
        expect(contrastRatio(c.ink, c.surface), greaterThanOrEqualTo(4.5));
        expect(contrastRatio(c.ink, c.background), greaterThanOrEqualTo(4.5));
        expect(contrastRatio(c.muted, c.surface), greaterThanOrEqualTo(4.5));
      }
    });

    testWidgets('页漫开启章末停顿提示后末页首次翻页提示停顿，再次翻页进入下一话', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(450, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final png = (await tester.runAsync(() => _buildSolidPng(450, 640)))!;
      final store = _ProTestStore()
        ..settings = const AppSettings(volumeKeyPaging: true)
        ..bookPrefs['Src::stopBook'] = const BookReaderPrefs(
          bookKey: 'Src::stopBook',
          readingMode: 'paged',
          pagedDirection: 'ltr',
          stopAtChapterEnd: true,
        );
      final ch1 = _mkChapter('st1', 0, '第 1 话 · 停顿');
      final ch2 = _mkChapter('st2', 1, '第 2 话 · 续篇');
      final m1 = ChapterManifest(
        sourceId: 'Src',
        bookId: 'stopBook',
        bookKey: 'Src::stopBook',
        chapterId: ch1.id,
        chapterTitle: ch1.title,
        editionKey: ch1.editionKey,
        chapterKey: ch1.chapterKey,
        revision: 'r1',
        offline: false,
        pages: const [
          PageEntry(
            imageId: 's1-0',
            index: 0,
            width: 450,
            height: 640,
            imageToken: 'st1/0',
            offlineReady: false,
          ),
        ],
      );
      final m2 = ChapterManifest(
        sourceId: 'Src',
        bookId: 'stopBook',
        bookKey: 'Src::stopBook',
        chapterId: ch2.id,
        chapterTitle: ch2.title,
        editionKey: ch2.editionKey,
        chapterKey: ch2.chapterKey,
        revision: 'r1',
        offline: false,
        pages: const [
          PageEntry(
            imageId: 's2-0',
            index: 0,
            width: 450,
            height: 640,
            imageToken: 'st2/0',
            offlineReady: false,
          ),
        ],
      );
      final api = _ProCoreApi(
        store: store,
        manifestsByChapterKey: {ch1.chapterKey: m1, ch2.chapterKey: m2},
        imagesByToken: {'st1/0': png, 'st2/0': png},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildJoveTheme(),
          home: LiveReaderPage(
            api: api,
            detail: _mkDetail(
              bookId: 'stopBook',
              title: '章末停顿书',
              defaultMode: ReadingMode.paged,
              chapters: [ch1, ch2],
            ),
            initialChapter: ch1,
            onToggleTheme: () {},
          ),
        ),
      );
      await _precacheList(tester, [png]);
      await _pumpReader(tester);

      // 当前在第 1 话唯末页，首次向后翻页触发章末停顿拦截
      expect(NativeCoreBridge.debugSimulateVolumeKey(1), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('已到本话末尾，再翻一次进入下一话'), findsOneWidget);
      expect(find.text('第 1 话 · 停顿'), findsOneWidget);

      // 再翻一次解锁邻章并进入第 2 话
      await _pumpReader(tester);
      expect(NativeCoreBridge.debugSimulateVolumeKey(1), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('第 2 话 · 续篇'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets(
      '窄屏大字 320x640@1.6x、横屏 800x390@1.2x、减弱动效与横竖屏独立锁位零溢出且热区 >= 44dp',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final png = (await tester.runAsync(() => _buildSolidPng(400, 1000)))!;
        final ch = _mkChapter('cf1', 0, '超长章节标题极端视口抗溢出与三套主题巡检验证');
        final manifest = ChapterManifest(
          sourceId: 'Src',
          bookId: 'craftBook',
          bookKey: 'Src::craftBook',
          chapterId: ch.id,
          chapterTitle: ch.title,
          editionKey: ch.editionKey,
          chapterKey: ch.chapterKey,
          revision: 'r1',
          offline: false,
          pages: [
            for (var i = 0; i < 5; i++)
              PageEntry(
                imageId: 'cf-p$i',
                index: i,
                width: 400,
                height: 1000,
                imageToken: 'cf/$i',
                offlineReady: false,
              ),
          ],
        );

        for (final (viewport, scale, theme, disableAnim)
            in <(Size, double, ThemeData, bool)>[
              (
                const Size(320, 640),
                1.6,
                buildJoveTheme(brightness: Brightness.light),
                false,
              ),
              (
                const Size(800, 390),
                1.2,
                buildJoveTheme(brightness: Brightness.dark, amoled: true),
                true,
              ),
            ]) {
          final store = _ProTestStore()
            ..bookPrefs['Src::craftBook'] = const BookReaderPrefs(
              bookKey: 'Src::craftBook',
              webtoonPadding: 6,
            );
          final api = _ProCoreApi(
            store: store,
            manifestsByChapterKey: {ch.chapterKey: manifest},
            imagesByToken: {for (var i = 0; i < 5; i++) 'cf/$i': png},
          );
          tester.view.physicalSize = viewport;
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(scale),
                  disableAnimations: disableAnim,
                ),
                child: child!,
              ),
              home: LiveReaderPage(
                api: api,
                detail: _mkDetail(
                  bookId: 'craftBook',
                  title: '极端排版窄屏大字与横屏抗溢出压力作品',
                  defaultMode: ReadingMode.paged,
                  chapters: [ch],
                ),
                initialChapter: ch,
                onToggleTheme: () {},
              ),
            ),
          );
          await _precacheList(tester, [png]);
          await _pumpReader(tester);
          expect(tester.takeException(), isNull);

          // 校验顶栏锁按钮与版式建议胶囊热区 >= 44x44dp
          final lockMenuSize = tester.getSize(
            find.byKey(const Key('reader-lock-menu-button')),
          );
          expect(lockMenuSize.width, greaterThanOrEqualTo(44.0));
          expect(lockMenuSize.height, greaterThanOrEqualTo(44.0));

          final acceptSize = tester.getSize(
            find.byKey(const Key('reader-layout-suggestion-accept')),
          );
          final dismissSize = tester.getSize(
            find.byKey(const Key('reader-layout-suggestion-dismiss')),
          );
          expect(acceptSize.height, greaterThanOrEqualTo(44.0));
          expect(dismissSize.width, greaterThanOrEqualTo(44.0));
          expect(dismissSize.height, greaterThanOrEqualTo(44.0));

          // 打开设置面板切换全部 3 个 Tab，校验恢复默认按钮热区 >= 44x44dp 且零溢出
          await tester.tap(find.byKey(const Key('reader-settings-button')));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final resetSize = tester.getSize(
            find.byKey(const Key('reader-book-prefs-reset')),
          );
          expect(resetSize.width, greaterThanOrEqualTo(44.0));
          expect(resetSize.height, greaterThanOrEqualTo(44.0));

          for (var tabIdx = 0; tabIdx < 3; tabIdx++) {
            await tester.tap(find.byKey(Key('reader-settings-tab-$tabIdx')));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
          }
          await tester.tapAt(const Offset(40, 24));
          await tester.pumpAndSettle();

          // 打开悬浮小锁：校验 48x48dp 热区；在竖屏拖至左边缘顶部，旋转至横屏仍保持独立默认右侧，转回竖屏记忆仍在左侧！
          await tester.tap(find.byKey(const Key('reader-lock-menu-button')));
          await tester.pumpAndSettle();
          final floatingLock = find.byKey(const Key('reader-floating-lock'));
          final lockSize = tester.getSize(floatingLock);
          expect(lockSize.width, greaterThanOrEqualTo(44.0));
          expect(lockSize.height, greaterThanOrEqualTo(44.0));
          if (viewport.height > viewport.width) {
            await tester.drag(floatingLock, const Offset(-260, -140));
            await tester.pumpAndSettle();
            final portraitLeftX = tester.getCenter(floatingLock).dx;
            expect(portraitLeftX, lessThan(viewport.width * 0.3));

            // 切到横屏：横屏独立坐标仍停靠在右边缘
            tester.view.physicalSize = const Size(800, 390);
            await tester.pumpAndSettle();
            expect(tester.getCenter(floatingLock).dx, greaterThan(400));

            // 转回竖屏：竖屏独立记忆仍在左边缘
            tester.view.physicalSize = viewport;
            await tester.pumpAndSettle();
            expect(
              tester.getCenter(floatingLock).dx,
              closeTo(portraitLeftX, 1.0),
            );
          }
          await tester.tap(floatingLock);
          await tester.pumpAndSettle();

          // 解锁后工具栏保持沉浸隐藏态，直接长按中心打开单图菜单：校验四项动作热区均 >= 44dp 且零溢出
          final hold = await tester.startGesture(
            Offset(viewport.width / 2, viewport.height / 2),
          );
          await tester.pump(const Duration(milliseconds: 520));
          await hold.up();
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          for (final k in const <Key>[
            Key('reader-img-action-favorite'),
            Key('reader-img-action-save'),
            Key('reader-img-action-share'),
            Key('reader-img-action-cover'),
          ]) {
            final sz = tester.getSize(find.byKey(k));
            expect(sz.width, greaterThanOrEqualTo(44.0));
            expect(sz.height, greaterThanOrEqualTo(44.0));
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 1));
        }
      },
    );
  });
}

double _pow24(double base) {
  // base^2.4 = base^2 * base^0.4，使用 dart:math 精确幂运算前的纯展开或直接调 math.pow
  if (base <= 0) return 0.0;
  // 利用自然对数近似或查 math
  return base * base * _fifthRootSquared(base);
}

double _fifthRootSquared(double x) {
  // 牛顿迭代求 t = x^(1/5) (t^5 = x)，再返回 t^2 = x^(2/5) = x^0.4
  var t = 1.0;
  for (var i = 0; i < 16; i++) {
    final t4 = t * t * t * t;
    t = (4.0 * t + x / t4) / 5.0;
  }
  return t * t;
}
