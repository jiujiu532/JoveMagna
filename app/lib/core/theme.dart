import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'motion_tokens.dart';

/// JoveComic 视觉令牌：暗幕画廊（Cinema Screening Gallery）深色 + 暖棉纸（Warm Cotton Paper）浅色 + 纯黑夜读（AMOLED）。
abstract final class JovePalette {
  // 浅色 · 暖棉纸系（告别刺眼纯白，沉稳浓墨配琥珀赤陶）
  static const lightBackground = Color(0xFFFAF7F0);
  static const lightReaderCanvas = Color(0xFFF2ECE0);
  static const lightSurface = Color(0xFFFDFBF7);
  static const lightContainerLow = Color(0xFFF8F4EC);
  static const lightContainer = Color(0xFFF2ECE0);
  static const lightContainerHigh = Color(0xFFE9E0D1);
  static const lightContainerHighest = Color(0xFFE0D5C3);
  static const lightPrimary = Color(0xFF864411);
  static const lightOnPrimary = Color(0xFFFDFBF7);
  static const lightSecondary = Color(0xFF5C4938);
  static const lightOnSecondary = Color(0xFFFDFBF7);
  static const lightTertiary = Color(0xFF1B6B46);
  static const lightOnTertiary = Color(0xFFFDFBF7);
  static const lightActive = Color(0xFF7A3D0E);
  static const lightPrimaryContainer = Color(0xFFF5E1CA);
  static const lightOnPrimaryContainer = Color(0xFF331702);
  static const lightInk = Color(0xFF221D17);
  static const lightMuted = Color(0xFF594F43);
  static const lightSubtle = Color(0xFF6B5F50);
  static const lightHairline = Color(0xFFDDD3C2);

  // 深色 · 暗幕画廊系（深曜石靛黑画布 + 暖象牙白字 + 放映机琥珀金点缀）
  static const darkBackground = Color(0xFF0B0E14);
  static const darkReaderCanvas = Color(0xFF050608);
  static const darkSurface = Color(0xFF111620);
  static const darkContainer = Color(0xFF171D2A);
  static const darkContainerHigh = Color(0xFF1E2636);
  static const darkContainerHighest = Color(0xFF263044);
  static const darkPrimary = Color(0xFFE5A93C);
  static const darkOnPrimary = Color(0xFF161004);
  static const darkSecondary = Color(0xFFD8C39E);
  static const darkOnSecondary = Color(0xFF221A0D);
  static const darkTertiary = Color(0xFF63D29D);
  static const darkOnTertiary = Color(0xFF052918);
  static const darkActive = Color(0xFFF2BA52);
  static const darkPrimaryContainer = Color(0xFF3A2A0E);
  static const darkOnPrimaryContainer = Color(0xFFFCE6B8);
  static const darkInk = Color(0xFFF4F0E6);
  static const darkMuted = Color(0xFFA8B0C2);
  static const darkSubtle = Color(0xFF8892A8);
  static const darkHairline = Color(0xFF242D3F);

  // AMOLED 画布留纯黑，滚动内容上方的底栏与浮层仍保留精确明度阶梯。
  static const amoledContainerLow = Color(0xFF060606);
  static const amoledContainer = Color(0xFF0C0C0C);
  static const amoledContainerHigh = Color(0xFF131313);
  static const amoledContainerHighest = Color(0xFF1B1B1B);

  // 状态语义色（满足浅/深/纯黑三态 >= 4.5:1 对比度）
  static const okLight = Color(0xFF1B6B46);
  static const okBgLight = Color(0xFFD6EFE2);
  static const okDark = Color(0xFF63D29D);
  static const okBgDark = Color(0xFF113524);
  static const warningLight = Color(0xFF7D4906);
  static const warningDark = Color(0xFFEEB64E);
  static const dangerLight = Color(0xFFB8322B);
  static const dangerDark = Color(0xFFFF8A80);
}

