part of 'push_center_page.dart';

mixin _PushCardRouteSheetMixin on _PushCenterPageStateBase {
  Widget _buildCardRoutesSection(BuildContext context, PushCenterState st) {
    final cands = st.cardCandidates;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '单卡独立转发路由',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              '未配置独立通道的卡片自动跟随全局推送规则。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            if (cands.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('暂无可用卡片候选', style: TextStyle(fontSize: 12, color: Colors.grey)),
              )
            else
              for (final cand in cands)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    cand.routeConfigured
                        ? Icons.alt_route_rounded
                        : Icons.sim_card_outlined,
                    size: 18,
                    color: cand.route?.active == true
                        ? const Color(0xFF22D3EE)
                        : Colors.grey,
                  ),
                  title: Text(
                    cand.label.isNotEmpty
                        ? cand.label
                        : (cand.phone.isNotEmpty ? cand.phone : cand.iccidMasked),
                    style: const TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(
                    '${cand.iccidMasked}${cand.slot > 0 ? ' · SIM ${cand.slot}' : ''}'
                    ' · ${cand.route?.active == true ? '独立转发中' : (cand.routeConfigured ? '已配置未启用' : '跟随全局')}',
                    style: const TextStyle(fontSize: 11),
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded, size: 18),
                  onTap: () => _openCardRouteSheet(context, cand),
                ),
          ],
        ),
      ),
    );
  }

  Future<void> _openCardRouteSheet(
    BuildContext context,
    CardPushCandidate cand,
  ) async {
    final conn = ref.read(connectionProvider);
    final devId = _editDeviceId ?? conn.activeDeviceId ?? '';
    final epoch = _editEpoch ?? conn.sessionEpoch;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _CardRouteEditSheet(
        candidate: cand,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      ),
    );
  }
}

class _CardRouteEditSheet extends ConsumerStatefulWidget {
  const _CardRouteEditSheet({
    required this.candidate,
    required this.expectedDeviceId,
    required this.expectedEpoch,
  });

  final CardPushCandidate candidate;
  final String expectedDeviceId;
  final int expectedEpoch;

  @override
  ConsumerState<_CardRouteEditSheet> createState() => _CardRouteEditSheetState();
}

class _CardRouteEditSheetState extends ConsumerState<_CardRouteEditSheet> {
  late final TextEditingController _labelCtrl;
  final _whUrlCtrl = TextEditingController();
  final _whSecretCtrl = TextEditingController();
  late final TextEditingController _tgChatCtrl;
  late final TextEditingController _tgBaseCtrl;
  final _tgTokenCtrl = TextEditingController();

  late bool _enabled;
  bool _clearWh = false;
  bool _clearWhSec = false;
  bool _clearTg = false;
  bool _clearTgTok = false;
  bool _saving = false;
  String? _inlineErr;

