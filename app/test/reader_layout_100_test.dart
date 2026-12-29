import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/core_api.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/native_bridge.dart';
import 'package:jovecomic_app/core/privacy_controller.dart';
import 'package:jovecomic_app/core/reading_activity.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/live_reader_page.dart';
import 'package:jovecomic_app/reader/paged_reader_view.dart';
import 'package:jovecomic_app/reader/reader_image_sheet.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_core_api.dart';

const _scene = Key('layout-scene');
const _red = Color(0xffe82a40);
const _blue = Color(0xff124abe);
const _green = Color(0xff309a4d);
const _pageWait = Duration(milliseconds: 550);
const _bookKey = 'local::test';

ChapterManifest _manifest(
  String id,
  List<int> heights, {
  bool measured = true,
}) => ChapterManifest(
  sourceId: 'local',
  bookId: 'test',
  bookKey: _bookKey,
  chapterId: id,
  chapterTitle: id,
  chapterKey: id,
  editionKey: 'edition',
  revision: 'v1',
  offline: true,
  pages: [
    for (var i = 0; i < heights.length; i++)
      PageEntry(
        imageId: '$id-$i',
        index: i,
        width: measured ? 100 : 0,
        height: measured ? heights[i] : 0,
        imageToken: '$i',
        offlineReady: true,
      ),
  ],
);

class _Marks extends Fake implements LibraryApi {
  final calls = <String>[];
  @override
  Future<void> mark(
    MangaDetail detail,
    List<ChapterSummary> chapters,
    String mode, {
    String beforeKey = '',
    Set<String> filters = const {},
    bool allMatching = false,
  }) async {
    calls.add(mode);
  }
}

class _Session extends Fake implements ReaderApi {
  _Session(this.core, this.anchor);
  final _LayoutApi core;
  final ReadingAnchor? anchor;
  final commits = <ReadingAnchor>[];
  bool closed = false;

  @override
  Future<ReaderResult> open(
    MangaDetail detail,
    ChapterSummary chapter, {
    bool resume = false,
    bool localOnly = false,
  }) async => ReaderResult(
    readerId: 'r1',
    windowSeq: 0,
    localOnly: localOnly,
    status: 'ok',
    anchorStatus: anchor == null ? 'none' : 'exact',
    anchor: anchor,
    manifest: core.manifest,
    previousKey: '',
    nextKey: '',
  );
  @override
  Future<Uint8List> image(
    String readerId,
    String imageToken, {
    bool prefetch = false,
    Future<void>? cancel,
  }) => core.fetchImageBytes(imageToken);
  @override
  Future<void> commit(
    String readerId,
    int seq,
    ReadingAnchor anchor, {
    bool confirm = false,
  }) async => commits.add(anchor);
  @override
  Future<void> mark(
    String readerId,
    MangaDetail detail,
    ChapterSummary chapter,
    String mode,
  ) async => core.marks.calls.add(mode);
  @override
  Future<void> close(String readerId) async => closed = true;
}

class _LayoutApi extends FakeCoreApi {
  _LayoutApi(this.manifest);
  @override
  _Session? reader;
  final ChapterManifest manifest;
  final images = <Uint8List>[];
  final marks = _Marks();
  @override
  LibraryApi get library => marks;
  @override
  Future<ChapterManifest> getChapterManifest({
    required String sourceId,
    required String bookId,
    required String chapterId,
    required String chapterTitle,
    String editionKey = '',
    String chapterKey = '',
  }) async => manifest;
  @override
  Future<Uint8List> fetchImageBytes(String imageToken) async =>
      images[int.parse(imageToken)];
}

// 两侧各有 10% 绿边，中间红蓝各半。用于在实际合成画面中区分左右和旋转。
Future<Uint8List> _sample(int height, Color? solid) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawColor(solid ?? _green, ui.BlendMode.src);
  if (solid == null) {
    canvas.drawRect(
      Rect.fromLTWH(10, 0, 40, height.toDouble()),
      ui.Paint()..color = _red,
    );
    canvas.drawRect(
      Rect.fromLTWH(50, 0, 40, height.toDouble()),
      ui.Paint()..color = _blue,
    );
  }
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

