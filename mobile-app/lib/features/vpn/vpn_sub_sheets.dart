part of 'vpn_page.dart';

mixin _VpnSubSheetsMixin on _VpnPageStateBase {
  Widget _buildSubsView(BuildContext context, VpnState vpn) {
    final auto = vpn.subAutoState;
    final report = vpn.lastSubRefreshReport;
    final canDelete = vpn.subscriptions.length >= 2;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (auto != null) ...[
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  U30IconBadge(
                    icon: Icons.schedule_rounded,
                    color: auto.enabled
                        ? const Color(0xFF22D3EE)
                        : const Color(0xFF94A3B8),
                    size: 32,
                    iconSize: 17,
                    radius: 9,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              '自动巡检',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                            U30StatusPill(
                              text: auto.enabled ? '已开启' : '已关闭',
                              color: auto.enabled
                                  ? const Color(0xFF34D399)
                                  : const Color(0xFF94A3B8),
                              fontSize: 10,
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '上次 ${auto.lastCheckAt.isNotEmpty ? auto.lastCheckAt : '暂无'} · '
                          '下次 ${auto.enabled ? (auto.nextCheckAt.isNotEmpty ? auto.nextCheckAt : '待定') : '未计划'}',
                          style: TextStyle(
                            fontSize: 11,
                            fontFamily: 'monospace',
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
        ],
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 38,
                child: FilledButton.icon(
                  onPressed: vpn.actionBusy
                      ? null
                      : () =>
                          ref.read(vpnProvider.notifier).refreshSubscriptions(),
                  icon: const Icon(Icons.sync_rounded, size: 17),
                  label: const Text('刷新全部订阅'),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: 38,
              child: OutlinedButton.icon(
                onPressed:
                    vpn.actionBusy ? null : () => _openSubEditSheet(context),
                icon: const Icon(Icons.add_rounded, size: 17),
                label: const Text('添加订阅'),
              ),
            ),
          ],
        ),
        if (report != null) ...[
          const SizedBox(height: 10),
          _buildSubRefreshReportCard(context, report),
        ],
        const SizedBox(height: 10),
        if (vpn.subscriptions.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.all(20),
              child: Text('暂无订阅源，可点击上方「添加订阅」。', textAlign: TextAlign.center),
            ),
          )
        else
          for (final sub in vpn.subscriptions) ...[
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 11, 4, 11),
                child: Row(
                  children: [
                    const U30IconBadge(
                      icon: Icons.rss_feed_rounded,
                      color: Color(0xFF22D3EE),
                      size: 34,
                      iconSize: 18,
                      radius: 10,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  sub.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              if (sub.group.trim().isNotEmpty &&
                                  sub.group.trim() != sub.name.trim()) ...[
                                const SizedBox(width: 6),
                                Flexible(
                                  child: ConstrainedBox(
                                    constraints:
                                        const BoxConstraints(maxWidth: 112),
                                    child: U30StatusPill(
                                      text: sub.group.trim(),
                                      color: const Color(0xFF818CF8),
                                      fontSize: 10,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '${sub.host} · ${sub.count} 节点 · '
                            '${sub.intervalHours > 0 ? '每 ${sub.intervalHours}h' : '手动'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'monospace',
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: '订阅操作',
                      enabled: !vpn.actionBusy,
                      icon: Icon(
                        Icons.more_vert_rounded,
                        size: 20,
                        color: scheme.onSurfaceVariant,
                      ),
                      onSelected: (act) {
                        if (act == 'refresh') {
                          ref
                              .read(vpnProvider.notifier)
                              .refreshSubscriptions(id: sub.id);
                        } else if (act == 'edit') {
                          _openSubEditSheet(context, existing: sub);
                        } else if (act == 'delete') {
                          _confirmRemoveSub(context, sub);
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                            value: 'refresh', child: Text('刷新此订阅')),
                        const PopupMenuItem(value: 'edit', child: Text('编辑订阅')),
                        PopupMenuItem(
                          value: 'delete',
                          enabled: canDelete,
                          child: Text(
                            canDelete ? '删除订阅' : '删除订阅（至少保留 1 个）',
                            style: TextStyle(
                              color: canDelete ? const Color(0xFFFB7185) : null,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
      ],
    );
  }

  Widget _buildSubRefreshReportCard(
    BuildContext context,
    VpnSubRefreshReport report,
  ) {
    final failedCount = report.effectiveFailedIds.length;
    final hasIssue = report.hasAnyFailure;
    final color = hasIssue
        ? const Color(0xFFF59E0B)
        : const Color(0xFF10B981);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  failedCount > 0
                      ? '上次刷新存在失败（更新 ${report.changedIds.length} / 无变化 ${report.unchangedIds.length} / 失败 $failedCount${report.hasMergeFailure ? ' / 合并失败' : ''}）'
                      : (report.hasMergeFailure
                          ? '订阅已更新 ${report.changedIds.length} 项（无变化 ${report.unchangedIds.length} 项），配置合并失败'
                          : (hasIssue
                              ? '上次刷新未成功${report.error.isNotEmpty ? '（${report.error}）' : ''}'
                              : '上次刷新结果（更新 ${report.changedIds.length} / 无变化 ${report.unchangedIds.length}）')),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
          for (final item in report.items)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '• ${item.id}: ${!item.ok ? '失败（${item.error.isNotEmpty ? item.error : '未知错误'}）' : (item.changed ? '已更新（${item.count} 节点）' : '无变化（${item.count} 节点）')}',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11),
              ),
            ),
          if (report.mergedOk != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '融合状态：${report.mergedOk == true ? (report.mergedSkipped ? '无需重新融合' : '融合成功') : '融合失败（${report.mergedError}）'}',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11),
              ),
            ),
          if (report.warning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '提示：${report.warning}',
                style: const TextStyle(fontSize: 11, color: Color(0xFFF59E0B)),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _openSubEditSheet(
    BuildContext context, {
    VpnSubscriptionItem? existing,
  }) async {
    final before = ref.read(connectionProvider);
    final devId = before.activeDeviceId;
    final epoch = before.sessionEpoch;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _SubEditSheet(
        existing: existing,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      ),
    );
    if (saved == true && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(existing != null ? '已提交订阅更新' : '已提交新增订阅'),
        ),
      );
    }
  }

  Future<void> _confirmRemoveSub(
    BuildContext context,
    VpnSubscriptionItem sub,
  ) async {
    final before = ref.read(connectionProvider);
    final devId = before.activeDeviceId;
    final epoch = before.sessionEpoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除订阅'),
        content: Text('确定删除订阅「${sub.name}」并重新融合配置吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFE11D48)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    final after = ref.read(connectionProvider);
    if (after.activeDeviceId != devId || after.sessionEpoch != epoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已切换，已取消删除')),
      );
      return;
    }
    await ref.read(vpnProvider.notifier).removeSubscription(
          sub.id,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
  }

  @override
  Future<void> _openDiagnosticsSheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const _VpnDiagnosticsSheet(),
    );
  }
}

class _SubEditSheet extends ConsumerStatefulWidget {
  const _SubEditSheet({
    this.existing,
    this.expectedDeviceId,
    this.expectedEpoch,
  });

  final VpnSubscriptionItem? existing;
  final String? expectedDeviceId;
  final int? expectedEpoch;

  @override
  ConsumerState<_SubEditSheet> createState() => _SubEditSheetState();
}

class _SubEditSheetState extends ConsumerState<_SubEditSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _groupCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _intervalCtrl;
  String? _inlineErr;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _groupCtrl = TextEditingController(text: e?.group ?? '');
    _urlCtrl = TextEditingController();
    _intervalCtrl = TextEditingController(
      text: (e?.intervalHours ?? 24).toString(),
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _groupCtrl.dispose();
    _urlCtrl.dispose();
    _intervalCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final hours = int.tryParse(_intervalCtrl.text.trim());
    if (hours == null) {
      setState(() => _inlineErr = '刷新间隔需为 0~720 整数小时');
      return;
    }
    final isEdit = widget.existing != null;
    final err = validateVpnSubscriptionInput(
      name: _nameCtrl.text,
      group: _groupCtrl.text,
      url: _urlCtrl.text,
      intervalHours: hours,
      isEdit: isEdit,
    );
    if (err != null) {
      setState(() => _inlineErr = err);
      return;
    }
    setState(() {
      _inlineErr = null;
      _submitting = true;
    });
    final res = await ref.read(vpnProvider.notifier).saveSubscription(
          id: widget.existing?.id,
          isEdit: isEdit,
          name: _nameCtrl.text,
          group: _groupCtrl.text,
          url: _urlCtrl.text,
          intervalHours: hours,
          expectedDeviceId: widget.expectedDeviceId,
          expectedEpoch: widget.expectedEpoch,
        );
    if (!mounted) return;
    setState(() => _submitting = false);
    if (res.ok) {
      Navigator.pop(context, true);
    } else {
      setState(() => _inlineErr = res.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.existing != null;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              isEdit ? '编辑订阅' : '添加订阅',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '订阅名称',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _groupCtrl,
              decoration: const InputDecoration(
                labelText: '策略组名称（不含逗号）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _urlCtrl,
              obscureText: true,
              decoration: InputDecoration(
                labelText: isEdit ? '订阅链接（留空保留原链接）' : 'HTTP/HTTPS 订阅链接',
                helperText: isEdit ? '留空保留原订阅链接；本地账本绝不存储明文 URL' : '本地账本绝不存储明文 URL',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _intervalCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '自动刷新间隔（小时，0=仅手动，最大 720）',
                border: OutlineInputBorder(),
              ),
            ),
            if (_inlineErr != null) ...[
              const SizedBox(height: 8),
              Text(
                _inlineErr!,
                style: const TextStyle(fontSize: 12, color: Color(0xFFFB7185)),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _submitting ? null : () => Navigator.pop(context),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _submitting ? null : _submit,
                  child: Text(_submitting ? '提交中...' : '保存并融合'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
