import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import 'call_monitor_controller.dart';

/// Dedicated card for optional experimental on-device incoming call alerts.
/// Strictly separated from router-side 24h forwarding (Bark / TG / Webhook / etc.).
class LocalCallAlertCard extends ConsumerStatefulWidget {
  const LocalCallAlertCard({super.key});

  @override
  ConsumerState<LocalCallAlertCard> createState() => _LocalCallAlertCardState();
}

class _LocalCallAlertCardState extends ConsumerState<LocalCallAlertCard> {
  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (!mounted) return;
      ref.read(callMonitorProvider.notifier).syncStatus();
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (prev == false && resumed) {
        ref.read(callMonitorProvider.notifier).syncStatus();
      }
    });
    final conn = ref.watch(connectionProvider);
    final st = ref.watch(callMonitorProvider);
    final ctrl = ref.read(callMonitorProvider.notifier);

    if (!st.supported) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 0),
                leading: Icon(Icons.phone_android_rounded, color: Color(0xFF94A3B8)),
                title: Text(
                  '本机来电提醒（当前平台不支持后台常驻）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '独立于设备端转发：iOS 自签 IPA（无 APNs/PushKit）与鸿蒙本地通知不保障深度后台监听，关键来电与验证码建议启用下方设备端 Bark / Telegram 转发。',
                  style: TextStyle(fontSize: 11),
                ),
                trailing: Chip(
                  label: Text('仅限 Android', style: TextStyle(fontSize: 11)),
                  visualDensity: VisualDensity.compact,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    const Text(
                      '直达：',
                      style: TextStyle(fontSize: 10.5, color: Color(0xFF94A3B8)),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () async {
                        await Clipboard.setData(
                          const ClipboardData(text: 'u30air://comm/dialer'),
                        );
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已复制 u30air://comm/dialer')),
                        );
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: const Color(0xFF06B6D4).withValues(alpha: 0.4),
                          ),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text(
                          '复制来电直达',
                          style: TextStyle(fontSize: 10.5, color: Color(0xFF06B6D4)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () async {
                        await Clipboard.setData(
                          const ClipboardData(text: 'u30air://comm/sms'),
                        );
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已复制 u30air://comm/sms')),
                        );
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: const Color(0xFF06B6D4).withValues(alpha: 0.4),
                          ),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text(
                          '复制短信直达',
                          style: TextStyle(fontSize: 10.5, color: Color(0xFF06B6D4)),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    final canToggle = conn.isAuthenticated && !st.busy;
    final statusBadge = st.running
        ? '运行中'
        : (st.permissionDenied ? '缺通知权限' : '实验·已关');
    final badgeColor = st.running
        ? const Color(0xFF10B981)
        : (st.permissionDenied ? const Color(0xFFF59E0B) : const Color(0xFF94A3B8));

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.ring_volume_outlined,
                  size: 18,
                  color: Color(0xFF06B6D4),
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '本机来电提醒（实验·Android 前台服务）',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                  ),
                ),
                Chip(
                  label: Text(
                    statusBadge,
                    style: TextStyle(fontSize: 11, color: badgeColor),
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '独立于设备端 24h 转发：默认关闭，仅在内存中临时持有本次会话凭据（不写入磁盘或 Intent），退出登录/切设备/失效时立即停止。${st.statusText}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('启用本机后台来电提醒', style: TextStyle(fontSize: 13)),
              subtitle: Text(
                conn.isAuthenticated ? '使用 specialUse 前台服务每 8 秒轮询 VoWiFi 来电' : '需先登录设备后才能开启',
                style: const TextStyle(fontSize: 11),
              ),
              value: st.enabled || st.running,
              onChanged: canToggle
                  ? (next) async {
                      final r = await ctrl.setEnabled(next);
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(r.message)),
                      );
                    }
                  : null,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('锁屏隐私保护', style: TextStyle(fontSize: 13)),
              subtitle: const Text(
                '默认开启：锁屏仅显示“U30Air 有新来电”，隐藏来电号码',
                style: TextStyle(fontSize: 11),
              ),
              value: st.lockScreenPrivate,
              onChanged: st.busy
                  ? null
                  : (v) => ctrl.setLockScreenPrivate(v),
            ),
            if (st.permissionDenied)
              Container(
                margin: const EdgeInsets.only(top: 6),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                  ),
                ),
                child: const Text(
                  '未授予系统通知权限（POST_NOTIFICATIONS），无法保证来电提醒送达，请在系统应用设置中允许通知后重试。',
                  style: TextStyle(fontSize: 11),
                ),
              ),
            if (st.error != null && st.error!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  st.error!,
                  style: const TextStyle(fontSize: 11, color: Color(0xFFFB7185)),
                ),
              ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text(
                  '通知直达链接：',
                  style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                ),
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: const Icon(Icons.call_rounded, size: 14),
                  label: const Text('复制来电直达', style: TextStyle(fontSize: 11)),
                  onPressed: () async {
                    await Clipboard.setData(
                      const ClipboardData(text: 'u30air://comm/dialer'),
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制 u30air://comm/dialer')),
                    );
                  },
                ),
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: const Icon(Icons.sms_outlined, size: 14),
                  label: const Text('复制短信直达', style: TextStyle(fontSize: 11)),
                  onPressed: () async {
                    await Clipboard.setData(
                      const ClipboardData(text: 'u30air://comm/sms'),
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制 u30air://comm/sms')),
                    );
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
