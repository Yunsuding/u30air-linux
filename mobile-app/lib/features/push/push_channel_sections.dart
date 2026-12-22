part of 'push_center_page.dart';

mixin _PushChannelSectionsMixin on _PushCenterPageStateBase {
  List<Widget> _buildChannelSections(BuildContext context, PushCenterState st) {
    final cfg = st.config;
    final bot = st.tgBot;
    return [
      _channelTile(
        title: 'Bark（iOS 推送）',
        configured: cfg?.barkConfigured == true,
        preview: cfg?.barkPreview ?? '',
        cleared: _clearBark,
        children: [
          TextField(
            controller: _barkCtrl,
            obscureText: true,
            enabled: !_clearBark,
            decoration: InputDecoration(
              labelText: 'Bark URL（留空保持原值）',
              helperText: cfg?.barkConfigured == true
                  ? '当前已配置：${cfg!.barkPreview}'
                  : '未配置',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Checkbox(
                value: _clearBark,
                onChanged: cfg?.barkConfigured == true
                    ? (v) => _updateUi(() => _clearBark = v == true)
                    : null,
              ),
              const Expanded(child: Text('清除已保存 Bark 配置', style: TextStyle(fontSize: 12))),
              TextButton(
                onPressed: (st.busy || cfg?.barkConfigured != true)
                    ? null
                    : () => _runTest('bark'),
                child: const Text('测试 Bark'),
              ),
            ],
          ),
        ],
      ),
      _channelTile(
        title: 'Telegram 机器人',
        configured: cfg?.tgConfigured == true,
        preview: cfg?.tgTokenPreview ?? '',
        cleared: _clearTg,
        children: [
          if (bot != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'Bot 状态：${bot.running ? '运行中' : (bot.enabled ? '已启用未运行' : '已关闭')}'
                ' · 已处理 ${bot.handledCount}'
                '${bot.lastError.isNotEmpty ? '\n最近异常：${bot.lastError}' : ''}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('启用 Telegram Bot 交互指令'),
            value: _tgBotEnabled,
            onChanged: _clearTg ? null : (v) => _updateUi(() => _tgBotEnabled = v),
          ),
          TextField(
            controller: _tgTokenCtrl,
            obscureText: true,
            enabled: !_clearTg,
            decoration: InputDecoration(
              labelText: 'Bot Token（留空保持原值）',
              helperText: cfg?.tgTokenSet == true ? '已保存：${cfg!.tgTokenPreview}' : '未设置',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _tgChatCtrl,
            enabled: !_clearTg,
            decoration: const InputDecoration(
              labelText: 'Chat ID（多个用逗号分隔）',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _tgBaseCtrl,
            enabled: !_clearTg,
            decoration: const InputDecoration(
              labelText: 'Telegram API 地址（可选反代，留空默认官方）',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 4,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Checkbox(
                    value: _clearTg,
                    onChanged: (cfg?.tgConfigured == true || cfg?.tgTokenSet == true)
                        ? (v) => _updateUi(() => _clearTg = v == true)
                        : null,
                  ),
                  const Text('清除 TG 配置', style: TextStyle(fontSize: 12)),
                ],
              ),
              TextButton(
                onPressed: st.busy ? null : _runTgBotTest,
                child: const Text('测试 Bot'),
              ),
              TextButton(
                onPressed: (st.busy || cfg?.tgConfigured != true)
                    ? null
                    : () => _runTest('telegram'),
                child: const Text('测试推送'),
              ),
            ],
          ),
        ],
      ),
      _channelTile(
        title: 'Webhook（HMAC 签名）',
        configured: cfg?.webhookConfigured == true,
        preview: cfg?.webhookPreview ?? '',
        cleared: _clearWebhook,
        children: [
          TextField(
            controller: _whUrlCtrl,
            obscureText: true,
            enabled: !_clearWebhook,
            decoration: InputDecoration(
              labelText: 'Webhook URL（留空保持原值）',
              helperText: cfg?.webhookConfigured == true
                  ? '当前已配置：${cfg!.webhookPreview}'
                  : '未配置',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _whSecretCtrl,
            obscureText: true,
            enabled: !_clearWebhook,
            decoration: InputDecoration(
              labelText: 'HMAC Secret（留空保持原值）',
              helperText: cfg?.webhookSecretSet == true ? '已设置密钥' : '未设置',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Checkbox(
                value: _clearWebhook,
                onChanged: cfg?.webhookConfigured == true
                    ? (v) => _updateUi(() => _clearWebhook = v == true)
                    : null,
              ),
              const Expanded(child: Text('清除 Webhook 配置', style: TextStyle(fontSize: 12))),
              TextButton(
                onPressed: (st.busy || cfg?.webhookConfigured != true)
                    ? null
                    : () => _runTest('webhook'),
                child: const Text('测试 Webhook'),
              ),
            ],
          ),
        ],
      ),
      _channelTile(
        title: 'PushPlus（微信推送）',
        configured: cfg?.pushplusConfigured == true,
        preview: cfg?.pushplusPreview ?? '',
        cleared: _clearPushplus,
        children: [
          TextField(
            controller: _ppTokenCtrl,
            obscureText: true,
            enabled: !_clearPushplus,
            decoration: InputDecoration(
              labelText: 'PushPlus Token（留空保持原值）',
              helperText: cfg?.pushplusConfigured == true
                  ? '已保存：${cfg!.pushplusPreview}'
                  : '未设置',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Checkbox(
                value: _clearPushplus,
                onChanged: cfg?.pushplusConfigured == true
                    ? (v) => _updateUi(() => _clearPushplus = v == true)
                    : null,
              ),
              const Expanded(child: Text('清除 PushPlus Token', style: TextStyle(fontSize: 12))),
              TextButton(
                onPressed: (st.busy || cfg?.pushplusConfigured != true)
                    ? null
                    : () => _runTest('pushplus'),
                child: const Text('测试 PushPlus'),
              ),
            ],
          ),
        ],
      ),
      _channelTile(
        title: 'SMTP 邮件',
        configured: cfg?.smtpConfigured == true,
        preview: cfg?.smtpTo ?? '',
        cleared: _clearSmtp,
        children: [
          Row(
            children: [
              Expanded(
                flex: 3,
                child: TextField(
                  controller: _smtpHostCtrl,
                  enabled: !_clearSmtp,
                  decoration: const InputDecoration(
                    labelText: 'SMTP Host',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _smtpPortCtrl,
                  enabled: !_clearSmtp,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '端口',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            value: _smtpTls,
            decoration: const InputDecoration(
              labelText: '加密方式',
              border: OutlineInputBorder(),
            ),
            items: const [
              DropdownMenuItem(value: 'ssl', child: Text('SSL/TLS')),
              DropdownMenuItem(value: 'starttls', child: Text('STARTTLS')),
              DropdownMenuItem(value: 'none', child: Text('无加密')),
            ],
            onChanged: _clearSmtp ? null : (v) => _updateUi(() => _smtpTls = v ?? 'ssl'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _smtpUserCtrl,
            enabled: !_clearSmtp,
            decoration: const InputDecoration(labelText: 'SMTP 账号', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _smtpPassCtrl,
            obscureText: true,
            enabled: !_clearSmtp,
            decoration: InputDecoration(
              labelText: 'SMTP 密码（留空保持原值）',
              helperText: cfg?.smtpPassSet == true ? '已设置密码' : '未设置',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _smtpFromCtrl,
            enabled: !_clearSmtp,
            decoration: const InputDecoration(labelText: '发件人 From', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _smtpToCtrl,
            enabled: !_clearSmtp,
            decoration: const InputDecoration(labelText: '收件人 To', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Checkbox(
                value: _clearSmtp,
                onChanged: cfg?.smtpConfigured == true
                    ? (v) => _updateUi(() => _clearSmtp = v == true)
                    : null,
              ),
              const Expanded(child: Text('清除 SMTP 配置', style: TextStyle(fontSize: 12))),
              TextButton(
                onPressed: (st.busy || cfg?.smtpConfigured != true)
                    ? null
                    : () => _runTest('email'),
                child: const Text('测试邮件'),
              ),
            ],
          ),
        ],
      ),
    ];
  }

  Widget _channelTile({
    required String title,
    required bool configured,
    required String preview,
    required bool cleared,
    required List<Widget> children,
  }) {
    final badgeText = cleared ? '待清除' : (configured ? '已配置' : '未配置');
    final badgeColor = cleared
        ? const Color(0xFFFB7185)
        : (configured ? const Color(0xFF10B981) : Colors.grey);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ExpansionTile(
        initiallyExpanded: false,
        title: Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
        subtitle: Text(
          preview.isNotEmpty && configured && !cleared ? '$badgeText · $preview' : badgeText,
          style: TextStyle(fontSize: 11, color: badgeColor),
        ),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
        children: children,
      ),
    );
  }
}
