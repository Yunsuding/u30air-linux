import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/encrypted_config_backup.dart';
import '../../core/state/connection_controller.dart';
import '../../core/state/theme_controller.dart';
import '../update/update_controller.dart';

Future<void> showConfigBackupSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => const _ConfigBackupSheet(),
  );
}

class _ConfigBackupSheet extends ConsumerStatefulWidget {
  const _ConfigBackupSheet();

  @override
  ConsumerState<_ConfigBackupSheet> createState() => _ConfigBackupSheetState();
}

class _ConfigBackupSheetState extends ConsumerState<_ConfigBackupSheet> {
  int _mode = 0; // 0 = export, 1 = import
  bool _includeUpdateUrl = true;
  bool _includeTheme = true;
  bool _busy = false;
  String _exportedBlob = '';
  String? _error;
  EncryptedConfigPayload? _preview;

  final _expPwdCtrl = TextEditingController();
  final _expConfirmCtrl = TextEditingController();
  final _impBlobCtrl = TextEditingController();
  final _impPwdCtrl = TextEditingController();

  @override
  void dispose() {
    _expPwdCtrl.dispose();
    _expConfirmCtrl.dispose();
    _impBlobCtrl.dispose();
    _impPwdCtrl.dispose();
    super.dispose();
  }

  Future<void> _doExport() async {
    final pwd = _expPwdCtrl.text;
    if (pwd.length < 6 || pwd.length > 64) {
      setState(() => _error = '口令长度需为 6~64 位');
      return;
    }
    if (pwd != _expConfirmCtrl.text) {
      setState(() => _error = '两次输入的口令不一致');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _exportedBlob = '';
    });
    try {
      final conn = ref.read(connectionProvider);
      final upd = ref.read(appUpdateProvider);
      final theme = ref.read(appThemeModeProvider);
      final payload = EncryptedConfigPayload(
        devices: conn.devices,
        updateManifestUrl:
            _includeUpdateUrl ? upd.customManifestUrl.trim() : null,
        themeMode: _includeTheme ? encodeThemeMode(theme) : null,
      );
      final blob = encryptConfigBackup(payload, pwd);
      if (!mounted) return;
      setState(() => _exportedBlob = blob);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _doDecryptPreview() async {
    setState(() {
      _busy = true;
      _error = null;
      _preview = null;
    });
    try {
      final parsed = decryptConfigBackup(_impBlobCtrl.text, _impPwdCtrl.text);
      if (!mounted) return;
      setState(() => _preview = parsed);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _doImportConfirmed() async {
    final p = _preview;
    if (p == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await ref
          .read(connectionProvider.notifier)
          .importDevicesFromBackup(p.devices);
      if (p.updateManifestUrl != null && p.updateManifestUrl!.isNotEmpty) {
        await ref
            .read(appUpdateProvider.notifier)
            .setManifestUrl(p.updateManifestUrl!);
      }
      if (p.themeMode != null && p.themeMode!.isNotEmpty) {
        await ref
            .read(appThemeModeProvider.notifier)
            .setMode(decodeThemeMode(p.themeMode));
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('导入完成：新增 ${res.added} 台设备，补充 ${res.updated} 台设备端点'),
        ),
      );
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '导入失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 18,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '跨手机加密配置迁移',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              '仅导出设备地址、TLS 指纹与自定义头，绝不包含登录密码或会话令牌。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            SegmentedButton<int>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 0, label: Text('导出备份')),
                ButtonSegment(value: 1, label: Text('导入备份')),
              ],
              selected: {_mode},
              onSelectionChanged: (s) => setState(() {
                _mode = s.first;
                _error = null;
              }),
            ),
            const SizedBox(height: 12),
            if (_error != null) ...[
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFFB7185).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _error!,
                  style: const TextStyle(fontSize: 12, color: Color(0xFFFB7185)),
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (_mode == 0) ...[
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('包含自定义更新源地址', style: TextStyle(fontSize: 13)),
                value: _includeUpdateUrl,
                onChanged: (v) => setState(() => _includeUpdateUrl = v ?? true),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('包含外观主题偏好', style: TextStyle(fontSize: 13)),
                value: _includeTheme,
                onChanged: (v) => setState(() => _includeTheme = v ?? true),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _expPwdCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: '设置加密口令（6~64 位）',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _expConfirmCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: '确认加密口令',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              FilledButton.icon(
                onPressed: _busy ? null : _doExport,
                icon: const Icon(Icons.lock_outline_rounded, size: 18),
                label: Text(_busy ? '正在加密…' : '生成加密备份串'),
              ),
              if (_exportedBlob.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: SelectableText(
                    _exportedBlob,
                    maxLines: 5,
                    style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
                  ),
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: _exportedBlob));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已复制加密备份串')),
                    );
                  },
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('一键复制密文'),
                ),
              ],
            ] else ...[
              TextField(
                controller: _impBlobCtrl,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: '粘贴 U30CFG1:... 加密备份串',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _impPwdCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: '输入解密口令',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _busy ? null : _doDecryptPreview,
                icon: const Icon(Icons.lock_open_rounded, size: 18),
                label: Text(_busy ? '正在校验解密…' : '解密预览'),
              ),
              if (_preview != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF10B981).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '校验通过：包含 ${_preview!.devices.length} 台设备（'
                    '${_preview!.devices.fold<int>(0, (sum, d) => sum + d.endpoints.length)} 个接入地址）'
                    '${_preview!.updateManifestUrl != null ? ' · 含更新源' : ''}'
                    '${_preview!.themeMode != null ? ' · 含主题' : ''}。',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: _busy ? null : _doImportConfirmed,
                  icon: const Icon(Icons.download_done_rounded, size: 18),
                  label: const Text('确认合并导入'),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
