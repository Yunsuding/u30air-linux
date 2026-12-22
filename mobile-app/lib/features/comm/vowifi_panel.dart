import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/vowifi_models.dart';
import '../../core/state/connection_controller.dart';
import 'phase4d_ui/vowifi_diagnostics_sheet.dart';
import 'phase4d_ui/vowifi_keepalive_sheet.dart';
import 'vowifi_controller.dart';

part 'vowifi_panel_dialogs.dart';
part 'vowifi_panel_line_card.dart';

int _voWifiLineRank(VoWifiLineStatus line) {
  if (line.activeCall != null || line.voiceCallActive) return 0;
  if (line.voiceOtpArmed) return 1;
  if (line.registered) return 2;
  final st = line.state;
  if (!line.registered &&
      line.lastError.isEmpty &&
      (st == 'connecting' || st == 'registering' || st == 'starting')) {
    return 3;
  }
  return 4;
}

int _voWifiSlotOrder(int? slot) => (slot != null && slot > 0) ? slot : 99;

/// Sorts VoWiFi lines deterministically by live urgency, slot, and original order.
List<VoWifiLineStatus> sortVoWifiLines(List<VoWifiLineStatus> lines) {
  final indexed = <(int idx, VoWifiLineStatus line)>[
    for (var i = 0; i < lines.length; i++) (i, lines[i]),
  ];
  indexed.sort((a, b) {
    final rankDiff = _voWifiLineRank(a.$2).compareTo(_voWifiLineRank(b.$2));
    if (rankDiff != 0) return rankDiff;
    final slotDiff =
        _voWifiSlotOrder(a.$2.slot).compareTo(_voWifiSlotOrder(b.$2.slot));
    if (slotDiff != 0) return slotDiff;
    return a.$1.compareTo(b.$1);
  });
  return [for (final item in indexed) item.$2];
}

class VoWifiControlPanel extends ConsumerWidget {
  const VoWifiControlPanel({
    super.key,
    required this.onOpenConfig,
  });

