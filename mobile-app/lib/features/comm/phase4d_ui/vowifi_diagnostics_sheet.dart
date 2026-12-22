import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/vowifi_models.dart';
import '../../../core/platform/platform_adapters.dart';
import '../../../core/state/connection_controller.dart';
import '../phase4d_backend/vowifi_diagnostics_controller.dart';
import '../phase4d_models.dart';
import '../vowifi_controller.dart';

part 'vowifi_diagnostics_sections.dart';

Future<void> showVoWifiDiagnosticsSheet(
  BuildContext context, {
  int? initialSlot,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => VoWifiDiagnosticsSheet(initialSlot: initialSlot),
  );
}

class VoWifiDiagnosticsSheet extends ConsumerStatefulWidget {
  const VoWifiDiagnosticsSheet({super.key, this.initialSlot});

  final int? initialSlot;

  @override
  ConsumerState<VoWifiDiagnosticsSheet> createState() =>
      _VoWifiDiagnosticsSheetState();
}

class _VoWifiDiagnosticsSheetState
    extends ConsumerState<VoWifiDiagnosticsSheet>
    with _VoWifiDiagnosticsSections {
  late final String _expectedDeviceId;
  late final int _expectedEpoch;
  @override
  late final TextEditingController _hostCtrl;
  @override
  int _simSlot = 2;
  @override
  final Set<String> _modes = {'default', 'direct'};
  @override
  String _ipFamily = 'ipv4';
  @override
  String _selectedLineId = '';
  @override
  String _entitlementLineId = '';
  @override
  bool _hostSeeded = false;

  @override
  void initState() {
    super.initState();
    final conn = ref.read(connectionProvider);
    _expectedDeviceId = conn.activeDeviceId ?? '';
    _expectedEpoch = conn.sessionEpoch;
    final voBundle = ref.read(vowifiProvider).bundle;
    _simSlot = widget.initialSlot == 1 || widget.initialSlot == 2
        ? widget.initialSlot!
        : ((voBundle?.config.slot == 1) ? 1 : 2);
    final initialHost = voBundle?.lines
            .map((l) => l.epdgHost)
            .firstWhere((h) => h.isNotEmpty, orElse: () => '') ??
        '';
    _hostCtrl = TextEditingController(text: initialHost);
    _hostSeeded = initialHost.isNotEmpty;
    if (voBundle != null && voBundle.lines.isNotEmpty) {
      _selectedLineId = voBundle.lines.first.lineId;
    }
    Future.microtask(() {
      if (!mounted) return;
      final live = ref.read(connectionProvider);
      if (live.isAuthenticated &&
          live.activeDeviceId == _expectedDeviceId &&
          live.sessionEpoch == _expectedEpoch) {
        ref.read(vowifiDiagnosticsProvider.notifier).loadProbeStatus(silent: true);
      }
    });
  }

  @override
  void dispose() {
    _hostCtrl.dispose();
    super.dispose();
  }

  @override
  void _showMsg(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget _kvRow(String label, String value) {
    if (value.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 88,
            child: Text(
              label,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: const Color(0xFF94A3B8),
                  ),
            ),
          ),
          Expanded(
            child: SelectableText(value, style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  @override
  Widget _banner(Color color, IconData icon, String text) {
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 12))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final sessionChanged = !conn.isAuthenticated ||
        conn.activeDeviceId != _expectedDeviceId ||
        conn.sessionEpoch != _expectedEpoch;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.84,
      maxChildSize: 0.95,
      minChildSize: 0.5,
      builder: (ctx, scrollCtrl) {
        if (sessionChanged) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('设备会话已切换，已关闭原设备的链路诊断视图'),
                  const SizedBox(height: 12),
                  FilledButton.tonal(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ),
          );
        }

        final diag = ref.watch(vowifiDiagnosticsProvider);
        final ctrl = ref.read(vowifiDiagnosticsProvider.notifier);
        final voBundle = ref.watch(vowifiProvider).bundle;
        final lines = voBundle?.lines ?? const <VoWifiLineStatus>[];
        final effectiveLineId = lines.isEmpty
            ? ''
            : (_selectedLineId.isEmpty
                ? (lines.length == 1 ? lines.first.lineId : '')
                : (lines.any((l) => l.lineId == _selectedLineId)
                    ? _selectedLineId
                    : ''));
        final probeSnap = diag.probeSnapshot;
        final probeRunning = probeSnap?.running == true;

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
              child: Row(
                children: [
                  const Icon(Icons.network_check_rounded, color: Color(0xFF06B6D4)),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'VoWiFi 链路诊断',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新探活状态',
                    onPressed: diag.probeLoading
                        ? null
                        : () => ctrl.loadProbeStatus(),
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView(
                controller: scrollCtrl,
                padding: EdgeInsets.fromLTRB(
                  14,
                  10,
                  14,
                  24 + MediaQuery.of(context).viewInsets.bottom,
                ),
                children: [
                  if (diag.lastMessage != null && diag.lastMessage!.isNotEmpty)
                    _banner(
                      const Color(0xFF10B981),
                      Icons.check_circle_outline,
                      diag.lastMessage!,
                    ),
                  _buildSimCheckCard(diag, ctrl),
                  const SizedBox(height: 10),
                  _buildProbeCard(diag, ctrl, probeSnap, probeRunning),
                  const SizedBox(height: 10),
                  _buildEntitlementCard(
                    diag,
                    ctrl,
                    lines,
                    effectiveLineId,
                    voBundle?.isMultiMode == true,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
