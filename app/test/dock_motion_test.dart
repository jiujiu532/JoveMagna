import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:jovecomic_app/ui/dock_icons.dart';
import 'package:jovecomic_app/ui/glass_surface.dart';
import 'package:material_ui/material_ui.dart';

const _names = ['shelf', 'discover', 'downloads', 'profile'];
const _labels = ['书架', '发现', '下载', '我的'];
Finder _tab(int i) => find.byKey(Key('nav-tab-${_names[i]}'));
final _lens = find.byKey(const Key('dock-lens'));
final _glass = find.byKey(const Key('app-glass-dock'));

Future<List<int>> _mount(
  WidgetTester tester, {
  Size size = const Size(375, 560),
  double scale = 1,
  int count = 3,
  bool reduced = false,
  bool contrast = false,
  bool rtl = false,
  Brightness brightness = Brightness.light,
  ValueNotifier<int>? external,
}) async {
  final commits = <int>[];
  final selected = external ?? ValueNotifier(0);
  if (external == null) addTearDown(selected.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildJoveTheme(brightness: brightness),
      home: Center(
        child: SizedBox.fromSize(
          size: size,
          child: MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(scale),
              padding: const EdgeInsets.only(bottom: 22),
              disableAnimations: reduced,
              highContrast: contrast,
            ),
            child: Directionality(
              textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ValueListenableBuilder<int>(
                  valueListenable: selected,
                  builder: (context, value, _) => JoveGlassNavDock(
                    selectedIndex: value,
                    onSelected: (index) {
                      commits.add(index);
                      selected.value = index;
                    },
                    items: [
                      for (var i = 0; i < _names.length; i++)
                        JoveNavDockItem(
                          keyName: _names[i],
                          label: _labels[i],
                          icon: Icons.circle_outlined,
                          activeIcon: Icons.circle,
                          badgeCount: i == 2 ? count : 0,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return commits;
}

JoveDockIcon _icon(WidgetTester tester, int index) =>
    tester.widget<JoveDockIcon>(
      find.descendant(of: _tab(index), matching: find.byType(JoveDockIcon)),
    );

double _scaleX(WidgetTester tester, String key) =>
    tester.widget<Transform>(find.byKey(Key(key))).transform.entry(0, 0);

void _expectAt(WidgetTester tester, int index) {
  expect(
    tester.getCenter(_lens).dx,
    closeTo(tester.getCenter(_tab(index)).dx, 0.01),
  );
  expect(
    tester.getSemantics(_tab(index)).flagsCollection.isSelected,
    ui.Tristate.isTrue,
  );
}

// 比较真实绘制指令的几何参数，不把时钟在走当作图标已经移动。
List<Object> _geometry(WidgetTester tester, int index) {
  final paint = tester.widget<CustomPaint>(
    find.byKey(ValueKey('dock-icon-${_names[index]}')),
  );
  final canvas = TestRecordingCanvas();
  paint.painter!.paint(canvas, paint.size);
  return [
    for (final record in canvas.invocations)
      for (final arg in record.invocation.positionalArguments)
        if (arg is Offset || arg is double) arg as Object,
  ];
}

void main() {
  testWidgets('边缘实际模糊背后的条纹，向正文连续退回清晰图像', (tester) async {
    const scene = Key('edge-scene');
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: RepaintBoundary(
            key: scene,
            child: SizedBox.square(
              dimension: 100,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Row(
                    children: [
                      for (var i = 0; i < 20; i++)
                        Expanded(
                          child: ColoredBox(
                            color: i.isEven ? Colors.white : Colors.black,
                            child: const SizedBox.expand(),
                          ),
                        ),
                    ],
                  ),
                  const JoveEdgeFeather(height: 100, fromBottom: true),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(scene),
    );
    final bytes = await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        return await image.toByteData();
      } finally {
        image.dispose();
      }
    });
    int difference(int y) =>
        (bytes!.getUint8((y * 100 + 42) * 4) -
                bytes.getUint8((y * 100 + 47) * 4))
            .abs();
    expect(difference(1), greaterThan(240));
    expect(difference(50), inInclusiveRange(50, 180));
    expect(difference(98), lessThan(25));
  });

  testWidgets('按下先浮起，点击只确认一次；四个自绘图标在 640ms 后回到静态', (tester) async {
    final commits = await _mount(tester);
    expect(_glass, findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    for (final i in [1, 2, 3, 0]) {
      final rest = _geometry(tester, i);
      final start = tester.getCenter(_glass);
      final gesture = await tester.startGesture(tester.getCenter(_tab(i)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(tester.getCenter(_glass).dy, lessThan(start.dy));
      expect(_scaleX(tester, 'dock-body-transform'), greaterThan(1));
      expect(commits, isNot(contains(i)));
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 160));
      expect(_icon(tester, i).pulse.value, closeTo(0.25, 0.01));
      expect(_geometry(tester, i), isNot(equals(rest)));
      await tester.pump(const Duration(milliseconds: 480));
      expect(_icon(tester, i).pulse.value, 1);
      expect(_geometry(tester, i), equals(rest));
      await tester.pumpAndSettle();
      _expectAt(tester, i);
    }
    expect(commits, [1, 2, 3, 0]);
  });

  testWidgets('滑过只预览、邻近色连续；速度拉伸停指消退，释放才切到目标', (tester) async {
    final commits = await _mount(tester);
    final shelf = tester.getCenter(_tab(0));
    final discover = tester.getCenter(_tab(1));
    final downloads = tester.getCenter(_tab(2));
    final activeColor = _icon(tester, 0).color;
    final inactiveColor = _icon(tester, 1).color;
    final gesture = await tester.startGesture(shelf);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    final pressed = _scaleX(tester, 'dock-lens-transform');
    await gesture.moveTo(
      Offset.lerp(discover, downloads, 0.5)!,
      timeStamp: const Duration(milliseconds: 60),
    );
    await tester.pump();
    expect(_scaleX(tester, 'dock-lens-transform'), greaterThan(pressed));
    expect(_icon(tester, 1).color, _icon(tester, 2).color);
    expect(_icon(tester, 1).color, isNot(anyOf(activeColor, inactiveColor)));
    expect(
      tester.getSemantics(_tab(0)).flagsCollection.isSelected,
      ui.Tristate.isTrue,
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(_scaleX(tester, 'dock-lens-transform'), closeTo(pressed, 0.001));
    await gesture.moveTo(
      downloads,
      timeStamp: const Duration(milliseconds: 400),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(_lens).dx,
      closeTo(tester.getCenter(_tab(2)).dx, 0.1),
    );
    expect(commits, isEmpty);
    await gesture.up(timeStamp: const Duration(milliseconds: 600));
    expect(commits, [2]);
    await tester.pumpAndSettle();
    _expectAt(tester, 2);
  });

  testWidgets('快速释放预测邻栏，停留后在同一位置释放则就近落位', (tester) async {
    final commits = await _mount(tester);
    final start = tester.getCenter(_tab(0));
    final end = Offset.lerp(
      tester.getCenter(_tab(1)),
      tester.getCenter(_tab(2)),
      0.4,
    )!;
    for (final delay in [105, 250]) {
      final gesture = await tester.startGesture(start);
      await gesture.moveTo(end, timeStamp: const Duration(milliseconds: 100));
      await gesture.up(timeStamp: Duration(milliseconds: delay));
      await tester.pumpAndSettle();
      _expectAt(tester, delay == 105 ? 2 : 1);
    }
    expect(commits, [2, 1]);
  });

  testWidgets('拖出再移回、系统取消、第二指和拖回原栏都不提交', (tester) async {
    final commits = await _mount(tester);
    final start = tester.getCenter(_tab(0));
    final target = tester.getCenter(_tab(2));
    for (final interruption in ['out', 'cancel', 'second', 'return']) {
      final gesture = await tester.startGesture(start);
      await gesture.moveTo(target);
      await tester.pump();
      switch (interruption) {
        case 'out':
          await gesture.moveBy(const Offset(0, -80));
          await gesture.moveTo(target);
          await gesture.up();
        case 'cancel':
          await gesture.cancel();
        case 'second':
          final second = await tester.startGesture(start);
          await gesture.up();
          await second.up();
        case 'return':
          await gesture.moveTo(start);
          await gesture.up();
      }
      await tester.pumpAndSettle();
      expect(commits, isEmpty, reason: interruption);
      _expectAt(tester, 0);
      expect(_scaleX(tester, 'dock-body-transform'), 1);
    }
    await tester.tap(_tab(3));
    await tester.pumpAndSettle();
    expect(commits, [3]);
  });

  testWidgets('外部切页打断旧手势；连续点按以后一次为准', (tester) async {
    final page = ValueNotifier(0);
    addTearDown(page.dispose);
    final commits = await _mount(tester, external: page);
    final finger = await tester.startGesture(tester.getCenter(_tab(0)));
    await finger.moveTo(tester.getCenter(_tab(1)));
    page.value = 3;
    await tester.pump();
    await finger.up();
    await tester.pumpAndSettle();
    expect(commits, isEmpty);
    _expectAt(tester, 3);
    await tester.tap(_tab(2));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(_tab(0));
    await tester.pumpAndSettle();
    expect(commits, [2, 0]);
    _expectAt(tester, 0);
  });

  testWidgets('减弱动效保留滑选反馈，不弹跳、拉伸或播放图标', (tester) async {
    final commits = await _mount(tester, reduced: true, rtl: true);
    final start = tester.getCenter(_glass);
    final finger = await tester.startGesture(tester.getCenter(_tab(0)));
    await finger.moveTo(tester.getCenter(_tab(2)));
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.getCenter(_glass), start);
    expect(_scaleX(tester, 'dock-body-transform'), 1);
    expect(_scaleX(tester, 'dock-lens-transform'), 1);
    expect(tester.getCenter(_lens), tester.getCenter(_tab(2)));
    expect(commits, isEmpty);
    await finger.up();
    await tester.pump();
    expect(commits, [2]);
    _expectAt(tester, 2);
    expect(_icon(tester, 2).pulse.value, 1);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('窄屏双倍字号和暗色高对比：保留安全区、下载数语义和四个点击目标', (tester) async {
    final commits = await _mount(
      tester,
      size: const Size(240, 500),
      scale: 2,
      count: 138,
      brightness: Brightness.dark,
      contrast: true,
    );
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 4; i++) {
      expect(tester.getSize(_tab(i)).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(_tab(i)).height, greaterThanOrEqualTo(48));
      expect(tester.getSemantics(_tab(i)).label, _labels[i]);
    }
    expect(tester.getSemantics(_tab(2)).value, contains('138'));
    expect(find.text('99+'), findsOneWidget);
    expect(
      tester.getTopRight(find.byKey(const ValueKey('dock-icon-downloads'))).dx,
      lessThanOrEqualTo(tester.getTopLeft(find.text('99+')).dx),
    );
    expect(tester.getBottomLeft(_glass).dy, lessThanOrEqualTo(550 - 22));
    expect(find.byType(BackdropFilter), findsNothing);
    tester.semantics.tap(find.semantics.byLabel('下载'));
    await tester.pumpAndSettle();
    _expectAt(tester, 2);
    expect(commits, [2]);
  });

  testWidgets('横屏限制底栏宽度，键盘可操作，边缘只做一次 dstIn 模糊', (tester) async {
    final commits = await _mount(tester, size: const Size(760, 340));
    expect(tester.getSize(_glass).width, 364);
    final edge = find.byType(JoveEdgeFeather);
    expect(
      find.descendant(of: edge, matching: find.byType(BackdropFilter)),
      findsOneWidget,
    );
    final mask = tester.widget<CustomPaint>(
      find.descendant(of: edge, matching: find.byType(CustomPaint)),
    );
    final canvas = TestRecordingCanvas();
    mask.painter!.paint(canvas, tester.getSize(edge));
    final paint =
        canvas.invocations.last.invocation.positionalArguments.last as Paint;
    expect(paint.blendMode, BlendMode.dstIn);
    expect(
      find.descendant(of: _glass, matching: find.byType(Opacity)),
      findsNothing,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(commits, [1]);
    _expectAt(tester, 1);
  });

  testWidgets('小控件无独立模糊，弹层封顶 12；jelly 按下为 0.985，取消立即恢复', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Column(
            children: [
              JoveSpringTap(
                onTap: () => taps++,
                pressedScale: 0.92,
                child: const SizedBox(width: 90, height: 60),
              ),
              JoveGlassIconButton(
                icon: Icons.add,
                label: '添加',
                onPressed: () => taps++,
              ),
              const JoveGlassSurface(
                blurSigma: 19,
                child: SizedBox(width: 240, height: 44),
              ),
              const JoveGlassSurface(
                blurSigma: 24,
                child: SizedBox(width: 240, height: 120),
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsOneWidget);
    final filter = tester.widget<BackdropFilter>(find.byType(BackdropFilter));
    expect(filter.filter, ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12));
    final card = find.byType(JoveSpringTap);
    final scale = tester
        .widget<ScaleTransition>(
          find.descendant(of: card, matching: find.byType(ScaleTransition)),
        )
        .scale;
    final press = await tester.startGesture(tester.getCenter(card));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(scale.value, closeTo(0.985, 0.0001));
    await press.cancel();
    await tester.pump();
    expect(scale.value, 1);
    expect(taps, 0);
    await tester.tap(find.byType(JoveGlassIconButton));
    await tester.pumpAndSettle();
    expect(taps, 1);
  });
}
