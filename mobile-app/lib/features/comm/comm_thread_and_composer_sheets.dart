part of 'comm_page.dart';

class _ThreadDetailSheet extends ConsumerWidget {
  const _ThreadDetailSheet({
    required this.expectedDeviceId,
    required this.expectedEpoch,
    required this.thread,
    required this.onCopyOtp,
    required this.onReply,
  });

  final String expectedDeviceId;
  final int expectedEpoch;
  final SmsThreadSummary thread;
  final void Function(String code) onCopyOtp;
  final Future<void> Function(SmsThreadSummary liveThread) onReply;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final conn = ref.watch(connectionProvider);
    final sessionChanged = !conn.isAuthenticated ||
        conn.activeDeviceId != expectedDeviceId ||
        conn.sessionEpoch != expectedEpoch;
    final state = ref.watch(smsInboxProvider);
    final ctrl = ref.read(smsInboxProvider.notifier);
    final liveThread =
        state.threads.where((t) => t.threadId == thread.threadId).firstOrNull ??
            thread;
    final matchesSelectedThread =
        state.selectedThreadId == thread.threadId && !sessionChanged;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.78,
      maxChildSize: 0.94,
      minChildSize: 0.45,
      builder: (ctx, scrollCtrl) {
        if (sessionChanged) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('设备会话已切换，已隐藏原设备会话内容'),
                  const SizedBox(height: 12),
                  FilledButton.tonal(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ),
          );
        }
        return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        liveThread.peer,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        '${liveThread.cardLabel} · 共 ${liveThread.totalCount} 条',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (liveThread.unreadCount > 0 && !sessionChanged)
                  TextButton(
                    onPressed: state.actionBusy
                        ? null
                        : () => ctrl.markThreadRead(
                              liveThread,
                              expectedDeviceId: expectedDeviceId,
                              expectedEpoch: expectedEpoch,
                            ),
                    child: const Text('标为已读'),
                  ),
                FilledButton.tonalIcon(
                  onPressed: sessionChanged ? null : () => onReply(liveThread),
                  icon: const Icon(Icons.reply_rounded, size: 16),
                  label: const Text('回复'),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: sessionChanged
                ? const Center(child: Text('设备会话已切换，请关闭此面板'))
                : !matchesSelectedThread
                    ? const Center(child: CircularProgressIndicator())
                    : ListView.builder(
                        controller: scrollCtrl,
                        padding: const EdgeInsets.all(14),
                        itemCount: state.items.length +
                            (state.nextCursor != null ? 1 : 0),
                        itemBuilder: (ctx, i) {
                          if (i >= state.items.length) {
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: OutlinedButton(
                                onPressed:
                                    state.loadingMore ? null : ctrl.loadMore,
                                child: Text(
                                  state.loadingMore ? '加载中…' : '加载更早消息',
                                ),
                              ),
                            );
                          }
                          final m = state.items[i];
                          final align = m.isOutbound
                              ? Alignment.centerRight
                              : Alignment.centerLeft;
                          final bg = m.isOutbound
                              ? const Color(0xFF06B6D4).withValues(alpha: 0.16)
                              : Theme.of(context)
                                  .colorScheme
                                  .surfaceContainerHighest;
                          return Align(
                            alignment: align,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 320),
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: bg,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SelectableText(
                                    m.text.isNotEmpty
                                        ? m.text
                                        : (m.isCall ? '[语音通话记录]' : ''),
                                  ),
                                  if (m.transcript.isNotEmpty) ...[
                                    const SizedBox(height: 4),
                                    Text(
                                      '转写：${m.transcript}',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall,
                                    ),
                                  ],
                                  if (m.translation.isNotEmpty) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      '译文：${m.translation}',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall,
                                    ),
                                  ],
                                  if (m.audioId.isNotEmpty)
                                    CommRecordingBar(
                                      message: m,
                                      expectedDeviceId: expectedDeviceId,
                                      expectedEpoch: expectedEpoch,
                                    ),
                                  if (m.otpCode.isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    ActionChip(
                                      avatar: const Icon(
                                        Icons.copy_rounded,
                                        size: 14,
                                      ),
                                      label: Text('复制 ${m.otpCode}'),
                                      onPressed: () => onCopyOtp(m.otpCode),
                                    ),
                                  ],
                                  const SizedBox(height: 4),
                                  Text(
                                    [
                                      m.time,
                                      m.isVoWifi ? 'VoWiFi' : 'SIM ${m.slot}',
                                      if (m.deliveryStatus.isNotEmpty)
                                        m.deliveryLabel,
                                      if (m.parts > 1)
                                        '${m.deliveredParts}/${m.parts}片',
                                    ].join(' · '),
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(fontSize: 10),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ],
      );
      },
    );
  }
}