@immutable
class JoveColors extends ThemeExtension<JoveColors> {
  const JoveColors({
    required this.brightness,
    required this.background,
    required this.readerBackdrop,
    required this.surface,
    required this.raised,
    required this.containerHigh,
    required this.accent,
    required this.accentContainer,
    required this.onAccentContainer,
    required this.ink,
    required this.muted,
    required this.subtle,
    required this.hairline,
    required this.glassTint,
    required this.glassSpecular,
    required this.activeTrack,
    required this.inactiveTrack,
    required this.thumbFill,
    required this.warning,
    required this.danger,
    required this.ok,
    required this.okContainer,
    this.isAmoled = false,
    Color? onAccent,
    Color? surfaceContainerLowest,
    Color? surfaceContainerLow,
    Color? surfaceContainer,
    Color? surfaceContainerHighest,
    Color? secondary,
    Color? tertiary,
    Color? active,
  }) : onAccent =
           onAccent ??
           (brightness == Brightness.dark
               ? JovePalette.darkOnPrimary
               : JovePalette.lightOnPrimary),
       surfaceContainerLowest = surfaceContainerLowest ?? surface,
       surfaceContainerLow = surfaceContainerLow ?? surface,
       surfaceContainer = surfaceContainer ?? raised,
       surfaceContainerHighest = surfaceContainerHighest ?? containerHigh,
       secondary = secondary ?? accent,
       tertiary = tertiary ?? ok,
       active = active ?? activeTrack;

  final Brightness brightness;
  final bool isAmoled;
  final Color onAccent;
  final Color surfaceContainerLowest;
  final Color surfaceContainerLow;
  final Color surfaceContainer;
  Color get surfaceContainerHigh => containerHigh;
  final Color surfaceContainerHighest;

  // 未读标记、已下载标记与当前交互项，不与告警色混用。
  final Color secondary;
  final Color tertiary;
  final Color active;
  final Color background;
  final Color readerBackdrop;
  final Color surface;
  final Color raised;
  final Color containerHigh;
  final Color accent;
  final Color accentContainer;
  final Color onAccentContainer;
  final Color ink;
  final Color muted;
  final Color subtle;
  final Color hairline;
  final Color glassTint;
  final Color glassSpecular;
  final Color activeTrack;
  final Color inactiveTrack;
  final Color thumbFill;
  final Color warning;
  final Color danger;
  final Color ok;
  final Color okContainer;

  bool get isDark => brightness == Brightness.dark;

  static const light = JoveColors(
    brightness: Brightness.light,
    background: JovePalette.lightBackground,
    readerBackdrop: JovePalette.lightReaderCanvas,
    surface: JovePalette.lightSurface,
    surfaceContainerLowest: JovePalette.lightSurface,
    surfaceContainerLow: JovePalette.lightContainerLow,
    raised: JovePalette.lightContainer,
    containerHigh: JovePalette.lightContainerHigh,
    surfaceContainerHighest: JovePalette.lightContainerHighest,
    accent: JovePalette.lightPrimary,
    onAccent: JovePalette.lightOnPrimary,
    secondary: JovePalette.lightSecondary,
    tertiary: JovePalette.lightTertiary,
    active: JovePalette.lightActive,
    accentContainer: JovePalette.lightPrimaryContainer,
    onAccentContainer: JovePalette.lightOnPrimaryContainer,
    ink: JovePalette.lightInk,
    muted: JovePalette.lightMuted,
    subtle: JovePalette.lightSubtle,
    hairline: JovePalette.lightHairline,
    glassTint: Color(0xEBFAF7F0),
    glassSpecular: Color(0xB8FFFFFF),
    activeTrack: JovePalette.lightPrimary,
    inactiveTrack: Color(0x22221D17),
    thumbFill: JovePalette.lightSurface,
    warning: JovePalette.warningLight,
    danger: JovePalette.dangerLight,
    ok: JovePalette.okLight,
    okContainer: JovePalette.okBgLight,
  );

  static const dark = JoveColors(
    brightness: Brightness.dark,
    background: JovePalette.darkBackground,
    readerBackdrop: JovePalette.darkReaderCanvas,
    surface: JovePalette.darkSurface,
    surfaceContainerLowest: JovePalette.darkReaderCanvas,
    surfaceContainerLow: JovePalette.darkSurface,
    raised: JovePalette.darkContainer,
    containerHigh: JovePalette.darkContainerHigh,
    surfaceContainerHighest: JovePalette.darkContainerHighest,
    accent: JovePalette.darkPrimary,
    onAccent: JovePalette.darkOnPrimary,
    secondary: JovePalette.darkSecondary,
    tertiary: JovePalette.darkTertiary,
    active: JovePalette.darkActive,
    accentContainer: JovePalette.darkPrimaryContainer,
    onAccentContainer: JovePalette.darkOnPrimaryContainer,
    ink: JovePalette.darkInk,
    muted: JovePalette.darkMuted,
    subtle: JovePalette.darkSubtle,
    hairline: JovePalette.darkHairline,
    glassTint: Color(0xD8111620),
    glassSpecular: Color(0x33F4F0E6),
    activeTrack: JovePalette.darkPrimary,
    inactiveTrack: Color(0x2CF4F0E6),
    thumbFill: JovePalette.darkInk,
    warning: JovePalette.warningDark,
    danger: JovePalette.dangerDark,
    ok: JovePalette.okDark,
    okContainer: JovePalette.okBgDark,
  );

