import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/state/connection_controller.dart';
import '../phase4d_backend/vowifi_keepalive_controller.dart';
import '../phase4d_models.dart';
import 'vowifi_keepalive_editor_page.dart';

Future<void> showVoWifiKeepaliveSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => const VoWifiKeepaliveSheet(),
  );
}

class VoWifiKeepaliveSheet extends ConsumerStatefulWidget {
  const VoWifiKeepaliveSheet({super.key});

  @override
  ConsumerState<VoWifiKeepaliveSheet> createState() =>
      _VoWifiKeepaliveSheetState();
}

class _VoWifiKeepaliveSheetState extends ConsumerState<VoWifiKeepaliveSheet> {
  late final String _expectedDeviceId;
  late final int _expectedEpoch;

  @override
  void initState() {
    super.initState();
    final conn = ref.read(connectionProvider);
    _expectedDeviceId = conn.activeDeviceId ?? '';
    _expectedEpoch = conn.sessionEpoch;
    Future.microtask(() {
      if (!mounted) return;
      final live = ref.read(connectionProvider);
      if (live.isAuthenticated &&
          live.activeDeviceId == _expectedDeviceId &&
          live.sessionEpoch == _expectedEpoch) {
        ref.read(vowifiKeepaliveProvider.notifier).refresh(silent: true);
      }
    });
  }

  ({String label, Color color}) _statusMeta(String status) {
    switch (status.toLowerCase()) {
      case 'overdue':
        return (label: '已到期', color: const Color(0xFFEF4444));
      case 'urgent':
        return (label: '紧急', color: const Color(0xFFF97316));
      case 'soon':
        return (label: '临期', color: const Color(0xFFF59E0B));
      case 'disabled':
        return (label: '已停用', color: const Color(0xFF94A3B8));
      default:
        return (label: '正常', color: const Color(0xFF10B981));
    }
  }

  Future<void> _openEditor({KeepaliveRuleItem? initial}) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => VoWifiKeepaliveEditorPage(
          expectedDeviceId: _expectedDeviceId,
          expectedEpoch: _expectedEpoch,
          initialRule: initial,
        ),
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
      initialChildSize: 0.72,
      maxChildSize: 0.92,
      minChildSize: 0.45,
      builder: (ctx, scrollCtrl) {
        if (sessionChanged) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('设备会话已切换，已隐藏原设备的保号规则'),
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

        final st = ref.watch(vowifiKeepaliveProvider);
        final ctrl = ref.read(vowifiKeepaliveProvider.notifier);

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
              child: Row(
                children: [
                  const Icon(Icons.event_repeat_rounded, color: Color(0xFF10B981)),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '保号规则与打卡',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新规则',
                    onPressed: st.loading ? null : () => ctrl.refresh(),
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: st.saving ? null : () => _openEditor(),
                    icon: const Icon(Icons.add_rounded, size: 16),
                    label: const Text('新增规则'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: st.loading && st.items.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      controller: scrollCtrl,
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
                      children: [
                        if (st.error != null && st.error!.isNotEmpty)
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFB7185).withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: const Color(0xFFFB7185).withValues(alpha: 0.35),
                              ),
                            ),
                            child: Text(st.error!, style: const TextStyle(fontSize: 12)),
                          ),
                        if (st.lastMessage != null && st.lastMessage!.isNotEmpty)
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: const Color(0xFF10B981).withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: const Color(0xFF10B981).withValues(alpha: 0.35),
                              ),
                            ),
                            child: Text(
                              st.lastMessage!,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        if (st.items.isEmpty)
                          const Card(
                            child: Padding(
                              padding: EdgeInsets.all(20),
                              child: Center(
                                child: Text('暂无保号规则，点击右上角「新增规则」添加'),
                              ),
                            ),
                          )
                        else
                          for (final item in st.items)
                            _buildRuleCard(context, st, ctrl, item),
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildRuleCard(
    BuildContext context,
    KeepaliveListState st,
    VoWifiKeepaliveController ctrl,
    KeepaliveRuleItem item,
  ) {
    final meta = _statusMeta(item.status);
    final subtitleParts = <String>[
      if (item.iccidMasked.isNotEmpty) item.iccidMasked,
      if (item.phone.isNotEmpty) item.phone,
      '周期 ${item.cycleDays} 天',
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    item.label,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 14,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: meta.color.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    item.enabled
                        ? '${meta.label} · 剩 ${item.daysLeft} 天'
                        : meta.label,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: meta.color,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              subtitleParts.join(' · '),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 2),
            Text(
              '上次活跃：${item.lastActivity} · 到期：${item.dueDate}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (item.note.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(item.note, style: const TextStyle(fontSize: 12)),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilledButton.tonalIcon(
                  onPressed: st.saving
                      ? null
                      : () async {
                          final r = await ctrl.touchRule(
                            key: item.key,
                            expectedDeviceId: _expectedDeviceId,
                            expectedEpoch: _expectedEpoch,
                          );
                          if (!mounted) return;
                          ScaffoldMessenger.of(this.context).showSnackBar(
                            SnackBar(content: Text(r.message)),
                          );
                        },
                  icon: const Icon(Icons.check_circle_outline, size: 16),
                  label: const Text('今日打卡'),
                ),
                OutlinedButton.icon(
                  onPressed: st.saving ? null : () => _openEditor(initial: item),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('编辑'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
