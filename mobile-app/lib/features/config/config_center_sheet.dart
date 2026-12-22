import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/device_profile.dart';
import '../../core/network/api_client.dart';
import '../../core/state/connection_controller.dart';
import 'config_backup_sheet.dart';

part 'config_center_panels.dart';
part 'config_center_dialogs.dart';

Future<void> showConfigCenterSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => const ConfigCenterSheet(),
  );
}

class ConfigCenterSheet extends ConsumerStatefulWidget {
  const ConfigCenterSheet({super.key});

  @override
  ConsumerState<ConfigCenterSheet> createState() => _ConfigCenterSheetState();
}

abstract class _ConfigCenterSheetStateBase extends ConsumerState<ConfigCenterSheet> {
  final TextEditingController _userController =
      TextEditingController(text: 'ubuntu');
  final TextEditingController _pwdController = TextEditingController();
  bool _remember = true;
  bool _obscurePwd = true;
  String? _syncedTargetKey;
  String? _syncedDeviceId;

  String _trustLabel(EndpointTrustLevel level) {
    switch (level) {
      case EndpointTrustLevel.trustedHttps:
        return '自有域名 HTTPS';
      case EndpointTrustLevel.pinnedHttps:
        return '局域网 :8443 指纹钉扎';
      case EndpointTrustLevel.trustedTailscale:
        return 'Tailscale HTTPS';
      case EndpointTrustLevel.manualLanHttp:
        return '局域网 HTTP (手动)';
    }
  }

  IconData _trustIcon(EndpointTrustLevel level) {
    switch (level) {
      case EndpointTrustLevel.trustedHttps:
        return Icons.verified_user_outlined;
      case EndpointTrustLevel.pinnedHttps:
        return Icons.fingerprint;
      case EndpointTrustLevel.trustedTailscale:
        return Icons.vpn_lock_outlined;
      case EndpointTrustLevel.manualLanHttp:
        return Icons.lan_outlined;
    }
  }

  Color _trustColor(EndpointTrustLevel level) {
    switch (level) {
      case EndpointTrustLevel.trustedHttps:
        return const Color(0xFF10B981);
      case EndpointTrustLevel.pinnedHttps:
        return const Color(0xFF06B6D4);
      case EndpointTrustLevel.trustedTailscale:
        return const Color(0xFF6366F1);
      case EndpointTrustLevel.manualLanHttp:
        return const Color(0xFFF59E0B);
    }
  }

  Future<void> _openAddDeviceDialog() async {
    final result = await showDialog<_NewDeviceDraft>(
      context: context,
      builder: (_) => const _AddDeviceDialog(),
    );
    if (result == null || !mounted) return;
    final ep = ServerEndpoint(
      id: 'ep_${DateTime.now().microsecondsSinceEpoch}',
      label: result.endpointLabel,
      baseUrl: result.baseUrl,
      trustLevel: result.trustLevel,
      pinnedCertSha256: result.pin,
      customHeaders: result.customHeaders,
      userConfirmedLan: result.userConfirmedLan,
    );
    await ref.read(connectionProvider.notifier).addDevice(
          name: result.deviceName,
          username: result.username,
          initialEndpoint: ep,
        );
  }

