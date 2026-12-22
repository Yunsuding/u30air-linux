part of 'cellular_sim_page.dart';

extension _CellularRadioSections on _CellularSimPageState {
  Widget _buildDataAndApnCard(
    CellularPageState st,
    CellularController ctrl,
    int apnSlot,
    bool apnLocked,
    bool anyBusy,
  ) {
    final dataKnown = st.dataUp != null;
    final dataOn = st.dataUp == true;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        !dataKnown ? '移动数据状态未知' : (dataOn ? '移动数据已开启' : '移动数据已关闭'),
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      Text(
                        [
                          if (st.iface.isNotEmpty) st.iface,
                          if (st.publicIpv4.isNotEmpty) st.publicIpv4 else if (st.ipv4.isNotEmpty) st.ipv4,
                        ].join(' · '),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: dataOn,
                  onChanged: (anyBusy || !dataKnown)
                      ? null
                      : (v) async {
                          final t = !v
                              ? await _confirmForSession(
                                  '关闭蜂窝移动数据？',
                                  '关闭移动数据后远程连接可能中断，仅保留局域网 Wi-Fi。确定继续？',
                                  danger: true,
                                )
                              : (deviceId: ref.read(connectionProvider).activeDeviceId ?? '', epoch: ref.read(connectionProvider).sessionEpoch);
                          if (t == null) return;
                          final r = await ctrl.toggleMobileData(v);
                          _snack(r.message);
                        },
                ),
              ],
            ),
            const Divider(height: 20),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                const Text('APN 目标卡槽', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 1, label: Text('SIM 1')),
                    ButtonSegment(value: 2, label: Text('SIM 2')),
                  ],
                  selected: {apnSlot},
                  onSelectionChanged: (s) {
                    final target = s.first;
                    if (target == apnSlot) return;
                    _updateUi(() {
                      _apnDirty = false;
                      _syncedApnVer = -1;
                    });
                    ctrl.loadApnForSlot(target);
                  },
                ),
              ],
            ),
            if (apnLocked || (!st.apn.isComplete && !st.loading))
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  apnLocked ? '双待保护期间（或保护状态未知时），SIM 2 APN 为只读。' : 'SIM $apnSlot APN/PDP/鉴权或漫游状态不完整，已禁用保存以免误改配置。',
                  style: const TextStyle(fontSize: 11, color: Color(0xFFF59E0B)),
                ),
              ),
            const SizedBox(height: 10),
            TextField(
              controller: _apnCtrl,
              enabled: !apnLocked && st.apn.isComplete,
              onChanged: (_) => _updateUi(() => _apnDirty = true),
              decoration: const InputDecoration(labelText: 'APN 名称（留空默认）', border: OutlineInputBorder(), isDense: true),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: st.apn.isComplete ? _pdp : null,
                    hint: const Text('未知'),
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'PDP 协议', border: OutlineInputBorder(), isDense: true),
                    items: kApnPdpOptions.map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
                    onChanged: (apnLocked || !st.apn.isComplete)
                        ? null
                        : (v) { if (v != null) _updateUi(() { _pdp = v; _apnDirty = true; }); },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: st.apn.isComplete ? _auth : null,
                    hint: const Text('未知'),
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '鉴权方式', border: OutlineInputBorder(), isDense: true),
                    items: kApnAuthOptions.map((v) => DropdownMenuItem(value: v, child: Text(v.toUpperCase()))).toList(),
                    onChanged: (apnLocked || !st.apn.isComplete)
                        ? null
                        : (v) { if (v != null) _updateUi(() { _auth = v; _apnDirty = true; }); },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _userCtrl,
                    enabled: !apnLocked && st.apn.isComplete,
                    onChanged: (_) => _updateUi(() => _apnDirty = true),
                    decoration: const InputDecoration(labelText: '用户名（可选）', border: OutlineInputBorder(), isDense: true),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _passCtrl,
                    enabled: !apnLocked && st.apn.isComplete,
                    obscureText: true,
                    onChanged: (_) => _updateUi(() => _apnDirty = true),
                    decoration: InputDecoration(
                      labelText: st.apn.passwordSet ? '密码（已设，留空不变）' : '密码（可选）',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('允许数据漫游（可能产生费用）', style: TextStyle(fontSize: 13)),
              value: st.apn.isComplete ? _roaming : false,
              onChanged: (apnLocked || !st.apn.isComplete)
                  ? null
                  : (v) => _updateUi(() { _roaming = v; _apnDirty = true; }),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton.tonalIcon(
                onPressed: (anyBusy || apnLocked || !st.apn.isComplete)
                    ? null
                    : () async {
                        final r = await ctrl.saveApn(
                          slot: apnSlot,
                          apn: _apnCtrl.text,
                          pdp: _pdp,
                          auth: _auth,
                          user: _userCtrl.text,
                          password: _passCtrl.text,
                          roaming: _roaming,
                        );
                        if (r.ok && mounted) {
                          _passCtrl.clear();
                          _updateUi(() => _apnDirty = false);
                        }
                        _snack(r.message);
                      },
                icon: const Icon(Icons.save_outlined, size: 18),
                label: Text('保存 SIM $apnSlot APN'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHighRiskRadioSection(
    BuildContext context,
    DeviceOpsState ops,
    CellularPageState st,
    CellularController ctrl,
    bool anyBusy,
  ) {
    final half = st.bandLockHalfApplied;
    final airOn = ops.airplaneMode == true;
    final standbyBlocked = ops.sim2StandbyProtected != false;
    return Card(
      child: ExpansionTile(
        initiallyExpanded: false,
        leading: const Icon(Icons.warning_amber_rounded, color: Color(0xFFFB7185)),
        title: const Text(
          '高危射频与基带操作（锁频 / 飞行模式 / 重启基带）',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
        ),
        subtitle: Text(
          st.bandLock.known ? st.bandLock.nrSummary : '默认折叠防误触',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
        children: [
          if (half != null)
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.45)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    half.lteOutcomeUnknown ? 'NR 已更新，LTE 结果未知（可能已生效）' : 'NR 已更新，LTE 未更新（请勿自动重试）',
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFFF59E0B)),
                  ),
                  const SizedBox(height: 4),
                  Text(half.error, style: const TextStyle(fontSize: 11)),
                  const SizedBox(height: 6),
                  if (half.lteOutcomeUnknown)
                    OutlinedButton(onPressed: anyBusy ? null : ctrl.refreshAll, child: const Text('刷新核对频段'))
                  else
                    OutlinedButton(
                      onPressed: anyBusy ? null : () async { final r = await ctrl.restorePreviousNrBand(); _snack(r.message); },
                      child: const Text('恢复原 NR 配置'),
                    ),
                ],
              ),
            ),
          DropdownButtonFormField<String>(
            value: st.bandLock.modeKnown ? _mode : null,
            hint: const Text('制式未知'),
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: '网络制式',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            items: kNetModeOptions
                .map((m) => DropdownMenuItem(value: m.value, child: Text(m.label)))
                .toList(),
            onChanged: anyBusy
                ? null
                : (v) async {
                    if (v == null) return;
                    final t = await _confirmForSession(
                      '切换网络制式为 $v？',
                      '切换制式可能导致蜂窝网络短暂断开重注网。',
                      danger: true,
                    );
                    if (t == null) return;
                    _updateUi(() => _mode = v);
                    final r = await ctrl.quickLockBand(kind: 'mode', val: v);
                    _snack(r.message);
                  },
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final preset in const [
                (label: 'N41', kind: 'nr', val: '41'),
                (label: 'N78', kind: 'nr', val: '78'),
                (label: 'N41+N78', kind: 'nr', val: '41,78'),
                (label: 'N28', kind: 'nr', val: '28'),
                (label: '全频段自动', kind: 'reset', val: 'auto'),
              ])
                ActionChip(
                  label: Text(preset.label, style: const TextStyle(fontSize: 11)),
                  onPressed: anyBusy
                      ? null
                      : () async {
                          final r = await ctrl.quickLockBand(
                            kind: preset.kind,
                            val: preset.val,
                          );
                          _snack(r.message);
                        },
                ),
            ],
          ),
          const SizedBox(height: 8),
          const Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '5G NR / 4G LTE 频段（未勾选或全选 = 全频段自动 / 后端空串）',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final b in kNrBandOptions)
                FilterChip(
                  label: Text(b.label, style: const TextStyle(fontSize: 11)),
                  selected: _nrSelected.contains(b.value),
                  onSelected: (sel) => _updateUi(() {
                    if (sel) {
                      _nrSelected.add(b.value);
                    } else {
                      _nrSelected.remove(b.value);
                    }
                  }),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final b in kLteBandOptions)
                FilterChip(
                  label: Text(b.label, style: const TextStyle(fontSize: 11)),
                  selected: _lteSelected.contains(b.value),
                  onSelected: (sel) => _updateUi(() {
                    if (sel) {
                      _lteSelected.add(b.value);
                    } else {
                      _lteSelected.remove(b.value);
                    }
                  }),
                ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: FilledButton.tonal(
              onPressed: anyBusy
                  ? null
                  : () async {
                      final nrVal = (_nrSelected.isEmpty ||
                              _nrSelected.length == kNrBandOptions.length)
                          ? ''
                          : kNrBandOptions
                              .where((b) => _nrSelected.contains(b.value))
                              .map((b) => b.value)
                              .join(',');
                      final lteVal = (_lteSelected.isEmpty ||
                              _lteSelected.length == kLteBandOptions.length)
                          ? ''
                          : kLteBandOptions
                              .where((b) => _lteSelected.contains(b.value))
                              .map((b) => b.value)
                              .join(',');
                      final t = await _confirmForSession(
                        '应用 NR + LTE 锁频？',
                        '将按序先下发 NR（${nrVal.isEmpty ? '自动模式' : nrVal}），确认成功后再下发 LTE（${lteVal.isEmpty ? '自动模式' : lteVal}）。',
                        danger: true,
                      );
                      if (t == null) return;
                      final r = await ctrl.applyBandLock(nrVal: nrVal, lteVal: lteVal);
                      _snack(r.message);
                    },
              child: const Text('保存 NR + LTE 锁频'),
            ),
          ),
          const Divider(height: 22),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: airOn ? const Color(0xFF10B981) : const Color(0xFFFB7185),
                ),
                onPressed: (anyBusy || standbyBlocked || ops.airplaneMode == null)
                    ? null
                    : () async {
                        final nextOn = !airOn;
                        final t = await _confirmForSession(
                          nextOn ? '开启飞行模式？' : '关闭飞行模式？',
                          nextOn
                              ? '开启飞行模式将关闭双卡射频并断开全部蜂窝数据，仅保留局域网 Wi-Fi。确认继续？'
                              : '将恢复双卡射频并重新注网。确认继续？',
                          danger: nextOn,
                        );
                        if (t == null) return;
                        final r = await ctrl.setAirplaneMode(nextOn);
                        _snack(r.message);
                      },
                icon: const Icon(Icons.airplanemode_active_rounded, size: 16),
                label: Text(
                  ops.airplaneMode == null
                      ? '飞行模式未知'
                      : (airOn ? '关闭飞行模式' : '开启飞行模式'),
                ),
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(foregroundColor: const Color(0xFFFB7185)),
                onPressed: anyBusy
                    ? null
                    : () async {
                        final t = await _confirmForSession(
                          '重启基带 (Modem Restart)？',
                          '将重置 5G/4G 调制解调器，蜂窝网络将中断约 15~30 秒。确认继续？',
                          danger: true,
                        );
                        if (t == null) return;
                        final r = await ctrl.restartModem();
                        _snack(r.message);
                      },
                icon: const Icon(Icons.restart_alt_rounded, size: 16),
                label: const Text('重启基带'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _cellSectionTitle(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
        child: Text(
          text,
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.bold,
                color: const Color(0xFF06B6D4),
              ),
        ),
      );

  Widget _cellBanner(Color color, IconData icon, String text) => Container(
        margin: const EdgeInsets.only(bottom: 8),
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
          ],
        ),
      );
}
