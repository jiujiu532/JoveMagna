import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/gestures.dart' show kPrimaryButton, kTouchSlop;
import 'package:flutter/physics.dart' show SpringSimulation;
import 'package:material_ui/material_ui.dart';

import '../core/haptics.dart';
import '../core/motion_tokens.dart';
import '../core/theme.dart';
import 'dock_icons.dart';

part 'dock_motion.dart';

/// 封面和按钮共享轻按反馈；点击与长按仍交给 Flutter 手势竞技场。
class JoveSpringTap extends StatelessWidget {
  const JoveSpringTap({
    super.key,
    required this.child,
    required this.onTap,
    this.onLongPress,
    this.pressedScale = 0.985,
    this.haptic,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;
  final JoveHapticCue? haptic;

  @override
  Widget build(BuildContext context) => _JellyPress(
    enabled: onTap != null || onLongPress != null,
    pressedScale: pressedScale,
    builder: (cancel) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapCancel: onTap == null ? null : cancel,
      onTap: onTap == null
          ? null
          : () {
              if (haptic != null) JoveHaptics.play(context, haptic!);
              onTap!();
            },
      onLongPress: onLongPress,
      child: child,
    ),
  );
}

/// 光学液态玻璃表面（外投影 + 菲涅尔左上高光边 + 柔和通透模糊），克制地用于悬浮导航与阅读浮层。
class JoveGlassSurface extends StatelessWidget {
  const JoveGlassSurface({
    super.key,
    required this.child,
    this.radius = 24.0,
    this.padding = EdgeInsets.zero,
    this.blurSigma = 12.0,
    this.tintOverride,
    this.shadowStrength = 1.0,
    this.specularStrength = 1.0,
  });

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  final double blurSigma;
  final Color? tintOverride;
  final double shadowStrength;
  final double specularStrength;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final tint = highContrast
        ? colors.surface
        : (tintOverride ?? colors.glassTint);
    final sigma = highContrast ? 0.0 : blurSigma.clamp(0.0, 12.0);
    final content = CustomPaint(
      foregroundPainter: _GlassMeniscusPainter(
        radius: radius,
        specularColor: highContrast ? colors.ink : colors.glassSpecular,
        subtleBorderColor: highContrast
            ? colors.ink
            : colors.ink.withValues(alpha: colors.isDark ? 0.08 : 0.06),
        strength: highContrast ? 1 : specularStrength,
      ),
      child: ColoredBox(
        color: tint,
        child: Padding(padding: padding, child: child),
      ),
    );

    return CustomPaint(
      painter: shadowStrength > 0
          ? _OuterGlassShadowPainter(
              radius: radius,
              alpha: (colors.isDark ? 0.34 : 0.10) * shadowStrength,
            )
          : null,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            // 先由内容定尺寸。小按钮、提示条、滑轨不为自身创建背景滤镜层。
            if (sigma > 0)
              Positioned.fill(
                child: LayoutBuilder(
                  builder: (context, bounds) {
                    if (bounds.maxHeight < 52 || bounds.maxWidth < 112) {
                      return const SizedBox.shrink();
                    }
                    return BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
                      child: const SizedBox.expand(),
                    );
                  },
                ),
              ),
            content,
          ],
        ),
      ),
    );
  }
}