  static final amoled = dark.copyWith(
    isAmoled: true,
    background: Colors.black,
    readerBackdrop: Colors.black,
    surface: Colors.black,
    surfaceContainerLowest: Colors.black,
    surfaceContainerLow: JovePalette.amoledContainerLow,
    surfaceContainer: JovePalette.amoledContainer,
    raised: JovePalette.amoledContainerHigh,
    containerHigh: JovePalette.amoledContainerHigh,
    surfaceContainerHighest: JovePalette.amoledContainerHighest,
    accentContainer: const Color(0xFF2E210A),
    okContainer: const Color(0xFF0F2E1F),
    glassTint: JovePalette.amoledContainer,
    glassSpecular: const Color(0x28F4F0E6),
    ink: Colors.white,
    hairline: const Color(0xFF262626),
  );

  static JoveColors of(BuildContext context) {
    final ext = Theme.of(context).extension<JoveColors>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  TextStyle badgeStyle({Color? color}) => TextStyle(
    fontSize: 10.5,
    height: 1.2,
    fontWeight: FontWeight.w600,
    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    color: color ?? muted,
  );

  @override
  JoveColors copyWith({
    Brightness? brightness,
    bool? isAmoled,
    Color? onAccent,
    Color? surfaceContainerLowest,
    Color? surfaceContainerLow,
    Color? surfaceContainer,
    Color? surfaceContainerHighest,
    Color? secondary,
    Color? tertiary,
    Color? active,
    Color? background,
    Color? readerBackdrop,
    Color? surface,
    Color? raised,
    Color? containerHigh,
    Color? accent,
    Color? accentContainer,
    Color? onAccentContainer,
    Color? ink,
    Color? muted,
    Color? subtle,
    Color? hairline,
    Color? glassTint,
    Color? glassSpecular,
    Color? activeTrack,
    Color? inactiveTrack,
    Color? thumbFill,
    Color? warning,
    Color? danger,
    Color? ok,
    Color? okContainer,
  }) => JoveColors(
    brightness: brightness ?? this.brightness,
    isAmoled: isAmoled ?? this.isAmoled,
    onAccent: onAccent ?? this.onAccent,
    surfaceContainerLowest:
        surfaceContainerLowest ?? this.surfaceContainerLowest,
    surfaceContainerLow: surfaceContainerLow ?? this.surfaceContainerLow,
    surfaceContainer: surfaceContainer ?? this.surfaceContainer,
    surfaceContainerHighest:
        surfaceContainerHighest ?? this.surfaceContainerHighest,
    secondary: secondary ?? this.secondary,
    tertiary: tertiary ?? this.tertiary,
    active: active ?? this.active,
    background: background ?? this.background,
    readerBackdrop: readerBackdrop ?? this.readerBackdrop,
    surface: surface ?? this.surface,
    raised: raised ?? this.raised,
    containerHigh: containerHigh ?? this.containerHigh,
    accent: accent ?? this.accent,
    accentContainer: accentContainer ?? this.accentContainer,
    onAccentContainer: onAccentContainer ?? this.onAccentContainer,
    ink: ink ?? this.ink,
    muted: muted ?? this.muted,
    subtle: subtle ?? this.subtle,
    hairline: hairline ?? this.hairline,
    glassTint: glassTint ?? this.glassTint,
    glassSpecular: glassSpecular ?? this.glassSpecular,
    activeTrack: activeTrack ?? this.activeTrack,
    inactiveTrack: inactiveTrack ?? this.inactiveTrack,
    thumbFill: thumbFill ?? this.thumbFill,
    warning: warning ?? this.warning,
    danger: danger ?? this.danger,
    ok: ok ?? this.ok,
    okContainer: okContainer ?? this.okContainer,
  );

  @override
  JoveColors lerp(ThemeExtension<JoveColors>? other, double t) {
    if (other is! JoveColors) return this;
    return JoveColors(
      brightness: t < 0.5 ? brightness : other.brightness,
      isAmoled: t < 0.5 ? isAmoled : other.isAmoled,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      surfaceContainerLowest: Color.lerp(
        surfaceContainerLowest,
        other.surfaceContainerLowest,
        t,
      )!,
      surfaceContainerLow: Color.lerp(
        surfaceContainerLow,
        other.surfaceContainerLow,
        t,
      )!,
      surfaceContainer: Color.lerp(
        surfaceContainer,
        other.surfaceContainer,
        t,
      )!,
      surfaceContainerHighest: Color.lerp(
        surfaceContainerHighest,
        other.surfaceContainerHighest,
        t,
      )!,
      secondary: Color.lerp(secondary, other.secondary, t)!,
      tertiary: Color.lerp(tertiary, other.tertiary, t)!,
      active: Color.lerp(active, other.active, t)!,
      background: Color.lerp(background, other.background, t)!,
      readerBackdrop: Color.lerp(readerBackdrop, other.readerBackdrop, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      raised: Color.lerp(raised, other.raised, t)!,
      containerHigh: Color.lerp(containerHigh, other.containerHigh, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      accentContainer: Color.lerp(accentContainer, other.accentContainer, t)!,
      onAccentContainer: Color.lerp(
        onAccentContainer,
        other.onAccentContainer,
        t,
      )!,
      ink: Color.lerp(ink, other.ink, t)!,
      muted: Color.lerp(muted, other.muted, t)!,
      subtle: Color.lerp(subtle, other.subtle, t)!,
      hairline: Color.lerp(hairline, other.hairline, t)!,
      glassTint: Color.lerp(glassTint, other.glassTint, t)!,
      glassSpecular: Color.lerp(glassSpecular, other.glassSpecular, t)!,
      activeTrack: Color.lerp(activeTrack, other.activeTrack, t)!,
      inactiveTrack: Color.lerp(inactiveTrack, other.inactiveTrack, t)!,
      thumbFill: Color.lerp(thumbFill, other.thumbFill, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      ok: Color.lerp(ok, other.ok, t)!,
      okContainer: Color.lerp(okContainer, other.okContainer, t)!,
    );
  }
}

SystemUiOverlayStyle joveSystemUiStyle(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  return SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    statusBarBrightness: brightness,
    systemStatusBarContrastEnforced: false,
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarDividerColor: Colors.transparent,
    systemNavigationBarIconBrightness: dark
        ? Brightness.light
        : Brightness.dark,
    systemNavigationBarContrastEnforced: false,
  );
}

ThemeData buildJoveTheme({
  Brightness brightness = Brightness.light,
  bool amoled = false,
}) {
  final colors = switch (brightness) {
    Brightness.light => JoveColors.light,
    Brightness.dark => amoled ? JoveColors.amoled : JoveColors.dark,
  };
  final scheme = ColorScheme(
    brightness: brightness,
    primary: colors.accent,
    onPrimary: colors.onAccent,
    primaryContainer: colors.accentContainer,
    onPrimaryContainer: colors.onAccentContainer,
    secondary: colors.secondary,
    onSecondary: colors.isDark
        ? JovePalette.darkOnSecondary
        : JovePalette.lightOnSecondary,
    secondaryContainer: colors.accentContainer,
    onSecondaryContainer: colors.onAccentContainer,
    tertiary: colors.tertiary,
    onTertiary: colors.isDark
        ? JovePalette.darkOnTertiary
        : JovePalette.lightOnTertiary,
    tertiaryContainer: colors.okContainer,
    onTertiaryContainer: colors.isDark
        ? const Color(0xFFB7F4D3)
        : const Color(0xFF072717),
    error: colors.danger,
    onError: colors.isDark ? const Color(0xFF4E0E0A) : JovePalette.lightSurface,
    surface: colors.surface,
    surfaceContainerLowest: colors.surfaceContainerLowest,
    surfaceContainerLow: colors.surfaceContainerLow,
    surfaceContainer: colors.surfaceContainer,
    surfaceContainerHigh: colors.surfaceContainerHigh,
    surfaceContainerHighest: colors.surfaceContainerHighest,
    surfaceTint: Colors.transparent,
    onSurface: colors.ink,
    onSurfaceVariant: colors.muted,
    outline: colors.hairline,
    outlineVariant: colors.hairline,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: colors.background,
    appBarTheme: AppBarThemeData(
      backgroundColor: colors.background,
      foregroundColor: colors.ink,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        fontSize: 18.5,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.3,
        color: colors.ink,
      ),
      systemOverlayStyle: joveSystemUiStyle(brightness),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: colors.surfaceContainer,
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: colors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: colors.hairline, width: 0.9),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: colors.accent,
        foregroundColor: colors.onAccent,
        elevation: 0,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        textStyle: const TextStyle(
          fontSize: 13.5,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.1,
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: colors.ink,
        side: BorderSide(color: colors.hairline, width: 1),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        textStyle: const TextStyle(
          fontSize: 13.5,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.1,
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: colors.accent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: colors.surfaceContainerLow,
      selectedColor: colors.accentContainer,
      disabledColor: colors.surfaceContainerLow.withValues(alpha: 0.5),
      side: BorderSide(color: colors.hairline, width: 0.85),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      labelStyle: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w500,
        color: colors.ink,
      ),
      secondaryLabelStyle: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        color: colors.onAccentContainer,
      ),
      checkmarkColor: colors.onAccentContainer,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return colors.onAccent;
        return colors.muted;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return colors.accent;
        return colors.surfaceContainerHighest;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return Colors.transparent;
        return colors.subtle.withValues(alpha: 0.65);
      }),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: colors.isAmoled
          ? colors.surfaceContainerHigh
          : colors.surface,
      surfaceTintColor: Colors.transparent,
      modalBackgroundColor: colors.isAmoled
          ? colors.surfaceContainerHigh
          : colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: colors.isAmoled
          ? colors.surfaceContainerHigh
          : colors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.hairline, width: 0.9),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: colors.isDark
          ? colors.containerHigh
          : const Color(0xFF28221B),
      contentTextStyle: TextStyle(
        color: colors.isDark ? colors.ink : JovePalette.lightSurface,
        fontSize: 13.5,
        fontWeight: FontWeight.w500,
      ),
      actionTextColor: colors.isDark ? colors.accent : JovePalette.darkPrimary,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      filled: true,
      fillColor: colors.surfaceContainerLow,
      hintStyle: TextStyle(color: colors.subtle, fontSize: 13.5),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colors.hairline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colors.hairline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colors.accent, width: 1.4),
      ),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: colors.active,
      linearTrackColor: colors.inactiveTrack,
    ),
    dividerTheme: DividerThemeData(
      color: colors.hairline,
      thickness: 0.8,
      space: 1,
    ),
    dividerColor: colors.hairline,
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    extensions: <ThemeExtension<dynamic>>[colors],
  );
}

