import 'package:flutter/material.dart';

import '../../core/models/overview_models.dart';
import '../overview/overview_controller.dart';

/// Classifies cellular radio quality from RSRP (dBm) and optional SINR (dB).
({String label, Color color}) classifyCellularSignal({
  double? rsrp,
  double? sinr,
}) {
  if (rsrp == null) {
    return (label: '待采样', color: const Color(0xFF94A3B8));
  }
  if (rsrp >= -85 && (sinr == null || sinr >= 15)) {
    return (label: '信号极佳', color: const Color(0xFF10B981));
  }
  if (rsrp >= -95 && (sinr == null || sinr >= 8)) {
    return (label: '信号良好', color: const Color(0xFF06B6D4));
  }
  if (rsrp >= -108) {
    return (label: '信号一般', color: const Color(0xFFF59E0B));
  }
  return (label: '信号较弱', color: const Color(0xFFFB7185));
}

/// Compact real-time cellular signal card with rolling RSRP/SINR sparklines
/// to help position the pocket router for best 5G/LTE reception.
class CellularSignalTrendCard extends StatelessWidget {
  const CellularSignalTrendCard({
    super.key,
    required this.qos,
    required this.history,
    required this.onSampleNow,
  });

  final CellularQosInfo? qos;
  final List<SignalSample> history;
  final VoidCallback? onSampleNow;

  String _fmt(double? value, String unit) {
    if (value == null) return '--';
    final s = value == value.roundToDouble()
        ? value.toInt().toString()
        : value.toStringAsFixed(1);
    return '$s $unit';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final quality = classifyCellularSignal(rsrp: qos?.rsrp, sinr: qos?.sinr);
    final titleParts = <String>[
      if (qos != null && qos!.rat.isNotEmpty) qos!.rat,
      if (qos != null && qos!.band.isNotEmpty) qos!.band,
    ];
    final titleText = titleParts.isNotEmpty ? titleParts.join(' · ') : '蜂窝信号监测';
    final subText = qos != null && qos!.operatorName.isNotEmpty
        ? qos!.operatorName
        : '实时采样用于优化设备摆放位置';

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.network_cell_rounded, size: 19, color: quality.color),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        titleText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        subText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: quality.color.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    quality.label,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: quality.color,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '立即采样',
                  visualDensity: VisualDensity.compact,
                  onPressed: onSampleNow,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _metricBox(
                    context,
                    label: 'RSRP',
                    value: _fmt(qos?.rsrp, 'dBm'),
                    accent: const Color(0xFF06B6D4),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _metricBox(
                    context,
                    label: 'RSRQ',
                    value: _fmt(qos?.rsrq, 'dB'),
                    accent: const Color(0xFF818CF8),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _metricBox(
                    context,
                    label: 'SINR',
                    value: _fmt(qos?.sinr, 'dB'),
                    accent: const Color(0xFF10B981),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (history.length < 2)
              Container(
                width: double.infinity,
                height: 54,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '点击右上角刷新或停留片刻即可绘制实时趋势（已采 ${history.length} 点）',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              )
            else ...[
              SizedBox(
                width: double.infinity,
                height: 64,
                child: CustomPaint(
                  painter: _SignalTrendPainter(
                    samples: history,
                    gridColor: scheme.outlineVariant.withValues(alpha: 0.35),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  _legendDot('RSRP', const Color(0xFF06B6D4)),
                  const SizedBox(width: 12),
                  _legendDot('SINR', const Color(0xFF10B981)),
                  const Spacer(),
                  Text(
                    '最近 ${history.length} 次采样',
                    style: TextStyle(
                      fontSize: 10,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _metricBox(
    BuildContext context, {
    required String label,
    required String value,
    required Color accent,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: accent,
            ),
          ),
          const SizedBox(height: 1),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
            ),
          ),
        ],
      ),
    );
  }

  Widget _legendDot(String label, Color color) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 3,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(fontSize: 10, color: color)),
        ],
      );
}

class _SignalTrendPainter extends CustomPainter {
  _SignalTrendPainter({
    required this.samples,
    required this.gridColor,
  });

  final List<SignalSample> samples;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.7;
    for (final frac in [0.2, 0.5, 0.8]) {
      final y = size.height * frac;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    void drawSeries({
      required double? Function(SignalSample s) pick,
      required double minVal,
      required double maxVal,
      required Color color,
    }) {
      final path = Path();
      var started = false;
      final denom = samples.length > 1 ? samples.length - 1 : 1;
      for (var i = 0; i < samples.length; i++) {
        final v = pick(samples[i]);
        if (v == null || !v.isFinite) continue;
        final x = (i / denom) * size.width;
        final norm = ((v - minVal) / (maxVal - minVal)).clamp(0.0, 1.0);
        final y = size.height - 4 - norm * (size.height - 8);
        if (!started) {
          path.moveTo(x, y);
          started = true;
        } else {
          path.lineTo(x, y);
        }
      }
      if (!started) return;
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..strokeWidth = 1.9
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    drawSeries(
      pick: (s) => s.rsrp,
      minVal: -125,
      maxVal: -65,
      color: const Color(0xFF06B6D4),
    );
    drawSeries(
      pick: (s) => s.sinr,
      minVal: -5,
      maxVal: 30,
      color: const Color(0xFF10B981),
    );
  }

  @override
  bool shouldRepaint(covariant _SignalTrendPainter oldDelegate) =>
      oldDelegate.samples != samples || oldDelegate.gridColor != gridColor;
}