class JoveGlassIconButton extends StatelessWidget {
  const JoveGlassIconButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.buttonKey,
    this.size = 40.0,
    this.minHitSize = 48.0,
    this.iconSize = 19.0,
    this.minimal = false,
    this.active = false,
    this.haptic = JoveHapticCue.action,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final Key? buttonKey;
  final double size;
  final double minHitSize;
  final double iconSize;
  final bool minimal;
  final bool active;
  final JoveHapticCue? haptic;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final enabled = onPressed != null;
    final fg = !enabled
        ? colors.subtle
        : (active ? colors.onAccentContainer : colors.ink);
    return Semantics(
      button: true,
      enabled: enabled,
      selected: active,
      label: label,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: Material(
          type: MaterialType.transparency,
          child: _JellyPress(
            enabled: enabled,
            builder: (cancel) => InkWell(
              key: buttonKey,
              customBorder: const CircleBorder(),
              onTapCancel: cancel,
              onTap: !enabled
                  ? null
                  : () {
                      if (haptic != null) JoveHaptics.play(context, haptic!);
                      onPressed!();
                    },
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.transparent,
              child: SizedBox.square(
                dimension: math.max(minHitSize, size),
                child: Center(
                  child: minimal && !active
                      ? SizedBox.square(
                          dimension: size,
                          child: Icon(icon, size: iconSize, color: fg),
                        )
                      : JoveGlassSurface(
                          radius: size / 2,
                          blurSigma: 0,
                          shadowStrength: 0,
                          specularStrength: active ? 0.85 : 0.45,
                          tintOverride: active
                              ? colors.accentContainer
                              : colors.surfaceContainerLow.withValues(
                                  alpha: colors.isDark ? 0.72 : 0.85,
                                ),
                          child: SizedBox.square(
                            dimension: size,
                            child: Icon(icon, size: iconSize, color: fg),
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class JoveEdgeFeather extends StatelessWidget {
  const JoveEdgeFeather({
    super.key,
    required this.height,
    this.fromBottom = false,
  });

  final double height;
  final bool fromBottom;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final wash = colors.background.withValues(alpha: highContrast ? 1 : 0.34);
    // 一次取样，沿边缘用八个透明度控制点软化；不按条带反复模糊。
    final mask = LinearGradient(
      begin: fromBottom ? Alignment.bottomCenter : Alignment.topCenter,
      end: fromBottom ? Alignment.topCenter : Alignment.bottomCenter,
      stops: const [0, 0.14, 0.29, 0.43, 0.58, 0.74, 0.89, 1],
      colors: const [
        Color(0xff000000),
        Color(0xf9000000),
        Color(0xe3000000),
        Color(0xbb000000),
        Color(0x80000000),
        Color(0x41000000),
        Color(0x0d000000),
        Color(0x00000000),
      ],
    );
    return IgnorePointer(
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: ClipRect(
          child: highContrast
              ? ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: mask.createShader,
                  child: ColoredBox(color: wash),
                )
              : BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                  child: CustomPaint(painter: _FeatherMask(mask, wash)),
                ),
        ),
      ),
    );
  }
}

/// 直接写入 BackdropFilter 的离屏层；外包 ShaderMask 会使取样只读到空层。
class _FeatherMask extends CustomPainter {
  const _FeatherMask(this.mask, this.wash);

  final LinearGradient mask;
  final Color wash;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..color = wash);
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = mask.createShader(bounds)
        ..blendMode = BlendMode.dstIn,
    );
  }

  @override
  bool shouldRepaint(_FeatherMask oldDelegate) =>
      wash != oldDelegate.wash || mask != oldDelegate.mask;
}

/// 简洁中文分区标题（无无意义英文编码，干净克制）。
class JoveSectionHeader extends StatelessWidget {
  const JoveSectionHeader({
    super.key,
    required this.title,
    this.subtitle = '',
    this.trailing,
  });

  final String title;
  final String subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: colors.ink,
                ),
              ),
              if (subtitle.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(fontSize: 12, color: colors.muted),
                ),
              ],
            ],
          ),
        ),
        ?trailing,
      ],
    );
  }
}

@immutable
class JoveNavDockItem {
  const JoveNavDockItem({
    required this.keyName,
    required this.icon,
    required this.activeIcon,
    required this.label,
    this.badgeCount = 0,
  });

  final String keyName;
  final IconData icon;
  final IconData activeIcon;
  final String label;
  final int badgeCount;
}

/// 预览只存在于底栏内部，页面和读屏选中态只认外部确认的 selectedIndex。
class JoveGlassNavDock extends StatelessWidget {
  const JoveGlassNavDock({
    super.key,
    required this.selectedIndex,
    required this.items,
    required this.onSelected,
  });

