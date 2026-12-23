import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/esim_models.dart';
import '../../core/platform/platform_adapters.dart';
import '../../core/state/connection_controller.dart';
import '../../core/widgets/u30_ui.dart';
import '../comm/phase4d_backend/vowifi_keepalive_controller.dart';
import '../comm/phase4d_models.dart';
import '../comm/phase4d_ui/vowifi_keepalive_sheet.dart';
import 'esim_controller.dart';

part 'esim_page_sections.dart';
part 'esim_page_cards.dart';
part 'esim_edit_dialog.dart';

/// Pins enabled eSIM profiles ahead of disabled/unknown profiles stably.
List<EuiccProfileItem> sortEsimProfiles(List<EuiccProfileItem> profiles) {
  final active = <EuiccProfileItem>[];
  final others = <EuiccProfileItem>[];
  for (final p in profiles) {
    if (p.enabled) {
      active.add(p);
    } else {
      others.add(p);
    }
  }
  return [...active, ...others];
}

/// Builds a masked-ICCID lookup map that refuses ambiguous duplicate entries.
Map<String, KeepaliveRuleItem?> buildUniqueKeepaliveMap(
  List<KeepaliveRuleItem> rules,
) {
  final map = <String, KeepaliveRuleItem?>{};
  for (final r in rules) {
    final key = r.iccidMasked.trim();
    if (key.isEmpty) continue;
    map[key] = map.containsKey(key) ? null : r;
  }
  return map;
}

class EsimPage extends ConsumerStatefulWidget {
  const EsimPage({
    super.key,
    required this.onOpenConfig,
  });

  final VoidCallback onOpenConfig;

  @override
  ConsumerState<EsimPage> createState() => _EsimPageState();
}

abstract class _EsimPageStateBase extends ConsumerState<EsimPage> {
  final TextEditingController _lpaCtrl = TextEditingController();
  final TextEditingController _smdpCtrl = TextEditingController();
  final TextEditingController _midCtrl = TextEditingController();
  final TextEditingController _ccCtrl = TextEditingController();
  final TextEditingController _nickCtrl = TextEditingController();

  String _downloadProxy = 'default';
  String _notifProxy = 'default';
  bool _installOnly = false;
  bool _autoEnable = false;
  bool _autoNotify = false;
  bool _attachImei = false;
  bool _showManualFields = false;
  bool _pasting = false;
  bool _lastInputWasFullLpa = false;
  String? _pendingDraftOpId;
  int? _pendingDraftRev;
  int _draftRev = 0;
  int _keepaliveRequestedEpoch = -1;
  Map<String, KeepaliveRuleItem?> _uniqueKeepalive = const {};

  void _clearDrafts() {
    _draftRev++;
    _lpaCtrl.clear();
    _smdpCtrl.clear();
    _midCtrl.clear();
    _ccCtrl.clear();
    _nickCtrl.clear();
    if (mounted) {
      setState(() {
        _downloadProxy = 'default';
        _notifProxy = 'default';
        _installOnly = false;
        _autoEnable = false;
        _autoNotify = false;
        _attachImei = false;
        _lastInputWasFullLpa = false;
        _pendingDraftOpId = null;
        _pendingDraftRev = null;
      });
    }
  }

  Future<void> _onScanPressed() async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final startRev = _draftRev;

