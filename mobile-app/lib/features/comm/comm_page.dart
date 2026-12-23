import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/sms_models.dart';
import '../../core/models/vowifi_models.dart';
import '../../core/platform/platform_adapters.dart';
import '../../core/state/connection_controller.dart';
import '../../core/widgets/u30_ui.dart';
import '../push/push_controller.dart';
import 'bilingual/bilingual.dart';
import 'comm_call_card_parts.dart';
import 'comm_dialer_widgets.dart';
import 'local_call_recorder.dart';
import 'local_call_recordings_sheet.dart';
import 'phase4d_backend/recording_player_controller.dart';
import 'phase4d_ui/comm_recording_bar.dart';
import 'sms_controller.dart';
import 'vowifi_audio_session.dart';
import 'vowifi_controller.dart';
import 'vowifi_panel.dart';

part 'comm_sms_tab.dart';
part 'comm_sms_cards.dart';
part 'comm_dialer_tab.dart';
part 'comm_call_cards.dart';
part 'comm_thread_and_composer_sheets.dart';
part 'comm_raw_sim_sheet.dart';

class CommPage extends ConsumerStatefulWidget {
  const CommPage({
    super.key,
    required this.onOpenConfig,
    this.onOpenPush,
  });

  final VoidCallback onOpenConfig;
  final VoidCallback? onOpenPush;

  @override
  ConsumerState<CommPage> createState() => _CommPageState();
}

enum _CommTab { sms, dialer, vowifi }

