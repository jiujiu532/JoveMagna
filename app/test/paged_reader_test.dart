import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/haptics.dart';
import 'package:jovecomic_app/core/models.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/reader/paged_physics.dart';
import 'package:jovecomic_app/reader/paged_reader_view.dart';
import 'package:material_ui/material_ui.dart';

const Size _viewport = Size(360, 480);
const Key _sceneKey = Key('night-ferry-paged-scene');

// 《夜航线》合成夹具特征色常量（24-bit RGB）
const int _spreadLeftCyan = 0x00E5FF;
const int _spreadRightMagenta = 0xFF00AA;
const int _spreadBodyNavy = 0x16324F;
const int _ticketPaperYellow = 0xFDE047;
const int _ticketInkBlack = 0x000000;
const int _ticketPageSlate = 0x1E293B;
const int _longTopRed = 0xEF4444;
const int _longMidGreen = 0x22C55E;
const int _longBotBlue = 0x3B82F6;

/// 3×5 点阵字模（用于在第 6 张合成 PNG 中绘制真实微缩船票号 `7319` / `7913`，
/// 并在放大平移后从真实渲染帧 RGBA 像素中逐格采样解码）。
const Map<String, List<int>> _digitGlyph3x5 = <String, List<int>>{
  '1': <int>[
    0, 1, 0, //
    1, 1, 0, //
    0, 1, 0, //
    0, 1, 0, //
    1, 1, 1, //
  ],
  '3': <int>[
    1, 1, 1, //
    0, 0, 1, //
    1, 1, 1, //
    0, 0, 1, //
    1, 1, 1, //
  ],
  '7': <int>[
    1, 1, 1, //
    0, 0, 1, //
    0, 1, 0, //
    0, 1, 0, //
    0, 1, 0, //
  ],
  '9': <int>[
    1, 1, 1, //
    1, 0, 1, //
    1, 1, 1, //
    0, 0, 1, //
    1, 1, 1, //
  ],
};

/// 为《夜航线》第 [chapterNo] 话（1 或 2）、第 [pageIndex] 张（0..7）编码唯一可辨识主体色。
int _regularPageRgb(int chapterNo, int pageIndex) {
  final r = 40 + chapterNo * 70; // ch1: 110, ch2: 180
  final g = 30 + pageIndex * 26; // 30..212
  final b = chapterNo == 1 ? 210 - pageIndex * 15 : 85 + pageIndex * 18;
  return ((r & 0xFF) << 16) | ((g & 0xFF) << 8) | (b & 0xFF);
}

Future<Uint8List> _encodePicture(
  int width,
  int height,
  void Function(ui.Canvas canvas) paint,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  paint(canvas);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  try {
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    return byteData!.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

/// 合成常规 3:4 页（画布 `360×480`，对应清单 `1440×1920`）。
Future<Uint8List> _buildRegularPng(int chapterNo, int pageIndex) {
  final rgb = _regularPageRgb(chapterNo, pageIndex);
  return _encodePicture(360, 480, (canvas) {
    canvas.drawColor(Color(0xFF000000 | rgb), ui.BlendMode.src);
    // 顶部细装饰条，保证中心与主体均为唯一编码色。
    canvas.drawRect(
      const Rect.fromLTWH(24, 16, 312, 12),
      ui.Paint()..color = const Color(0xFFFFFFFF),
    );
  });
}

/// 合成第 4 张（`index == 3`）3:2 横跨双页（画布 `720×480`，对应清单 `2880×1920`）：
/// 最左边缘贴边绘制亮青色 `L` 特征带，最右边缘贴边绘制亮洋红 `R` 特征带。
Future<Uint8List> _buildSpreadPng() {
  return _encodePicture(720, 480, (canvas) {
    canvas.drawColor(
      const Color(0xFF000000 | _spreadBodyNavy),
      ui.BlendMode.src,
    );
    // 左贴边 L 特征色带 (x: 0..36)
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 36, 480),
      ui.Paint()..color = const Color(0xFF000000 | _spreadLeftCyan),
    );
    // 左 L 几何笔画
    final markPaint = ui.Paint()..color = const Color(0xFF001F29);
    canvas.drawRect(const Rect.fromLTWH(8, 210, 6, 48), markPaint);
    canvas.drawRect(const Rect.fromLTWH(8, 252, 20, 6), markPaint);

    // 右贴边 R 特征色带 (x: 684..720)
    canvas.drawRect(
      const Rect.fromLTWH(684, 0, 36, 480),
      ui.Paint()..color = const Color(0xFF000000 | _spreadRightMagenta),
    );
    // 右 R 几何笔画
    canvas.drawRect(const Rect.fromLTWH(692, 210, 6, 48), markPaint);
    canvas.drawRect(const Rect.fromLTWH(692, 210, 18, 22), markPaint);
  });
}

// 船票局部几何参数（在 720×960 原图上，位于右下方角落）
const Rect _ticketBoxIn720x960 = Rect.fromLTWH(436, 656, 224, 96);
const double _ticketDigitsOriginX = 488;
const double _ticketDigitsOriginY = 684;
const double _ticketCellSize = 8; // 单字 3*8=24 宽, 5*8=40 高
const double _ticketDigitAdvance = 32; // 24 + 8 间距，4 位共 120px

