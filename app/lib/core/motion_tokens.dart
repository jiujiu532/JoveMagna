import 'package:flutter/widgets.dart';

abstract final class JoveMotion {
  static const contact = Duration(milliseconds: 120);
  static const enter = Duration(milliseconds: 420);
  static const exit = Duration(milliseconds: 320);
  static const coverFlight = Duration(milliseconds: 420);
  static const coverReturn = Duration(milliseconds: 360);
  static const tapScroll = Duration(milliseconds: 260);

  static const ease = Curves.easeOutCubic;
  static const retract = Curves.easeInCubic;
  static const settle = Cubic(.2, 1.08, .34, 1);
  static const spring = SpringDescription(
    mass: .64,
    stiffness: 270,
    damping: 19,
  );

  static bool reduceMotionOf(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration duration(BuildContext context, Duration normal) =>
      reduceMotionOf(context) ? Duration.zero : normal;
}
