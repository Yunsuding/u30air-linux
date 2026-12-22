part of 'vowifi_panel.dart';

Future<void> _showMultiConfigDialog(
  BuildContext context,
  WidgetRef ref,
  VoWifiStatusBundle bundle,
) async {
  final conn = ref.read(connectionProvider);
  final devId = conn.activeDeviceId ?? '';
  final epoch = conn.sessionEpoch;
  var enabled = bundle.config.multiEnabled;
  var busyMode = bundle.config.busyCallMode;
  final enabledIds = bundle.multiCandidates
      .where((c) => c.enabled && isValidVoLineId(c.lineId))
      .map((c) => c.lineId)
      .toSet();
  final candidateIds = bundle.multiCandidates.map((c) => c.lineId).toSet();
  final selected = bundle.config.multiProfiles.toSet()..addAll(enabledIds);

  final saved = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlg) {
        final staleIds = selected
            .where((id) => !candidateIds.contains(id))
            .toList();
        final canSave = staleIds.isEmpty &&
            (!enabled ||
                (selected.length >= 2 &&
                    selected.length <= 8 &&
                    enabledIds.every(selected.contains)));
        return AlertDialog(
          title: const Text('多号码待机策略（SIM 2）'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('启用多号码轮询待机'),
                  subtitle: const Text('仅支持 SIM 2 副卡，需选择 2~8 个号码且包含当前启用卡'),
                  value: enabled,
                  onChanged: (v) => setDlg(() {
                    enabled = v;
                    if (v) selected.addAll(enabledIds);
                  }),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  value: busyMode,
                  decoration: const InputDecoration(
                    labelText: '忙时来电策略',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: const [
                    DropdownMenuItem(value: 'reject', child: Text('直接拒接')),
                    DropdownMenuItem(
                      value: 'record',
                      child: Text('仅本地静音录音（需白名单）'),
                    ),
                  ],
                  onChanged: (v) {
                    if (v != null) setDlg(() => busyMode = v);
                  },
                ),
                const SizedBox(height: 12),
                const Text(
                  '候选 eSIM 号码：',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                if (bundle.multiCandidates.isEmpty)
                  const Text(
                    '未读取到 SIM 2 候选列表，请先在 eSIM 页面刷新 SIM 2。',
                    style: TextStyle(fontSize: 12, color: Color(0xFFF59E0B)),
                  )
                else
                  for (final cand in bundle.multiCandidates)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: selected.contains(cand.lineId),
                      onChanged: ((enabled && cand.enabled) ||
                              (!cand.available && !selected.contains(cand.lineId)))
                          ? null
                          : (checked) {
                              setDlg(() {
                                if (checked == true) {
                                  selected.add(cand.lineId);
                                } else {
                                  selected.remove(cand.lineId);
                                }
                              });
                            },
                      title: Text(
                        cand.label.isNotEmpty ? cand.label : cand.iccidMasked,
                        style: const TextStyle(fontSize: 13),
                      ),
                      subtitle: Text(
                        [
                          cand.iccidMasked,
                          if (cand.phone.isNotEmpty) cand.phone,
                          if (cand.enabled) '当前已启用（必选）',
                          if (!cand.available) '暂不可用',
                        ].join(' · '),
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                for (final staleId in staleIds)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    value: selected.contains(staleId),
                    onChanged: (checked) {
                      setDlg(() {
                        if (checked == true) {
                          selected.add(staleId);
                        } else {
                          selected.remove(staleId);
                        }
                      });
                    },
                    title: Text(
                      '已失效历史号码 #${staleId.length > 6 ? staleId.substring(0, 6) : staleId}',
                      style: const TextStyle(
                        fontSize: 13,
                        color: Color(0xFFFB7185),
                      ),
                    ),
                    subtitle: const Text(
                      '该号码已不在当前 SIM 2 候选中，请取消勾选后再保存',
                      style: TextStyle(fontSize: 11),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: canSave ? () => Navigator.pop(ctx, true) : null,
              child: const Text('保存策略'),
            ),
          ],
        );
      },
    ),
  );
  if (saved != true || !context.mounted) return;
  final live = ref.read(connectionProvider);
  if (!live.isAuthenticated ||
      live.activeDeviceId != devId ||
      live.sessionEpoch != epoch) {
    return;
  }
  final res = await ref.read(vowifiProvider.notifier).saveMultiConfig(
        multiEnabled: enabled,
        multiProfiles: selected.toList(),
        busyCallMode: busyMode,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(res.message)),
  );
}