/// 合成第 6 张（`index == 5`）船票页（画布 `720×960`，对应清单 `1440×1920`）：
/// 在右下角船票框内用 3×5 像素点阵绘制 `7319`（第一话）或 `7913`（第二话）。
Future<Uint8List> _buildTicketPng(String ticketCode) {
  assert(ticketCode.length == 4);
  return _encodePicture(720, 960, (canvas) {
    canvas.drawColor(
      const Color(0xFF000000 | _ticketPageSlate),
      ui.BlendMode.src,
    );
    canvas.drawRect(
      _ticketBoxIn720x960,
      ui.Paint()..color = const Color(0xFF000000 | _ticketPaperYellow),
    );
    final ink = ui.Paint()..color = const Color(0xFF000000 | _ticketInkBlack);
    for (var d = 0; d < 4; d++) {
      final glyph = _digitGlyph3x5[ticketCode[d]]!;
      final baseX = _ticketDigitsOriginX + d * _ticketDigitAdvance;
      for (var row = 0; row < 5; row++) {
        for (var col = 0; col < 3; col++) {
          if (glyph[row * 3 + col] == 1) {
            canvas.drawRect(
              Rect.fromLTWH(
                baseX + col * _ticketCellSize,
                _ticketDigitsOriginY + row * _ticketCellSize,
                _ticketCellSize,
                _ticketCellSize,
              ),
              ink,
            );
          }
        }
      }
    }
  });
}

/// 合成 1:5 竖长图（`360×1800`）：顶段红、中段绿、底段蓝，并在 62% 处绘制亮黄中线浮标。
Future<Uint8List> _buildLongStripInPagedPng() {
  return _encodePicture(360, 1800, (canvas) {
    canvas.drawColor(const Color(0xFF000000 | _longMidGreen), ui.BlendMode.src);
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 360, 240),
      ui.Paint()..color = const Color(0xFF000000 | _longTopRed),
    );
    canvas.drawRect(
      const Rect.fromLTWH(0, 1560, 360, 240),
      ui.Paint()..color = const Color(0xFF000000 | _longBotBlue),
    );
    // 62% 图高处（y = 1800 * 0.62 = 1116）绘制 24px 高亮黄浮标带
    canvas.drawRect(
      const Rect.fromLTWH(0, 1104, 360, 24),
      ui.Paint()..color = const Color(0xFF000000 | _ticketPaperYellow),
    );
  });
}

/// 《夜航线》两话合成夹具仓：两话各 8 张，无外网与私有文件依赖。
class _NightFerryFixture {
  _NightFerryFixture._({
    required this.chapter1,
    required this.chapter2,
    required this.bytesByToken,
  });

  final ChapterManifest chapter1;
  final ChapterManifest chapter2;
  final Map<String, Uint8List> bytesByToken;

  static Future<_NightFerryFixture> create() async {
    final bytes = <String, Uint8List>{};

    Future<ChapterManifest> buildChapter({
      required int chapterNo,
      required String ticketCode,
    }) async {
      final pages = <PageEntry>[];
      for (var i = 0; i < 8; i++) {
        final token = 'nf-c$chapterNo-p${i + 1}-tok';
        final isSpread = i == 3; // 第 4 张横跨双页 2880×1920
        final isTicket = i == 5; // 第 6 张船票票号页 1440×1920
        if (isSpread) {
          bytes[token] = await _buildSpreadPng();
        } else if (isTicket) {
          bytes[token] = await _buildTicketPng(ticketCode);
        } else {
          bytes[token] = await _buildRegularPng(chapterNo, i);
        }
        pages.add(
          PageEntry(
            imageId: 'nf-c$chapterNo-img-${i + 1}',
            index: i,
            width: isSpread ? 2880 : 1440,
            height: 1920,
            imageToken: token,
            offlineReady: true,
          ),
        );
      }
      return ChapterManifest(
        sourceId: 'synthetic',
        bookId: 'night-ferry',
        bookKey: 'synthetic::night-ferry',
        chapterId: 'ch-$chapterNo',
        chapterTitle: '夜航线 第$chapterNo话',
        editionKey: 'orig',
        chapterKey: 'nf-ch-$chapterNo',
        revision: 'rev-nf-1',
        offline: true,
        pages: pages,
      );
    }

    final ch1 = await buildChapter(chapterNo: 1, ticketCode: '7319');
    final ch2 = await buildChapter(chapterNo: 2, ticketCode: '7913');
    return _NightFerryFixture._(
      chapter1: ch1,
      chapter2: ch2,
      bytesByToken: bytes,
    );
  }
}

class _CapturedFrame {
  const _CapturedFrame(this.width, this.height, this.rgba);

  final int width;
  final int height;
  final ByteData rgba;

  int rgbAt(int x, int y) {
    final cx = x.clamp(0, width - 1);
    final cy = y.clamp(0, height - 1);
    return rgba.getUint32((cy * width + cx) * 4) >>> 8;
  }

  bool isCloseColor(int x, int y, int targetRgb, {int tolerance = 18}) {
    final actual = rgbAt(x, y);
    final dr = (((actual >> 16) & 0xFF) - ((targetRgb >> 16) & 0xFF)).abs();
    final dg = (((actual >> 8) & 0xFF) - ((targetRgb >> 8) & 0xFF)).abs();
    final db = ((actual & 0xFF) - (targetRgb & 0xFF)).abs();
    return dr <= tolerance && dg <= tolerance && db <= tolerance;
  }
}

Future<_CapturedFrame> _captureScene(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_sceneKey),
  );
  final data = (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1.0);
    try {
      final raw = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      return (image.width, image.height, raw!);
    } finally {
      image.dispose();
    }
  }))!;
  return _CapturedFrame(data.$1, data.$2, data.$3);
}

