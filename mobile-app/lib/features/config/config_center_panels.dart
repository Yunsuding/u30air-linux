part of 'config_center_sheet.dart';

mixin _ConfigCenterPanelsMixin on _ConfigCenterSheetStateBase {
  Widget _buildEndpointTile(
    DeviceProfile dev,
    ServerEndpoint ep,
    PingResult? ping,
  ) {
    final selected = dev.activeEndpointId == ep.id;
    final trustColor = _trustColor(ep.trustLevel);
    final latency = ping != null && ping.ok ? ping.latencyMs : ep.lastLatencyMs;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: selected
              ? const Color(0xFF06B6D4)
              : Colors.grey.withValues(alpha: 0.2),
          width: selected ? 1.5 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => ref.read(connectionProvider.notifier).selectEndpoint(ep.id),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                color: selected ? const Color(0xFF06B6D4) : null,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(_trustIcon(ep.trustLevel),
                            size: 14, color: trustColor),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            ep.label,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: trustColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _trustLabel(ep.trustLevel),
                            style: TextStyle(fontSize: 10, color: trustColor),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      ep.baseUrl,
                      style: Theme.of(context).textTheme.bodySmall,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (ping != null && ping.ok)
                          Text(
                            '${ping.latencyMs} ms · v${ping.panelVersion ?? '?'}'
                            '${ping.tlsEnabled ? ' · TLS' : ''}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFF10B981),
                            ),
                          )
                        else if (ping != null && !ping.ok)
                          Text(
                            '不可达',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFFFB7185),
                            ),
                          )
                        else if (latency != null)
                          Text(
                            '上次 ${latency}ms',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        if (!ep.canSendCredentials)
                          const Text(
                            '未确认发送凭据',
                            style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFFF59E0B),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '编辑地址',
                icon: const Icon(Icons.edit_outlined, size: 18),
                onPressed: () => _openEndpointDialog(device: dev, existing: ep),
              ),
              if (dev.endpoints.length > 1)
                IconButton(
                  tooltip: '删除地址',
                  icon: const Icon(Icons.delete_outline, size: 18),
                  onPressed: () async {
                    final err = await ref
                        .read(connectionProvider.notifier)
                        .removeEndpoint(dev.id, ep.id);
                    if (err != null && mounted) {
                      ScaffoldMessenger.of(context)
                          .showSnackBar(SnackBar(content: Text(err)));
                    }
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _pendingPhaseLabel(WriteLifecyclePhase phase) {
    switch (phase) {
      case WriteLifecyclePhase.partial:
        return '部分生效';
      case WriteLifecyclePhase.accepted:
        return '异步处理中';
      case WriteLifecyclePhase.verifying:
        return '核对中';
      case WriteLifecyclePhase.succeeded:
        return '已完成';
      case WriteLifecyclePhase.failed:
        return '已拒绝';
      case WriteLifecyclePhase.prepared:
      case WriteLifecyclePhase.submitted:
        return '提交中';
      case WriteLifecyclePhase.unknown:
        return '结果未知';
    }
  }

  Widget _buildAuthenticatedPanel(
    DeviceProfile dev,
    ServerEndpoint? activeEp,
    Map<String, PingResult> probes,
  ) {
    final conn = ref.read(connectionProvider);
    final ping = activeEp != null ? probes[activeEp.id] : null;
    final devId = dev.expectedDeviceId ?? ping?.deviceId ?? '--';
    final shortId = devId.length > 12 ? '${devId.substring(0, 12)}...' : devId;
    final isUnverified =
        conn.sessionVerification == SessionVerificationStatus.unverifiedOffline;
    final isVerifying =
        conn.sessionVerification == SessionVerificationStatus.verifying;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              isUnverified
                  ? Icons.cloud_off_outlined
                  : (isVerifying
                      ? Icons.sync_rounded
                      : Icons.verified_rounded),
              color: isUnverified || isVerifying
                  ? const Color(0xFFF59E0B)
                  : const Color(0xFF10B981),
              size: 28,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isUnverified
                        ? '已保存会话（待在线验证）· ${dev.username}'
                        : (isVerifying
                            ? '正在验证会话 · ${dev.username}'
                            : '已连接 · ${dev.username}'),
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: isUnverified || isVerifying
                          ? const Color(0xFFF59E0B)
                          : const Color(0xFF10B981),
                    ),
                  ),
                  Text(
                    '入口：${activeEp?.label ?? '--'} · ID: $shortId',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            OutlinedButton.icon(
              onPressed: () => ref.read(connectionProvider.notifier).logout(),
              icon: const Icon(Icons.logout_rounded, size: 16),
              label: const Text('退出'),
            ),
          ],
        ),
        if (isUnverified) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  conn.sessionVerificationError ?? '尚未在线验证会话（保留本地凭据）',
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFFF59E0B),
                  ),
                ),
              ),
              TextButton(
                onPressed: () async {
                  final ok = await ref
                      .read(connectionProvider.notifier)
                      .retrySessionVerification();
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(ok ? '会话在线验证通过' : '暂未完成验证，请检查网络')),
                  );
                },
                child: const Text('重试验证'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildLoginPanel(
    ServerEndpoint? activeEp,
    AuthStatus status, {
    required bool hasMismatch,
    required bool endpointSelectionRequired,
    required String targetKey,
  }) {
    final canSend = activeEp?.canSendCredentials == true;
    final busy = status == AuthStatus.authenticating;
    final loginAllowed =
        canSend && !busy && !hasMismatch && !endpointSelectionRequired;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '设备登录认证',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _userController,
          decoration: const InputDecoration(
            labelText: '系统用户名',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _pwdController,
          obscureText: _obscurePwd,
          decoration: InputDecoration(
            labelText: '密码（仅换取加密 Token，不保存明文）',
            border: const OutlineInputBorder(),
            isDense: true,
            suffixIcon: IconButton(
              icon: Icon(
                _obscurePwd
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 18,
              ),
              onPressed: () => setState(() => _obscurePwd = !_obscurePwd),
            ),
          ),
        ),
        Row(
          children: [
            Checkbox(
              value: _remember,
              onChanged: (v) => setState(() => _remember = v ?? true),
            ),
            const Text('保持登录状态（30 天 Bearer Token）', style: TextStyle(fontSize: 12)),
          ],
        ),
        if (hasMismatch)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: Text(
              '检测到设备身份冲突，已禁用登录。请先在上方核对并处理冲突告警。',
              style: TextStyle(fontSize: 11, color: Color(0xFFFB7185)),
            ),
          )
        else if (endpointSelectionRequired)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: Text(
              '活动地址变更后需要重新显式点击选择一个接入地址后再登录。',
              style: TextStyle(fontSize: 11, color: Color(0xFFF59E0B)),
            ),
          )
        else if (!canSend)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: Text(
              '当前地址尚未满足安全发送凭据条件（请使用 HTTPS、补充 64 位 SHA-256 指纹，或在局域网 HTTP 模式下勾选手动确认）。',
              style: TextStyle(fontSize: 11, color: Color(0xFFF59E0B)),
            ),
          ),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: loginAllowed ? () => _submitLogin(targetKey) : null,
            icon: busy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.lock_open_rounded, size: 18),
            label: Text(busy ? '正在登录...' : '安全登录'),
          ),
        ),
      ],
    );
  }
}