  Future<void> _openEndpointDialog({
    required DeviceProfile device,
    ServerEndpoint? existing,
  }) async {
    final result = await showDialog<_EndpointDraft>(
      context: context,
      builder: (_) => _EndpointEditorDialog(existing: existing),
    );
    if (result == null || !mounted) return;
    final ep = ServerEndpoint(
      id: existing?.id ?? 'ep_${DateTime.now().microsecondsSinceEpoch}',
      label: result.label,
      baseUrl: result.baseUrl,
      trustLevel: result.trustLevel,
      pinnedCertSha256: result.pin,
      customHeaders: result.customHeaders,
      userConfirmedLan: result.userConfirmedLan,
    );
    final err = await ref
        .read(connectionProvider.notifier)
        .upsertEndpoint(device.id, ep);
    if (err != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(err)),
      );
    }
  }

  Future<void> _confirmDeleteDevice(DeviceProfile device) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除设备配置'),
        content: Text('确定删除「${device.name}」及其安全存储的登录凭据吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFE11D48),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      await ref.read(connectionProvider.notifier).deleteDevice(device.id);
    }
  }

  Future<void> _submitLogin(String expectedTargetKey) async {
    final connBefore = ref.read(connectionProvider);
    final currentKey =
        '${connBefore.activeDevice?.id ?? ''}|${connBefore.activeEndpoint?.id ?? ''}|${connBefore.sessionEpoch}';
    if (currentKey != expectedTargetKey ||
        connBefore.deviceIdMismatchWarning != null ||
        connBefore.endpointSelectionRequired ||
        connBefore.activeEndpoint?.canSendCredentials != true ||
        connBefore.authStatus == AuthStatus.authenticating) {
      _pwdController.clear();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('目标状态已变化或未满足安全登录条件，请重新确认')),
        );
      }
      return;
    }
    final user = _userController.text.trim();
    final pwd = _pwdController.text;
    if (user.isEmpty || pwd.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入用户名与密码')),
      );
      return;
    }
    final ok = await ref.read(connectionProvider.notifier).login(
          username: user,
          password: pwd,
          remember: _remember,
        );
    if (!mounted) {
      return;
    }
    if (ok) {
      _pwdController.clear();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('登录成功，Token 已加密存储')),
      );
    }
  }
}