Future<void> _showAckBlockedDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final conn = ref.read(connectionProvider);
  final devId = conn.activeDeviceId ?? '';
  final epoch = conn.sessionEpoch;
  final refreshed = await ref.read(vowifiProvider.notifier).refreshStatus();
  if (!context.mounted) return;
  final afterRefresh = ref.read(connectionProvider);
  if (!afterRefresh.isAuthenticated ||
      afterRefresh.activeDeviceId != devId ||
      afterRefresh.sessionEpoch != epoch) {
    return;
  }
  final voSnap = ref.read(vowifiProvider);
  final bundle = voSnap.bundle;
  if (!refreshed || voSnap.serviceStatusStale || bundle == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('未能刷新最新状态，请稍后重试')),
    );
    return;
  }
  if (!bundle.isServiceConfirmedStopped) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('未能确认 VoWiFi 服务已停止，请先停止服务并刷新')),
    );
    return;
  }
  if (!bundle.multiBlocked) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('当前未处于副卡切换锁定状态')),
    );
    return;
  }
  final validCandidates = bundle.multiCandidates
      .where((c) => isValidVoLineId(c.lineId) && (c.enabled || c.available))
      .toList();
  String? pickedId; // Never pre-select; require explicit human verification.
  var confirmedChecked = false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlg) => AlertDialog(
        title: const Text('解除副卡切换锁定'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '上次副卡切换结果不明确。VoWiFi 服务已停止，请人工核对并手动选择 SIM 2 当前实际启用的号码：',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 10),
            if (validCandidates.isEmpty)
              const Text('无候选号码，请先刷新 eSIM SIM 2 列表')
            else
              DropdownButtonFormField<String>(
                value: pickedId,
                hint: const Text('请手动选择当前启用号码'),
                decoration: const InputDecoration(
                  labelText: '当前实际启用号码',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                items: validCandidates
                    .map(
                      (c) => DropdownMenuItem(
                        value: c.lineId,
                        child: Text(
                          c.enabled
                              ? '${c.label.isNotEmpty ? c.label : c.iccidMasked}（已启用）'
                              : (c.label.isNotEmpty ? c.label : c.iccidMasked),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                    .toList(),
                onChanged: (v) => setDlg(() => pickedId = v),
              ),
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: confirmedChecked,
              onChanged: (v) => setDlg(() => confirmedChecked = v == true),
              title: const Text(
                '我已确认服务已停止，并已人工核对副卡当前实际启用号码',
                style: TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: (pickedId == null || !confirmedChecked)
                ? null
                : () => Navigator.pop(ctx, true),
            child: const Text('确认解锁'),
          ),
        ],
      ),
    ),
  );
  if (confirmed != true || pickedId == null || !context.mounted) return;
  final live = ref.read(connectionProvider);
  if (!live.isAuthenticated ||
      live.activeDeviceId != devId ||
      live.sessionEpoch != epoch) {
    return;
  }
  final voAfter = ref.read(vowifiProvider);
  if (voAfter.serviceStatusStale ||
      voAfter.bundle?.isServiceConfirmedStopped != true) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('VoWiFi 服务状态已过期或未确认停止，请重新刷新核对')),
    );
    return;
  }
  final res = await ref.read(vowifiProvider.notifier).acknowledgeMultiBlocked(
        pickedId!,
        manualVerified: confirmedChecked,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(res.message)),
  );
}

Future<void> _showUssiDialog(
  BuildContext context,
  WidgetRef ref,
  VoWifiLineStatus line,
) async {
  final conn = ref.read(connectionProvider);
  final devId = conn.activeDeviceId ?? '';
  final epoch = conn.sessionEpoch;
  final frozenIccid = line.iccidMasked;
  final frozenSlot = line.slot;
  final frozenMsisdn = line.msisdn;
  final frozenCarrier = line.carrier;
  final ctrl = TextEditingController();
  var action = 'send';
  bool? submit;
  var code = '';
  try {
    submit = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text('USSI 查询 · ${line.displayLabel}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                value: action,
                decoration: const InputDecoration(
                  labelText: '操作类型',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                items: const [
                  DropdownMenuItem(value: 'send', child: Text('发起指令 (send)')),
                  DropdownMenuItem(value: 'reply', child: Text('回复菜单 (reply)')),
                  DropdownMenuItem(value: 'close', child: Text('关闭会话 (close)')),
                ],
                onChanged: (v) {
                  if (v != null) {
                    setDlg(() {
                      action = v;
                      if (action == 'close') ctrl.clear();
                    });
                  }
                },
              ),
              if (action != 'close') ...[
                const SizedBox(height: 10),
                TextField(
                  controller: ctrl,
                  decoration: const InputDecoration(
                    labelText: 'USSI 代码（例如 *100#）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('发送'),
            ),
          ],
        ),
      ),
    );
    if (submit == true && action != 'close') {
      code = ctrl.text;
    }
  } finally {
    ctrl.clear();
    ctrl.dispose();
  }
  if (submit != true || !context.mounted) return;
  final live = ref.read(connectionProvider);
  if (!live.isAuthenticated ||
      live.activeDeviceId != devId ||
      live.sessionEpoch != epoch) {
    return;
  }
  final res = await ref.read(vowifiProvider.notifier).sendVoWifiUssi(
        lineId: line.lineId,
        action: action,
        code: action == 'close' ? '' : code,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        expectedIccid: frozenIccid,
        expectedSlot: frozenSlot,
        expectedMsisdn: frozenMsisdn,
        expectedCarrier: frozenCarrier,
      );
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(res.message)),
  );
}
