part of 'esim_page.dart';

mixin _EsimPageSectionsMixin on _EsimPageStateBase {
  Widget _buildDownloadFormCard({
    required BuildContext context,
    required EsimState state,
    required EsimController ctrl,
    required List<EuiccDownloadProxyChoice> proxies,
    required bool dlProxyValid,
    required String? dlProxy,
    required bool canWriteSlot,
    required bool scannerSupported,
    bool embeddedInSheet = false,
    VoidCallback? onLocalStateChanged,
    VoidCallback? onSubmittedSuccess,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final formBody = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Row(
          children: [
            U30IconBadge(
              icon: Icons.qr_code_scanner_rounded,
              color: Color(0xFF818CF8),
              size: 34,
              iconSize: 18,
              radius: 10,
            ),
            SizedBox(width: 10),
            Text(
              '扫码写入新 eSIM',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 42,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  onPressed: (state.scanning || state.busy || _pasting)
                      ? null
                      : _onScanPressed,
                  icon: const Icon(Icons.camera_alt_outlined, size: 18),
                  label: Text(
                    scannerSupported ? '原生相机扫码' : '相机不可用',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: 42,
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: (state.busy || state.scanning || _pasting)
                    ? null
                    : _pasteFromClipboard,
                icon: const Icon(Icons.content_paste_rounded, size: 17),
                label: const Text(
                  '粘贴 LPA',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
                  TextField(
                    controller: _lpaCtrl,
                    enabled: !state.busy,
                    onChanged: (v) {
                      _draftRev++;
                      if (v.trim().isNotEmpty) {
                        _smdpCtrl.clear();
                        _midCtrl.clear();
                        _ccCtrl.clear();
                        _lastInputWasFullLpa = true;
                      }
                      ctrl.invalidatePendingParse();
                    },
                    decoration: InputDecoration(
                      labelText: r'激活码（LPA:1$...）',
                      border: const OutlineInputBorder(),
                      suffixIcon: IconButton(
                        tooltip: '校验解析',
                        icon: const Icon(Icons.fact_check_outlined),
                        onPressed: (state.busy || _pasting)
                            ? null
                            : () {
                                final hasFull = _lpaCtrl.text.trim().isNotEmpty;
                                ctrl.parseActivationInput(
                                  activationCode: hasFull ? _lpaCtrl.text : '',
                                  smdp: hasFull ? '' : _smdpCtrl.text,
                                  matchingId: hasFull ? '' : _midCtrl.text,
                                  confirmationCode: _ccCtrl.text,
                                );
                              },
                      ),
                    ),
                  ),
                  if (state.parsedLpa != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF10B981).withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: const Color(0xFF10B981).withValues(alpha: 0.35),
                        ),
                      ),
                      child: Text(
                        'SM-DP+：${state.parsedLpa!.smdp}\n'
                        'Matching ID：${state.parsedLpa!.matchingId.isNotEmpty ? state.parsedLpa!.matchingId : '（空）'}'
                        '${state.parsedLpa!.confirmationRequired ? '\n⚠️ 该二维码要求填写 Confirmation Code' : ''}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () {
                        setState(() => _showManualFields = !_showManualFields);
                        onLocalStateChanged?.call();
                      },
                      icon: Icon(
                        _showManualFields
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        size: 18,
                      ),
                      label: const Text(
                        '手动分段输入 SM-DP+ / Matching ID',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (_showManualFields) ...[
                    TextField(
                      controller: _smdpCtrl,
                      enabled: !state.busy,
                      onChanged: (v) {
                        _draftRev++;
                        if (v.trim().isNotEmpty) {
                          if (_lastInputWasFullLpa ||
                              _lpaCtrl.text.trim().isNotEmpty) {
                            _lpaCtrl.clear();
                            _ccCtrl.clear();
                            _lastInputWasFullLpa = false;
                          }
                        }
                        ctrl.invalidatePendingParse();
                      },
                      decoration: const InputDecoration(
                        labelText: 'SM-DP+ 服务器域名',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _midCtrl,
                      enabled: !state.busy,
                      onChanged: (v) {
                        _draftRev++;
                        if (v.trim().isNotEmpty) {
                          if (_lastInputWasFullLpa ||
                              _lpaCtrl.text.trim().isNotEmpty) {
                            _lpaCtrl.clear();
                            _ccCtrl.clear();
                            _lastInputWasFullLpa = false;
                          }
                        }
                        ctrl.invalidatePendingParse();
                      },
                      decoration: const InputDecoration(
                        labelText: 'Matching ID（可选）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _ccCtrl,
                      enabled: !state.busy,
                      onChanged: (_) {
                        _draftRev++;
                        ctrl.invalidatePendingParse();
                      },
                      decoration: const InputDecoration(
                        labelText: '确认码 Confirmation Code（可选）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  TextField(
                    controller: _nickCtrl,
                    enabled: !state.busy,
                    onChanged: (_) => _draftRev++,
                    decoration: const InputDecoration(
                      labelText: '写入后备注名称（可选）',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    value: dlProxy,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: '下载代理出口',
                      errorText: dlProxyValid
                          ? null
                          : '原选代理已失效，请重新选择或显式切回默认直连',
                      border: const OutlineInputBorder(),
                    ),
                    items: _buildProxyItems(proxies),
                    onChanged: state.busy
                        ? null
                        : (v) {
                            setState(() => _downloadProxy = v ?? 'default');
                            onLocalStateChanged?.call();
                          },
                  ),
                  const SizedBox(height: 12),
                  Container(
                    decoration: BoxDecoration(
                      color: isDark
                          ? const Color(0xFF0C1322)
                          : const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: isDark
                            ? const Color(0xFF1F2B44)
                            : const Color(0xFFE2E8F0),
                      ),
                    ),
                    child: Column(
                      children: [
                        SwitchListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 12),
                          value: state.selectedSlot == 2 && _installOnly,
                          onChanged: (state.selectedSlot == 2 && !state.busy)
                              ? (v) {
                                  setState(() {
                                    _installOnly = v;
                                    if (v) {
                                      _autoEnable = false;
                                      _attachImei = false;
                                    }
                                  });
                                  onLocalStateChanged?.call();
                                }
                              : null,
                          title: const Text(
                            '仅安装模式（install_only）',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          subtitle: const Text(
                            '不自动启用、不附带 IMEI；需明确指定代理',
                            style: TextStyle(fontSize: 11),
                          ),
                        ),
                        const Divider(height: 1, indent: 12, endIndent: 12),
                        SwitchListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 12),
                          value: _autoEnable,
                          onChanged: (_installOnly || state.busy)
                              ? null
                              : (v) {
                                  setState(() => _autoEnable = v);
                                  onLocalStateChanged?.call();
                                },
                          title: const Text(
                            '下载完成后自动启用',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        const Divider(height: 1, indent: 12, endIndent: 12),
                        SwitchListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 12),
                          value: _autoNotify,
                          onChanged: state.busy
                              ? null
                              : (v) {
                                  setState(() => _autoNotify = v);
                                  onLocalStateChanged?.call();
                                },
                          title: const Text(
                            '自动上报安装回执',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          subtitle: const Text(
                            '默认关闭，避免过期代理节点阻断写卡',
                            style: TextStyle(fontSize: 11),
                          ),
                        ),
                        const Divider(height: 1, indent: 12, endIndent: 12),
                        SwitchListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 12),
                          value: _attachImei,
                          onChanged: (_installOnly || state.busy)
                              ? null
                              : (v) {
                                  setState(() => _attachImei = v);
                                  onLocalStateChanged?.call();
                                },
                          title: const Text(
                            '附带设备 IMEI',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    height: 44,
                    child: FilledButton.icon(
                      onPressed: (state.busy ||
                              state.scanning ||
                              state.parsing ||
                              _pasting ||
                              !dlProxyValid ||
                              !canWriteSlot ||
                              state.isDownloadLocked)
                          ? null
                          : () async {
                              final started =
                                  await _submitDownload(state, dlProxy!);
                              if (started) onSubmittedSuccess?.call();
                            },
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: Text(
                        !dlProxyValid
                            ? '请重新选择下载代理'
                            : (!canWriteSlot
                                ? '本槽未就绪或未确认空闲，禁止写卡'
                                : (state.isDownloadLocked
                                    ? '请先完成或核对当前任务'
                                    : '开始写入芯片')),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              );
    if (embeddedInSheet) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
        child: formBody,
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: formBody,
      ),
    );
  }

  List<Widget> _buildProfilesAndNotifsSection({
    required BuildContext context,
    required U30ConnectionState conn,
    required EsimState state,
    required EsimController ctrl,
    required EuiccOverviewData ov,
    required List<EuiccDownloadProxyChoice> proxies,
    required bool nfProxyValid,
    required String? nfProxy,
  }) {
    return [
            U30SectionHeader(
              title: '已安装号码（${ov.profiles.length}）',
              subtitle: ov.profilesOk ? null : '列表未完全校验',
              padding: const EdgeInsets.fromLTRB(2, 4, 2, 8),
            ),
            if (ov.profiles.isEmpty)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    ov.isEuicc ? '芯片内暂无已安装 Profile' : '当前卡槽未检测到 eUICC 芯片',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              )
            else
              for (final p in sortEsimProfiles(ov.profiles))
                _buildProfileCard(
                  context,
                  ov,
                  p,
                  state.busy || state.isDownloadLocked,
                ),

            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const U30IconBadge(
                          icon: Icons.notifications_active_outlined,
                          color: Color(0xFF22D3EE),
                          size: 30,
                          iconSize: 16,
                          radius: 8,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '待处理运营商回执（${ov.notifications.length}）',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (ov.notifications.isEmpty)
                      Text(
                        ov.notificationsOk ? '当前无待处理回执' : '回执列表暂未读取',
                        style: Theme.of(context).textTheme.bodySmall,
                      )
                    else ...[
                      DropdownButtonFormField<String>(
                        value: nfProxy,
                        isExpanded: true,
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: '上报回执代理出口',
                          errorText: nfProxyValid
                              ? null
                              : '原选回执代理已失效，请重新选择或显式切回默认直连',
                          border: const OutlineInputBorder(),
                        ),
                        items: _buildProxyItems(proxies),
                        onChanged: state.busy
                            ? null
                            : (v) =>
                                setState(() => _notifProxy = v ?? 'default'),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.tonal(
                              onPressed: (state.busy ||
                                      state.isDownloadLocked ||
                                      !ov.notificationsOk ||
                                      !nfProxyValid ||
                                      ov.chip == null)
                                  ? null
                                  : () async {
                                      final r =
                                          await ctrl.processNotification(
                                        seq: 'all',
                                        downloadProxy: nfProxy!,
                                        expectedDeviceId:
                                            conn.activeDeviceId ?? '',
                                        expectedEpoch: conn.sessionEpoch,
                                        expectedSlot: ov.slot,
                                        expectedEid: ov.chip!.eid,
                                      );
                                      if (!context.mounted) return;
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(content: Text(r.message)),
                                      );
                                    },
                              child: const Text('上报全部'),
                            ),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: (state.busy ||
                                    state.isDownloadLocked ||
                                    !ov.notificationsOk ||
                                    ov.chip == null)
                                ? null
                                : () => _confirmRemoveAllNotifications(ov),
                            child: const Text('清理全部'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      for (final n in ov.notifications)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '${n.seq != null ? '#${n.seq}' : '#?'} · ${n.operation}',
                          ),
                          subtitle: Text(
                            '${n.cardLabel.isNotEmpty ? '${n.cardLabel} · ' : ''}${n.iccidMasked}\n${n.address}',
                          ),
                          trailing: Wrap(
                            spacing: 4,
                            children: [
                              TextButton(
                                onPressed: (state.busy ||
                                        state.isDownloadLocked ||
                                        !nfProxyValid ||
                                        ov.chip == null ||
                                        !n.canOperateIndividually)
                                    ? null
                                    : () async {
                                        final r =
                                            await ctrl.processNotification(
                                          seq: '${n.seq}',
                                          downloadProxy: nfProxy!,
                                          expectedDeviceId:
                                              conn.activeDeviceId ?? '',
                                          expectedEpoch: conn.sessionEpoch,
                                          expectedSlot: ov.slot,
                                          expectedEid: ov.chip!.eid,
                                        );
                                        if (!context.mounted) return;
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          SnackBar(content: Text(r.message)),
                                        );
                                      },
                                child: Text(
                                  n.canOperateIndividually ? '上报' : '用全部',
                                ),
                              ),
                              IconButton(
                                tooltip: n.canOperateIndividually
                                    ? '仅移除记录'
                                    : '序号 0 或无效不支持单删，请用清理全部',
                                icon: const Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                ),
                                onPressed: (state.busy ||
                                        state.isDownloadLocked ||
                                        ov.chip == null ||
                                        !n.canOperateIndividually)
                                    ? null
                                    : () async {
                                        final r =
                                            await ctrl.removeNotification(
                                          '${n.seq}',
                                          expectedDeviceId:
                                              conn.activeDeviceId ?? '',
                                          expectedEpoch: conn.sessionEpoch,
                                          expectedSlot: ov.slot,
                                          expectedEid: ov.chip!.eid,
                                        );
                                        if (!context.mounted) return;
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          SnackBar(content: Text(r.message)),
                                        );
                                      },
                              ),
                            ],
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
    ];
  }
}