/// 从真实渲染截图中定位黄色船票包围盒，测量其屏幕像素尺寸并按 3×5 点阵逐格解码 4 位票号。
({Rect ticketBounds, String code}) _decodeTicketFromFrame(
  _CapturedFrame frame,
) {
  int minX = frame.width;
  int minY = frame.height;
  int maxX = -1;
  int maxY = -1;

  for (var y = 0; y < frame.height; y++) {
    for (var x = 0; x < frame.width; x++) {
      if (frame.isCloseColor(x, y, _ticketPaperYellow, tolerance: 32)) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
    }
  }

  if (maxX < minX || maxY < minY) {
    return (ticketBounds: Rect.zero, code: '');
  }

  final boxW = (maxX - minX + 1).toDouble();
  final boxH = (maxY - minY + 1).toDouble();
  final bounds = Rect.fromLTWH(minX.toDouble(), minY.toDouble(), boxW, boxH);

  final relOriginX =
      (_ticketDigitsOriginX - _ticketBoxIn720x960.left) /
      _ticketBoxIn720x960.width;
  final relOriginY =
      (_ticketDigitsOriginY - _ticketBoxIn720x960.top) /
      _ticketBoxIn720x960.height;
  final relCellW = _ticketCellSize / _ticketBoxIn720x960.width;
  final relCellH = _ticketCellSize / _ticketBoxIn720x960.height;
  final relAdvance = _ticketDigitAdvance / _ticketBoxIn720x960.width;

  final buffer = StringBuffer();
  for (var d = 0; d < 4; d++) {
    final sampled = <int>[];
    for (var row = 0; row < 5; row++) {
      for (var col = 0; col < 3; col++) {
        final sx =
            (minX +
                    (relOriginX + d * relAdvance + (col + 0.5) * relCellW) *
                        boxW)
                .round();
        final sy = (minY + (relOriginY + (row + 0.5) * relCellH) * boxH)
            .round();
        final rgb = frame.rgbAt(sx, sy);
        final r = (rgb >> 16) & 0xFF;
        final g = (rgb >> 8) & 0xFF;
        final b = rgb & 0xFF;
        final luma = (r * 299 + g * 587 + b * 114) ~/ 1000;
        sampled.add(luma < 90 ? 1 : 0);
      }
    }

    String matched = '?';
    for (final entry in _digitGlyph3x5.entries) {
      var equal = true;
      for (var k = 0; k < 15; k++) {
        if (entry.value[k] != sampled[k]) {
          equal = false;
          break;
        }
      }
      if (equal) {
        matched = entry.key;
        break;
      }
    }
    buffer.write(matched);
  }

  return (ticketBounds: bounds, code: buffer.toString());
}

Future<void> _precacheFixtureImages(
  WidgetTester tester,
  Iterable<Uint8List> images,
) async {
  final ctx = tester.element(find.byKey(_sceneKey));
  await tester.runAsync(() async {
    for (final data in images) {
      await precacheImage(MemoryImage(data), ctx);
    }
  });
  await tester.pumpAndSettle();
}

void _configureViewport(WidgetTester tester) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = _viewport;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Widget _wrapScene(Widget child) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildJoveTheme(brightness: Brightness.dark)
        .copyWith(platform: TargetPlatform.android),
    home: Scaffold(
      body: RepaintBoundary(
        key: _sceneKey,
        child: SizedBox(
          width: _viewport.width,
          height: _viewport.height,
          child: child,
        ),
      ),
    ),
  );
}

