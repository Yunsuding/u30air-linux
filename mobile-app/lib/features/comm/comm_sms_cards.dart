part of 'comm_page.dart';

mixin _CommSmsCardsMixin on _CommPageStateBase {
  @override
  Widget _buildThreadCard(BuildContext context, SmsThreadSummary th) {
    final hasUnread = th.unreadCount > 0;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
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
                      width: 7,
                      height: 7,
                      decoration: const BoxDecoration(
                        color: Color(0xFF22D3EE),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      th.peer,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight:
                            hasUnread ? FontWeight.w700 : FontWeight.w600,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    th.lastTime,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontSize: 10.5,
                          fontFamily: 'monospace',
                        ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  _badge(th.cardLabel, const Color(0xFF818CF8)),
                  for (final ch in th.channels)
                    _badge(
                      ch == 'vowifi' ? 'VoWiFi' : 'SIM ${th.slot}',
                      ch == 'vowifi'
                          ? const Color(0xFF34D399)
                          : const Color(0xFF22D3EE),
                    ),
                  if (hasUnread)
                    _badge('${th.unreadCount} 条未读', const Color(0xFFFBBF24)),
                ],
              ),
              const SizedBox(height: 7),
              Text(
                th.lastText.isNotEmpty
                    ? th.lastText
                    : (th.lastKind == 'call' ? '[语音通话记录]' : ''),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontSize: 12.5,
                      height: 1.4,
                    ),
              ),
              if (th.lastOtp.isNotEmpty) ...[
                const SizedBox(height: 8),
                _buildOtpCopyPill(
                  context,
                  th.lastOtp,
                  '验证码 ${th.lastOtp} · 点击复制',
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOtpCopyPill(BuildContext context, String code, String label) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fg = isDark ? const Color(0xFF22D3EE) : const Color(0xFF0E7490);
    final bg = isDark
        ? const Color(0xFF22D3EE).withValues(alpha: 0.12)
        : const Color(0xFFE0F2FE);
    final border = isDark
        ? const Color(0xFF22D3EE).withValues(alpha: 0.4)
        : const Color(0xFF0891B2).withValues(alpha: 0.45);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => _copyText(code, '验证码'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.copy_rounded, size: 13.5, color: fg),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                softWrap: true,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'monospace',
                  color: fg,
                ),
              ),
            ),
          ],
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
                      color: Color(0xFF22D3EE),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(
                    '${item.isOutbound ? '发至' : '来自'} ${item.peer}',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  item.time,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontSize: 10.5,
                        fontFamily: 'monospace',
                      ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                _badge(item.cardLabel, const Color(0xFF818CF8)),
                _badge(
                  item.isVoWifi ? 'VoWiFi' : 'SIM ${item.slot}',
                  item.isVoWifi
                      ? const Color(0xFF34D399)
                      : const Color(0xFF22D3EE),
                ),
                if (item.isCall) _badge('语音通话', const Color(0xFFFBBF24)),
                if (item.deliveryStatus.isNotEmpty)
                  _badge(
                    item.deliveryLabel,
                    item.deliveryStatus == 'failed'
                        ? const Color(0xFFFB7185)
                        : const Color(0xFF94A3B8),
                  ),
              ],
            ),
            const SizedBox(height: 7),
            SelectableText(
              item.text.isNotEmpty ? item.text : (item.isCall ? '[语音通话]' : ''),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontSize: 13,
                    height: 1.4,
                  ),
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
              _buildOtpCopyPill(context, item.otpCode, '复制验证码 ${item.otpCode}'),
            ],
          ],
        ),
      ),
    );
  }

  Widget _badge(String text, Color color) {
    return U30StatusPill(text: text, color: color, fontSize: 10);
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