Future<_LayoutApi> _open(
  WidgetTester tester,
  List<int> heights,
  BookReaderPrefs prefs, {
  List<Color?> colors = const [],
  bool private = false,
  bool session = false,
  bool protected = false,
  ReadingAnchor? anchor,
  bool measured = true,
  List<String>? records,
  Size size = const Size(400, 600),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final api = _LayoutApi(_manifest('a', heights, measured: measured));
  if (session) api.reader = _Session(api, anchor);
  final privacy = protected ? PrivacyController(api) : null;
  if (privacy != null) {
    await privacy.initialize();
    await privacy.setDeviceLock(true);
    expect(privacy.deviceLock, isTrue);
    addTearDown(privacy.dispose);
    await api.saveSettings(
      const AppSettings(volumeKeyPaging: true, keepScreenOn: true),
    );
  }
  ReadingPolicy.bind(
    api,
    ReadingPolicy(
      isPrivate: () => private || (privacy?.obscured ?? false),
      record: (key, title, start, end) => records?.add(key),
    ),
  );
  api.bookPrefsMap[_bookKey] = prefs.copyWith(bookKey: _bookKey);
  final detail = MangaDetail(
    sourceId: 'local',
    bookId: 'test',
    bookKey: _bookKey,
    title: '双色样张',
    coverUrl: '',
    defaultMode: ReadingMode.paged,
    catalogRevision: 'catalog',
    readerPrefs: prefs,
    chapters: const [
      ChapterSummary(
        id: 'a',
        chapterKey: 'a',
        editionKey: 'edition',
        title: 'a',
        index: 0,
      ),
    ],
  );
  await tester.runAsync(() async {
    for (var i = 0; i < heights.length; i++) {
      api.images.add(
        await _sample(heights[i], i < colors.length ? colors[i] : null),
      );
    }
  });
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
    for (final bytes in api.images) {
      await precacheImage(MemoryImage(bytes), context);
    }
  });
  await tester.pumpAndSettle();
  await tester.pump(_pageWait);
  return api;
}

Future<Color Function(int, int)> _pixels(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_scene),
  );
  final data = await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      return (image.width, (await image.toByteData())!);
    } finally {
      image.dispose();
    }
  });
  final (width, bytes) = data!;
  return (x, y) =>
      Color(0xff000000 | (bytes.getUint32((y * width + x) * 4) >> 8));
}

Future<void> _turn(WidgetTester tester, {bool rtl = true}) async {
  await tester.dragFrom(
    Offset(rtl ? 85 : 315, 310),
    Offset(rtl ? 205 : -205, 0),
  );
  await tester.pumpAndSettle();
  await tester.pump(_pageWait);
}

