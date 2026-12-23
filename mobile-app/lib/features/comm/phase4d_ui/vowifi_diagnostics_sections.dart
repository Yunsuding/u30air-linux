part of 'vowifi_diagnostics_sheet.dart';

mixin _VoWifiDiagnosticsSections on ConsumerState<VoWifiDiagnosticsSheet> {
  void _showMsg(String msg);
  Widget _kvRow(String label, String value);
  Widget _banner(Color color, IconData icon, String text);
  int get _simSlot;
  set _simSlot(int v);
  TextEditingController get _hostCtrl;
  bool get _hostSeeded;
  set _hostSeeded(bool v);
  Set<String> get _modes;
  String get _ipFamily;
  set _ipFamily(String v);
  set _selectedLineId(String v);
  String get _entitlementLineId;
  set _entitlementLineId(String v);

  Widget _buildSimCheckCard(
    VoWifiDiagnosticsState diag,
    VoWifiDiagnosticsController ctrl,
  ) {
    final res = diag.simCheck;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.sim_card_alert_outlined, size: 18, color: Color(0xFF22D3EE)),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '1. 只读 SIM 身份核查（单次 AT，不自动重试）',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                SegmentedButton<int>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(value: 1, label: Text('SIM 1')),
                    ButtonSegment(value: 2, label: Text('SIM 2')),
                  ],
                  selected: {_simSlot},
                  onSelectionChanged: diag.simChecking
                      ? null
                      : (s) => setState(() => _simSlot = s.first),
                ),
                const Spacer(),
                FilledButton.tonalIcon(
                  onPressed: diag.simChecking
                      ? null
                      : () async {
                          final r = await ctrl.runSimCheck(slot: _simSlot);
                          if (!mounted) return;
                          final latest = ref.read(vowifiDiagnosticsProvider).simCheck;
                          if (!_hostSeeded &&
                              latest != null &&
                              latest.epdgFqdn.isNotEmpty) {
                            _hostCtrl.text = latest.epdgFqdn;
                            _hostSeeded = true;
                          }
                          _showMsg(r.message);
                        },
                  icon: diag.simChecking
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.search_rounded, size: 16),
                  label: Text(diag.simChecking ? '核查中…' : '执行核查'),
                ),
              ],
            ),
            if (diag.simCheckError != null && diag.simCheckError!.isNotEmpty)
              _banner(const Color(0xFFFB7185), Icons.error_outline, diag.simCheckError!),
            if (res != null) ...[
              const SizedBox(height: 10),
              Chip(
                avatar: Icon(
                  res.readyForVoWifi
                      ? Icons.verified_outlined
                      : Icons.warning_amber_rounded,
                  size: 16,
                  color: res.readyForVoWifi
                      ? const Color(0xFF10B981)
                      : const Color(0xFFF59E0B),
                ),
                label: Text(
                  res.readyForVoWifi ? '身份就绪，可尝试 VoWiFi' : '暂不满足 VoWiFi 条件',
                  style: const TextStyle(fontSize: 11),
                ),
              ),
              const SizedBox(height: 4),
              _kvRow('卡槽 / 数据槽', 'SIM ${res.slot}（当前数据 SIM ${res.activeDataSlot}）'),
              _kvRow('ICCID（脱敏）', res.iccidMasked),
              _kvRow('IMSI（脱敏）', res.imsiMasked),
              _kvRow('MCC / MNC', '${res.mcc} / ${res.mnc}'),
              _kvRow('网络标识', res.networkIdentity),
              _kvRow('ePDG 域名', res.epdgFqdn),
              _kvRow('IMS 域', res.imsDomain),
              _kvRow('说明', res.reason),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildProbeCard(
    VoWifiDiagnosticsState diag,
    VoWifiDiagnosticsController ctrl,
    VoWifiProbeSnapshot? probeSnap,
    bool probeRunning,
  ) {
    final busy = diag.probeSubmitting || probeRunning;
    final probeRes = probeSnap?.result;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.radar_rounded, size: 18, color: Color(0xFF818CF8)),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '2. ePDG 链路探活（UDP 500/4500）',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _hostCtrl,
              enabled: !busy,
              decoration: const InputDecoration(
                labelText: 'ePDG 域名或 IP（留空使用设备当前配置）',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final m in const ['default', 'direct', 'socks5'])
                  FilterChip(
                    label: Text(
                      m == 'default'
                          ? '默认路由'
                          : (m == 'direct' ? '蜂窝直连' : 'SOCKS5'),
                      style: const TextStyle(fontSize: 11),
                    ),
                    selected: _modes.contains(m),
                    onSelected: busy
                        ? null
                        : (sel) => setState(() {
                              if (sel) {
                                _modes.add(m);
                              } else if (_modes.length > 1) {
                                _modes.remove(m);
                              }
                            }),
                  ),
                ChoiceChip(
                  label: const Text('IPv4', style: TextStyle(fontSize: 11)),
                  selected: _ipFamily == 'ipv4',
                  onSelected: busy ? null : (_) => setState(() => _ipFamily = 'ipv4'),
                ),
                ChoiceChip(
                  label: const Text('IPv6', style: TextStyle(fontSize: 11)),
                  selected: _ipFamily == 'ipv6',
                  onSelected: busy ? null : (_) => setState(() => _ipFamily = 'ipv6'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: busy
                  ? null
                  : () async {
                      final h = _hostCtrl.text.trim();
                      final r = await ctrl.startProbe(
                        host: h.isEmpty ? null : h,
                        modes: _modes.toList(),
                        ipFamily: _ipFamily,
                      );
                      _showMsg(r.message);
                    },
              icon: busy
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.play_arrow_rounded, size: 18),
              label: Text(
                probeRunning ? '探活任务运行中…' : (diag.probeSubmitting ? '提交中…' : '发起探活'),
              ),
            ),
            if (diag.probeCorrelationAmbiguous)
              _banner(
                const Color(0xFFF59E0B),
                Icons.warning_amber_rounded,
                diag.probeAmbiguousMessage ??
                    '探活任务归属无法唯一确认（可能被其他终端触发或中断），以下结果仅供只读参考，原写入记录保持待核实。',
              ),
            if (diag.probeError != null && diag.probeError!.isNotEmpty)
              _banner(const Color(0xFFFB7185), Icons.error_outline, diag.probeError!),
            if (probeSnap != null && probeSnap.error.isNotEmpty)
              _banner(const Color(0xFFFB7185), Icons.error_outline, probeSnap.error),
            if (probeRes != null) ...[
              const SizedBox(height: 10),
              Text(
                probeRes.summary,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: probeRes.anyReplied
                      ? const Color(0xFF10B981)
                      : const Color(0xFFF59E0B),
                ),
              ),
              if (probeSnap?.startedAt.isNotEmpty == true)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '目标 ${probeRes.host} · 启动 ${probeSnap!.startedAt}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              const SizedBox(height: 6),
              for (final item in probeRes.results)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Row(
                    children: [
                      Icon(
                        item.ok ? Icons.check_circle : Icons.cancel_outlined,
                        size: 15,
                        color: item.ok
                            ? const Color(0xFF10B981)
                            : const Color(0xFFFB7185),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '${item.routeMode} · UDP ${item.port}'
                          '${item.resolvedIp.isNotEmpty ? ' · ${item.resolvedIp}' : ''}'
                          ' · ${item.status}'
                          '${item.rttMs != null ? ' · ${item.rttMs!.toStringAsFixed(1)}ms' : ''}'
                          '${item.detail.isNotEmpty ? '（${item.detail}）' : ''}',
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEntitlementCard(
    VoWifiDiagnosticsState diag,
    VoWifiDiagnosticsController ctrl,
    List<VoWifiLineStatus> lines,
    String effectiveLineId,
    bool isMultiMode,
  ) {
    final ent =
        effectiveLineId == _entitlementLineId ? diag.entitlement : null;
    final missingLine =
        (isMultiMode || lines.length > 1) && effectiveLineId.isEmpty;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.verified_user_outlined, size: 18, color: Color(0xFF10B981)),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '3. 运营商 WFC / TS.43 资格检查',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '此操作会向运营商服务器发起一次外部资格查询请求，不会自动重放。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (lines.length > 1) ...[
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                value: effectiveLineId.isEmpty ? null : effectiveLineId,
                decoration: const InputDecoration(
                  labelText: '目标线路',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                items: lines
                    .map((l) => DropdownMenuItem(
                          value: l.lineId,
                          child: Text(l.displayLabel, overflow: TextOverflow.ellipsis),
                        ))
                    .toList(),
                onChanged: diag.entitlementRunning
                    ? null
                    : (v) => setState(() {
                          _selectedLineId = v ?? '';
                          _entitlementLineId = '';
                        }),
              ),
            ],
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: (diag.entitlementRunning || missingLine)
                  ? null
                  : () async {
                      final submitLine = effectiveLineId;
                      setState(() => _entitlementLineId = submitLine);
                      final r = await ctrl.runEntitlement(lineId: submitLine);
                      _showMsg(r.message);
                    },
              icon: diag.entitlementRunning
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.cloud_done_outlined, size: 16),
              label: Text(diag.entitlementRunning ? '查询中…' : '发起资格检查'),
            ),
            if (diag.entitlementError != null && diag.entitlementError!.isNotEmpty)
              _banner(const Color(0xFFFB7185), Icons.error_outline, diag.entitlementError!),
            if (ent != null) ...[
              const SizedBox(height: 10),
              _kvRow('方案 / 运营商', '${ent.scheme} · ${ent.carrier}'),
              _kvRow(
                '资格状态',
                ent.entitled ? '已具备资格' : (ent.pending ? '运营商处理中 / 待等待' : '未确认具备资格'),
              ),
              _kvRow('建议动作', ent.action),
              _kvRow('号码', ent.msisdn),
              _kvRow('详情', ent.detail),
              if (ent.websheetUrl != null && ent.websheetUrl!.isNotEmpty) ...[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () async {
                    final uri = Uri.tryParse(ent.websheetUrl!);
                    if (uri == null || uri.scheme.toLowerCase() != 'https') {
                      _showMsg('验证链接不是有效的 HTTPS 地址');
                      return;
                    }
                    final opened = await ref
                        .read(externalBrowserBridgeProvider)
                        .openUrl(uri);
                    if (!opened) {
                      _showMsg('未能拉起系统浏览器，请检查系统设置或改用 Web 控制台打开');
                    }
                  },
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                  label: const Text('在系统浏览器打开 HTTPS 验证页'),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
