import 'dart:math' as math;

import 'package:flutter/material.dart';

class SpeedPoint {
  const SpeedPoint({required this.rxBytesPerSec, required this.txBytesPerSec});

  final double rxBytesPerSec;
  final double txBytesPerSec;
}

class SpeedSparkline extends StatelessWidget {
  const SpeedSparkline({
    super.key,
    required this.points,
    this.height = 76,
  });

  final List<SpeedPoint> points;
  final double height;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SpeedSparklinePainter(
          points: points,
          gridColor: isDark
              ? Colors.white.withValues(alpha: 0.07)
              : Colors.black.withValues(alpha: 0.06),
        ),
      ),
    );
  }
}

class _SpeedSparklinePainter extends CustomPainter {
  _SpeedSparklinePainter({
    required this.points,
    required this.gridColor,
  });

  final List<SpeedPoint> points;
  final Color gridColor;

  static const Color _rxColor = Color(0xFF06B6D4);
  static const Color _txColor = Color(0xFF6366F1);

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(0, size.height * 0.5),
      Offset(size.width, size.height * 0.5),
      gridPaint,
    );
    canvas.drawLine(
      Offset(0, size.height - 1),
      Offset(size.width, size.height - 1),
      gridPaint,
    );

    if (points.isEmpty) return;

    var maxVal = 1024.0;
    for (final p in points) {
      maxVal = math.max(maxVal, math.max(p.rxBytesPerSec, p.txBytesPerSec));
    }
    maxVal *= 1.15;

    final usablePoints = points.length == 1
        ? [points.first, points.first]
        : points;

    void drawSeries(double Function(SpeedPoint) selector, Color color, bool fill) {
      final line = Path();
      final area = Path();
      final stepX = size.width / math.max(1, usablePoints.length - 1);
      for (var i = 0; i < usablePoints.length; i++) {
        final x = i * stepX;
        final ratio = (selector(usablePoints[i]) / maxVal).clamp(0.0, 1.0);
        final y = (size.height - 4) * (1.0 - ratio) + 2;
        if (i == 0) {
          line.moveTo(x, y);
          area.moveTo(x, size.height);
          area.lineTo(x, y);
        } else {
          final prevX = (i - 1) * stepX;
          final midX = (prevX + x) * 0.5;
          final prevRatio = (selector(usablePoints[i - 1]) / maxVal).clamp(0.0, 1.0);
          final prevY = (size.height - 4) * (1.0 - prevRatio) + 2;
          line.cubicTo(midX, prevY, midX, y, x, y);
          area.cubicTo(midX, prevY, midX, y, x, y);
        }
      }
      if (fill) {
        area.lineTo(size.width, size.height);
        area.close();
        final fillPaint = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              color.withValues(alpha: 0.25),
              color.withValues(alpha: 0.0),
            ],
          ).createShader(Offset.zero & size);
        canvas.drawPath(area, fillPaint);
      }
      final strokePaint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round;
      canvas.drawPath(line, strokePaint);
    }

    drawSeries((p) => p.txBytesPerSec, _txColor, false);
    drawSeries((p) => p.rxBytesPerSec, _rxColor, true);
  }

  @override
  bool shouldRepaint(covariant _SpeedSparklinePainter oldDelegate) {
    return oldDelegate.points != points || oldDelegate.gridColor != gridColor;
  }
}
