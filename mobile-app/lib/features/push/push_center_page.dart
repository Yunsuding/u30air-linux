import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import '../../core/widgets/u30_ui.dart';
import 'call_monitor_controller.dart';
import 'local_call_alert_card.dart';
import 'push_controller.dart';

part 'push_channel_sections.dart';
part 'push_card_route_sheet.dart';

class PushCenterPage extends ConsumerStatefulWidget {
  const PushCenterPage({super.key});

  @override
  ConsumerState<PushCenterPage> createState() => _PushCenterPageState();
}

abstract class _PushCenterPageStateBase extends ConsumerState<PushCenterPage> {
  final _barkCtrl = TextEditingController();
  final _tgTokenCtrl = TextEditingController();
  final _tgChatCtrl = TextEditingController();
  final _tgBaseCtrl = TextEditingController();
  final _whUrlCtrl = TextEditingController();
  final _whSecretCtrl = TextEditingController();
  final _ppTokenCtrl = TextEditingController();
  final _smtpHostCtrl = TextEditingController();
  final _smtpPortCtrl = TextEditingController();
  final _smtpUserCtrl = TextEditingController();
  final _smtpPassCtrl = TextEditingController();
  final _smtpFromCtrl = TextEditingController();
  final _smtpToCtrl = TextEditingController();
  final _blocklistCtrl = TextEditingController();

  bool _enabled = false;
  bool _pushSms = true;
  bool _pushCalls = true;
  bool _autoHangupCalls = false;
  bool _tgBotEnabled = false;
  String _smtpTls = 'ssl';

  bool _clearBark = false;
  bool _clearTg = false;
  bool _clearWebhook = false;
  bool _clearPushplus = false;
  bool _clearSmtp = false;
  String? _syncedDeviceId;
  int? _syncedEpoch;
  int _syncedVersion = -1;
  String? _editDeviceId;
  int? _editEpoch;

  void _updateUi(VoidCallback fn) {
    if (mounted) setState(fn);
  }

  void _resetFormForSessionSwitch() {
    _syncedDeviceId = null;
    _syncedEpoch = null;
    _syncedVersion = -1;
    _editDeviceId = null;
    _editEpoch = null;
    _enabled = false;
    _pushSms = true;
    _pushCalls = true;
    _autoHangupCalls = false;
    _tgBotEnabled = false;
    _smtpTls = 'ssl';
    _barkCtrl.clear();
    _tgTokenCtrl.clear();
    _tgChatCtrl.clear();
    _tgBaseCtrl.clear();
    _whUrlCtrl.clear();
    _whSecretCtrl.clear();
    _ppTokenCtrl.clear();
    _smtpHostCtrl.clear();
    _smtpPortCtrl.clear();
    _smtpUserCtrl.clear();
    _smtpPassCtrl.clear();
    _smtpFromCtrl.clear();
    _smtpToCtrl.clear();
    _blocklistCtrl.clear();
    _clearBark = false;
    _clearTg = false;
    _clearWebhook = false;
    _clearPushplus = false;
    _clearSmtp = false;
  }

  void _syncFromConfig(PushCenterState st, U30ConnectionState conn) {
    if (_editDeviceId != null &&
        (_editDeviceId != conn.activeDeviceId ||
            _editEpoch != conn.sessionEpoch ||
            !conn.isAuthenticated)) {
      _resetFormForSessionSwitch();
    }
    final cfg = st.config;
    final devId = st.boundDeviceId ?? conn.activeDeviceId;
    final epoch = st.boundEpoch ?? conn.sessionEpoch;
    if (!st.configKnown ||
        cfg == null ||
        !conn.isAuthenticated ||
        devId == null ||
        devId.isEmpty ||
        epoch <= 0 ||
        devId != conn.activeDeviceId ||
        epoch != conn.sessionEpoch) {
      return;
    }
    if (_syncedDeviceId == devId &&
        _syncedEpoch == epoch &&
        _syncedVersion == st.dataVersion) {
      return;
    }
    _syncedDeviceId = devId;
    _syncedEpoch = epoch;
    _syncedVersion = st.dataVersion;
    _editDeviceId = devId;
    _editEpoch = epoch;
    _enabled = cfg.enabled;
    _pushSms = cfg.pushSms;
    _pushCalls = cfg.pushCalls;
    _autoHangupCalls = cfg.autoHangupCalls;
    _tgBotEnabled = cfg.tgBotEnabled;
    _smtpTls = cfg.smtpTls;
    _tgChatCtrl.text = cfg.tgChatId;
    _tgBaseCtrl.text = cfg.tgApiBase;
    _smtpHostCtrl.text = cfg.smtpHost;
    _smtpPortCtrl.text = cfg.smtpPort.toString();
    _smtpUserCtrl.text = cfg.smtpUser;
    _smtpFromCtrl.text = cfg.smtpFrom;
    _smtpToCtrl.text = cfg.smtpTo;
    _blocklistCtrl.text = cfg.keywordBlocklist;
    // Secrets are strictly cleared after sync so previews are never written back.
    _barkCtrl.clear();
    _tgTokenCtrl.clear();
    _whUrlCtrl.clear();
    _whSecretCtrl.clear();
    _ppTokenCtrl.clear();
    _smtpPassCtrl.clear();
    _clearBark = false;
    _clearTg = false;
    _clearWebhook = false;
    _clearPushplus = false;
    _clearSmtp = false;
  }