  @override
  void initState() {
    super.initState();
    final r = widget.candidate.route;
    _enabled = r?.enabled ?? true;
    _labelCtrl = TextEditingController(
      text: r?.label.isNotEmpty == true ? r!.label : widget.candidate.label,
    );
    _tgChatCtrl = TextEditingController(text: r?.tgChatId ?? '');
    _tgBaseCtrl = TextEditingController(text: r?.tgApiBase ?? '');
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    _whUrlCtrl.dispose();
    _whSecretCtrl.dispose();
    _tgChatCtrl.dispose();
    _tgBaseCtrl.dispose();
    _tgTokenCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _inlineErr = null;
    });
    final res = await ref.read(pushCenterProvider.notifier).saveCardRoute(
          cardId: widget.candidate.cardId,
          enabled: _enabled,
          label: _labelCtrl.text,
          webhookUrl: _whUrlCtrl.text,
          webhookSecret: _whSecretCtrl.text,
          clearWebhook: _clearWh,
          clearWebhookSecret: _clearWhSec,
          tgChatId: _tgChatCtrl.text,
          tgApiBase: _tgBaseCtrl.text,
          tgBotToken: _tgTokenCtrl.text,
          clearTg: _clearTg,
          clearTgToken: _clearTgTok,
          expectedDeviceId: widget.expectedDeviceId,
          expectedEpoch: widget.expectedEpoch,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    if (res.ok) {
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
    } else {
      setState(() => _inlineErr = res.message);
    }
  }

  Future<void> _delete() async {
    setState(() {
      _saving = true;
      _inlineErr = null;
    });
    final res = await ref.read(pushCenterProvider.notifier).deleteCardRoute(
          widget.candidate.cardId,
          expectedDeviceId: widget.expectedDeviceId,
          expectedEpoch: widget.expectedEpoch,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    if (res.ok) {
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
    } else {
      setState(() => _inlineErr = res.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (next.activeDeviceId != widget.expectedDeviceId ||
          next.sessionEpoch != widget.expectedEpoch ||
          !next.isAuthenticated) {
        _whUrlCtrl.clear();
        _whSecretCtrl.clear();
        _tgTokenCtrl.clear();
      }
    });
    final c = widget.candidate;
    final r = c.route;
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
              '单卡独立路由 · ${c.iccidMasked}',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启用独立转发通道'),
              value: _enabled,
              onChanged: _saving ? null : (v) => setState(() => _enabled = v),
            ),
            TextField(
              controller: _labelCtrl,
              decoration: const InputDecoration(labelText: '卡片备注', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _whUrlCtrl,
              obscureText: true,
              enabled: !_clearWh,
              decoration: InputDecoration(
                labelText: '独立 Webhook URL（留空保留）',
                helperText: r?.webhookConfigured == true ? '已配置：${r!.webhookPreview}' : '未配置',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _whSecretCtrl,
              obscureText: true,
              enabled: !_clearWh && !_clearWhSec,
              decoration: InputDecoration(
                labelText: 'Webhook Secret（留空保留）',
                helperText: r?.webhookSecretSet == true ? '已设置' : '未设置',
                border: const OutlineInputBorder(),
              ),
            ),
            Wrap(
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: _clearWh,
                      onChanged: r?.webhookConfigured == true
                          ? (v) => setState(() => _clearWh = v == true)
                          : null,
                    ),
                    const Text('清除 Webhook', style: TextStyle(fontSize: 12)),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: _clearWhSec,
                      onChanged: r?.webhookSecretSet == true && !_clearWh
                          ? (v) => setState(() => _clearWhSec = v == true)
                          : null,
                    ),
                    const Text('清除 Secret', style: TextStyle(fontSize: 12)),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _tgChatCtrl,
              enabled: !_clearTg,
              decoration: const InputDecoration(labelText: '独立 TG Chat ID', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _tgTokenCtrl,
              obscureText: true,
              enabled: !_clearTg && !_clearTgTok,
              decoration: InputDecoration(
                labelText: '独立 TG Bot Token（留空复用全局或原值）',
                helperText: r?.tgTokenSet == true ? '已保存：${r!.tgTokenPreview}' : (r?.tgUsesGlobalToken == true ? '当前复用全局 Token' : '未设置'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _tgBaseCtrl,
              enabled: !_clearTg,
              decoration: const InputDecoration(labelText: '独立 TG API 地址（可选）', border: OutlineInputBorder()),
            ),
            Wrap(
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: _clearTg,
                      onChanged: r?.tgConfigured == true || (r?.tgChatId.isNotEmpty ?? false)
                          ? (v) => setState(() => _clearTg = v == true)
                          : null,
                    ),
                    const Text('清除 TG', style: TextStyle(fontSize: 12)),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: _clearTgTok,
                      onChanged: r?.tgTokenSet == true && !_clearTg
                          ? (v) => setState(() => _clearTgTok = v == true)
                          : null,
                    ),
                    const Text('清除独立 Token', style: TextStyle(fontSize: 12)),
                  ],
                ),
              ],
            ),
            if (_inlineErr != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(_inlineErr!, style: const TextStyle(fontSize: 12, color: Color(0xFFFB7185))),
              ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (c.routeConfigured) ...[
                  TextButton(
                    onPressed: _saving ? null : _delete,
                    child: const Text('移除独立路由', style: TextStyle(color: Color(0xFFFB7185))),
                  ),
                  TextButton(
                    onPressed: _saving
                        ? null
                        : () async {
                            final res = await ref
                                .read(pushCenterProvider.notifier)
                                .testPush(
                                  cardId: c.cardId,
                                  expectedDeviceId: widget.expectedDeviceId,
                                  expectedEpoch: widget.expectedEpoch,
                                );
                            if (!mounted) return;
                            setState(() => _inlineErr = res.ok ? null : res.message);
                            if (res.ok && context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
                            }
                          },
                    child: const Text('测试推送'),
                  ),
                  TextButton(
                    onPressed: _saving
                        ? null
                        : () async {
                            final res = await ref
                                .read(pushCenterProvider.notifier)
                                .testTgBot(
                                  cardId: c.cardId,
                                  draftToken: _tgTokenCtrl.text,
                                  draftApiBase: _tgBaseCtrl.text,
                                  expectedDeviceId: widget.expectedDeviceId,
                                  expectedEpoch: widget.expectedEpoch,
                                );
                            if (!mounted) return;
                            setState(() => _inlineErr = res.ok ? null : res.message);
                            if (res.ok && context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
                            }
                          },
                    child: const Text('测试 Bot'),
                  ),
                ],
                FilledButton(
                  onPressed: _saving ? null : _save,
                  child: Text(_saving ? '保存中...' : '保存路由'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
