import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// 四枚图标共享一个选中动画时钟。切页后只重绘新图标，不重建玻璃底板。
class JoveDockIcon extends StatelessWidget {
  const JoveDockIcon({
    super.key,
    required this.name,
    required this.fallback,
    required this.color,
    required this.emphasis,
    required this.pulse,
  });

  static const duration = Duration(milliseconds: 640);

  final String name;
  final IconData fallback;
  final Color color;
  final double emphasis;
  final Animation<double> pulse;

  @override
  Widget build(BuildContext context) {
    final glyph = switch (name) {
      'shelf' => _Glyph.shelf,
      'discover' => _Glyph.compass,
      'downloads' => _Glyph.download,
      'profile' => _Glyph.sliders,
      _ => null,
    };
    if (glyph == null) return Icon(fallback, color: color, size: 23);
    return RepaintBoundary(
      child: CustomPaint(
        key: ValueKey('dock-icon-$name'),
        size: const Size.square(23),
        painter: _DockPainter(glyph, color, emphasis, pulse),
      ),
    );
  }
}

enum _Glyph { shelf, compass, download, sliders }

class _DockPainter extends CustomPainter {
  _DockPainter(this.glyph, this.color, this.emphasis, this.pulse)
    : super(repaint: pulse);

  final _Glyph glyph;
  final Color color;
  final double emphasis;
  final Animation<double> pulse;

  // 三个部件依次起势，末尾各自衰减至静态形状，重按可从头播放。
  double _beat(int part) {
    final t = ((pulse.value - part * 0.12) / 0.76).clamp(0.0, 1.0);
    return math.sin(2 * math.pi * t) * (1 - t) * (1 - t) * 1.65;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 1.75 + 0.35 * emphasis;
    final fill = Paint()..color = color;
    switch (glyph) {
      case _Glyph.shelf:
        canvas.drawLine(const Offset(2, 21), const Offset(22, 21), line);
        for (var i = 0; i < 3; i++) {
          final lift = _beat(i);
          final height = const [12.0, 14.0, 11.5][i];
          canvas.save();
          canvas.translate(4.6 + 5.65 * i, 17.8 - 2.4 * lift);
          if (i == 2) canvas.rotate(0.29 - lift * 0.13);
          final spine = RRect.fromLTRBR(
            -1.65,
            -height,
            1.65,
            0,
            const Radius.circular(0.8),
          );
          canvas.drawRRect(spine, line);
          canvas.drawLine(
            Offset(-1.5, 3 - height),
            Offset(1.5, 3 - height),
            line,
          );
          canvas.restore();
        }
      case _Glyph.compass:
        canvas.translate(12, 12);
        canvas.drawCircle(Offset.zero, 9.4 + 0.65 * _beat(0), line);
        canvas.rotate(math.pi / 4 + 1.8 * _beat(1));
        final needle = Path()
          ..moveTo(0, -6.8)
          ..lineTo(2.65, 0)
          ..lineTo(0, 6.8)
          ..lineTo(-2.65, 0)
          ..close();
        canvas.drawPath(needle, line);
        canvas.drawPath(
          Path()
            ..moveTo(0, -6.8)
            ..lineTo(2.65, 0)
            ..lineTo(0, 0.75 + _beat(2))
            ..lineTo(-2.65, 0)
            ..close(),
          fill,
        );
      case _Glyph.download:
        final tip = 15.0 - 3 * _beat(1);
        canvas.drawLine(
          Offset(12, 4.4 - 2.2 * _beat(0)),
          Offset(12, tip),
          line,
        );
        canvas.drawPath(
          Path()
            ..moveTo(7.2, tip - 4.5)
            ..lineTo(12, tip)
            ..lineTo(16.8, tip - 4.5),
          line,
        );
        final base = 20.0 + 1.6 * _beat(2);
        canvas.drawPath(
          Path()
            ..moveTo(3.5, 15.6)
            ..lineTo(3.5, base - 2)
            ..quadraticBezierTo(3.5, base, 5.5, base)
            ..lineTo(18.5, base)
            ..quadraticBezierTo(20.5, base, 20.5, base - 2)
            ..lineTo(20.5, 15.6),
          line,
        );
      case _Glyph.sliders:
        for (var i = 0; i < 3; i++) {
          final y = 5.0 + 7 * i;
          final direction = i.isOdd ? -1 : 1;
          final x = const [8.0, 16.0, 10.5][i] + direction * 5 * _beat(i);
          canvas.drawLine(Offset(2.5, y), Offset(x - 2.3, y), line);
          canvas.drawLine(Offset(x + 2.3, y), Offset(21.5, y), line);
          canvas.drawCircle(Offset(x, y), 2.25, line);
        }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DockPainter oldDelegate) =>
      glyph != oldDelegate.glyph ||
      color != oldDelegate.color ||
      emphasis != oldDelegate.emphasis ||
      pulse != oldDelegate.pulse;
}
