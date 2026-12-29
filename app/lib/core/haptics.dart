import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

enum JoveHapticCue { pageTurn, selection, detent, action }

class _HapticGate {
  Duration? _last;
  final Map<JoveHapticCue, Duration> _lastForCue = <JoveHapticCue, Duration>{};

  static Duration interval(JoveHapticCue cue) => Duration(
    milliseconds: switch (cue) {
      JoveHapticCue.detent => 70,
      JoveHapticCue.selection => 80,
      JoveHapticCue.action => 100,
      JoveHapticCue.pageTurn => 110,
    },
  );

  bool accept(JoveHapticCue cue, Duration now) {
    final last = _last;
    if (last != null && now - last < const Duration(milliseconds: 65)) {
      return false;
    }
    final previous = _lastForCue[cue];
    if (previous != null && now - previous < interval(cue)) {
      return false;
    }
    _last = now;
    _lastForCue[cue] = now;
    return true;
  }
}

abstract final class JoveHaptics {
  static final Stopwatch _clock = Stopwatch()..start();
  static final _HapticGate _gate = _HapticGate();

  static bool play(BuildContext context, JoveHapticCue cue) {
    if (!context.mounted) return false;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      return false;
    }
    if (!TickerMode.valuesOf(context).enabled) return false;
    if (!_gate.accept(cue, _clock.elapsed)) return false;
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS)) {
      unawaited(_send());
    }
    return true;
  }

  static Future<void> _send() async {
    try {
      await HapticFeedback.selectionClick();
    } on PlatformException {
      // 忽略不支持触觉的宿主。
    } on MissingPluginException {
      // 忽略测试宿主。
    }
  }
}
