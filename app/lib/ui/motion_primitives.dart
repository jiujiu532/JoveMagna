import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/motion_tokens.dart';

/// 只构造已经确认进入的页面。转场最多绘制两页，动画帧不重新构造业务页面。
class JovePaneStack extends StatefulWidget {
  const JovePaneStack({super.key, required this.index, required this.builder});

  final int index;
  final IndexedWidgetBuilder builder;

  @override
  State<JovePaneStack> createState() => _JovePaneStackState();
}

class _JovePaneStackState extends State<JovePaneStack>
    with SingleTickerProviderStateMixin {
  final _visited = <int, Widget>{};
  late final _flight = AnimationController(
    vsync: this,
    duration: JoveMotion.enter,
    value: 1,
  )..addStatusListener(_settled);
  late int _front = widget.index;
  int? _back;
  bool _reduced = false;

  void _settled(AnimationStatus status) {
    if (_back != null &&
        (status == AnimationStatus.completed ||
            status == AnimationStatus.dismissed)) {
      setState(() {
        _front = widget.index;
        _back = null;
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = JoveMotion.reduceMotionOf(context);
    if (_reduced && _back != null) {
      _flight.stop();
      _front = widget.index;
      _back = null;
    }
  }

  @override
  void didUpdateWidget(JovePaneStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index) return;
    if (_reduced) {
      _front = widget.index;
      _back = null;
    } else if (_back == widget.index) {
      // 原路折返沿用当前裁切边，不能把未铺满的新页瞬间扩成整屏。
      _flight.reverse();
    } else if (_front == widget.index) {
      _flight.forward();
    } else {
      final previous = _back != null && _cut.transform(_flight.value) < .5
          ? _back
          : _front;
      _back = null;
      _front = widget.index;
      _flight.forward(from: 0);
      _back = previous;
    }
  }

  @override
  void dispose() {
    _flight.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.index;
    _visited[active] = widget.builder(context, active);
    final order = [
      for (final i in _visited.keys)
        if (i != _front) i,
      _front,
    ];
    final direction =
        (_front > (_back ?? _front) ? 1.0 : -1.0) *
        (Directionality.of(context) == TextDirection.rtl ? -1 : 1);
    return Stack(
      fit: StackFit.expand,
      children: [
        for (final i in order)
          _RetainedPane(
            key: ValueKey('pane-$i'),
            active: active == i,
            visible: i == _front || i == _back,
            incoming: i == _front,
            direction: direction,
            flight: _back == null ? null : _flight,
            child: _visited[i]!,
          ),
      ],
    );
  }
}

const _cut = Cubic(.18, .72, .18, 1);

class _RetainedPane extends StatefulWidget {
  const _RetainedPane({
    required super.key,
    required this.active,
    required this.visible,
    required this.incoming,
    required this.direction,
    required this.flight,
    required this.child,
  });

  final bool active;
  final bool visible;
  final bool incoming;
  final double direction;
  final Animation<double>? flight;
  final Widget child;

  @override
  State<_RetainedPane> createState() => _RetainedPaneState();
}

class _RetainedPaneState extends State<_RetainedPane> {
  late Size _size;
  late MediaQueryData _media;

  @override
  Widget build(BuildContext context) {
    final flight = widget.flight;
    final moving = flight != null && widget.visible;
    return Offstage(
      offstage: !widget.visible,
      child: TickerMode(
        enabled: widget.active,
        child: ExcludeFocus(
          excluding: !widget.active,
          child: ExcludeSemantics(
            excluding: !widget.active,
            child: IgnorePointer(
              // 折返时另一页仍在前景，不能穿透到下方已恢复活动的页面。
              ignoring: !widget.active || (moving && !widget.incoming),
              child: HeroMode(
                enabled: widget.active,
                child: ClipPath(
                  clipper: moving && widget.incoming
                      ? _DiagonalCut(flight, widget.direction)
                      : null,
                  clipBehavior: moving && widget.incoming
                      ? Clip.antiAlias
                      : Clip.none,
                  child: AnimatedBuilder(
                    animation: moving ? flight : kAlwaysCompleteAnimation,
                    builder: (context, child) {
                      final p = moving ? _cut.transform(flight.value) : 1.0;
                      final offset = !moving
                          ? Offset.zero
                          : widget.incoming
                          ? Offset(-24 * widget.direction, 12) * (1 - p)
                          : Offset(10 * widget.direction, -4) * p;
                      return Transform.translate(offset: offset, child: child);
                    },
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        // 横竖屏或输入法变化只传给当前显示的页面，保留隐藏列表原来的约束。
                        if (widget.visible) {
                          _size = constraints.biggest;
                          _media = MediaQuery.of(context);
                        }
                        return OverflowBox(
                          alignment: Alignment.topLeft,
                          minWidth: _size.width,
                          maxWidth: _size.width,
                          minHeight: _size.height,
                          maxHeight: _size.height,
                          child: MediaQuery(
                            data: _media,
                            child: ColoredBox(
                              color: Theme.of(context).scaffoldBackgroundColor,
                              child: widget.child,
                            ),
                          ),
                        );
                      },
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

class _DiagonalCut extends CustomClipper<Path> {
  _DiagonalCut(this.flight, this.direction) : super(reclip: flight);
  final Animation<double> flight;
  final double direction;

  @override
  Path getClip(Size size) {
    final tilt = math.min(180.0, size.width * .46);
    final edge = (size.width + tilt) * _cut.transform(flight.value);
    double x(double value) => direction > 0 ? value : size.width - value;
    return Path()
      ..moveTo(x(0), 0)
      ..lineTo(x(edge - tilt), 0)
      ..lineTo(x(edge), size.height)
      ..lineTo(x(0), size.height)
      ..close();
  }

  @override
  bool shouldReclip(_DiagonalCut oldClipper) =>
      oldClipper.flight != flight || oldClipper.direction != direction;
}