class _ConfigCenterSheetState extends _ConfigCenterSheetStateBase
    with _ConfigCenterPanelsMixin {
  @override
  void dispose() {
    _userController.dispose();
    _pwdController.dispose();
    super.dispose();
  }

  void _syncTarget(DeviceProfile? dev, ServerEndpoint? activeEp, int epoch) {
    final targetKey = '${dev?.id ?? ''}|${activeEp?.id ?? ''}|$epoch';
    if (targetKey != _syncedTargetKey) {
      _syncedTargetKey = targetKey;
      // Clear password draft whenever device, endpoint, or session epoch changes.
      _pwdController.clear();
      _obscurePwd = true;
    }
    if (dev != null && dev.id != _syncedDeviceId) {
      _syncedDeviceId = dev.id;
      _userController.text = dev.username;
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final dev = conn.activeDevice;
    final activeEp = conn.activeEndpoint;
    _syncTarget(dev, activeEp, conn.sessionEpoch);

    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(16, 4, 16, 20 + bottomInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.86,
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '接口与多设备配置中心',
                          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                              ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '远程推荐自有域名 HTTPS（手机免装 Tailscale）；局域网推荐 :8443 指纹钉扎',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Device switcher bar
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final item in conn.devices)
                    InputChip(
                      selected: item.id == dev?.id,
                      label: Text(item.name),
                      avatar: Icon(
                        Icons.router_outlined,
                        size: 16,
                        color: item.id == dev?.id
                            ? const Color(0xFF06B6D4)
                            : null,
                      ),
                      onSelected: (_) =>
                          ref.read(connectionProvider.notifier).selectDevice(item.id),
                      onDeleted: conn.devices.isNotEmpty
                          ? () => _confirmDeleteDevice(item)
                          : null,
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.add_rounded, size: 16),
                    label: const Text('新增设备'),
                    onPressed: _openAddDeviceDialog,
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.sync_lock_outlined, size: 16),
                    label: const Text('迁移备份'),
                    onPressed: () => showConfigBackupSheet(context),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Device ID mismatch alert
              if (conn.deviceIdMismatchWarning != null) ...[
                Card(
                  color: const Color(0xFFE11D48).withValues(alpha: 0.14),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Row(
                          children: [
                            Icon(Icons.gpp_bad_outlined,
                                color: Color(0xFFFB7185), size: 18),
                            SizedBox(width: 6),
                            Text(
                              '设备身份冲突告警',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Color(0xFFFB7185),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          conn.deviceIdMismatchWarning!,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        if (conn.mismatchedNewDeviceId != null) ...[
                          const SizedBox(height: 8),
                          OutlinedButton(
                            onPressed: () => ref
                                .read(connectionProvider.notifier)
                                .acceptNewDeviceIdentity(
                                  conn.mismatchedNewDeviceId!,
                                ),
                            child: const Text('确认更换为新设备并清除旧凭据'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],

              // Pending writes verification alert
              if (conn.activePendingWrites.isNotEmpty) ...[
                Card(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Row(
                          children: [
                            Icon(Icons.pending_actions_rounded,
                                color: Color(0xFFFBBF24), size: 18),
                            SizedBox(width: 6),
                            Text(
                              '待确认操作（禁止自动重放）',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Color(0xFFFBBF24),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        for (final w in conn.activePendingWrites)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '${w.action} · ${w.targetScope} (${_pendingPhaseLabel(w.phase)})',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w600,
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (w.detailSummary != null &&
                                    w.detailSummary!.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(
                                      w.detailSummary!,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(fontSize: 11),
                                    ),
                                  ),
                                Wrap(
                                  spacing: 8,
                                  children: [
                                    TextButton(
                                      onPressed: w.phase ==
                                                  WriteLifecyclePhase.verifying ||
                                              w.status ==
                                                  PendingWriteStatus.inFlight ||
                                              !conn.isAuthenticated
                                          ? null
                                          : () async {
                                              final res = await ref
                                                  .read(connectionProvider
                                                      .notifier)
                                                  .reconcilePendingWrite(w.id);
                                              if (!context.mounted) return;
                                              ScaffoldMessenger.of(context)
                                                  .showSnackBar(
                                                SnackBar(
                                                  content: Text(res.summary),
                                                ),
                                              );
                                            },
                                      child: Text(
                                        w.phase == WriteLifecyclePhase.verifying
                                            ? '核对中…'
                                            : '只读核对',
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: w.phase ==
                                                  WriteLifecyclePhase.verifying ||
                                              w.status ==
                                                  PendingWriteStatus.inFlight
                                          ? null
                                          : () => ref
                                              .read(connectionProvider.notifier)
                                              .archivePendingWrite(w.id),
                                      child: const Text('知情归档'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],

              if (conn.lastError != null) ...[
                Card(
                  color: const Color(0xFFE11D48).withValues(alpha: 0.1),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.error_outline,
                            size: 18, color: Color(0xFFFB7185)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            conn.lastError!,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFFFB7185),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],

              if (dev == null)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      children: [
                        const Icon(Icons.hub_outlined,
                            size: 36, color: Color(0xFF06B6D4)),
                        const SizedBox(height: 8),
                        const Text(
                          '尚未配置 U30Air 设备',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '点击下方按钮添加自有域名 HTTPS 或局域网 :8443 接入地址。',
                          style: Theme.of(context).textTheme.bodySmall,
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _openAddDeviceDialog,
                          icon: const Icon(Icons.add_link_rounded),
                          label: const Text('添加第一台设备'),
                        ),
                      ],
                    ),
                  ),
                )
              else ...[
                // Endpoints list header
                Row(
                  children: [
                    Text(
                      '接入地址（${dev.endpoints.length}）',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: conn.probing
                          ? null
                          : () => ref
                              .read(connectionProvider.notifier)
                              .probeActiveDevice(),
                      icon: conn.probing
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.speed_rounded, size: 16),
                      label: const Text('全部探测'),
                    ),
                    TextButton.icon(
                      onPressed: () => _openEndpointDialog(device: dev),
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: const Text('添加'),
                    ),
                  ],
                ),
                for (final ep in dev.endpoints)
                  _buildEndpointTile(dev, ep, conn.probeResults[ep.id]),
                const SizedBox(height: 12),

                // Authentication section
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: conn.isAuthenticated
                        ? _buildAuthenticatedPanel(dev, activeEp, conn.probeResults)
                        : _buildLoginPanel(
                            activeEp,
                            conn.authStatus,
                            hasMismatch: conn.deviceIdMismatchWarning != null,
                            endpointSelectionRequired: conn.endpointSelectionRequired,
                            targetKey: _syncedTargetKey ?? '',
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
}