void main() {
  late _NightFerryFixture fixture;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  test('BoundedPagePhysics 单元契约：默认 const 兼容、前后 ±30% 对称阈值、过半反拖撤回与快甩单页', () {
    // 1. 验证向后兼容铁律：无参 const 构造
    const legacyPhysics = BoundedPagePhysics();
    expect(legacyPhysics.distanceThresholdFraction, 0.30);
    expect(legacyPhysics.allowImplicitScrolling, isFalse);

    PageMetrics metricsAt(double page) => PageMetrics(
      minScrollExtent: 0.0,
      maxScrollExtent: 4 * 360.0,
      pixels: page * 360.0,
      viewportDimension: 360.0,
      axisDirection: AxisDirection.left,
      viewportFraction: 1.0,
      devicePixelRatio: 1.0,
    );

    final tracker = PagedDragTracker(initialPage: 2);
    final physics = BoundedPagePhysics(tracker: tracker);

    // 2. 前翻 +32% (>= 30%) -> 翻到第 3 页；前翻 +25% (< 30%) -> 弹回第 2 页
    tracker
      ..beginDrag(originPage: 2, startPixels: 720, viewportDimension: 360)
      ..updateDrag(720 + 360 * 0.32);
    final forwardSim = physics.createBallisticSimulation(metricsAt(2.32), 0)!;
    expect(forwardSim.x(10.0), closeTo(3 * 360.0, 0.5));

    tracker
      ..beginDrag(originPage: 2, startPixels: 720, viewportDimension: 360)
      ..updateDrag(720 + 360 * 0.25);
    final shortForwardSim = physics.createBallisticSimulation(
      metricsAt(2.25),
      0,
    )!;
    expect(shortForwardSim.x(10.0), closeTo(2 * 360.0, 0.5));

    // 3. 回翻对称阈值：从第 2 页仅回拖 -32% (page = 1.68，不必拖 70%！) -> 对称翻到第 1 页
    tracker
      ..beginDrag(originPage: 2, startPixels: 720, viewportDimension: 360)
      ..updateDrag(720 - 360 * 0.32);
    final backwardSim = physics.createBallisticSimulation(metricsAt(1.68), 0)!;
    expect(backwardSim.x(10.0), closeTo(1 * 360.0, 0.5));

    tracker
      ..beginDrag(originPage: 2, startPixels: 720, viewportDimension: 360)
      ..updateDrag(720 - 360 * 0.25);
    final shortBackwardSim = physics.createBallisticSimulation(
      metricsAt(1.75),
      0,
    )!;
    expect(shortBackwardSim.x(10.0), closeTo(2 * 360.0, 0.5));

    // 4. 过半反拖可撤：拖到 65% (page = 2.65) 看到邻页，再慢速回拉到 56% 并停顿松手 (velocity = 0) -> 弹回第 2 页
    tracker
      ..beginDrag(originPage: 2, startPixels: 720, viewportDimension: 360)
      ..updateDrag(720 + 360 * 0.65)
      ..updateDrag(720 + 360 * 0.56);
    expect(tracker.reversed, isTrue);
    final reversedSim = physics.createBallisticSimulation(metricsAt(2.56), 0)!;
    expect(reversedSim.x(10.0), closeTo(2 * 360.0, 0.5));

    // 5. 高速快甩单步限制：velocity = +9000 或 -9000 最多只跨 1 页
    tracker
      ..beginDrag(originPage: 2, startPixels: 720, viewportDimension: 360)
      ..updateDrag(720 + 40);
    final flingNext = physics.createBallisticSimulation(metricsAt(2.11), 9000)!;
    expect(flingNext.x(10.0), closeTo(3 * 360.0, 0.5));

    tracker
      ..beginDrag(originPage: 2, startPixels: 720, viewportDimension: 360)
      ..updateDrag(720 - 40);
    final flingPrev = physics.createBallisticSimulation(
      metricsAt(1.89),
      -9000,
    )!;
    expect(flingPrev.x(10.0), closeTo(1 * 360.0, 0.5));
  });

  testWidgets('M3-4 / 夜航线 1：左右起（RTL / LTR）拖拽与边缘点击逐页往返，逻辑页序一致', (tester) async {
    _configureViewport(tester);
    fixture = (await tester.runAsync(_NightFerryFixture.create))!;

    var direction = ReadingDirection.rtl;
    final settledHistory = <int>[];
    var centerTaps = 0;
    final controller = PagedReaderController();

    late StateSetter hostSetState;
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          hostSetState = setState;
          return _wrapScene(
            PagedReaderView(
              chapters: <ChapterManifest>[fixture.chapter1],
              direction: direction,
              controller: controller,
              imageLoader: (slot, {forceRetry = false}) async =>
                  fixture.bytesByToken[slot.page.imageToken]!,
              onSlotChanged: (slot) => settledHistory.add(slot.indexInChapter),
              onCenterTap: () => centerTaps++,
            ),
          );
        },
      ),
    );
    await _precacheFixtureImages(tester, fixture.bytesByToken.values);

    // 初始在第 1 话第 1 张 (index 0)
    expect(controller.currentSlotIndex, 0);
    var frame = await _captureScene(tester);
    expect(frame.isCloseColor(180, 240, _regularPageRgb(1, 0)), isTrue);

    // RTL 右起（PageView reverse: true，下一页在左侧）：向右拖拽把左侧下一页拉入视口 -> 下一逻辑页 (index 1)
    await tester.dragFrom(const Offset(80, 240), const Offset(200, 0));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 1);
    frame = await _captureScene(tester);
    expect(frame.isCloseColor(180, 240, _regularPageRgb(1, 1)), isTrue);

    // RTL 右起：点击左边缘 (x = 36 < 30%) -> 下一逻辑页 (index 2)
    await tester.tapAt(const Offset(36, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 2);
    frame = await _captureScene(tester);
    expect(frame.isCloseColor(180, 240, _regularPageRgb(1, 2)), isTrue);

    // 点击中央菜单区 -> 触发 onCenterTap，不翻页
    await tester.tapAt(const Offset(180, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(centerTaps, 1);
    expect(controller.currentSlotIndex, 2);

    // RTL 右起：点击右边缘 (x = 324 > 70%) -> 回上一逻辑页 (index 1)
    await tester.tapAt(const Offset(324, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 1);

    // RTL 右起：向左拖拽把右侧上一页拉回视口 -> 回第 1 张 (index 0)
    await tester.dragFrom(const Offset(300, 240), const Offset(-200, 0));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 0);
    expect(settledHistory, <int>[1, 2, 1, 0]);

    // 切换为 LTR 左起：保持在同一逻辑页 (index 0)，物理方向镜像
    settledHistory.clear();
    hostSetState(() => direction = ReadingDirection.ltr);
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 0);

    // LTR 左起：向左拖拽 -> 下一逻辑页 (index 1)
    await tester.dragFrom(const Offset(300, 240), const Offset(-200, 0));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 1);

    // LTR 左起：点击右边缘 (x = 324 > 70%) -> 下一逻辑页 (index 2)
    await tester.tapAt(const Offset(324, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 2);

    // LTR 左起：点击左边缘 (x = 36 < 30%) -> 回上一逻辑页 (index 1)
    await tester.tapAt(const Offset(36, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 1);

    // LTR 左起：向右拖拽 -> 回第 1 张 (index 0)
    await tester.dragFrom(const Offset(80, 240), const Offset(200, 0));
    await tester.pumpAndSettle();
    expect(controller.currentSlotIndex, 0);
    expect(settledHistory, <int>[1, 2, 1, 0]);
  });

  testWidgets('M3-4 / 夜航线 2：第 4 张 2880×1920 横跨双页在竖屏视口下左右 L/R 完整无裁切', (
    tester,
  ) async {
    _configureViewport(tester);
    final localFixture = (await tester.runAsync(_NightFerryFixture.create))!;

    await tester.pumpWidget(
      _wrapScene(
        PagedReaderView(
          chapters: <ChapterManifest>[localFixture.chapter1],
          initialSlotIndex: 3, // 第 4 张横跨双页
          backgroundColor: const Color(0xFF000000),
          imageLoader: (slot, {forceRetry = false}) async =>
              localFixture.bytesByToken[slot.page.imageToken]!,
        ),
      ),
    );
    await _precacheFixtureImages(tester, localFixture.bytesByToken.values);

    final frame = await _captureScene(tester);
    // 720×480 (3:2) 在 360×480 竖屏下按 BoxFit.contain 等比缩放为 360×240，居中于 y: 120..360。
    // 左贴边 L 带 (原图 x: 0..36 -> 屏幕 x: 0..18) 与右贴边 R 带 (原图 x: 684..720 -> 屏幕 x: 342..360) 必须同时完整可见！
    // 在 y=180 避开中央字母深色笔画采样贴边亮色带，并在 (5, 240) 校验 L 笔画像素。
    expect(
      frame.isCloseColor(4, 180, _spreadLeftCyan, tolerance: 24),
      isTrue,
      reason: '左边缘 L 特征色块应完整可见，不得被水平裁切',
    );
    expect(
      frame.isCloseColor(5, 240, 0x001F29, tolerance: 28),
      isTrue,
      reason: '左侧 L 标记笔画完整渲染',
    );
    expect(
      frame.isCloseColor(355, 180, _spreadRightMagenta, tolerance: 24),
      isTrue,
      reason: '右边缘 R 特征色块应完整可见，不得被水平裁切',
    );
    expect(
      frame.isCloseColor(180, 240, _spreadBodyNavy, tolerance: 20),
      isTrue,
      reason: '横跨双页中央正文区域正常渲染',
    );
    // 上下留黑边证明等比完整包含而非拉伸变形
    expect(frame.isCloseColor(180, 40, 0x000000, tolerance: 6), isTrue);
    expect(frame.isCloseColor(180, 440, 0x000000, tolerance: 6), isTrue);
  });

  testWidgets(
    'M3-4 / 夜航线 3：第 6 张双击 2.4x 放大并平移，真实像素采样分辨第一话 7319 与第二话 7913，且放大态横拖不误翻页',
    (tester) async {
      _configureViewport(tester);
      final localFixture = (await tester.runAsync(_NightFerryFixture.create))!;

      Future<String> inspectChapterTicket(ChapterManifest chapter) async {
        final controller = PagedReaderController();
        var slotChangeCount = 0;

        await tester.pumpWidget(
          _wrapScene(
            PagedReaderView(
              key: ValueKey<String>('ticket-${chapter.chapterKey}'),
              chapters: <ChapterManifest>[chapter],
              direction: ReadingDirection.ltr,
              initialSlotIndex: 5, // 第 6 张船票页
              controller: controller,
              imageLoader: (slot, {forceRetry = false}) async =>
                  localFixture.bytesByToken[slot.page.imageToken]!,
              onSlotChanged: (_) => slotChangeCount++,
            ),
          ),
        );
        await _precacheFixtureImages(tester, localFixture.bytesByToken.values);

        // 未放大前（1.0x）：720×960 适配 360×480，船票纸宽为 224 * 0.5 = 112px
        final beforeZoom = _decodeTicketFromFrame(await _captureScene(tester));
        expect(beforeZoom.ticketBounds.width, closeTo(112.0, 4.0));

        // 在屏幕中心双击放大 (2.4x)
        await tester.tapAt(const Offset(180, 240));
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(const Offset(180, 240));
        await tester.pumpAndSettle();
        expect(controller.isZoomed, isTrue);

        // 在放大态下先大幅横向拖拽 (-220px) 再纵向拖拽 (-250px)，将右下角船票平移至视口内。
        // 若放大态未锁定翻页，向左横拖 220px 必然误翻到第 7 张！
        await tester.dragFrom(const Offset(320, 240), const Offset(-220, 0));
        await tester.pumpAndSettle();
        expect(
          controller.currentSlotIndex,
          5,
          reason: '放大态横向拖拽必须优先页内平移，不得误翻到邻页',
        );
        expect(slotChangeCount, 0);

        await tester.dragFrom(const Offset(180, 400), const Offset(0, -250));
        await tester.pumpAndSettle();
        expect(controller.currentSlotIndex, 5);
        expect(slotChangeCount, 0);

        // 真实渲染帧采样：验证船票已真实放大 ~2.4x (112 * 2.4 = 268.8px) 并逐点阵解码票号
        final zoomedDecoded = _decodeTicketFromFrame(
          await _captureScene(tester),
        );
        expect(
          zoomedDecoded.ticketBounds.width,
          closeTo(112.0 * 2.4, 8.0),
          reason: '真实渲染像素中的船票宽度应放大至 2.4 倍',
        );

        // 再次双击恢复 1.0x 适屏，确认解除锁定后可正常横拖翻页
        await tester.tapAt(const Offset(180, 240));
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(const Offset(180, 240));
        await tester.pumpAndSettle();
        expect(controller.isZoomed, isFalse);

        await tester.dragFrom(const Offset(300, 240), const Offset(-200, 0));
        await tester.pumpAndSettle();
        expect(controller.currentSlotIndex, 6);
        expect(slotChangeCount, 1);

        return zoomedDecoded.code;
      }

      final ch1Code = await inspectChapterTicket(localFixture.chapter1);
      final ch2Code = await inspectChapterTicket(localFixture.chapter2);

      expect(ch1Code, '7319', reason: '《夜航线》第一话第 6 张放大票号必须为 7319');
      expect(ch2Code, '7913', reason: '《夜航线》第二话第 6 张放大票号必须为 7913');
      expect(ch1Code, isNot(equals(ch2Code)));
    },
  );

  testWidgets(
    'M3-4 / 夜航线 4：物理手感与多指接管（快甩只落 1 页、过半 65% 反拖撤回 0 震动、第二指中途接管撤回防误翻防误点）',
    (tester) async {
      _configureViewport(tester);
      final localFixture = (await tester.runAsync(_NightFerryFixture.create))!;

      var platformVibrateCalls = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            platformVibrateCalls++;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      final controller = PagedReaderController();
      final settledSlots = <int>[];
      var hapticCueCalls = 0;
      var centerTaps = 0;

      await tester.pumpWidget(
        _wrapScene(
          PagedReaderView(
            chapters: <ChapterManifest>[localFixture.chapter1],
            direction: ReadingDirection.ltr,
            controller: controller,
            imageLoader: (slot, {forceRetry = false}) async =>
                localFixture.bytesByToken[slot.page.imageToken]!,
            onSlotChanged: (slot) => settledSlots.add(slot.slotIndex),
            onHapticFeedback: (cue) {
              if (cue == JoveHapticCue.pageTurn) hapticCueCalls++;
            },
            onCenterTap: () => centerTaps++,
          ),
        ),
      );
      await _precacheFixtureImages(tester, localFixture.bytesByToken.values);

      // 让 JoveHaptics 真实墙钟节流门限（110ms）就绪
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 130)),
      );

      // 1) 高速快甩 (4800 px/s)：严格只前进 1 页（0 -> 1），单次确认震动与回调
      await tester.fling(
        find.byKey(const Key('reader-paged-canvas-ltr')),
        const Offset(-280, 0),
        4800,
      );
      await tester.pumpAndSettle();
      expect(controller.currentSlotIndex, 1, reason: '高速快甩一次只能落 1 页');
      expect(settledSlots, <int>[1]);
      expect(hapticCueCalls, 1);
      expect(platformVibrateCalls, 1);

      // 2) 横拖过半 (65%) 看到邻页后末段反向回拉松手 -> 平滑弹回原页，0 震动、0 落页回调
      settledSlots.clear();
      hapticCueCalls = 0;
      platformVibrateCalls = 0;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 130)),
      );

      final drag = await tester.startGesture(const Offset(320, 240));
      // 分步向左拖过 65% 屏宽 (360 * 0.65 = 234px，另加触控 slop 20px -> -254px)
      for (var i = 0; i < 10; i++) {
        await drag.moveBy(const Offset(-25.4, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      // 跟手途中校验：画面左侧为第 2 张 (index 1)、右侧已露出第 3 张 (index 2) 候选页！
      final midDragFrame = await _captureScene(tester);
      expect(
        midDragFrame.isCloseColor(320, 240, _regularPageRgb(1, 2)),
        isTrue,
        reason: '横拖过半未松手时应跟手露出相邻候选页',
      );

      // 末段反向往右回拉 36px（此时页面仍跨过约 55% > 50%！），驻留平息瞬时速度后松手
      for (var i = 0; i < 4; i++) {
        await drag.moveBy(const Offset(9.0, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 120));
      await drag.up();
      await tester.pumpAndSettle();

      expect(controller.currentSlotIndex, 1, reason: '过半反拖松手必须弹回原页撤销翻页');
      expect(settledSlots, isEmpty, reason: '反拖撤销不得触发 onSlotChanged');
      expect(hapticCueCalls, 0, reason: '反拖撤销不得触发触觉反馈');
      expect(platformVibrateCalls, 0, reason: '反拖撤销底层震动次数必须为 0');
      final restoredFrame = await _captureScene(tester);
      expect(
        restoredFrame.isCloseColor(180, 240, _regularPageRgb(1, 1)),
        isTrue,
      );

      // 3) 第一指横拖半页途中，第二指按下接管缩放 -> 立即撤回翻页，全部抬起前不误翻、不误触单击
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 130)),
      );
      final finger1 = await tester.startGesture(const Offset(300, 240));
      for (var i = 0; i < 6; i++) {
        await finger1.moveBy(const Offset(-30, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      // 第二指在边缘点击区 (x = 330 > 70%) 按下中途接管！
      final finger2 = await tester.startGesture(const Offset(330, 240));
      await tester.pump();

      expect(controller.isMultiTouchLocked, isTrue);
      expect(controller.currentSlotIndex, 1);
      // 验证半途翻页已被立即撤销归位，右侧不再露出第 3 张
      final afterTakeoverFrame = await _captureScene(tester);
      expect(
        afterTakeoverFrame.isCloseColor(320, 240, _regularPageRgb(1, 1)),
        isTrue,
        reason: '第二指介入瞬间必须立即撤回半途翻页',
      );

      // 双指拉开进行缩放接管
      await finger1.moveBy(const Offset(-40, 0));
      await finger2.moveBy(const Offset(20, 0));
      await tester.pump();
      expect(controller.isZoomed, isTrue);

      // 先抬起第一指，再抬起第二指（第二指位于右边缘点击翻页区），等待双击/单击判定计时器结束
      await finger1.up();
      await tester.pump(const Duration(milliseconds: 20));
      expect(controller.isMultiTouchLocked, isTrue, reason: '未全部抬起前必须维持多指锁定');
      await finger2.up();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(controller.isMultiTouchLocked, isFalse);
      expect(controller.currentSlotIndex, 1, reason: '多指抬起过程严禁误翻页');
      expect(settledSlots, isEmpty);
      expect(hapticCueCalls, 0);
      expect(platformVibrateCalls, 0);
      expect(centerTaps, 0, reason: '多指抬起过程严禁误触发单击回调');
    },
  );

  testWidgets('M3-4 / 夜航线 5：跨章 8→1→8 不重不漏、前插上一话无跳变保持、页内 1:5 长图纵移与首尾边界回调', (
    tester,
  ) async {
    _configureViewport(tester);
    final localFixture = (await tester.runAsync(_NightFerryFixture.create))!;
    final longBytes = (await tester.runAsync(_buildLongStripInPagedPng))!;

    // A. 先只挂载 [第 2 话]，翻到第 2 话第 2 张，测试前插 [第 1 话] 无跳变、无闪烁、无误报，再回翻跨章 2:1 -> 1:8 -> 2:1
    var chapters = <ChapterManifest>[localFixture.chapter2];
    final transitions = <String>[];
    final boundaryAttempts = <int>[];
    var hapticCount = 0;
    final controller = PagedReaderController();

    late StateSetter hostSetState;
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          hostSetState = setState;
          return _wrapScene(
            PagedReaderView(
              chapters: chapters,
              direction: ReadingDirection.rtl,
              controller: controller,
              imageLoader: (slot, {forceRetry = false}) async =>
                  slot.page.imageToken == 'long-tok'
                  ? longBytes
                  : localFixture.bytesByToken[slot.page.imageToken]!,
              onSlotChanged: (slot) => transitions.add(
                '${slot.chapter.chapterKey}:${slot.indexInChapter + 1}',
              ),
              onBoundaryAttempt: boundaryAttempts.add,
              onHapticFeedback: (_) => hapticCount++,
            ),
          );
        },
      ),
    );
    await _precacheFixtureImages(tester, <Uint8List>[
      ...localFixture.bytesByToken.values,
      longBytes,
    ]);

    // 当前是 [第 2 话] 的第 1 张（首界）：在 RTL 下点右边缘 & 向左拖（回上一逻辑页方向） -> 触发 onBoundaryAttempt(-1)
    await tester.tapAt(const Offset(330, 240));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.dragFrom(const Offset(300, 240), const Offset(-180, 0));
    await tester.pumpAndSettle();
    expect(boundaryAttempts, <int>[-1, -1]);
    expect(controller.currentSlotIndex, 0);
    expect(transitions, isEmpty);
    expect(hapticCount, 0);

    // 在第 2 话（RTL）向右拖向前翻到第 2 张 (nf-ch-2:2)
    await tester.dragFrom(const Offset(60, 240), const Offset(200, 0));
    await tester.pumpAndSettle();
    expect(transitions, <String>['nf-ch-2:2']);
    expect(controller.currentSlotIndex, 1);

    // 模拟前部接入第 1 话：[第 1 话(8张), 第 2 话(8张)]
    transitions.clear();
    hapticCount = 0;
    hostSetState(() {
      chapters = <ChapterManifest>[
        localFixture.chapter1,
        localFixture.chapter2,
      ];
    });
    // 单帧 pump（不等待异步），验证同步缓存命中零闪烁、页身份重映射到全局 index 9 (8 + 1)
    await tester.pump();
    expect(controller.currentSlotIndex, 9);
    expect(controller.currentSlot!.chapter.chapterKey, 'nf-ch-2');
    expect(controller.currentSlot!.indexInChapter, 1);
    expect(transitions, isEmpty, reason: '前插上一话不得误触发落页回调');
    expect(hapticCount, 0, reason: '前插上一话不得误触发震动');
    final noBlinkFrame = await _captureScene(tester);
    expect(
      noBlinkFrame.isCloseColor(180, 240, _regularPageRgb(2, 1)),
      isTrue,
      reason: '前插重映射当帧画面保持原图不闪烁',
    );

    // 验证跨章往返：从 2:2 回翻 -> 2:1 -> 1:8 -> 1:7，再前翻 -> 1:8 -> 2:1（精确 8 -> 1 -> 8 不重不漏！）
    for (var i = 0; i < 3; i++) {
      // RTL 向左拖回上一逻辑页
      await tester.dragFrom(const Offset(300, 240), const Offset(-200, 0));
      await tester.pumpAndSettle();
    }
    for (var i = 0; i < 2; i++) {
      // RTL 向右拖进下一逻辑页
      await tester.dragFrom(const Offset(60, 240), const Offset(200, 0));
      await tester.pumpAndSettle();
    }
    expect(transitions, <String>[
      'nf-ch-2:1',
      'nf-ch-1:8',
      'nf-ch-1:7',
      'nf-ch-1:8',
      'nf-ch-2:1',
    ], reason: '跨章前后翻页 8 <-> 1 必须严格连续、不重不漏');
    expect(hapticCount, 5);

    // 跳到第 2 话末页（全局 index 15，nf-ch-2:8），模拟下一话未接入时继续前翻 -> 触发 onBoundaryAttempt(+1)
    boundaryAttempts.clear();
    controller.jumpToSlot(15);
    await tester.pumpAndSettle();
    // RTL 点击左边缘 & 向右拖尝试进入下一话
    await tester.tapAt(const Offset(30, 240));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.dragFrom(const Offset(60, 240), const Offset(180, 0));
    await tester.pumpAndSettle();
    expect(boundaryAttempts, <int>[1, 1]);
    expect(controller.currentSlotIndex, 15, reason: '末界未就绪时不得清空或乱跳页');

    // B. 页内 1:5 长图（360×1800）适宽纵读、initialRelativeOffset=0.62 中线恢复与纵向滚动回调
    final longChapter = ChapterManifest(
      sourceId: 'synthetic',
      bookId: 'night-ferry',
      bookKey: 'synthetic::night-ferry',
      chapterId: 'ch-long',
      chapterTitle: '夜航线 番外长图',
      editionKey: 'orig',
      chapterKey: 'nf-ch-long',
      revision: 'rev-long-1',
      offline: true,
      pages: <PageEntry>[
        const PageEntry(
          imageId: 'long-1',
          index: 0,
          width: 360,
          height: 1800,
          imageToken: 'long-tok',
          offlineReady: true,
        ),
        localFixture.chapter1.pages.first,
      ],
    );

    final reportedOffsets = <double>[];
    await tester.pumpWidget(
      _wrapScene(
        PagedReaderView(
          key: const Key('paged-long-strip-view'),
          chapters: <ChapterManifest>[longChapter],
          direction: ReadingDirection.ltr,
          initialSlotIndex: 0,
          initialRelativeOffset: 0.62,
          imageLoader: (slot, {forceRetry = false}) async =>
              slot.page.imageToken == 'long-tok'
              ? longBytes
              : localFixture.bytesByToken[slot.page.imageToken]!,
          onRelativeOffsetChanged: (_, offset) => reportedOffsets.add(offset),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 62% 处的亮黄浮标带必须正好位于视口正中线 (y = 240)！
    final midLongFrame = await _captureScene(tester);
    expect(
      midLongFrame.isCloseColor(180, 240, _ticketPaperYellow, tolerance: 24),
      isTrue,
      reason: 'initialRelativeOffset=0.62 应将长图 62% 处的黄色浮标精确定位在视口中线',
    );

    // 向上连续拖动纵向阅读至长图底部蓝色区，核对 onRelativeOffsetChanged 持续递增
    for (var i = 0; i < 3; i++) {
      await tester.timedDragFrom(
        const Offset(180, 400),
        const Offset(0, -240),
        const Duration(milliseconds: 180),
      );
      await tester.pumpAndSettle();
    }
    expect(reportedOffsets, isNotEmpty);
    expect(reportedOffsets.last, greaterThan(0.80));
    final bottomLongFrame = await _captureScene(tester);
    expect(
      bottomLongFrame.isCloseColor(180, 440, _longBotBlue, tolerance: 20),
      isTrue,
      reason: '页漫内长图应能纵向滑至图尾蓝色区域',
    );
    expect(math.max(0.0, reportedOffsets.last), lessThanOrEqualTo(1.0));
  });

  testWidgets('M3-4 / 补充边界：Widget 手势回翻 35% 对称落页、未知尺寸长图解码适宽与单图失败重试', (
    tester,
  ) async {
    _configureViewport(tester);
    final localFixture = (await tester.runAsync(_NightFerryFixture.create))!;
    final longBytes = (await tester.runAsync(_buildLongStripInPagedPng))!;

    var failFirstLoad = true;
    final controller = PagedReaderController();
    final mixedChapter = ChapterManifest(
      sourceId: 'synthetic',
      bookId: 'night-ferry',
      bookKey: 'synthetic::night-ferry',
      chapterId: 'ch-mixed',
      chapterTitle: '夜航线 未知尺寸与重试',
      editionKey: 'orig',
      chapterKey: 'nf-ch-mixed',
      revision: 'rev-mixed-1',
      offline: false,
      pages: <PageEntry>[
        localFixture.chapter1.pages[0],
        localFixture.chapter1.pages[1],
        // width=0, height=0 模拟在线清单缺像素尺寸的 1:5 长图
        const PageEntry(
          imageId: 'unknown-long',
          index: 2,
          width: 0,
          height: 0,
          imageToken: 'unknown-long-tok',
          offlineReady: false,
        ),
      ],
    );

    await tester.pumpWidget(
      _wrapScene(
        PagedReaderView(
          chapters: <ChapterManifest>[mixedChapter],
          direction: ReadingDirection.ltr,
          initialSlotIndex: 1, // 从第 2 页起
          controller: controller,
          imageLoader: (slot, {forceRetry = false}) async {
            if (slot.page.imageToken == 'unknown-long-tok') {
              if (failFirstLoad) {
                failFirstLoad = false;
                throw StateError('模拟单图网络超时');
              }
              return longBytes;
            }
            return localFixture.bytesByToken[slot.page.imageToken]!;
          },
        ),
      ),
    );
    await _precacheFixtureImages(tester, <Uint8List>[
      ...localFixture.bytesByToken.values,
      longBytes,
    ]);

    // 1. 从第 2 页向第 1 页仅慢速回拖 35% 屏宽（360 * 0.35 = 126px + 20px slop = 146px < 50%！）并驻留松手 -> 对称回翻到第 1 页
    final backDrag = await tester.startGesture(const Offset(60, 240));
    for (var i = 0; i < 8; i++) {
      await backDrag.moveBy(const Offset(18.25, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 120));
    await backDrag.up();
    await tester.pumpAndSettle();
    expect(
      controller.currentSlotIndex,
      0,
      reason: '回翻仅拖过 35% (<50%) 即应对称落定至上一页，无需拖过 70%',
    );

    // 2. 跳到第 3 张（首次加载失败），验证单图重试恢复并自动识别未知尺寸 1:5 长图从图顶满宽渲染
    controller.jumpToSlot(2);
    await tester.pumpAndSettle();
    expect(find.text('重试此图'), findsOneWidget);

    await tester.tap(find.byKey(const Key('paged-image-retry-0-2')));
    // runAsync 让 ui.ImmutableBuffer / ImageDescriptor.encoded 完成真实原生尺寸解码
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(find.text('重试此图'), findsNothing);

    final topLongFrame = await _captureScene(tester);
    expect(
      topLongFrame.isCloseColor(180, 30, _longTopRed, tolerance: 20),
      isTrue,
      reason: '未知尺寸长图重试解码后应自动按真实宽高比从图顶满宽渲染，而非缩成居中小条',
    );
  });

  testWidgets('回归：跳至尚未解码出帧的占位页并触发双指捏合，不会误访问已销毁旧页控制器', (tester) async {
    _configureViewport(tester);
    final localFixture = (await tester.runAsync(_NightFerryFixture.create))!;
    final controller = PagedReaderController();
    final slowPageGate = Completer<Uint8List>();
    addTearDown(() {
      if (!slowPageGate.isCompleted) {
        slowPageGate.complete(Uint8List(0));
      }
    });

    await tester.pumpWidget(
      _wrapScene(
        PagedReaderView(
          chapters: <ChapterManifest>[localFixture.chapter1],
          direction: ReadingDirection.ltr,
          controller: controller,
          imageLoader: (slot, {forceRetry = false}) {
            if (slot.indexInChapter == 4) return slowPageGate.future;
            return Future<Uint8List>.value(
              localFixture.bytesByToken[slot.page.imageToken]!,
            );
          },
        ),
      ),
    );
    await _precacheFixtureImages(tester, localFixture.bytesByToken.values);

    // 先在第 1 页落帧绑定 _activeZoomBridge，再直接跳到离屏且尚在加载占位的第 5 页（旧第 1 页已被卸载销毁）
    controller.jumpToSlot(4);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 在占位态触发双指按下与捏合，不应命中已销毁的旧页 TransformationController
    final g1 = await tester.startGesture(const Offset(120, 240));
    final g2 = await tester.startGesture(const Offset(240, 240));
    await g1.moveBy(const Offset(-30, 0));
    await g2.moveBy(const Offset(30, 0));
    await tester.pump(const Duration(milliseconds: 16));
    await g1.up();
    await g2.up();
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(controller.currentSlotIndex, 4);
  });
}
