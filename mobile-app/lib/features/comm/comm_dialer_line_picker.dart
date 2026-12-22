import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/vowifi_models.dart';
import '../../core/state/connection_controller.dart';

/// Single-row outbound line selector capsule paired with the local recordings button.
class DialerLineCapsuleRow extends StatelessWidget {
  const DialerLineCapsuleRow({
    super.key,
    required this.activeLine,
    required this.lineCount,
    required this.recordingsCount,
    required this.onOpenLinePicker,
    required this.onOpenRecordings,
  });

  final DialLineOption? activeLine;
  final int lineCount;
  final int recordingsCount;
  final VoidCallback onOpenLinePicker;
  final VoidCallback onOpenRecordings;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final ok = activeLine != null && !activeLine!.blocked;
    final dotColor = ok ? const Color(0xFF10B981) : const Color(0xFFF59E0B);
    final isVo = activeLine?.isVoWifi ?? false;
    final tagLabel =
        activeLine == null ? '未选' : (isVo ? 'VoWiFi' : 'SIM ${activeLine!.slot}');
    final labelText = activeLine == null
        ? '请选择呼出线路'
        : (activeLine!.blocked
            ? '${activeLine!.label}（不可用）'
            : activeLine!.label);

    return SizedBox(
      height: 42,
      child: Row(
        children: [
          Expanded(
            child: Material(
              color: scheme.surfaceContainerLow,
              shape: StadiumBorder(
                side: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.7),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('u30_line_capsule'),
                onTap: onOpenLinePicker,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          labelText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: (isVo
                                  ? const Color(0xFF06B6D4)
                                  : const Color(0xFF94A3B8))
                              .withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          tagLabel,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: isVo
                                ? const Color(0xFF22D3EE)
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '共 $lineCount 路',
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      Icon(
                        Icons.arrow_drop_down_rounded,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 42,
            height: 42,
            child: Material(
              color: scheme.surfaceContainerLow,
              shape: CircleBorder(
                side: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.7),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: IconButton(
                key: const ValueKey('u30_local_recs_btn'),
                tooltip: '本地通话录音',
                padding: EdgeInsets.zero,
                onPressed: onOpenRecordings,
                icon: recordingsCount > 0
                    ? Badge.count(
                        count: recordingsCount,
                        child: const Icon(Icons.graphic_eq_rounded, size: 19),
                      )
                    : const Icon(Icons.graphic_eq_rounded, size: 19),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Opens the grouped outbound line picker sheet; auto-closes on session switch.
Future<void> showDialerLinePickerSheet({
  required BuildContext context,
  required List<DialLineOption> lines,
  required String? selectedLineId,
  required String expectedDeviceId,
  required int expectedEpoch,
  required ValueChanged<String> onSelectLine,
  required VoidCallback onManageVoWifi,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => _DialerLinePickerSheet(
      lines: lines,
      selectedLineId: selectedLineId,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      onSelectLine: onSelectLine,
      onManageVoWifi: onManageVoWifi,
    ),
  );
}

class _DialerLinePickerSheet extends ConsumerWidget {
  const _DialerLinePickerSheet({
    required this.lines,
    required this.selectedLineId,
    required this.expectedDeviceId,
    required this.expectedEpoch,
    required this.onSelectLine,
    required this.onManageVoWifi,
  });

  final List<DialLineOption> lines;
  final String? selectedLineId;
  final String expectedDeviceId;
  final int expectedEpoch;
  final ValueChanged<String> onSelectLine;
  final VoidCallback onManageVoWifi;

  Widget _tile(BuildContext context, DialLineOption line) {
    final scheme = Theme.of(context).colorScheme;
    final selected = line.id == selectedLineId;
    final dotColor =
        line.blocked ? const Color(0xFFF59E0B) : const Color(0xFF10B981);
    final subBits = <String>[
      if (line.phone.isNotEmpty) line.phone,
      if (line.blocked)
        (line.blockedReason.isNotEmpty ? line.blockedReason : '当前不可用')
      else
        (line.isVoWifi ? '已注册 · 可呼出' : '蜂窝主卡可直拨'),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected
            ? const Color(0xFF10B981).withValues(alpha: 0.12)
            : scheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: selected
                ? const Color(0xFF10B981)
                : scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          dense: true,
          onTap: () {
            Navigator.of(context).pop();
            onSelectLine(line.id);
          },
          leading: Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          title: Text(
            line.blocked ? '${line.label}（不可用）' : line.label,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          subtitle: Text(subBits.join(' · '), style: const TextStyle(fontSize: 11)),
          trailing: selected
              ? const Icon(
                  Icons.check_circle_rounded,
                  size: 18,
                  color: Color(0xFF10B981),
                )
              : null,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen<U30ConnectionState>(connectionProvider, (_, next) {
      if (next.activeDeviceId != expectedDeviceId ||
          next.sessionEpoch != expectedEpoch ||
          !next.isAuthenticated) {
        if (Navigator.of(context).canPop()) Navigator.of(context).pop();
      }
    });
    final voLines = lines.where((l) => l.isVoWifi).toList();
    final simLines = lines.where((l) => !l.isVoWifi).toList();
    final scheme = Theme.of(context).colorScheme;

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.72,
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '选择呼出线路',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  if (voLines.isNotEmpty) ...[
                    Text(
                      'VoWiFi 线路（互联网通话）',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final l in voLines) _tile(context, l),
                    const SizedBox(height: 6),
                  ],
                  Text(
                    '蜂窝 SIM 卡槽（基带直拨）',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final l in simLines) _tile(context, l),
                  const SizedBox(height: 4),
                  OutlinedButton(
                    onPressed: () {
                      Navigator.of(context).pop();
                      onManageVoWifi();
                    },
                    child: const Text('管理 VoWiFi 线路 →'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