    final ctrl = ref.read(esimProvider.notifier);
    final scanRes = await ctrl.scanQrOnly();
    if (!mounted) return;
    final live = ref.read(connectionProvider);
    if (!live.isAuthenticated ||
        live.activeDeviceId != devId ||
        live.sessionEpoch != epoch) {
      return;
    }
    if (!scanRes.supported) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(scanRes.error ?? '当前平台暂不支持相机扫码')),
      );
      return;
    }
    final code = scanRes.code;
    if (code == null || code.isEmpty) {
      if (scanRes.error != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(scanRes.error!)),
        );
      }
      return;
    }
    if (_draftRev != startRev) {
      return;
    }
    _draftRev++;
    final parseRev = _draftRev;
    _lpaCtrl.text = code;
    _smdpCtrl.clear();
    _midCtrl.clear();
    _ccCtrl.clear();
    _lastInputWasFullLpa = true;

    final parseRes = await ctrl.parseActivationInput(activationCode: code);
    if (!mounted || parseRes.superseded || _draftRev != parseRev) return;
    final msg = parseRes.ok
        ? (parseRes.confirmationRequired ? '已识别二维码（需要填写确认码）' : '已识别并校验通过')
        : (parseRes.confirmationRequired
            ? '已识别二维码，但需填写 Confirmation Code'
            : '已识别内容，但校验未通过：${parseRes.error}');
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _pasteFromClipboard() async {
    if (_pasting) return;
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final startRev = _draftRev;
    setState(() => _pasting = true);
    try {
      final clip = await Clipboard.getData('text/plain');
      if (!mounted) return;
      final live = ref.read(connectionProvider);
      if (!live.isAuthenticated ||
          live.activeDeviceId != devId ||
          live.sessionEpoch != epoch ||
          _draftRev != startRev) {
        return;
      }
      final raw = clip?.text?.trim() ?? '';
      if (raw.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('剪贴板为空')),
        );
        return;
      }
      _draftRev++;
      _lpaCtrl.text = raw;
      _smdpCtrl.clear();
      _midCtrl.clear();
      _ccCtrl.clear();
      _lastInputWasFullLpa = true;
      await ref.read(esimProvider.notifier).parseActivationInput(
            activationCode: raw,
          );
    } finally {
      if (mounted) {
        setState(() => _pasting = false);
      }
    }
  }

  Future<bool> _submitDownload(EsimState state, String effectiveProxy) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final slot = state.selectedSlot;
    final eid = state.overview?.chip?.eid ?? '';
    final submittedRev = _draftRev;
    final frozenLpa = _lpaCtrl.text;
    final frozenSmdp = _smdpCtrl.text;
    final frozenMid = _midCtrl.text;
    final frozenCc = _ccCtrl.text;
    final frozenNick = _nickCtrl.text;
    final frozenInstallOnly = state.selectedSlot == 2 && _installOnly;
    final frozenAutoEnable = frozenInstallOnly ? false : _autoEnable;
    final frozenAutoNotify = _autoNotify;
    final frozenAttachImei = frozenInstallOnly ? false : _attachImei;
    final hasFull = frozenLpa.trim().isNotEmpty;
    final maskedEid = state.overview?.chip?.eidMasked.isNotEmpty == true
        ? state.overview!.chip!.eidMasked
        : maskEuiccEid(eid);

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('确认写入 SIM $slot eUICC'),
        content: Text(
          '即将提交激活码到 SIM $slot 芯片（$maskedEid）。\n'
          '• 输入模式：${hasFull ? '完整 LPA 激活码' : '手动 SM-DP+ / Matching ID'}\n'
          '• 代理模式：$effectiveProxy\n'
          '• 仅安装：${frozenInstallOnly ? '是（禁用自动启用与 IMEI）' : '否'}\n'
          '• 自动启用：${frozenAutoEnable ? '是' : '否'}\n'
          '• 自动上报回执：${frozenAutoNotify ? '是' : '否（推荐手动核对）'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('开始写入'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return false;
    final checkConn = ref.read(connectionProvider);
    if (!checkConn.isAuthenticated ||
        checkConn.activeDeviceId != devId ||
        checkConn.sessionEpoch != epoch ||
        ref.read(esimProvider).selectedSlot != slot) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话或卡槽已变化，已取消提交')),
      );
      return false;
    }
    if (_draftRev != submittedRev) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('输入内容已变化，请重新确认后再提交')),
      );
      return false;
    }

    final res = await ref.read(esimProvider.notifier).startDownload(
          activationCode: hasFull ? frozenLpa : '',
          smdp: hasFull ? '' : frozenSmdp,
          matchingId: hasFull ? '' : frozenMid,
          confirmationCode: frozenCc,
          nickname: frozenNick,
          downloadProxy: effectiveProxy,
          installOnly: frozenInstallOnly,
          autoEnable: frozenAutoEnable,
          autoNotify: frozenAutoNotify,
          attachImei: frozenAttachImei,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
          expectedSlot: slot,
          expectedEid: eid,
        );
    if (!mounted) return false;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.message)),
    );
    final live = ref.read(connectionProvider);
    if (res.outcome == DownloadSubmitOutcome.accepted &&
        live.activeDeviceId == devId &&
        live.sessionEpoch == epoch &&
        _draftRev == submittedRev) {
      _draftRev++;
      _pendingDraftOpId = null;
      _pendingDraftRev = null;
      _lastInputWasFullLpa = false;
      _lpaCtrl.clear();
      _smdpCtrl.clear();
      _midCtrl.clear();
      _ccCtrl.clear();
      _nickCtrl.clear();
      return true;
    } else if (res.outcome == DownloadSubmitOutcome.uncertain &&
        res.operationId != null) {
      _pendingDraftOpId = res.operationId;
      _pendingDraftRev = submittedRev;
      return true;
    }
    return false;
  }

  List<DropdownMenuItem<String>> _buildProxyItems(
    List<EuiccDownloadProxyChoice> proxies,
  ) {
    final seen = <String>{'default', 'vowifi'};
    final items = <DropdownMenuItem<String>>[
      const DropdownMenuItem(
        value: 'default',
        child: Text('默认直连（设备当前网络）', overflow: TextOverflow.ellipsis),
      ),
      const DropdownMenuItem(
        value: 'vowifi',
        child: Text('VoWiFi SOCKS5 代理', overflow: TextOverflow.ellipsis),
      ),
    ];
    for (final p in proxies) {
      if (p.id.isEmpty || !seen.add(p.id)) continue;
      items.add(
        DropdownMenuItem(
          value: p.id,
          child: Text(
            p.isUkHint ? '${p.name}（🇬🇧 提示）' : p.name,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
    return items;
  }

  Future<void> _confirmRemoveAllNotifications(EuiccOverviewData ov);
  Widget _buildProfileCard(
    BuildContext context,
    EuiccOverviewData ov,
    EuiccProfileItem p,
    bool locked,
  );
}

class _EsimPageState extends _EsimPageStateBase
    with _EsimPageSectionsMixin, _EsimPageCardsMixin {
  @override
  void dispose() {
    _lpaCtrl.dispose();
    _smdpCtrl.dispose();
    _midCtrl.dispose();
    _ccCtrl.dispose();
    _nickCtrl.dispose();
    super.dispose();
  }

  Future<void> _openDownloadSheet(BuildContext context) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Consumer(
          builder: (sheetCtx, sheetRef, _) {
            final liveState = sheetRef.watch(esimProvider);
            final liveCtrl = sheetRef.read(esimProvider.notifier);
            final liveOv = liveState.overview;
            final liveProxies =
                liveOv?.downloadProxies ?? const <EuiccDownloadProxyChoice>[];
            final liveValidIds = {
              'default',
              'vowifi',
              ...liveProxies.map((p) => p.id),
            };
            final liveDlValid = liveValidIds.contains(_downloadProxy);
            final liveCanWrite = liveOv != null &&
                liveOv.slot == liveState.selectedSlot &&
                liveOv.isEuicc &&
                liveOv.chip != null &&
                isValidEuiccEid(liveOv.chip!.eid) &&
                canDownloadOrResetOnSlot(
                  slot: liveState.selectedSlot,
                  activeDataSlot: liveOv.activeDataSlot,
                );
            final liveScannerOk =
                sheetRef.watch(qrScannerBridgeProvider).isSupported;
            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                14,
                4,
                14,
                MediaQuery.viewInsetsOf(sheetCtx).bottom + 20,
              ),
              child: _buildDownloadFormCard(
                context: sheetCtx,
                state: liveState,
                ctrl: liveCtrl,
                proxies: liveProxies,
                dlProxyValid: liveDlValid,
                dlProxy: liveDlValid ? _downloadProxy : null,
                canWriteSlot: liveCanWrite,
                scannerSupported: liveScannerOk,
                embeddedInSheet: true,
                onLocalStateChanged: () {
                  if (sheetCtx.mounted) setSheetState(() {});
                },
                onSubmittedSuccess: () {
                  if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                },
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated) {
        _keepaliveRequestedEpoch = -1;
        _clearDrafts();
      }
    });
    ref.listen<String?>(
      esimProvider.select((s) => s.lastCompletedOpId),
      (prev, next) {
        if (next != null &&
            next == _pendingDraftOpId &&
            _draftRev == _pendingDraftRev) {
          _draftRev++;
          _pendingDraftOpId = null;
          _pendingDraftRev = null;
          _lastInputWasFullLpa = false;
          _lpaCtrl.clear();
          _smdpCtrl.clear();
          _midCtrl.clear();
          _ccCtrl.clear();
          _nickCtrl.clear();
        }
      },
    );

    final conn = ref.watch(connectionProvider);
    final state = ref.watch(esimProvider);
    final activeTab = ref.watch(activeTabIndexProvider);
    final keepItems = ref.watch(vowifiKeepaliveProvider.select((s) => s.items));
    _uniqueKeepalive = buildUniqueKeepaliveMap(keepItems);
    if (conn.isAuthenticated &&
        activeTab == 3 &&
        _keepaliveRequestedEpoch != conn.sessionEpoch) {
      _keepaliveRequestedEpoch = conn.sessionEpoch;
      Future.microtask(() {
        if (mounted && ref.read(connectionProvider).isAuthenticated) {
          ref.read(vowifiKeepaliveProvider.notifier).refresh(silent: true);
        }
      });
    }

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
                        Icons.qr_code_scanner_rounded,
                        color: Color(0xFF818CF8),
                      ),
                      SizedBox(width: 8),
                      Text(
                        '原生扫码写 eSIM',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '连接并登录设备后，可免读卡器读取 eUICC 芯片容量、原生相机离线扫码写入 LPA 激活码、启停/删除 Profile 并管理运营商回执。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: widget.onOpenConfig,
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

    final ctrl = ref.read(esimProvider.notifier);
    final ov = state.overview;
    final proxies = ov?.downloadProxies ?? const <EuiccDownloadProxyChoice>[];
    final validProxyIds = {'default', 'vowifi', ...proxies.map((p) => p.id)};
    final nfProxyValid = validProxyIds.contains(_notifProxy);
    final nfProxy = nfProxyValid ? _notifProxy : null;
    final canResetSlot = ov != null &&
        ov.slot == state.selectedSlot &&
        ov.canReset &&
        canDownloadOrResetOnSlot(
          slot: state.selectedSlot,
          activeDataSlot: ov.activeDataSlot,
        );
    final canWriteSlot = ov != null &&
        ov.slot == state.selectedSlot &&
        ov.isEuicc &&
        ov.chip != null &&
        isValidEuiccEid(ov.chip!.eid) &&
        canDownloadOrResetOnSlot(
          slot: state.selectedSlot,
          activeDataSlot: ov.activeDataSlot,
        );
    final onDataSlot = ov != null && ov.activeDataSlot == state.selectedSlot;
    final showDownloadJobCard = state.downloadJob != null &&
        (state.downloadJob!.running ||
            state.downloadJob!.needsConfirmation ||
            state.downloadJob!.phase != 'idle');
    final suppressDuplicateLastMessage = showDownloadJobCard &&
        isDuplicateEsimJobMessage(state.downloadJob, state.lastMessage);

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: () => ctrl.loadOverview(force: false),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 88),
          children: [
          Row(
            children: [
              Expanded(
                child: U30SegmentedBar<int>(
                  items: const [
                    U30SegmentItem(value: 2, label: 'SIM 2 (副卡)'),
                    U30SegmentItem(value: 1, label: 'SIM 1'),
                  ],
                  selected: state.selectedSlot,
                  onChanged: state.busy
                      ? null
                      : (nextSlot) {
                          if (nextSlot != 2 && _installOnly) {
                            setState(() => _installOnly = false);
                          }
                          ctrl.selectSlot(nextSlot);
                        },
                ),
              ),
              const SizedBox(width: 8),
              U30IconBoxButton(
                tooltip: '静默刷新（no_reset）',
                icon: Icons.refresh_rounded,
                size: 40,
                onPressed:
                    state.loading ? null : () => ctrl.loadOverview(force: false),
              ),
              const SizedBox(width: 6),
              U30IconBoxButton(
                tooltip: '强制重读芯片（force）',
                icon: Icons.sync_problem_outlined,
                size: 40,
                onPressed: (state.loading || state.busy)
                    ? null
                    : () => ctrl.loadOverview(force: true),
              ),
            ],
          ),
          if (ov != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: canWriteSlot
                        ? const Color(0xFF34D399)
                        : const Color(0xFFFBBF24),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    ov.activeDataSlot > 0
                        ? '当前移动数据槽：SIM ${ov.activeDataSlot}'
                            '${onDataSlot ? '（本槽正在上网，禁用写卡与启用/停用切换）' : '（本槽空闲，可安全管理）'}'
                        : '移动数据槽未知（已暂禁写卡与复位，请刷新确认）',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontSize: 11.5,
                          color: canWriteSlot
                              ? const Color(0xFF34D399)
                              : const Color(0xFFFBBF24),
                        ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 10),

          if (state.error != null)
            _banner(
              const Color(0xFFFB7185),
              Icons.error_outline_rounded,
              state.error!,
            ),
          if (state.refreshError != null)
            _banner(
              const Color(0xFFF59E0B),
              Icons.warning_amber_rounded,
              state.refreshError!,
              actionLabel: '关闭',
              onAction: ctrl.clearBanner,
            ),
          if (state.lastMessage != null && !suppressDuplicateLastMessage)
            _banner(
              const Color(0xFF10B981),
              Icons.check_circle_outline_rounded,
              state.lastMessage!,
              actionLabel: '关闭',
              onAction: ctrl.clearBanner,
            ),

          if (showDownloadJobCard)
            _buildDownloadJobCard(
              context,
              state,
              state.downloadJob!,
              ctrl,
            ),

          if (state.opJob != null && state.opJob!.running)
            _buildOpJobCard(context, state.opJob!),

          if (state.loading && ov == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (ov != null && ov.chip != null)
            _buildChipHeroCard(context, ov),

          if (ov != null && !ov.isEuicc && canResetSlot)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: OutlinedButton.icon(
                onPressed: (state.busy || state.isDownloadLocked)
                    ? null
                    : () => ctrl.resetStandbySlot(
                          expectedDeviceId: conn.activeDeviceId,
                          expectedEpoch: conn.sessionEpoch,
                          expectedSlot: state.selectedSlot,
                        ),
                icon: const Icon(Icons.restart_alt_rounded),
                label: Text('软复位 SIM ${state.selectedSlot} 副卡槽重试'),
              ),
            ),

          if (ov != null)
            ..._buildProfilesAndNotifsSection(
              context: context,
              conn: conn,
              state: state,
              ctrl: ctrl,
              ov: ov,
              proxies: proxies,
              nfProxyValid: nfProxyValid,
              nfProxy: nfProxy,
            ),
        ],
      ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'u30_esim_write_fab',
        onPressed: () => _openDownloadSheet(context),
        icon: const Icon(Icons.qr_code_scanner_rounded),
        label: const Text('写卡'),
      ),
    );
  }
}
