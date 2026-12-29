part of 'glass_surface.dart';

/// 触摸只驱动视觉反馈，不在 Listener 中抢占列表滚动或自行判定点击。
class _JellyPress extends StatefulWidget {
  const _JellyPress({
    required this.enabled,
    required this.builder,
    this.pressedScale = 0.985,
  });

  final bool enabled;
  final double pressedScale;
  final Widget Function(VoidCallback cancel) builder;

  @override
  State<_JellyPress> createState() => _JellyPressState();
}

class _JellyPressState extends State<_JellyPress>
    with SingleTickerProviderStateMixin {
  late final _scale = AnimationController.unbounded(vsync: this, value: 1);
  PointerDownEvent? _down;

  void _cancel() {
    _down = null;
    _scale.value = 1;
  }

  @override
  void dispose() {
    _scale.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled && !JoveMotion.reduceMotionOf(context);
    if (!enabled && (_down != null || _scale.isAnimating)) _cancel();
    return Listener(
      onPointerDown: !enabled
          ? null
          : (event) {
              if (event.buttons != kPrimaryButton) return;
              if (_down != null) return _cancel();
              _down = event;
              // 旧调用仍可请求更轻的按压，但不再让封面骤缩。
              _scale.animateTo(
                widget.pressedScale.clamp(0.985, 1.0),
                duration: JoveMotion.contact,
                curve: JoveMotion.ease,
              );
            },
      onPointerMove: (event) {
        final down = _down;
        if (down != null &&
            (event.position - down.position).distance > kTouchSlop) {
          _cancel();
        }
      },
      onPointerCancel: (_) => _cancel(),
      onPointerUp: (event) {
        if (event.pointer != _down?.pointer) return;
        _down = null;
        _scale.animateWith(
          SpringSimulation(
            JoveMotion.spring,
            _scale.value,
            1,
            0,
            snapToEnd: true,
          ),
        );
      },
      child: ScaleTransition(scale: _scale, child: widget.builder(_cancel)),
    );
  }
}

class _DockTrack extends StatefulWidget {
  const _DockTrack({required this.dock, required this.size});

  final JoveGlassNavDock dock;
  final Size size;

  @override
  State<_DockTrack> createState() => _DockTrackState();
}

