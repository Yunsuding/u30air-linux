part of 'esim_page.dart';

mixin _EsimPageCardsMixin on _EsimPageStateBase {
  Future<void> _confirmMutateProfile(
    String verb,
    EuiccProfileItem profile,
    EuiccOverviewData ov,
  ) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final slot = ov.slot;
    final eid = ov.chip?.eid ?? '';
    final labels = {
      'enable': ('启用号码', '确认在 SIM $slot 启用「${profile.displayTitle}」？启用后将触发副卡槽软复位。'),
      'disable': ('停用号码', '确认在 SIM $slot 停用「${profile.displayTitle}」？'),
      'delete': (
        '永久删除号码',
        '即将从 SIM $slot eUICC 芯片永久删除「${profile.displayTitle}」(${profile.iccidMasked})！'
            '${profile.enabled ? '\n注意：该号码当前为启用状态，服务端会先尝试停用再删除。' : ''}'
            '\n此操作不可撤销。',
      ),
    };
    final info = labels[verb]!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(info.$1),
        content: Text(info.$2),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: verb == 'delete'
                ? FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFEF4444),
                  )
                : null,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(verb == 'delete' ? '永久删除' : '确认'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final res = await ref.read(esimProvider.notifier).mutateProfile(
          verb: verb,
          profile: profile,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
          expectedSlot: slot,
          expectedEid: eid,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.message)),
    );
  }

  Future<void> _editNicknameAndPhone(
    EuiccProfileItem profile,
    EuiccOverviewData ov,
  ) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final slot = ov.slot;
    final eid = ov.chip?.eid ?? '';
    final edited = await showDialog<({String nickname, String phone})?>(
      context: context,
      builder: (_) => _EditProfileDialog(
        title: '编辑信息 · ${profile.iccidMasked}',
        initialNickname: profile.nickname,
        initialPhone: profile.phone,
      ),
    );
    if (edited == null || !mounted) return;
    final ctrl = ref.read(esimProvider.notifier);
    if (edited.nickname.trim() != profile.nickname.trim()) {
      final r1 = await ctrl.updateNickname(
        profile,
        edited.nickname,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        expectedSlot: slot,
        expectedEid: eid,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(r1.message)),
      );
      if (!r1.ok) return;
    }
    final live = ref.read(connectionProvider);
    if (live.activeDeviceId != devId || live.sessionEpoch != epoch) return;
    if (edited.phone.trim() != profile.phone.trim()) {
      final r2 = await ctrl.updatePhone(
        profile,
        edited.phone,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        expectedSlot: slot,
        expectedEid: eid,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(r2.message)),
      );
    }
  }

  @override
  Future<void> _confirmRemoveAllNotifications(EuiccOverviewData ov) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final slot = ov.slot;
    final eid = ov.chip?.eid ?? '';
    final rawMasked = ov.chip?.eidMasked ?? '';
    final maskedEid = rawMasked.isNotEmpty ? rawMasked : maskEuiccEid(eid);
    final expectedSeqs = ov.notifications.map((n) => n.seq).toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认清理全部回执'),
        content: Text('将从 SIM $slot 芯片（$maskedEid）中移除全部 ${expectedSeqs.length} 条待处理回执记录。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认清理'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final r = await ref.read(esimProvider.notifier).removeNotification(
          'all',
          expectedDeviceId: devId,
          expectedEpoch: epoch,
          expectedSlot: slot,
          expectedEid: eid,
          expectedNotifSeqs: expectedSeqs,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(r.message)));
  }

  Widget _buildChipHeroCard(BuildContext context, EuiccOverviewData ov) {
    final chip = ov.chip!;
    final cap = chip.capacity;
    final ratio = (cap.usedPctEst / 100).clamp(0.0, 1.0);
    final cacheTag = ov.refreshing
        ? '刷新中'
        : (ov.stale ? '过期缓存' : (ov.cached ? '缓存' : '实时'));
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.memory_rounded, color: Color(0xFF06B6D4)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    cap.tierLabel,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFF06B6D4).withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    cacheTag,
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xFF22D3EE),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'EID：${chip.eidMasked.isNotEmpty ? chip.eidMasked : maskEuiccEid(chip.eid)}',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(fontFamily: 'monospace'),
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(value: ratio, minHeight: 7),
            const SizedBox(height: 6),
            Text(
              '可用 ${cap.freeKb.toStringAsFixed(1)} KB / 估总 ${cap.totalKbEst.toStringAsFixed(1)} KB · 约可再写 ${cap.estProfilesRemaining} 个号',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (chip.defaultSmdp.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                '默认 SM-DP+：${chip.defaultSmdp}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDownloadJobCard(
    BuildContext context,
    EsimState state,
    EuiccDownloadJob job,
    EsimController ctrl,
  ) {
    final conn = ref.read(connectionProvider);
    final color = job.needsConfirmation
        ? const Color(0xFFF59E0B)
        : (job.running
            ? const Color(0xFF06B6D4)
            : (job.ok == true
                ? const Color(0xFF10B981)
                : const Color(0xFFFB7185)));
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      color: color.withValues(alpha: 0.1),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (job.running)
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  Icon(Icons.info_outline_rounded, size: 18, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    job.needsConfirmation
                        ? '写卡结果待人工核实（SIM ${job.slot}）'
                        : '写卡任务 · ${job.phase}（SIM ${job.slot}）',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
                Text(
                  '${job.apduCount} APDU · ${job.elapsedSec}s',
                  style: const TextStyle(fontSize: 11),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(job.msg.isNotEmpty ? job.msg : job.error),
            if (job.warning.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                job.warning,
                style: const TextStyle(fontSize: 12, color: Color(0xFFF59E0B)),
              ),
            ],
            if (job.logs.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                job.logs
                    .skip(job.logs.length > 5 ? job.logs.length - 5 : 0)
                    .join('\n'),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(fontFamily: 'monospace', fontSize: 11),
              ),
            ],
            if (!job.running &&
                (job.phase == 'unknown' ||
                    job.phase == 'unconfirmed' ||
                    job.needsConfirmation)) ...[
              const SizedBox(height: 10),
              OutlinedButton(
                onPressed: (state.verifyingJob || state.busy)
                    ? null
                    : ctrl.resumeDownloadPoll,
                child: const Text('重试查询状态'),
              ),
            ],
            if (state.verifiedSlotOverview != null &&
                state.verifiedSlotOverview!.slot == job.slot) ...[
              const SizedBox(height: 8),
              Text(
                '已读 SIM ${job.slot} 核验结果：${state.verifiedSlotOverview!.profiles.length} 个号码'
                '（${state.verifiedSlotOverview!.profilesOk ? '列表已完整校验' : '列表未完整校验'}）',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (job.needsConfirmation) ...[
              const SizedBox(height: 10),
              Builder(
                builder: (_) {
                  final canAck = state.canAcknowledgeJob(
                    deviceId: conn.activeDeviceId,
                    epoch: conn.sessionEpoch,
                  );
                  return Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      OutlinedButton(
                        onPressed:
                            (state.verifyingJob || state.busy || job.running)
                                ? null
                                : ctrl.verifyDownloadSlot,
                        child: Text(
                          state.verifyingJob
                              ? '核对 SIM ${job.slot} 中…'
                              : '强制刷新核对 SIM ${job.slot}',
                        ),
                      ),
                      FilledButton(
                        onPressed: !canAck
                            ? null
                            : () async {
                                final r = await ctrl.acknowledgeDownload(
                                  expectedDeviceId: conn.activeDeviceId,
                                  expectedEpoch: conn.sessionEpoch,
                                  expectedOpId: job.operationId,
                                  expectedSlot: job.slot,
                                );
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(r.message)),
                                );
                              },
                        child: Text(
                          canAck ? '已人工核实，解除锁定' : '需先完成本机芯片比对',
                        ),
                      ),
                    ],
                  );
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildOpJobCard(BuildContext context, EuiccOpJob op) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '正在执行 ${op.verb} · ${op.apduCount} APDU',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(op.msg, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }

  @override
  Widget _buildProfileCard(
    BuildContext context,
    EuiccOverviewData ov,
    EuiccProfileItem p,
    bool locked,
  ) {
    final canEnable = canMutateProfileOnSlot(
      slot: ov.slot,
      activeDataSlot: ov.activeDataSlot,
      verb: 'enable',
      profileEnabled: p.enabled,
      enabledExplicit: p.enabledExplicit,
      profilesOk: ov.profilesOk,
      enabledIccid: ov.enabledIccid,
      profileIccid: p.iccid,
    );
    final canDisable = canMutateProfileOnSlot(
      slot: ov.slot,
      activeDataSlot: ov.activeDataSlot,
      verb: 'disable',
      profileEnabled: p.enabled,
      enabledExplicit: p.enabledExplicit,
      profilesOk: ov.profilesOk,
      enabledIccid: ov.enabledIccid,
      profileIccid: p.iccid,
    );
    final canDelete = canMutateProfileOnSlot(
      slot: ov.slot,
      activeDataSlot: ov.activeDataSlot,
      verb: 'delete',
      profileEnabled: p.enabled,
      enabledExplicit: p.enabledExplicit,
      profilesOk: ov.profilesOk,
      enabledIccid: ov.enabledIccid,
      profileIccid: p.iccid,
    );

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  p.regionFlag.isNotEmpty ? p.regionFlag : '📶',
                  style: const TextStyle(fontSize: 20),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        p.displayTitle,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        '${p.provider} · ${p.iccidMasked}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: (p.enabledExplicit == null
                            ? const Color(0xFFF59E0B)
                            : (p.enabled
                                ? const Color(0xFF10B981)
                                : const Color(0xFF94A3B8)))
                        .withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    p.enabledExplicit == null
                        ? '状态未知'
                        : (p.enabled ? '已启用' : '未启用'),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: p.enabledExplicit == null
                          ? const Color(0xFFF59E0B)
                          : (p.enabled
                              ? const Color(0xFF34D399)
                              : const Color(0xFF94A3B8)),
                    ),
                  ),
                ),
              ],
            ),
            if (p.phone.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                '手机号：${p.phone}',
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(fontFamily: 'monospace'),
              ),
            ],
            Builder(
              builder: (_) {
                final mask = p.iccidMasked.trim();
                final uniqueOnChip = mask.isNotEmpty &&
                    ov.profiles.where((x) => x.iccidMasked.trim() == mask).length == 1;
                final rule = uniqueOnChip ? _uniqueKeepalive[mask] : null;
                if (rule == null || !rule.enabled) {
                  return const SizedBox.shrink();
                }
                final expired = rule.daysLeft <= 0;
                final soon = rule.daysLeft <= 15;
                final badgeColor = expired
                    ? const Color(0xFFFB7185)
                    : (soon ? const Color(0xFFF59E0B) : const Color(0xFF10B981));
                final label = expired ? '保号已到期' : '保号剩 ${rule.daysLeft} 天';
                return Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => showVoWifiKeepaliveSheet(context),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: badgeColor.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.event_repeat_rounded,
                            size: 13,
                            color: badgeColor,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            label,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: badgeColor,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (!p.enabled)
                  FilledButton.tonal(
                    onPressed: (locked || !canEnable)
                        ? null
                        : () => _confirmMutateProfile('enable', p, ov),
                    child: const Text('启用'),
                  )
                else
                  OutlinedButton(
                    onPressed: (locked || !canDisable)
                        ? null
                        : () => _confirmMutateProfile('disable', p, ov),
                    child: const Text('停用'),
                  ),
                OutlinedButton(
                  onPressed: locked ? null : () => _editNicknameAndPhone(p, ov),
                  child: const Text('备注/号码'),
                ),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFFB7185),
                  ),
                  onPressed: (locked || !canDelete)
                      ? null
                      : () => _confirmMutateProfile('delete', p, ov),
                  child: const Text('删除'),
                ),
              ],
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
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
          if (actionLabel != null && onAction != null)
            TextButton(
              onPressed: onAction,
              child: Text(actionLabel, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }
}
