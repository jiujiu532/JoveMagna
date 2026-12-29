import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/haptics.dart';
import '../core/motion_tokens.dart';
import '../core/theme.dart';
import '../ui/glass_surface.dart';

/// 单次阅读会话内的悬浮小锁贴边坐标记忆（横竖屏独立保存）。
@immutable
class ReaderLockDockSpot {
  const ReaderLockDockSpot({this.dockRight = true, this.yRatio = 0.52});

  final bool dockRight;
  final double yRatio;

  ReaderLockDockSpot copyWith({bool? dockRight, double? yRatio}) =>
      ReaderLockDockSpot(
        dockRight: dockRight ?? this.dockRight,
        yRatio: (yRatio ?? this.yRatio).clamp(0.0, 1.0),
      );
}

/// Venera-Next 风格防误触悬浮小锁：
/// - 锁定时单击小锁立即解锁并轻震反馈；
/// - 直接拖动或长按拖动可在安全区内自由移动，松手后平滑弹性吸附至最近左右边缘；
/// - 横屏与竖屏独立记忆纵坐标比例；
/// - 闲置 3 秒后自动半透明淡化至 `0.32`，触摸立即恢复清晰。
class ReaderMenuLockButton extends StatefulWidget {
  const ReaderMenuLockButton({
    super.key,
    required this.visible,
    required this.viewport,
    required this.portraitSpot,
    required this.landscapeSpot,
    required this.onSpotChanged,
    required this.onUnlock,
  });

  final bool visible;
  final Size viewport;
  final ReaderLockDockSpot portraitSpot;
  final ReaderLockDockSpot landscapeSpot;
  final void Function(ReaderLockDockSpot spot, {required bool isLandscape})
  onSpotChanged;
  final VoidCallback onUnlock;

  @override
  State<ReaderMenuLockButton> createState() => _ReaderMenuLockButtonState();
}

class _ReaderMenuLockButtonState extends State<ReaderMenuLockButton> {
  static const double _hitSize = 48.0;
  static const double _visualSize = 44.0;
  static const double _edgeMargin = 10.0;
  static const double _verticalMargin = 16.0;
  static const double _dragSlop = 6.0;
  static const Duration _idleDuration = Duration(seconds: 3);

  Timer? _idleTimer;
  bool _idleDimmed = false;
  int? _activePointer;
  Offset _pointerDownGlobal = Offset.zero;
  Offset _dragOriginTopLeft = Offset.zero;
  Offset? _draggingTopLeft;
  bool _moved = false;

  bool get _isLandscape => widget.viewport.width > widget.viewport.height;

  ReaderLockDockSpot get _activeSpot =>
      _isLandscape ? widget.landscapeSpot : widget.portraitSpot;

  @override
  void initState() {
    super.initState();
    if (widget.visible) {
      _restartIdleTimer();
    }
  }