class _SmsComposerSheet extends ConsumerStatefulWidget {
  const _SmsComposerSheet({
    required this.expectedDeviceId,
    required this.expectedEpoch,
    this.preferredLineId,
    this.preferredIccidMasked = '',
    this.isReply = false,
    this.initialTo = '',
  });

  final String expectedDeviceId;
  final int expectedEpoch;
  final String? preferredLineId;
  final String preferredIccidMasked;
  final bool isReply;
  final String initialTo;

  @override
  ConsumerState<_SmsComposerSheet> createState() => _SmsComposerSheetState();
}

class _SmsComposerSheetState extends ConsumerState<_SmsComposerSheet> {
  late final TextEditingController _toCtrl;
  final TextEditingController _textCtrl = TextEditingController();
  String? _selectedLineId;
  String _selectedIccidMasked = '';
  bool _initializedDefault = false;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _toCtrl = TextEditingController(text: widget.initialTo);
    _selectedLineId = widget.preferredLineId;
  }

  @override
  void dispose() {
    _toCtrl.dispose();
    _textCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final sessionChanged = !conn.isAuthenticated ||
        conn.activeDeviceId != widget.expectedDeviceId ||
        conn.sessionEpoch != widget.expectedEpoch;
    final lines = ref.watch(smsInboxProvider).sendLines;
    if (sessionChanged) {
      return Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          12,
          16,
          24 + MediaQuery.of(context).viewInsets.bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '设备会话已切换，已禁用并隐藏原会话草稿。',
              style: TextStyle(color: Color(0xFFFB7185), fontSize: 13),
            ),
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    }
    if (!_initializedDefault && lines.isNotEmpty) {
      if (widget.isReply) {
        final cand = widget.preferredLineId == null
            ? null
            : lines.where((l) => l.id == widget.preferredLineId).firstOrNull;
        final iccidMismatch = cand != null &&
            widget.preferredIccidMasked.isNotEmpty &&
            (cand.iccidMasked.isEmpty ||
                cand.iccidMasked != widget.preferredIccidMasked);
        if (cand != null && !iccidMismatch) {
          _selectedLineId = cand.id;
          _selectedIccidMasked = widget.preferredIccidMasked.isNotEmpty
              ? widget.preferredIccidMasked
              : cand.iccidMasked;
        } else {
          _selectedLineId = null;
          _selectedIccidMasked = '';
        }
      } else {
        final def = _selectedLineId != null
            ? (lines.where((l) => l.id == _selectedLineId).firstOrNull ??
                lines.where((l) => !l.receiveOnly).firstOrNull ??
                lines.first)
            : (lines.where((l) => !l.receiveOnly).firstOrNull ?? lines.first);
        _selectedLineId = def.id;
        _selectedIccidMasked = def.iccidMasked;
      }
      _initializedDefault = true;
    }
    // Never silently fall back to another line when a chosen or replied line disappears.
    final effectiveId = (_selectedLineId != null &&
            lines.any((l) => l.id == _selectedLineId))
        ? _selectedLineId
        : null;
    final selected = lines.where((l) => l.id == effectiveId).firstOrNull;
    final selectedIccidMismatch = selected != null &&
        _selectedIccidMasked.isNotEmpty &&
        (selected.iccidMasked.isEmpty ||
            selected.iccidMasked != _selectedIccidMasked);
    final isVo = selected?.isVoWifi ?? false;
    final runeLen = _textCtrl.text.runes.length;
    final missingReplyLine =
        widget.isReply && lines.isNotEmpty && effectiveId == null;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        0,
        16,
        16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '发送短信',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            if (missingReplyLine) ...[
              const SizedBox(height: 8),
              const Text(
                '原会话线路当前不可用或已换卡，请手动选择发信线路后再发送。',
                style: TextStyle(color: Color(0xFFF59E0B), fontSize: 12),
              ),
            ],
            if (selectedIccidMismatch) ...[
              const SizedBox(height: 8),
              const Text(
                '当前线路卡身份（ICCID）已变化或无法核验，请重新选择发信线路。',
                style: TextStyle(color: Color(0xFFFB7185), fontSize: 12),
              ),
            ],
            const SizedBox(height: 12),
            if (lines.isEmpty)
              const Text('未检测到可用发信线路，请先刷新设备状态。')
            else
              DropdownButtonFormField<String>(
                value: effectiveId,
                decoration: const InputDecoration(
                  labelText: '发送线路',
                  border: OutlineInputBorder(),
                ),
                items: lines
                    .map(
                      (l) => DropdownMenuItem(
                        value: l.id,
                        child: Text(
                          '${l.label}（${l.displaySubtitle}）',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                    .toList(),
                onChanged: _submitting
                    ? null
                    : (v) {
                        final picked =
                            lines.where((l) => l.id == v).firstOrNull;
                        setState(() {
                          _selectedLineId = v;
                          _selectedIccidMasked = picked?.iccidMasked ?? '';
                        });
                      },
              ),
            if (selected != null && selected.receiveOnly) ...[
              const SizedBox(height: 8),
              Text(
                selected.receiveOnlyReason,
                style: const TextStyle(color: Color(0xFFFB7185), fontSize: 12),
              ),
            ],
            const SizedBox(height: 10),
            TextField(
              controller: _toCtrl,
              keyboardType: TextInputType.phone,
              enabled: !_submitting,
              decoration: InputDecoration(
                labelText: '收件号码',
                hintText: isVo ? '例如 +447700900123' : '例如 10086 或 +86138...',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _textCtrl,
              maxLines: 4,
              enabled: !_submitting,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: '短信内容',
                helperText: isVo ? '$runeLen / 600 字（VoWiFi 上限）' : '$runeLen 字',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: (_submitting ||
                      selected == null ||
                      selected.receiveOnly ||
                      selectedIccidMismatch)
                  ? null
                  : () async {
                      final liveLine = ref
                          .read(smsInboxProvider)
                          .sendLines
                          .where((l) => l.id == effectiveId)
                          .firstOrNull;
                      if (liveLine == null || liveLine.receiveOnly) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('发信线路状态已变化，请重新选择')),
                        );
                        return;
                      }
                      if (_selectedIccidMasked.isNotEmpty &&
                          (liveLine.iccidMasked.isEmpty ||
                              liveLine.iccidMasked != _selectedIccidMasked)) {
                        setState(() {
                          _selectedLineId = null;
                          _selectedIccidMasked = '';
                        });
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('当前线路卡身份（ICCID）已变化或无法核验，请重新选择'),
                          ),
                        );
                        return;
                      }
                      setState(() => _submitting = true);
                      try {
                        final res = await ref
                            .read(smsInboxProvider.notifier)
                            .sendSms(
                              line: liveLine,
                              to: _toCtrl.text,
                              text: _textCtrl.text,
                              expectedIccidMasked: _selectedIccidMasked,
                              expectedDeviceId: widget.expectedDeviceId,
                              expectedEpoch: widget.expectedEpoch,
                              requireLiveSendLine: true,
                            );
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(res.message)),
                        );
                        if (res.outcome == SmsSendOutcome.sent ||
                            res.outcome == SmsSendOutcome.pending) {
                          Navigator.of(context).pop();
                        }
                      } finally {
                        if (mounted) {
                          setState(() => _submitting = false);
                        }
                      }
                    },
              icon: _submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send_rounded, size: 18),
              label: Text(_submitting ? '正在提交…' : '单次发送（防重发保护）'),
            ),
          ],
        ),
      ),
    );
  }
}