class _DockTrackState extends State<_DockTrack>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const _rim = 6.0;
  late final _position = AnimationController.unbounded(
    vsync: this,
    value: widget.dock.selectedIndex.toDouble(),
  );
  late final _lift = AnimationController.unbounded(vsync: this);
  late final _flow = AnimationController.unbounded(vsync: this);
  late final _surface = Listenable.merge([_position, _lift, _flow]);
  late final _shape = Listenable.merge([_lift, _flow]);
  late final _pulse = AnimationController(
    vsync: this,
    value: 1,
    duration: JoveDockIcon.duration,
  );

  final _pointers = <int>{};
  PointerDownEvent? _down;
  bool _dragging = false;
  bool _reduced = false;
  bool _rtl = false;
  double _lastX = 0;
  Duration _lastMove = Duration.zero;
  double _velocity = 0;
  int? _landing;

  int get _selected => widget.dock.selectedIndex;
  int get _count => widget.dock.items.length;
  double get _slot => (widget.size.width - 2 * _rim) / _count;
  double get _direction => _rtl ? -1 : 1;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = JoveMotion.reduceMotionOf(context);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    if (_reduced != reduced || _rtl != rtl) {
      _reduced = reduced;
      _rtl = rtl;
      _reset();
    }
  }

  @override
  void didUpdateWidget(_DockTrack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.size != oldWidget.size ||
        _count != oldWidget.dock.items.length) {
      _reset();
    } else if (_selected != oldWidget.dock.selectedIndex) {
      // 外部切页也能中断预览；确认自己的提交时则保留刚刚传入的速度。
      if (_landing != _selected || _down != null) _settle(_selected);
      if (!_reduced) _pulse.forward(from: 0);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _pointers.clear();
      _reset();
    }
  }

  void _reset() {
    _down = null;
    _landing = null;
    _position.value = _selected.toDouble();
    _lift.value = 0;
    _flow.value = 0;
    _pulse.value = 1;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _position.dispose();
    _lift.dispose();
    _flow.dispose();
    _pulse.dispose();
    super.dispose();
  }

  void _spring(
    AnimationController controller,
    double target, [
    double speed = 0,
  ]) {
    if (_reduced || (controller.value == target && speed == 0)) {
      controller.value = target;
    } else {
      controller.animateWith(
        SpringSimulation(
          JoveMotion.spring,
          controller.value,
          target,
          speed,
          snapToEnd: true,
        ),
      );
    }
  }

  void _settle(int index, [double velocity = 0]) {
    _down = null;
    _landing = index;
    _spring(_position, index.toDouble(), velocity.clamp(-6.0, 6.0));
    _spring(_lift, 0);
    _spring(_flow, 0);
  }

  void _select(int index, [double velocity = 0]) {
    _settle(index, velocity);
    if (index == _selected && !_reduced) _pulse.forward(from: 0);
    JoveHaptics.play(context, JoveHapticCue.selection);
    widget.dock.onSelected(index);
    // 外部未接受新页时，不把临时位置留作第二个选中态。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _down == null && _landing == index && _selected != index) {
        _settle(_selected);
      }
    });
  }

  bool _inside(Offset point) => RRect.fromRectAndRadius(
    Offset.zero & widget.size,
    Radius.circular(widget.size.height / 2),
  ).contains(point);

  // 统一以栏位为单位，命中始终使用未缩放的底板坐标。
  double _indexAt(double x) {
    final fromStart = _rtl ? widget.size.width - x : x;
    return ((fromStart - _rim) / _slot - 0.5).clamp(0.0, _count - 1.0);
  }

  void _begin(PointerDownEvent event) {
    _pointers.add(event.pointer);
    if (_pointers.length > 1) {
      if (_down != null) _settle(_selected);
      return;
    }
    if (event.buttons != kPrimaryButton || !_inside(event.localPosition)) {
      return;
    }
    _down = event;
    _dragging = false;
    _landing = null;
    _lastMove = event.timeStamp;
    _lastX = event.localPosition.dx;
    _velocity = 0;
    _spring(_position, _indexAt(_lastX).roundToDouble());
    if (!_reduced) {
      _lift.animateTo(1, duration: JoveMotion.contact, curve: JoveMotion.ease);
    }
  }

  void _move(PointerMoveEvent event) {
    final down = _down;
    if (down == null || event.pointer != down.pointer) return;
    final point = event.localPosition;
    final delta = point - down.localPosition;
    if (!_inside(point) ||
        (!_dragging &&
            delta.dy.abs() > kTouchSlop &&
            delta.dy.abs() > delta.dx.abs())) {
      _settle(_selected);
      return;
    }
    if (!_dragging && delta.dx.abs() < 5) return;
    _dragging = true;
    final distance = (point.dx - _lastX) * _direction / _slot;
    final micros = (event.timeStamp - _lastMove).inMicroseconds;
    _lastMove = event.timeStamp;
    _lastX = point.dx;
    _velocity = micros > 0 ? (distance * 1e6 / micros).clamp(-14.0, 14.0) : 0;
    _position.value = _indexAt(_lastX);
    if (!_reduced) {
      // 拖多久不决定拉伸量。停止输入后仅回收形变，不让高光离开手指。
      final speed = micros > 0 ? _velocity : distance * 60;
      _flow.value = (speed / 14).clamp(-1.0, 1.0);
      _flow.animateTo(0, duration: JoveMotion.exit, curve: JoveMotion.ease);
    }
  }

  void _end(PointerEvent event) {
    _pointers.remove(event.pointer);
    final down = _down;
    if (down == null || event.pointer != down.pointer) return;
    if (event is PointerCancelEvent || !_inside(event.localPosition)) {
      _settle(_selected);
      return;
    }
    if (!_dragging) {
      _select(_indexAt(down.localPosition.dx).round());
      return;
    }
    // 预测只影响分界线附近的选择，停住再松手不会继续滑行。
    final idle = (event.timeStamp - _lastMove).inMilliseconds;
    final velocity = _velocity * (1 - idle / 90).clamp(0.0, 1.0);
    final projected =
        _indexAt(event.localPosition.dx) + (velocity * 0.06).clamp(-0.24, 0.24);
    final next = projected.round().clamp(0, _count - 1);
    if (next == _selected) {
      _settle(_selected);
    } else {
      _select(next, velocity);
    }
  }

  double get _pressure => _lift.value.clamp(0.0, 1.0);
  double get _stretch => _flow.value.clamp(-1.0, 1.0) * _direction;
  double get _preview => _position.value.clamp(0.0, _count - 1.0);

  Widget _transform(BuildContext context, Widget? child) => Transform.translate(
    offset: Offset(_stretch * 2, -_pressure * 1.8),
    child: Transform.scale(
      key: const Key('dock-body-transform'),
      scaleX: 1 + _pressure * 0.016 + _stretch.abs() * 0.012,
      scaleY: 1 + _pressure * 0.05 - _stretch.abs() * 0.022,
      child: child,
    ),
  );

  Widget _lens(BuildContext context, Widget? child) {
    final position = _preview;
    // 接近圆角时回收侧向形变，避免高光被外沿切平。
    final room = math.min(position, _count - 1 - position);
    final flow = _stretch * (0.25 + room * 2).clamp(0.0, 1.0);
    return Transform.translate(
      offset: Offset(_direction * position * _slot + flow * 3, 0),
      child: _DockLens(pressure: _pressure, stretch: flow),
    );
  }

  Widget _tabs(BuildContext context, Widget? child) => Row(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (var i = 0; i < _count; i++)
        Expanded(
          child: _NavDockButton(
            key: Key('nav-tab-${widget.dock.items[i].keyName}'),
            item: widget.dock.items[i],
            selected: i == _selected,
            proximity: (1 - (_preview - i).abs()).clamp(0.0, 1.0),
            pulse: i == _selected ? _pulse : kAlwaysCompleteAnimation,
            onTap: () => _select(i),
          ),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    if (_slot <= 0) return const SizedBox.shrink();
    return SizedBox.fromSize(
      size: widget.size,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _begin,
        onPointerMove: _move,
        onPointerCancel: _end,
        onPointerUp: _end,
        child: AnimatedBuilder(
          animation: _shape,
          builder: _transform,
          // 底板滤镜作为静态子树；只有移动中的指示器和邻近色逐帧更新。
          child: JoveGlassSurface(
            key: const ValueKey('app-glass-dock'),
            radius: widget.size.height / 2,
            padding: const EdgeInsets.symmetric(horizontal: _rim, vertical: 5),
            child: Stack(
              fit: StackFit.expand,
              clipBehavior: Clip.none,
              children: [
                PositionedDirectional(
                  start: 0,
                  top: 0,
                  bottom: 0,
                  width: _slot,
                  child: AnimatedBuilder(animation: _surface, builder: _lens),
                ),
                AnimatedBuilder(animation: _position, builder: _tabs),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
