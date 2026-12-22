part of 'comm_page.dart';

mixin _CommSmsCardsMixin on _CommPageStateBase {
  @override
  Widget _buildThreadCard(BuildContext context, SmsThreadSummary th) {
    final hasUnread = th.unreadCount > 0;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _openThreadDetail(th),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (hasUnread) ...[
                    Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: Color(0xFF06B6D4),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      th.peer,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight:
                            hasUnread ? FontWeight.bold : FontWeight.w600,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    th.lastTime,
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(fontSize: 11),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  _badge(th.cardLabel, const Color(0xFF818CF8)),
                  for (final ch in th.channels)
                    _badge(
                      ch == 'vowifi' ? 'VoWiFi' : 'SIM ${th.slot}',
                      ch == 'vowifi'
                          ? const Color(0xFF10B981)
                          : const Color(0xFF06B6D4),
                    ),
                  if (hasUnread)
                    _badge('${th.unreadCount} 条未读', const Color(0xFFF59E0B)),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                th.lastText.isNotEmpty
                    ? th.lastText
                    : (th.lastKind == 'call' ? '[语音通话记录]' : ''),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              if (th.lastOtp.isNotEmpty) ...[
                const SizedBox(height: 8),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _copyText(th.lastOtp, '验证码'),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF06B6D4).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: const Color(0xFF06B6D4).withValues(alpha: 0.4),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.copy_rounded,
                          size: 14,
                          color: Color(0xFF22D3EE),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '验证码 ${th.lastOtp} · 点击复制',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF22D3EE),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget _buildMessageCard(BuildContext context, SmsMessageItem item) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (item.unread) ...[
                  Container(
                    width: 7,
                    height: 7,
                    decoration: const BoxDecoration(
                      color: Color(0xFF06B6D4),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(
                    '${item.isOutbound ? '发至' : '来自'} ${item.peer}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  item.time,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(fontSize: 11),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                _badge(item.cardLabel, const Color(0xFF818CF8)),
                _badge(
                  item.isVoWifi ? 'VoWiFi' : 'SIM ${item.slot}',
                  item.isVoWifi
                      ? const Color(0xFF10B981)
                      : const Color(0xFF06B6D4),
                ),
                if (item.isCall) _badge('语音通话', const Color(0xFFF59E0B)),
                if (item.deliveryStatus.isNotEmpty)
                  _badge(
                    item.deliveryLabel,
                    item.deliveryStatus == 'failed'
                        ? const Color(0xFFFB7185)
                        : const Color(0xFF94A3B8),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            SelectableText(
              item.text.isNotEmpty ? item.text : (item.isCall ? '[语音通话]' : ''),
            ),
            if (item.transcript.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '转写：${item.transcript}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (item.translation.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                '译文：${item.translation}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (item.otpCode.isNotEmpty) ...[
              const SizedBox(height: 8),
              ActionChip(
                avatar: const Icon(Icons.copy_rounded, size: 15),
                label: Text('复制验证码 ${item.otpCode}'),
                onPressed: () => _copyText(item.otpCode, '验证码'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _badge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.w600),
      ),
    );
  }

  @override
  Widget _emptyCard(String title, String subtitle) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            const Icon(Icons.inbox_outlined, size: 36, color: Colors.grey),
            const SizedBox(height: 8),
            Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