abstract class _CommPageStateBase extends ConsumerState<CommPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _dialNumber = '';
  String? _selectedDialLineId;
  String? _selectedVoCallId;
  String? _selectedVoLineId;
  bool _suppressVoCallFallback = false;
  bool _showInCallDtmf = false;
  String _dtmfHistory = '';
  String? _dtmfTargetKey;

  void _setSubTab(_CommTab tab) => ref.read(commSubTabProvider.notifier).state = tab.index;

  void _appendDigit(String digit) {
    if (digit == '+') {
      if (_dialNumber.isEmpty) setState(() => _dialNumber = '+');
      return;
    }
    final len = _dialNumber.startsWith('+') ? _dialNumber.length - 1 : _dialNumber.length;
    if (len < 24) setState(() => _dialNumber += digit);
  }

  void _backspace() {
    if (_dialNumber.isNotEmpty) {
      setState(() => _dialNumber = _dialNumber.substring(0, _dialNumber.length - 1));
    }
  }

  Future<void> _onDialPressed(DialLineOption? selectedLine) async {
    final target = normalizeDialNumber(_dialNumber);
    if (target.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先输入被叫号码')),
      );
      return;
    }
    if (selectedLine == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先选择呼出线路')),
      );
      return;
    }
    if (selectedLine.blocked) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            selectedLine.blockedReason.isNotEmpty
                ? selectedLine.blockedReason
                : '所选线路当前不可呼出',
          ),
        ),
      );
      return;
    }
    final voCtrl = ref.read(vowifiProvider.notifier);
    if (selectedLine.isVoWifi) {
      final res = await voCtrl.dialVoWifi(
        lineId: selectedLine.lineId,
        to: target,
      );
      if (!mounted) return;
      if (res.ok) {
        setState(() => _suppressVoCallFallback = false);
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message)),
      );
    } else {
      final res = await voCtrl.dialCellular(
        slot: selectedLine.slot,
        number: target,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message)),
      );
    }
  }

  Future<void> _copyText(String value, String label) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已复制$label到剪贴板')),
    );
  }

  Future<void> _openComposer({
    String? preferredLineId,
    String preferredIccidMasked = '',
    bool isReply = false,
    String initialTo = '',
  }) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    await ref.read(smsInboxProvider.notifier).loadSendLines();
    if (!mounted) return;
    final live = ref.read(connectionProvider);
    if (!live.isAuthenticated ||
        live.activeDeviceId != devId ||
        live.sessionEpoch != epoch) {
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _SmsComposerSheet(
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        preferredLineId: preferredLineId,
        preferredIccidMasked: preferredIccidMasked,
        isReply: isReply,
        initialTo: initialTo,
      ),
    );
  }

  Future<void> _openThreadDetail(SmsThreadSummary thread) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final ok =
        await ref.read(smsInboxProvider.notifier).selectThread(thread.threadId);
    if (!mounted) return;
    final live = ref.read(connectionProvider);
    if (live.activeDeviceId != devId || live.sessionEpoch != epoch) return;
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('加载会话详情失败，请刷新后重试')),
      );
      return;
    }
    final recCtrl = ref.read(recordingPlayerProvider.notifier);
    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => _ThreadDetailSheet(
          expectedDeviceId: devId,
          expectedEpoch: epoch,
          thread: thread,
          onCopyOtp: (code) => _copyText(code, '验证码'),
          onReply: (liveThread) async {
            Navigator.of(context).pop();
            final current = ref.read(connectionProvider);
            if (!current.isAuthenticated ||
                current.activeDeviceId != devId ||
                current.sessionEpoch != epoch) {
              return;
            }
            String? preferredId;
            var preferredIccid = '';
            if (liveThread.lineId.isNotEmpty) {
              preferredId = 'vo:${liveThread.lineId}';
            } else if (liveThread.channels.length == 1 &&
                liveThread.channels.first == 'cellular' &&
                (liveThread.slot == 1 || liveThread.slot == 2)) {
              preferredId = 'cell:${liveThread.slot}';
              preferredIccid = liveThread.iccidMasked;
            }
            await _openComposer(
              preferredLineId: preferredId,
              preferredIccidMasked: preferredIccid,
              isReply: true,
              initialTo: liveThread.peer,
            );
          },
        ),
      );
    } finally {
      unawaited(recCtrl.stopAndCleanup());
    }
  }

  Future<void> _openRawSimManager(int slot) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _RawSimSmsSheet(
        slot: slot,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      ),
    );
  }

  Future<void> _exportAndCopy(String format) async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final res = await ref.read(smsInboxProvider.notifier).exportMessages(
          format,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
    if (!mounted) return;
    final live = ref.read(connectionProvider);
    if (live.activeDeviceId != devId || live.sessionEpoch != epoch) return;
    if (!res.ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.error)),
      );
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('导出成功（${res.filename}）'),
        content: Text(
          res.content.isEmpty
              ? '当前筛选条件下没有可导出的消息。'
              : '共导出 ${res.content.length} 字符，是否复制到剪贴板保存？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
          if (res.content.isNotEmpty)
            FilledButton(
              onPressed: () async {
                final nowConn = ref.read(connectionProvider);
                if (nowConn.activeDeviceId != devId ||
                    nowConn.sessionEpoch != epoch) {
                  Navigator.of(ctx).pop();
                  return;
                }
                await Clipboard.setData(ClipboardData(text: res.content));
                if (!ctx.mounted) return;
                Navigator.of(ctx).pop();
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('已复制 ${res.filename} 内容')),
                );
              },
              child: const Text('复制全部内容'),
            ),
        ],
      ),
    );
  }

  Future<void> _confirmClearVoWifi() async {
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    var deleteAudio = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: const Text('清空 VoWiFi 消息记录'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('此操作将清空服务端保存的 VoWiFi 短信/通话记录（不会删除 SIM 实体卡内短信）。'),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: deleteAudio,
                onChanged: (v) => setDlgState(() => deleteAudio = v ?? false),
                title: const Text('同时删除关联语音验证码录音'),
              ),
            ],
          ),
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
              child: const Text('确认清空'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    final live = ref.read(connectionProvider);
    if (live.activeDeviceId != devId || live.sessionEpoch != epoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('设备会话已变化，已取消清空操作')),
      );
      return;
    }
    final res = await ref.read(smsInboxProvider.notifier).clearVoWifiHistory(
          deleteAudio: deleteAudio,
          expectedDeviceId: devId,
          expectedEpoch: epoch,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.message)),
    );
  }

  Widget _inlineBanner({
    required Color color,
    required IconData icon,
    required String text,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Container(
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
          if (actionLabel != null && onAction != null)
            TextButton(
              onPressed: onAction,
              child: Text(actionLabel, style: const TextStyle(fontSize: 12)),
            ),
        ],
      ),
    );
  }

  Widget _buildThreadCard(BuildContext context, SmsThreadSummary th);
  Widget _buildMessageCard(BuildContext context, SmsMessageItem item);
  Widget _emptyCard(String title, String subtitle);
  Widget _buildCellularCallCard({
    required BuildContext context,
    required VoWifiState voState,
    required CellularCallsSnapshot snap,
    required VoWifiController voCtrl,
  });
  Widget _buildActiveCallCard({
    required BuildContext context,
    required U30ConnectionState conn,
    required VoWifiState voState,
    required VoWifiAudioState audioState,
    required VoWifiLineStatus callLine,
    required VoWifiCallSnapshot call,
    required VoWifiController voCtrl,
    required VoWifiAudioController audioCtrl,
  });
}