  @override
  void didUpdateWidget(covariant ReaderMenuLockButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible && !oldWidget.visible) {
      _idleDimmed = false;
      _draggingTopLeft = null;
      _activePointer = null;
      _moved = false;
      _restartIdleTimer();
    } else if (!widget.visible && oldWidget.visible) {
      _cancelIdleTimer();
      _idleDimmed = false;
      _draggingTopLeft = null;
      _activePointer = null;
      _moved = false;
    } else if (widget.visible &&
        (oldWidget.viewport.width > oldWidget.viewport.height) !=
            _isLandscape &&
        _draggingTopLeft != null) {
      // 旋转屏幕时释放半途拖拽坐标，立即切回目标方向的独立记忆锚点。
      _draggingTopLeft = null;
      _activePointer = null;
      _moved = false;
    }
  }

  @override
  void dispose() {
    _cancelIdleTimer();
    super.dispose();
  }

  void _cancelIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  void _restartIdleTimer() {
    _cancelIdleTimer();
    if (!widget.visible) return;
    _idleTimer = Timer(_idleDuration, () {
      if (mounted && widget.visible && _activePointer == null) {
        setState(() => _idleDimmed = true);
      }
    });
  }

  ({double minX, double maxX, double minY, double maxY}) _safeBounds(
    EdgeInsets pad,
  ) {
    final minX = pad.left + _edgeMargin;
    final maxX = math.max(
      minX,
      widget.viewport.width - pad.right - _edgeMargin - _hitSize,
    );
    final minY = pad.top + _verticalMargin;
    final maxY = math.max(
      minY,
      widget.viewport.height - pad.bottom - _verticalMargin - _hitSize,
    );
    return (minX: minX, maxX: maxX, minY: minY, maxY: maxY);
  }

  Offset _dockedTopLeft(
    ReaderLockDockSpot spot,
    ({double minX, double maxX, double minY, double maxY}) bounds,
  ) {
    final x = spot.dockRight ? bounds.maxX : bounds.minX;
    final y =
        bounds.minY + (bounds.maxY - bounds.minY) * spot.yRatio.clamp(0.0, 1.0);
    return Offset(x, y);
  }

  void _handlePointerDown(PointerDownEvent event, Offset currentTopLeft) {
    if (!widget.visible || _activePointer != null) return;
    _cancelIdleTimer();
    _activePointer = event.pointer;
    _pointerDownGlobal = event.position;
    _dragOriginTopLeft = currentTopLeft;
    _moved = false;
    if (_idleDimmed) {
      setState(() => _idleDimmed = false);
    }
  }

  void _handlePointerMove(
    PointerMoveEvent event,
    ({double minX, double maxX, double minY, double maxY}) bounds,
  ) {
    if (event.pointer != _activePointer) return;
    final delta = event.position - _pointerDownGlobal;
    if (!_moved && delta.distance <= _dragSlop) return;
    _moved = true;
    final nextX = (_dragOriginTopLeft.dx + delta.dx).clamp(
      bounds.minX,
      bounds.maxX,
    );
    final nextY = (_dragOriginTopLeft.dy + delta.dy).clamp(
      bounds.minY,
      bounds.maxY,
    );
    setState(() {
      _draggingTopLeft = Offset(nextX, nextY);
      _idleDimmed = false;
    });
  }

  void _handlePointerUp(
    PointerUpEvent event,
    ({double minX, double maxX, double minY, double maxY}) bounds,
  ) {
    if (event.pointer != _activePointer) return;
    final wasMoved = _moved;
    final finalPos = _draggingTopLeft ?? _dragOriginTopLeft;
    _activePointer = null;
    _moved = false;

    if (!wasMoved) {
      setState(() => _draggingTopLeft = null);
      JoveHaptics.play(context, JoveHapticCue.action);
      widget.onUnlock();
      return;
    }

    final centerX = finalPos.dx + _hitSize * 0.5;
    final dockRight = centerX > widget.viewport.width * 0.5;
    final spanY = math.max(1.0, bounds.maxY - bounds.minY);
    final yRatio = ((finalPos.dy - bounds.minY) / spanY).clamp(0.0, 1.0);
    final nextSpot = ReaderLockDockSpot(dockRight: dockRight, yRatio: yRatio);

    setState(() => _draggingTopLeft = null);
    JoveHaptics.play(context, JoveHapticCue.detent);
    widget.onSpotChanged(nextSpot, isLandscape: _isLandscape);
    _restartIdleTimer();
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (event.pointer != _activePointer) return;
    _activePointer = null;
    _moved = false;
    setState(() => _draggingTopLeft = null);
    _restartIdleTimer();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();

    final colors = JoveColors.of(context);
    final pad = MediaQuery.paddingOf(context);
    final bounds = _safeBounds(pad);
    final docked = _dockedTopLeft(_activeSpot, bounds);
    final current = _draggingTopLeft ?? docked;
    final isDragging = _draggingTopLeft != null;
    final snapDuration = isDragging
        ? Duration.zero
        : JoveMotion.duration(context, const Duration(milliseconds: 240));
    final fadeDuration = JoveMotion.duration(
      context,
      const Duration(milliseconds: 260),
    );

    return AnimatedPositioned(
      duration: snapDuration,
      curve: JoveMotion.settle,
      left: current.dx,
      top: current.dy,
      width: _hitSize,
      height: _hitSize,
      child: AnimatedOpacity(
        opacity: _idleDimmed && !isDragging ? 0.32 : 1.0,
        duration: fadeDuration,
        curve: JoveMotion.ease,
        child: Semantics(
          button: true,
          label: '解除菜单锁定',
          hint: '点按解锁，拖动可调整停靠位置',
          onTap: () {
            JoveHaptics.play(context, JoveHapticCue.action);
            widget.onUnlock();
          },
          child: Listener(
            key: const Key('reader-floating-lock'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) => _handlePointerDown(e, current),
            onPointerMove: (e) => _handlePointerMove(e, bounds),
            onPointerUp: (e) => _handlePointerUp(e, bounds),
            onPointerCancel: _handlePointerCancel,
            child: Center(
              child: JoveGlassSurface(
                radius: _visualSize / 2,
                blurSigma: 10,
                shadowStrength: isDragging ? 0.95 : 0.62,
                specularStrength: isDragging ? 0.95 : 0.65,
                tintOverride: isDragging
                    ? colors.accentContainer.withValues(
                        alpha: colors.isDark ? 0.92 : 0.96,
                      )
                    : colors.glassTint,
                child: Container(
                  width: _visualSize,
                  height: _visualSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: isDragging
                        ? Border.all(color: colors.accent, width: 1.4)
                        : null,
                  ),
                  child: Icon(
                    Icons.lock_rounded,
                    size: 19,
                    color: isDragging
                        ? (colors.isDark
                              ? colors.onAccentContainer
                              : colors.accent)
                        : colors.accent,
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