  final VoidCallback onOpenConfig;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final conn = ref.watch(connectionProvider);
    if (!conn.isAuthenticated) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.wifi_calling_3_outlined,
                        color: Color(0xFF10B981),
                      ),
                      SizedBox(width: 8),
                      Text(
                        'VoWiFi 多号码与实时通话',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '连接并登录设备后，可管理多号码待机、语音验证码接听窗口与实时双向通话。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: onOpenConfig,
                    icon: const Icon(Icons.hub_outlined, size: 18),
                    label: const Text('打开接口配置中心'),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    final voState = ref.watch(vowifiProvider);
    final ctrl = ref.read(vowifiProvider.notifier);
    final b = voState.bundle;

    return RefreshIndicator(
      onRefresh: ctrl.refreshStatus,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 24),
        children: [
          if (voState.error != null)
            _banner(const Color(0xFFFB7185), Icons.error_outline, voState.error!),
          if (voState.refreshError != null)
            _banner(
              const Color(0xFFF59E0B),
              Icons.warning_amber_rounded,
              voState.refreshError!,
              onDismiss: ctrl.clearBanner,
            ),
          if (voState.lastMessage != null)
            _banner(
              const Color(0xFF10B981),
              Icons.check_circle_outline,
              voState.lastMessage!,
              onDismiss: ctrl.clearBanner,
            ),
          if (voState.loading && b == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 48),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (b != null) ...[
            if (b.multiBlocked) _buildMultiBlockedCard(context, ref, voState),
            _buildServiceHeroCard(context, voState, ctrl, b),
            const SizedBox(height: 10),
            _buildQuickToolsRow(context, ref, voState, b),
            const SizedBox(height: 12),
            _buildLinesHeader(context, b),
            const SizedBox(height: 6),
            ..._buildSortedLineCards(context, ref, voState, b),
            if (voState.lastUssdResult != null &&
                voState.lastUssdResult!.isNotEmpty) ...[
              const SizedBox(height: 4),
              _buildUssdResultCard(context, voState.lastUssdResult!),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildMultiBlockedCard(
    BuildContext context,
    WidgetRef ref,
    VoWifiState voState,
  ) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: const Color(0xFFFB7185).withValues(alpha: 0.12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: const Color(0xFFFB7185).withValues(alpha: 0.40),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.lock_outline, color: Color(0xFFFB7185), size: 18),
                SizedBox(width: 6),
                Text(
                  '副卡切换状态待人工核对',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              '上次多号码切卡结果不明确，请停止服务并确认 SIM 2 当前启用号码后再解除锁定。',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: voState.actionBusy
                  ? null
                  : () => _showAckBlockedDialog(context, ref),
              child: const Text('核对并解除锁定'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildServiceHeroCard(
    BuildContext context,
    VoWifiState voState,
    VoWifiController ctrl,
    VoWifiStatusBundle b,
  ) {
    final effectiveServiceActive =
        voState.serviceStatusStale ? null : b.serviceActiveExplicit;
    final registeredCount = b.lines.where((l) => l.registered).length;
    final totalLines = b.lines.length;
    final scheme = Theme.of(context).colorScheme;

    final Color stateColor;
    final String stateTitle;
    if (effectiveServiceActive == true) {
      stateColor = const Color(0xFF10B981);
      stateTitle = 'mu300-vowifi 运行中';
    } else if (effectiveServiceActive == false) {
      stateColor = const Color(0xFF94A3B8);
      stateTitle = 'mu300-vowifi 已停止';
    } else {
      stateColor = const Color(0xFFF59E0B);
      stateTitle = 'mu300-vowifi 状态未知';
    }

    final Color regTint;
    if (totalLines == 0 || registeredCount == 0) {
      regTint = scheme.onSurfaceVariant;
    } else if (registeredCount == totalLines) {
      regTint = const Color(0xFF10B981);
    } else {
      regTint = const Color(0xFFF59E0B);
    }

    final showStatusLabel = b.statusLabel.isNotEmpty &&
        b.statusLabel != '运行中' &&
        b.statusLabel != '已停止';

    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: stateColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    Icons.wifi_calling_3_rounded,
                    size: 21,
                    color: stateColor,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        stateTitle,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          _voMetaPill(
                            context,
                            '已注册 $registeredCount/$totalLines 路',
                            tint: totalLines > 0 ? regTint : null,
                          ),
                          _voMetaPill(
                            context,
                            b.engineAvailable ? 'ims-go' : '引擎不可用',
                            tint: b.engineAvailable
                                ? null
                                : const Color(0xFFFB7185),
                          ),
                          _voMetaPill(
                            context,
                            b.config.multiEnabled ? '多号模式' : '单号模式',
                          ),
                          if (voState.serviceStatusStale)
                            _voMetaPill(
                              context,
                              '刷新失败，待核实',
                              tint: const Color(0xFFF59E0B),
                            ),
                          if (showStatusLabel)
                            _voMetaPill(context, b.statusLabel),
                        ],
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '刷新状态',
                  visualDensity: VisualDensity.compact,
                  onPressed: ctrl.refreshStatus,
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
              ],
            ),
            if (b.lastError.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFFB7185).withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: const Color(0xFFFB7185).withValues(alpha: 0.30),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: Icon(
                        Icons.error_outline_rounded,
                        size: 14,
                        color: Color(0xFFFB7185),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '最近错误：${b.lastError}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFFFB7185),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const Divider(height: 18, thickness: 0.6),
            Row(
              children: [
                if (effectiveServiceActive == true) ...[
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: FilledButton.tonal(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: voState.actionBusy
                            ? null
                            : () => ctrl.controlService('restart'),
                        child: const Text(
                          '重启服务',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: voState.actionBusy
                            ? null
                            : () => ctrl.reregister(global: true),
                        child: const Text(
                          '重新注册',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 36,
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 36),
                        foregroundColor: const Color(0xFFFB7185),
                        side: BorderSide(
                          color:
                              const Color(0xFFFB7185).withValues(alpha: 0.50),
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: voState.actionBusy
                          ? null
                          : () => ctrl.controlService('stop'),
                      child: const Text('停止', style: TextStyle(fontSize: 12.5)),
                    ),
                  ),
                ] else if (effectiveServiceActive == false) ...[
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: voState.actionBusy
                            ? null
                            : () => ctrl.controlService('start'),
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: const Text(
                          '启动服务',
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                  ),
                ] else ...[
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: voState.actionBusy
                            ? null
                            : () => ctrl.controlService('stop'),
                        child: const Text(
                          '尝试停止',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: FilledButton.tonal(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: ctrl.refreshStatus,
                        child: const Text(
                          '刷新状态',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuickToolsRow(
    BuildContext context,
    WidgetRef ref,
    VoWifiState voState,
    VoWifiStatusBundle b,
  ) {
    final multiSub = b.config.multiEnabled
        ? '已启用 · ${b.config.multiProfiles.length}号'
        : '单号待机';
    return Row(
      children: [
        Expanded(
          child: _buildToolCard(
            context,
            icon: Icons.layers_outlined,
            accent: const Color(0xFF06B6D4),
            title: '多号策略',
            subtitle: multiSub,
            onTap: voState.actionBusy
                ? null
                : () => _showMultiConfigDialog(context, ref, b),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _buildToolCard(
            context,
            icon: Icons.network_check_rounded,
            accent: const Color(0xFF10B981),
            title: '链路诊断',
            subtitle: 'ePDG / SIM',
            onTap: () => showVoWifiDiagnosticsSheet(context),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _buildToolCard(
            context,
            icon: Icons.event_repeat_rounded,
            accent: const Color(0xFF818CF8),
            title: '保号规则',
            subtitle: '周期提醒',
            onTap: () => showVoWifiKeepaliveSheet(context),
          ),
        ),
      ],
    );
  }

  Widget _buildToolCard(
    BuildContext context, {
    required IconData icon,
    required Color accent,
    required String title,
    required String subtitle,
    required VoidCallback? onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Opacity(
          opacity: enabled ? 1.0 : 0.5,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 20, color: accent),
                const SizedBox(height: 5),
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLinesHeader(BuildContext context, VoWifiStatusBundle b) {
    final registeredCount = b.lines.where((l) => l.registered).length;
    final totalLines = b.lines.length;
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        const Text(
          '待机线路',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
        ),
        const SizedBox(width: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '$registeredCount/$totalLines 在线',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        const Spacer(),
        TextButton.icon(
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            minimumSize: Size.zero,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () => _showVoiceMutexInfoDialog(context),
          icon: const Icon(Icons.info_outline_rounded, size: 15),
          label: const Text('互斥说明', style: TextStyle(fontSize: 11.5)),
        ),
      ],
    );
  }

  List<Widget> _buildSortedLineCards(
    BuildContext context,
    WidgetRef ref,
    VoWifiState voState,
    VoWifiStatusBundle b,
  ) {
    final sorted = sortVoWifiLines(b.lines);
    if (sorted.isEmpty) {
      return [
        Card(
          margin: const EdgeInsets.only(bottom: 10),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
            child: Center(
              child: Text(
                '暂无 VoWiFi 线路',
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      ];
    }
    return [
      for (final line in sorted)
        _buildVoWifiLineCard(context, ref, voState, line),
    ];
  }

  Widget _buildUssdResultCard(BuildContext context, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.sms_outlined,
                  size: 16,
                  color: Color(0xFF06B6D4),
                ),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    '最近 USSI/USSD 返回',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton(
                  tooltip: '复制返回内容',
                  visualDensity: VisualDensity.compact,
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: text));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制 USSI/USSD 返回内容')),
                    );
                  },
                  icon: const Icon(Icons.copy_rounded, size: 17),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: SelectableText(
                text,
                style: const TextStyle(fontSize: 12, height: 1.45),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _banner(
    Color color,
    IconData icon,
    String text, {
    VoidCallback? onDismiss,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: EdgeInsets.fromLTRB(12, 8, onDismiss != null ? 4 : 12, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 12))),
          if (onDismiss != null)
            IconButton(
              tooltip: '关闭提示',
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(),
              padding: const EdgeInsets.all(4),
              onPressed: onDismiss,
              icon: Icon(Icons.close_rounded, size: 16, color: color),
            ),
        ],
      ),
    );
  }
}