class _CommPageState extends _CommPageStateBase
    with
        _CommSmsTabMixin,
        _CommSmsCardsMixin,
        _CommDialerTabMixin,
        _CommCallCardsMixin {
  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  _CommTab _tabFromIndex(int idx) {
    if (idx == 1) return _CommTab.dialer;
    if (idx == 2) return _CommTab.vowifi;
    return _CommTab.sms;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (prev == false &&
          resumed &&
          ref.read(activeTabIndexProvider) == 2 &&
          ref.read(connectionProvider).isAuthenticated) {
        ref.read(pushCenterProvider.notifier).refresh(silent: true);
      }
    });
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated) {
        _searchCtrl.clear();
        if (mounted) {
          ScaffoldMessenger.of(context).clearSnackBars();
          if (_dialNumber.isNotEmpty || _selectedDialLineId != null || _selectedVoCallId != null ||
              _selectedVoLineId != null || _suppressVoCallFallback || _showInCallDtmf ||
              _dtmfHistory.isNotEmpty || _dtmfTargetKey != null) {
            setState(() {
              _dialNumber = '';
              _selectedDialLineId = null;
              _selectedVoCallId = null;
              _selectedVoLineId = null;
              _suppressVoCallFallback = false;
              _showInCallDtmf = false;
              _dtmfHistory = '';
              _dtmfTargetKey = null;
            });
          }
        }
      }
    });
    final conn = ref.watch(connectionProvider);
    final smsState = ref.watch(smsInboxProvider);
    final pushBadgeCount = conn.isAuthenticated
        ? ref.watch(pushCenterProvider.select((s) => s.badgePendingCount))
        : null;
    final subTab = _tabFromIndex(ref.watch(commSubTabProvider));

    return Scaffold(
      body: Column(
        children: [
          _buildCommTopBar(
            context,
            subTab,
            smsState.totalUnread,
            pushBadgeCount,
          ),
          Expanded(
            child: switch (subTab) {
              _CommTab.sms => _buildSmsInbox(context, conn, smsState),
              _CommTab.dialer => _buildSmartphoneDialer(),
              _CommTab.vowifi => _buildVoWifiPlaceholder(),
            },
          ),
        ],
      ),
      floatingActionButton: (subTab == _CommTab.sms && conn.isAuthenticated)
          ? FloatingActionButton.extended(
              heroTag: 'u30_sms_compose_fab',
              onPressed: smsState.actionBusy ? null : () => _openComposer(),
              icon: const Icon(Icons.edit_outlined),
              label: const Text('写短信'),
            )
          : null,
    );
  }
}

extension _FirstOrNullSms<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