/// 单次高度声明的画廊卡片容器（1px 细边 + 单层色调，杜绝嵌套大灰框）。
class JoveSurfaceCard extends StatelessWidget {
  const JoveSurfaceCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.radius = 14.0,
    this.color,
    this.borderColor,
    this.borderWidth = 0.9,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final Color? color;
  final Color? borderColor;
  final double borderWidth;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final bg =
        color ??
        (colors.isAmoled ? colors.surfaceContainerLow : colors.surface);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: borderColor ?? colors.hairline,
          width: borderWidth,
        ),
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

/// 统一画廊筛选胶囊（摒弃粗硬线框，选中态为琥珀柔光底 + 高对比字）。
class JoveFilterPill extends StatelessWidget {
  const JoveFilterPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.countText = '',
    this.leading,
    this.compact = false,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final String countText;
  final IconData? leading;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final enabled = onTap != null;
    final fg = !enabled
        ? colors.subtle.withValues(alpha: 0.58)
        : (selected ? colors.onAccentContainer : colors.muted);
    final bg = !enabled
        ? colors.surfaceContainerLow.withValues(alpha: 0.55)
        : (selected ? colors.accentContainer : colors.surfaceContainerLow);
    final border = !enabled
        ? colors.hairline.withValues(alpha: 0.55)
        : (selected
              ? colors.accent.withValues(alpha: colors.isDark ? 0.52 : 0.36)
              : colors.hairline);
    return Semantics(
      button: true,
      selected: selected,
      enabled: enabled,
      excludeSemantics: true,
      label: countText.isEmpty ? label : '$label $countText',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          splashFactory: NoSplash.splashFactory,
          highlightColor: Colors.transparent,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compact ? 32 : 36),
            child: AnimatedContainer(
              duration: JoveMotion.duration(
                context,
                const Duration(milliseconds: 160),
              ),
              curve: Curves.easeOutCubic,
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 11 : 13,
                vertical: compact ? 5 : 7,
              ),
              decoration: ShapeDecoration(
                color: bg,
                shape: StadiumBorder(
                  side: BorderSide(color: border, width: 0.9),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (leading != null) ...[
                    Icon(leading, size: 14.5, color: fg),
                    const SizedBox(width: 5),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: compact ? 12 : 12.5,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: fg,
                        height: 1.15,
                      ),
                    ),
                  ),
                  if (countText.isNotEmpty) ...[
                    const SizedBox(width: 5),
                    Text(
                      countText,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        color: !enabled
                            ? colors.subtle.withValues(alpha: 0.52)
                            : (selected ? colors.accent : colors.subtle),
                        height: 1.1,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