void main() {
  test('配对以每话为界，封面、宽图、长图和落单页不与下一话拼接', () {
    final slots = flattenPagedSlots([
      _manifest('a', [130, 140, 150, 55, 400, 145]),
      _manifest('b', [140, 150, 140]),
    ], prefs: const BookReaderPrefs(dualPage: true, widePage: 'split'));
    expect(slots.map((s) => s.images.map((i) => i.page.imageId).join('+')), [
      'a-0',
      'a-1+a-2',
      'a-3',
      'a-3',
      'a-4',
      'a-5',
      'b-0',
      'b-1+b-2',
    ]);
    expect(slots.where((s) => s.isChapterEnd).map((s) => s.chapter.chapterId), [
      'a',
      'b',
    ]);
  });

  testWidgets('末幅按右起顺序拆页，滑动期间保留原图身份，只在后半页读完', (tester) async {
    final api = await _open(tester, [
      60,
    ], const BookReaderPrefs(widePage: 'split'));
    expect((await _pixels(tester))(200, 300), _blue);
    expect(api.marks.calls, ['autoProgress']);
    await _turn(tester);
    expect((await _pixels(tester))(200, 300), _red);
    expect(api.marks.calls, ['autoProgress', 'autoRead']);
    expect(api.savedAnchorsLog, isNotEmpty);
    expect(
      api.savedAnchorsLog.every(
        (a) => a.imageIndex == 0 && a.imageId == 'a-0' && a.totalInChapter == 1,
      ),
      isTrue,
    );
  });

  testWidgets('反转拆页后边缘轻点翻到另一半，下一张仍可双击缩放', (tester) async {
    final api = await _open(tester, [
      60,
      130,
    ], const BookReaderPrefs(widePage: 'split', reverseSplit: true));
    expect((await _pixels(tester))(200, 300), _red);
    await tester.tapAt(const Offset(60, 310));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect((await _pixels(tester))(200, 300), _blue);
    await _turn(tester);
    expect(api.savedAnchorsLog.last.imageIndex, 1);
    await tester.tapAt(const Offset(200, 300));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(const Offset(200, 300));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer))
          .transformationController!
          .value
          .getMaxScaleOnAxis(),
      greaterThan(2),
    );
  });

  testWidgets('宽图顺时针旋转适配，原图字节和图号不变', (tester) async {
    final api = await _open(tester, [
      60,
    ], const BookReaderPrefs(widePage: 'rotate'));
    final pixel = await _pixels(tester);
    expect(pixel(200, 150), _red);
    expect(pixel(200, 450), _blue);
    expect(tester.widget<RawImage>(find.byType(RawImage)).image!.width, 100);
    expect(api.savedAnchorsLog.last.imageIndex, 0);
  });

  for (final rtl in [true, false]) {
    testWidgets('双页左右起与长按目标一致，封面单置可关闭，翻页跳过已展示原图 rtl=$rtl', (tester) async {
      final api = await _open(
        tester,
        [130, 130, 130, 130],
        BookReaderPrefs(
          dualPage: true,
          singleCover: false,
          pagedDirection: rtl ? 'rtl' : 'ltr',
        ),
        colors: [_red, _blue, _green, _red],
      );
      final pixel = await _pixels(tester);
      expect(pixel(100, 300), rtl ? _blue : _red);
      expect(pixel(300, 300), rtl ? _red : _blue);
      await tester.longPressAt(const Offset(100, 300));
      await tester.pumpAndSettle();
      final sheet = tester.widget<ReaderImageActionSheet>(
        find.byType(ReaderImageActionSheet),
      );
      expect(sheet.target.page.index, rtl ? 1 : 0);
      await tester.tapAt(const Offset(200, 30));
      await tester.pumpAndSettle();
      await _turn(tester, rtl: rtl);
      expect(api.savedAnchorsLog.last.imageIndex, 2);
      expect(api.marks.calls.last, 'autoRead');
      final after = await _pixels(tester);
      expect(after(100, 300), rtl ? _red : _green);
    });
  }

  for (final mode in ['webtoon', 'paged']) {
    testWidgets('$mode 左裁 10% 并隔页互换，放大显示不拉伸', (tester) async {
      await _open(tester, [
        90,
        90,
      ], BookReaderPrefs(readingMode: mode, cropLeft: 10, alternateCrop: true));
      final strip = mode == 'webtoon';
      final first = await _pixels(tester);
      expect(first(20, 220), _red);
      expect(first(380, 220), _green);
      if (!strip) await _turn(tester);
      final second = await _pixels(tester);
      expect(second(20, strip ? 470 : 220), _green);
      expect(second(380, strip ? 470 : 220), _blue);
    });
  }

  testWidgets('本书设置滑杆可调可恢复，窄屏可选择拆页和封面', (tester) async {
    final api = await _open(
      tester,
      [60],
      const BookReaderPrefs(),
      size: const Size(320, 660),
    );
    Future<void> tap(String key) async {
      final f = find.byKey(Key(key));
      await tester.ensureVisible(f);
      await tester.pumpAndSettle();
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await tap('reader-settings-button');
    await tap('reader-crop-left');
    expect(api.bookPrefsMap[_bookKey]!.cropLeft, inInclusiveRange(20, 25));
    await tap('reader-crop-alternate');
    expect(api.bookPrefsMap[_bookKey]!.alternateCrop, isTrue);
    await tap('reader-crop-reset');
    expect(api.bookPrefsMap[_bookKey]!.cropLeft, 0);
    expect(api.bookPrefsMap[_bookKey]!.alternateCrop, isFalse);
    await tap('reader-wide-split');
    await tap('reader-reverse-split');
    await tap('reader-dual-page');
    await tap('reader-single-cover');
    final prefs = api.bookPrefsMap[_bookKey]!;
    expect(prefs.widePage, 'split');
    expect(prefs.reverseSplit, isTrue);
    expect(prefs.dualPage, isTrue);
    expect(prefs.singleCover, isFalse);
  });

  testWidgets('异步测量后宽图优先拆页，双页正常配对，横屏重排保留所在半页', (tester) async {
    final api = await _open(
      tester,
      [60, 130, 130],
      const BookReaderPrefs(dualPage: true, widePage: 'split'),
      measured: false,
      colors: [null, _red, _blue],
    );
    final controller = tester
        .widget<PagedReaderView>(find.byType(PagedReaderView))
        .controller!;
    expect(controller.slots.length, 3);
    expect(controller.currentSlot!.splitPart, 1);
    await _turn(tester);
    tester.view.physicalSize = const Size(600, 400);
    await tester.pumpAndSettle();
    expect(controller.currentSlot!.splitPart, 2);
    expect((await _pixels(tester))(300, 200), _red);
    await tester.dragFrom(const Offset(90, 200), const Offset(320, 0));
    await tester.pumpAndSettle();
    await tester.pump(_pageWait);
    expect(controller.currentSlot!.companion!.indexInChapter, 2);
    expect(api.savedAnchorsLog.last.imageIndex, 1);
  });

  testWidgets('进入设置和失焦时立即结算，遮挡期间与后台不计时', (tester) async {
    final records = <String>[];
    await _open(tester, [130], const BookReaderPrefs(), records: records);
    expect(records, isEmpty);
    await tester.tap(find.byKey(const Key('reader-settings-button')));
    await tester.pumpAndSettle();
    expect(records, [_bookKey]);
    await tester.pump(const Duration(seconds: 2));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(records, [_bookKey]);
    await tester.tapAt(const Offset(200, 20));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 2));
    expect(records, [_bookKey, _bookKey]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('会话从双页第 2 张接续，保留原图进度，下一次翻到下一组', (tester) async {
    final api = await _open(
      tester,
      [130, 130, 130, 130],
      const BookReaderPrefs(dualPage: true, singleCover: false),
      session: true,
      anchor: const ReadingAnchor(
        schemaVersion: 2,
        manifestRevision: 'v1',
        bookKey: _bookKey,
        sourceId: 'local',
        bookId: 'test',
        chapterId: 'a',
        chapterTitle: 'a',
        editionKey: 'edition',
        chapterKey: 'a',
        imageId: 'a-1',
        imageIndex: 1,
        totalInChapter: 4,
        relativeOffset: 0,
        readingMode: ReadingMode.paged,
        direction: ReadingDirection.rtl,
        updatedAtMs: 1,
      ),
    );
    expect(api.reader!.commits.last.imageId, 'a-1');
    expect(api.reader!.commits.last.imageIndex, 1);
    await _turn(tester);
    expect(api.reader!.commits.last.imageIndex, 2);
    expect(api.reader!.commits.last.totalInChapter, 4);
    expect(api.marks.calls.last, 'autoRead');
  });

  testWidgets('切回前台取消解锁，阅读器保持暂停，认证成功才恢复音量翻页', (tester) async {
    const channel = MethodChannel('app.jovecomic.app/storage');
    final messenger = tester.binding.defaultBinaryMessenger;
    var allow = true;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'authenticateDevice' ? allow : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final api = await _open(
      tester,
      [130, 130, 130],
      const BookReaderPrefs(),
      session: true,
      protected: true,
    );
    final privacy = PrivacyController.forApi(api)!;
    expect(NativeCoreBridge.debugVolumeInterceptEnabled, isTrue);
    privacy.setForeground(false);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    privacy.setForeground(true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    allow = false;
    await privacy.unlock();
    final writes = api.reader!.commits.length;
    final marks = api.marks.calls.length;
    expect(privacy.obscured, isTrue);
    expect(NativeCoreBridge.debugSimulateVolumeKey(1), isFalse);
    expect(NativeCoreBridge.debugKeepScreenOn, isFalse);
    await tester.pump(const Duration(seconds: 8));
    expect(api.reader!.commits.length, writes);
    expect(api.marks.calls.length, marks);
    allow = true;
    await privacy.unlock();
    expect(privacy.obscured, isFalse);
    expect(NativeCoreBridge.debugVolumeInterceptEnabled, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('会话无痕条漫只做本地裁边，退出只关闭会话，无进度和读标', (tester) async {
    final api = await _open(
      tester,
      [90, 90],
      const BookReaderPrefs(
        readingMode: 'webtoon',
        cropLeft: 10,
        alternateCrop: true,
      ),
      session: true,
      private: true,
    );
    final pixels = await _pixels(tester);
    expect(pixels(20, 220), _red);
    expect(pixels(20, 470), _green);
    await tester.dragFrom(const Offset(200, 400), const Offset(0, -200));
    await tester.pumpAndSettle();
    await tester.pump(_pageWait);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(api.reader!.closed, isTrue);
    expect(api.reader!.commits, isEmpty);
    expect(api.savedAnchorsLog, isEmpty);
    expect(api.marks.calls, isEmpty);
  });

  testWidgets('无痕阅读可翻页，切后台和退出时均不写入进度、读标和时长', (tester) async {
    final records = <String>[];
    final api = await _open(
      tester,
      [60, 130],
      const BookReaderPrefs(widePage: 'split'),
      private: true,
      records: records,
    );
    await _turn(tester);
    await _turn(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(_pageWait);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(api.savedAnchorsLog, isEmpty);
    expect(api.marks.calls, isEmpty);
    expect(records, isEmpty);
  });
}
