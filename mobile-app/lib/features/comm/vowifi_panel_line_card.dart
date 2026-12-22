part of 'vowifi_panel.dart';

Widget _buildVoWifiLineCard(
  BuildContext context,
  WidgetRef ref,
  VoWifiState voState,
  VoWifiLineStatus line,
) {
  final ctrl = ref.read(vowifiProvider.notifier);
  final scheme = Theme.of(context).colorScheme;
  final primaryTitle = line.carrier.isNotEmpty ? line.carrier : line.displayLabel;
  final subtitleParts = <String>[
    if (line.msisdn.isNotEmpty && line.msisdn != primaryTitle) line.msisdn,
    if (line.iccidMasked.isNotEmpty && line.iccidMasked != primaryTitle)
      line.iccidMasked,
  ];

  final Color statusColor;
  final String statusText;
  if (line.voiceCallActive) {
    statusColor = const Color(0xFFF59E0B);
    statusText = '自动录音中';
  } else if (line.activeCall != null) {
    statusColor = const Color(0xFF06B6D4);
    statusText = line.activeCall!.stateLabel;
  } else if (line.voiceOtpArmed) {
    statusColor = const Color(0xFF818CF8);
    statusText = line.registered ? '接听中 · 已注册' : '接听窗口开启';
  } else if (line.registered) {
    statusColor = const Color(0xFF10B981);
    statusText = '已注册';
  } else if (line.lastError.isEmpty &&
      (line.state == 'connecting' ||
          line.state == 'registering' ||
          line.state == 'starting')) {
    statusColor = const Color(0xFF06B6D4);
    statusText = line.stateLabel.isNotEmpty ? line.stateLabel : '连接中';
  } else {
    statusColor = line.lastError.isNotEmpty
        ? const Color(0xFFFB7185)
        : const Color(0xFFF59E0B);
    statusText = line.stateLabel.isNotEmpty ? line.stateLabel : '未注册';
  }

  final borderColor = line.voiceCallActive
      ? const Color(0xFFF59E0B).withValues(alpha: 0.55)
      : (line.voiceOtpArmed
          ? const Color(0xFF818CF8).withValues(alpha: 0.55)
          : (line.registered
              ? const Color(0xFF10B981).withValues(alpha: 0.35)
              : scheme.outlineVariant.withValues(alpha: 0.55)));

  final metaChips = <Widget>[
    if (line.slot != null && line.slot! > 0)
      _voMetaPill(context, 'SIM ${line.slot}'),
    if (line.routeMode.isNotEmpty)
      _voMetaPill(context, '路由 ${line.routeMode}'),
    if (line.epdgIp.isNotEmpty)
      _voMetaPill(context, 'ePDG ${line.epdgIp}'),
    if (line.supportsBrowserAudio)
      _voMetaPill(
        context,
        '实时语音',
        tint: const Color(0xFF10B981),
      ),
  ];

  return Card(
    margin: const EdgeInsets.only(bottom: 10),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(14),
      side: BorderSide(color: borderColor, width: 1),
    ),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Layer 1: Carrier / identity and semantic status pill.
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: statusColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      primaryTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (subtitleParts.isNotEmpty) ...[
                      const SizedBox(height: 1),
                      Text(
                        subtitleParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: statusColor.withValues(alpha: 0.35)),
                ),
                child: Text(
                  statusText,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: statusColor,
                  ),
                ),
              ),
            ],
          ),

          // Layer 2: Structured metadata chips and line-level alerts.
          if (metaChips.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: metaChips,
            ),
          ],
          if (line.lastError.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFFB7185).withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFFFB7185).withValues(alpha: 0.30),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.error_outline_rounded,
                      size: 14,
                      color: Color(0xFFFB7185),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      line.lastError,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFFB7185),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (line.voiceCallActive) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.mic_rounded,
                    size: 15,
                    color: Color(0xFFF59E0B),
                  ),
                  const SizedBox(width: 6),
                  const Expanded(
                    child: Text(
                      '正在自动录音（人工双向语音已锁定）',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Color(0xFFF59E0B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (line.activeCall != null &&
                      isValidVoControlId(line.activeCall!.callId)) ...[
                    const SizedBox(width: 6),
                    FilledButton.tonal(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 30),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: voState.actionBusy
                          ? null
                          : () => ctrl.hangupCall(
                                callId: line.activeCall!.callId,
                                lineId: line.lineId,
                              ),
                      child: const Text('结束录音', style: TextStyle(fontSize: 11)),
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (line.voiceOtpArmed) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFF818CF8).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFF818CF8).withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.hearing_rounded,
                    size: 15,
                    color: Color(0xFF818CF8),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '语音验证码接听窗口 · 剩余 ${line.voiceOtpRemainingSec} 秒',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: Color(0xFF818CF8),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],

          // Layer 3: Fixed single-row action bar.
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 36,
                  child: line.voiceOtpArmed
                      ? OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: voState.actionBusy
                              ? null
                              : () => ctrl.disarmVoiceOtp(lineId: line.lineId),
                          icon: const Icon(
                            Icons.hearing_disabled_outlined,
                            size: 16,
                          ),
                          label: const Text(
                            '关闭接听窗口',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12),
                          ),
                        )
                      : FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: voState.actionBusy
                              ? null
                              : () => ctrl.armVoiceOtp(
                                    lineId: line.lineId,
                                    seconds: 300,
                                  ),
                          icon: const Icon(Icons.hearing_outlined, size: 16),
                          label: const Text(
                            '语音接听 5分钟',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                height: 36,
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: (voState.actionBusy || !line.registered)
                      ? null
                      : () => _showUssiDialog(context, ref, line),
                  child: const Text('USSI', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                height: 36,
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: voState.actionBusy
                      ? null
                      : () => ctrl.reregister(lineId: line.lineId),
                  child: const Text('重连', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

Widget _voMetaPill(
  BuildContext context,
  String text, {
  Color? tint,
}) {
  final scheme = Theme.of(context).colorScheme;
  final bg = tint != null
      ? tint.withValues(alpha: 0.12)
      : scheme.surfaceContainerHighest.withValues(alpha: 0.65);
  final fg = tint ?? scheme.onSurfaceVariant;
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 10.5,
        fontWeight: tint != null ? FontWeight.w600 : FontWeight.w500,
        color: fg,
      ),
    ),
  );
}

Future<void> _showVoiceMutexInfoDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Row(
        children: [
          Icon(
            Icons.record_voice_over_outlined,
            size: 20,
            color: Color(0xFF818CF8),
          ),
          SizedBox(width: 8),
          Text('语音接听互斥说明'),
        ],
      ),
      content: const Text(
        '仅开启“语音验证码接听窗口”不影响人工语音拨打或接听；\n\n'
        '但当服务端正在自动接听录音（voice_call_active）时，该线路会锁定并禁止接入人工双向语音，需等待录音结束或手动点击“结束录音”。',
        style: TextStyle(fontSize: 13, height: 1.5),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}