  Future<void> _save() async {
    final port = int.tryParse(_smtpPortCtrl.text.trim());
    if (port == null || port < 1 || port > 65535) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('SMTP 端口需为 1~65535 整数')),
      );
      return;
    }
    final res = await ref.read(pushCenterProvider.notifier).savePushConfig(
          enabled: _enabled,
          pushSms: _pushSms,
          pushCalls: _pushCalls,
          autoHangupCalls: _autoHangupCalls,
          tgBotEnabled: _tgBotEnabled,
          keywordBlocklist: _blocklistCtrl.text,
          barkUrl: _barkCtrl.text,
          clearBark: _clearBark,
          tgBotToken: _tgTokenCtrl.text,
          tgChatId: _tgChatCtrl.text,
          tgApiBase: _tgBaseCtrl.text,
          clearTg: _clearTg,
          webhookUrl: _whUrlCtrl.text,
          webhookSecret: _whSecretCtrl.text,
          clearWebhook: _clearWebhook,
          pushplusToken: _ppTokenCtrl.text,
          clearPushplus: _clearPushplus,
          smtpHost: _smtpHostCtrl.text,
          smtpPort: port,
          smtpUser: _smtpUserCtrl.text,
          smtpPass: _smtpPassCtrl.text,
          smtpFrom: _smtpFromCtrl.text,
          smtpTo: _smtpToCtrl.text,
          smtpTls: _smtpTls,
          clearSmtp: _clearSmtp,
          expectedDeviceId: _editDeviceId ?? '',
          expectedEpoch: _editEpoch ?? 0,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
  }

  Future<void> _runTest(String channel) async {
    final res = await ref.read(pushCenterProvider.notifier).testPush(
          channel: channel,
          expectedDeviceId: _editDeviceId ?? '',
          expectedEpoch: _editEpoch ?? 0,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
  }

  Future<void> _runTgBotTest() async {
    final res = await ref.read(pushCenterProvider.notifier).testTgBot(
          draftToken: _tgTokenCtrl.text,
          draftApiBase: _tgBaseCtrl.text,
          expectedDeviceId: _editDeviceId ?? '',
          expectedEpoch: _editEpoch ?? 0,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
  }

  @override
  void dispose() {
    _barkCtrl.dispose();
    _tgTokenCtrl.dispose();
    _tgChatCtrl.dispose();
    _tgBaseCtrl.dispose();
    _whUrlCtrl.dispose();
    _whSecretCtrl.dispose();
    _ppTokenCtrl.dispose();
    _smtpHostCtrl.dispose();
    _smtpPortCtrl.dispose();
    _smtpUserCtrl.dispose();
    _smtpPassCtrl.dispose();
    _smtpFromCtrl.dispose();
    _smtpToCtrl.dispose();
    _blocklistCtrl.dispose();
    super.dispose();
  }
}

class _PushCenterPageState extends _PushCenterPageStateBase
    with _PushChannelSectionsMixin, _PushCardRouteSheetMixin {
  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted && ref.read(connectionProvider).isAuthenticated) {
        unawaited(ref.read(pushCenterProvider.notifier).refresh());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changed = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changed) _resetFormForSessionSwitch();
    });
    final conn = ref.watch(connectionProvider);
    final st = ref.watch(pushCenterProvider);
    _syncFromConfig(st, conn);
    final cfg = st.config;
    final rq = st.retryQueue;
    final pend = rq?.pending;

    return Scaffold(
      appBar: AppBar(
        title: const Text('消息转发与推送'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: st.loading
                ? null
                : () {
                    unawaited(
                      ref.read(callMonitorProvider.notifier).syncStatus(),
                    );
                    ref.read(pushCenterProvider.notifier).refresh();
                  },
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () {
          unawaited(ref.read(callMonitorProvider.notifier).syncStatus());
          return ref.read(pushCenterProvider.notifier).refresh();
        },
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 32),
          children: [
            if (st.error != null)
              _statusBanner(const Color(0xFFFB7185), st.error!),
            if (st.notice != null)
              _statusBanner(const Color(0xFF10B981), st.notice!),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        U30IconBadge(
                          icon: Icons.notifications_active_outlined,
                          color: _enabled
                              ? const Color(0xFF34D399)
                              : const Color(0xFF818CF8),
                          size: 34,
                          iconSize: 18,
                          radius: 10,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                '设备端 24h 转发总控',
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                cfg == null
                                    ? '正在读取设备端推送配置...'
                                    : '已配置 ${cfg.activeChannelCount} / 5 条通道 · 独立路由 ${cfg.cardRouteCount} 张卡',
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(fontSize: 11.5),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          value: _enabled,
                          onChanged: (st.busy || cfg == null)
                              ? null
                              : (v) => setState(() => _enabled = v),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        FilterChip(
                          label: const Text('转发短信'),
                          selected: _pushSms,
                          onSelected: cfg == null ? null : (v) => setState(() => _pushSms = v),
                        ),
                        FilterChip(
                          label: const Text('来电提醒'),
                          selected: _pushCalls,
                          onSelected: cfg == null ? null : (v) => setState(() => _pushCalls = v),
                        ),
                        FilterChip(
                          label: const Text('来电自动拒接'),
                          selected: _autoHangupCalls,
                          onSelected: cfg == null
                              ? null
                              : (v) => setState(() => _autoHangupCalls = v),
                        ),
                      ],
                    ),
                    if (rq != null) ...[
                      const Divider(height: 18),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '待重试: ${pend ?? '未知'} · 重试中: ${rq.retrying} · 失败: ${rq.failed} · 过期: ${rq.expired}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          TextButton.icon(
                            onPressed: st.busy
                                ? null
                                : () async {
                                    final res = await ref
                                        .read(pushCenterProvider.notifier)
                                        .retryQueueNow(
                                          expectedDeviceId: _editDeviceId ?? '',
                                          expectedEpoch: _editEpoch ?? 0,
                                        );
                                    if (!context.mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(content: Text(res.message)),
                                    );
                                  },
                            icon: const Icon(Icons.replay_rounded, size: 16),
                            label: const Text('立即重发'),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            const LocalCallAlertCard(),
            const SizedBox(height: 10),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Text(
                '全局转发通道（默认全折叠，密钥留空保留原值）',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
              ),
            ),
            ..._buildChannelSections(context, st),
            const SizedBox(height: 10),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: _blocklistCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        labelText: '关键词屏蔽列表（逗号或换行分隔）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: (st.busy || cfg == null) ? null : _save,
                        icon: const Icon(Icons.save_rounded, size: 18),
                        label: Text(st.busy ? '保存中...' : '保存推送与来电配置'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            _buildCardRoutesSection(context, st),
            if (st.events.isNotEmpty) ...[
              const SizedBox(height: 10),
              Card(
                child: ExpansionTile(
                  initiallyExpanded: false,
                  title: Text('最近推送记录（${st.events.length}）', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  children: [
                    for (final ev in st.events.take(10))
                      ListTile(
                        dense: true,
                        leading: Icon(
                          ev.ok ? Icons.check_circle_outline : Icons.error_outline,
                          size: 16,
                          color: ev.ok ? const Color(0xFF10B981) : const Color(0xFFFB7185),
                        ),
                        title: Text(ev.title, style: const TextStyle(fontSize: 12)),
                        subtitle: Text(
                          '${ev.time.isNotEmpty ? '${ev.time} · ' : ''}${ev.detail}',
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

  Widget _statusBanner(Color color, String text) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Expanded(child: Text(text, style: TextStyle(fontSize: 12, color: color))),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: () => ref.read(pushCenterProvider.notifier).clearMessages(),
            icon: Icon(Icons.close_rounded, size: 16, color: color),
          ),
        ],
      ),
    );
  }
}