  final int selectedIndex;
  final List<JoveNavDockItem> items;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final labelHeight = MediaQuery.textScalerOf(context).scale(11.5) * 1.15;
    final height = math.max(60.0, 44 + labelHeight);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: JoveEdgeFeather(
            height: bottomInset + height + 28,
            fromBottom: true,
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: LayoutBuilder(
              builder: (context, bounds) {
                // 窄屏先让出两侧留白，不缩小四个触摸区。
                final gap = ((bounds.maxWidth - items.length * 48 - 12) / 2)
                    .clamp(0.0, 18.0);
                final width = math.min(364.0, bounds.maxWidth - gap * 2);
                return Align(
                  heightFactor: 1,
                  alignment: Alignment.bottomCenter,
                  child: _DockTrack(dock: this, size: Size(width, height)),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// 底板和指示器共用一个取样层。速度改变高光的长短和重心，不改变布局与命中区。
class _DockLens extends StatelessWidget {
  const _DockLens({required this.pressure, required this.stretch});

  final double pressure;
  final double stretch;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final contrast = MediaQuery.highContrastOf(context);
    final rimColor = contrast
        ? colors.ink
        : colors.accent.withValues(alpha: colors.isDark ? 0.42 : 0.28);
    final baseTint = colors.isDark
        ? colors.accent.withValues(alpha: 0.16)
        : colors.accentContainer.withValues(alpha: 0.86);
    final topTint = colors.isDark
        ? colors.accent.withValues(alpha: 0.24)
        : Color.lerp(colors.accentContainer, colors.surface, 0.32)!;
    return Transform.scale(
      key: const Key('dock-lens-transform'),
      scaleX: 1 + pressure * 0.035 + stretch.abs() * 0.22,
      scaleY: 1 + pressure * 0.04 - stretch.abs() * 0.08,
      child: DecoratedBox(
        key: const Key('dock-lens'),
        decoration: ShapeDecoration(
          shape: StadiumBorder(
            side: BorderSide(color: rimColor, width: contrast ? 1.5 : 0.85),
          ),
          color: contrast ? colors.accentContainer : null,
          gradient: contrast
              ? null
              : LinearGradient(
                  begin: Alignment(-0.65 + stretch, -1),
                  end: Alignment(0.65 + stretch, 1),
                  colors: [
                    topTint,
                    baseTint,
                    Color.lerp(
                      baseTint,
                      colors.accent.withValues(alpha: 0.34),
                      pressure * 0.35,
                    )!,
                  ],
                ),
          shadows: pressure <= 0 || contrast
              ? null
              : [
                  BoxShadow(
                    color: colors.accent.withValues(alpha: 0.20 * pressure),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
        ),
      ),
    );
  }
}

class _NavDockButton extends StatelessWidget {
  const _NavDockButton({
    super.key,
    required this.item,
    required this.selected,
    required this.proximity,
    required this.pulse,
    required this.onTap,
  });

  final JoveNavDockItem item;
  final bool selected;
  final double proximity;
  final Animation<double> pulse;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = JoveColors.of(context);
    final contrast = MediaQuery.highContrastOf(context);
    final activeFg = contrast
        ? colors.onAccentContainer
        : (colors.isDark ? colors.accent : colors.onAccentContainer);
    final fg = Color.lerp(
      contrast
          ? colors.ink
          : Color.lerp(colors.muted, colors.ink, colors.isDark ? 0.22 : 0.12),
      activeFg,
      proximity * proximity * (3 - 2 * proximity),
    )!;
    return Semantics(
      container: true,
      excludeSemantics: true,
      button: true,
      selected: selected,
      label: item.label,
      value: item.badgeCount > 0 ? '${item.badgeCount} 个进行中任务' : null,
      onTap: onTap,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              onTap();
              return null;
            },
          ),
        },
        child: Builder(
          builder: (context) => DecoratedBox(
            decoration: ShapeDecoration(
              shape: StadiumBorder(
                side: Focus.of(context).hasFocus
                    ? BorderSide(color: colors.accent, width: 2)
                    : BorderSide.none,
              ),
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    height: 23,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        JoveDockIcon(
                          name: item.keyName,
                          fallback: selected ? item.activeIcon : item.icon,
                          color: fg,
                          pulse: pulse,
                          emphasis: proximity,
                        ),
                        if (item.badgeCount > 0)
                          Flexible(child: _DockBadge(count: item.badgeCount)),
                      ],
                    ),
                  ),
                  const SizedBox(height: 2),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      item.label,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: fg,
                        height: 1.15,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 与图标共享行宽而非叠在箭头上，读屏始终报完整计数。
class _DockBadge extends StatelessWidget {
  const _DockBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Container(
      margin: const EdgeInsetsDirectional.only(start: 1),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: ShapeDecoration(
        color: JoveColors.of(context).accent,
        shape: const StadiumBorder(),
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: Theme.of(context).colorScheme.onPrimary,
          height: 1.15,
        ),
      ),
    ),
  );
}

class _OuterGlassShadowPainter extends CustomPainter {
  const _OuterGlassShadowPainter({required this.radius, required this.alpha});

  final double radius;
  final double alpha;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || alpha <= 0) return;
    final rect = Offset.zero & size;
    final effective = math.min(radius, size.shortestSide / 2);
    final silhouette = RRect.fromRectAndRadius(
      rect,
      Radius.circular(effective),
    );
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(rect.inflate(28))
      ..addRRect(silhouette);
    canvas.save();
    canvas.clipPath(outside, doAntiAlias: true);
    canvas.drawRRect(
      silhouette.shift(const Offset(0, 5)),
      Paint()
        ..color = Colors.black.withValues(alpha: alpha)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OuterGlassShadowPainter oldDelegate) =>
      radius != oldDelegate.radius || alpha != oldDelegate.alpha;
}

class _GlassMeniscusPainter extends CustomPainter {
  const _GlassMeniscusPainter({
    required this.radius,
    required this.specularColor,
    required this.subtleBorderColor,
    required this.strength,
  });

  final double radius;
  final Color specularColor;
  final Color subtleBorderColor;
  final double strength;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final effective = math.min(radius, size.shortestSide / 2);
    final rrect = RRect.fromRectAndRadius(
      rect.deflate(0.45),
      Radius.circular(math.max(0.0, effective - 0.45)),
    );
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: <Color>[
          specularColor.withValues(alpha: specularColor.a * strength),
          subtleBorderColor,
          specularColor.withValues(alpha: specularColor.a * 0.14 * strength),
        ],
        stops: const <double>[0.0, 0.52, 1.0],
      ).createShader(rect);
    canvas.drawRRect(rrect, rimPaint);
  }

  @override
  bool shouldRepaint(_GlassMeniscusPainter oldDelegate) =>
      radius != oldDelegate.radius ||
      specularColor != oldDelegate.specularColor ||
      subtleBorderColor != oldDelegate.subtleBorderColor ||
      strength != oldDelegate.strength;
}
