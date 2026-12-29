import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:jovecomic_app/core/motion_tokens.dart';
import 'package:jovecomic_app/core/theme.dart';
import 'package:material_ui/material_ui.dart';

double _contrast(Color a, Color b) {
  final x = a.computeLuminance();
  final y = b.computeLuminance();
  return (math.max(x, y) + .05) / (math.min(x, y) + .05);
}

void main() {
  for (final (name, colors) in [
    ('浅色', JoveColors.light),
    ('深炭', JoveColors.dark),
    ('AMOLED', JoveColors.amoled),
  ]) {
    test('$name：五阶表面、语义前景与系统栏保持一致', () {
      final theme = buildJoveTheme(
        brightness: colors.brightness,
        amoled: colors.isAmoled,
      );
      final scheme = theme.colorScheme;
      expect(theme.extension<JoveColors>(), same(colors));
      final steps = [
        scheme.surfaceContainerLowest,
        scheme.surfaceContainerLow,
        scheme.surfaceContainer,
        scheme.surfaceContainerHigh,
        scheme.surfaceContainerHighest,
      ];
      expect(steps, [
        colors.surfaceContainerLowest,
        colors.surfaceContainerLow,
        colors.surfaceContainer,
        colors.containerHigh,
        colors.surfaceContainerHighest,
      ]);
      final tones = steps.map((c) => c.computeLuminance());
      final ascending = colors.isDark ? tones : tones.toList().reversed;
      expect(ascending.toSet(), hasLength(5));
      expect(ascending, orderedEquals(ascending.toList()..sort()));
      expect(scheme.secondary, colors.secondary);
      expect(scheme.tertiary, colors.tertiary);
      expect(theme.progressIndicatorTheme.color, colors.active);
      for (final (fg, bg) in [
        (scheme.onPrimary, scheme.primary),
        (scheme.onPrimaryContainer, scheme.primaryContainer),
        (scheme.onSecondary, scheme.secondary),
        (scheme.onTertiary, scheme.tertiary),
        (scheme.onSecondaryContainer, scheme.secondaryContainer),
        (scheme.onTertiaryContainer, scheme.tertiaryContainer),
        (colors.ink, colors.background),
        (colors.ink, steps.last),
        (colors.accent, steps.last),
        (colors.active, steps.last),
        (colors.muted, steps.last),
        (colors.subtle, colors.surfaceContainer),
        (colors.warning, colors.surfaceContainer),
      ]) {
        expect(_contrast(fg, bg), greaterThanOrEqualTo(4.5));
      }
      final bars = theme.appBarTheme.systemOverlayStyle!;
      final icons = colors.isDark ? Brightness.light : Brightness.dark;
      expect(bars.statusBarColor, Colors.transparent);
      expect(bars.statusBarBrightness, colors.brightness);
      expect(bars.statusBarIconBrightness, icons);
      expect(bars.systemNavigationBarColor, Colors.transparent);
      expect(bars.systemNavigationBarIconBrightness, icons);
    });
  }

  test('AMOLED 只覆盖深色表面，主题插值同步更新扩展色', () {
    expect(
      buildJoveTheme(amoled: true).extension<JoveColors>(),
      JoveColors.light,
    );
    final black = JoveColors.amoled;
    expect(black.surface, Colors.black);
    expect(black.readerBackdrop, Colors.black);
    expect(black.glassTint, const Color(0xFF0C0C0C));
    expect(black.raised, const Color(0xFF131313));
    expect(black.surfaceContainerHigh, black.raised);
    final start = JoveColors.light.copyWith(active: Colors.black);
    final mid = start.lerp(black, .5);
    expect(mid.active, Color.lerp(start.active, black.active, .5));
    expect(
      mid.surfaceContainer,
      Color.lerp(start.surfaceContainer, black.surfaceContainer, .5),
    );
  });

  testWidgets('深炭切入 AMOLED 再退出：实际画布与底栏分别恢复', (tester) async {
    const scene = Key('theme-scene');
    Future<(int, int)> frame(bool amoled) async {
      await tester.pumpWidget(
        MaterialApp(
          themeMode: ThemeMode.dark,
          darkTheme: buildJoveTheme(
            brightness: Brightness.dark,
            amoled: amoled,
          ),
          home: RepaintBoundary(
            key: scene,
            child: Scaffold(
              bottomNavigationBar: NavigationBar(
                destinations: const [
                  NavigationDestination(icon: Icon(Icons.book), label: '书架'),
                  NavigationDestination(icon: Icon(Icons.search), label: '发现'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(scene),
      );
      // 避开图标和指示器，取最终合成的 RGBA 像素，防止抬升染色覆盖黑底。
      return (await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          int pixel(int y) => bytes.getUint32((y * image.width + 8) * 4);
          return (pixel(8), pixel(image.height - 8));
        } finally {
          image.dispose();
        }
      }))!;
    }

    final charcoal = await frame(false);
    expect(charcoal, (0x0B0E14FF, 0x171D2AFF));
    expect(await frame(true), (0x000000FF, 0x0C0C0CFF));
    expect(await frame(false), charcoal);
  });

  testWidgets('交互动效遵循系统降动效，时序与弹簧参数不漂移', (tester) async {
    expect(JoveMotion.contact, const Duration(milliseconds: 120));
    expect(JoveMotion.enter, const Duration(milliseconds: 420));
    expect(JoveMotion.exit, const Duration(milliseconds: 320));
    expect(JoveMotion.settle, const Cubic(.2, 1.08, .34, 1));
    expect(JoveMotion.spring.mass, .64);
    expect(JoveMotion.spring.stiffness, 270);
    expect(JoveMotion.spring.damping, 19);
    for (final disabled in [false, true]) {
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(disableAnimations: disabled),
          child: const SizedBox(),
        ),
      );
      final context = tester.element(find.byType(SizedBox));
      expect(JoveMotion.reduceMotionOf(context), disabled);
      expect(
        JoveMotion.duration(context, JoveMotion.enter),
        disabled ? Duration.zero : JoveMotion.enter,
      );
    }
  });
}
