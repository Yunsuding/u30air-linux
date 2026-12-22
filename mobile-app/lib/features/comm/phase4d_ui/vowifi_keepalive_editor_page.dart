import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/state/connection_controller.dart';
import '../phase4d_backend/vowifi_keepalive_controller.dart';
import '../phase4d_models.dart';
import '../vowifi_controller.dart';

class VoWifiKeepaliveEditorPage extends ConsumerStatefulWidget {
  const VoWifiKeepaliveEditorPage({
    super.key,
    required this.expectedDeviceId,
    required this.expectedEpoch,
    this.initialRule,
  });

  final String expectedDeviceId;
  final int expectedEpoch;
  final KeepaliveRuleItem? initialRule;

  @override
  ConsumerState<VoWifiKeepaliveEditorPage> createState() =>
      _VoWifiKeepaliveEditorPageState();
}

class _VoWifiKeepaliveEditorPageState
    extends ConsumerState<VoWifiKeepaliveEditorPage> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _keyCtrl;
  late final TextEditingController _labelCtrl;
  late final TextEditingController _cycleCtrl;
  late final TextEditingController _dateCtrl;
  late final TextEditingController _noteCtrl;
  late bool _enabled;
  bool _submitting = false;

  bool get _isEditing => widget.initialRule != null;

  static String _formatDate(DateTime d) {
    final y = d.year.toString().padLeft(4, '0');
    final m = d.month.toString().padLeft(2, '0');
    final day = d.day.toString().padLeft(2, '0');
    return '$y-$m-$day';
  }

  @override
  void initState() {
    super.initState();
    final r = widget.initialRule;
    _keyCtrl = TextEditingController(text: r?.key ?? '');
    _labelCtrl = TextEditingController(text: r?.label ?? '');
    _cycleCtrl = TextEditingController(text: '${r?.cycleDays ?? 180}');
    _dateCtrl = TextEditingController(
      text: (r != null && isValidKeepaliveDate(r.lastActivity))
          ? r.lastActivity
          : _formatDate(DateTime.now()),
    );
    _noteCtrl = TextEditingController(text: r?.note ?? '');
    _enabled = r?.enabled ?? true;
  }

  @override
  void dispose() {
    _keyCtrl.dispose();
    _labelCtrl.dispose();
    _cycleCtrl.dispose();
    _dateCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final first = DateTime(2015);
    final last = DateTime.now().add(const Duration(days: 30));
    final raw = DateTime.tryParse(_dateCtrl.text.trim()) ?? DateTime.now();
    final initial = raw.isBefore(first)
        ? first
        : (raw.isAfter(last) ? last : raw);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
    );
    if (picked != null && mounted) {
      setState(() => _dateCtrl.text = _formatDate(picked));
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    final cycle = int.parse(_cycleCtrl.text.trim());
    setState(() => _submitting = true);
    try {
      final res = await ref.read(vowifiKeepaliveProvider.notifier).saveRule(
            key: _keyCtrl.text.trim(),
            label: _labelCtrl.text.trim(),
            cycleDays: cycle,
            lastActivity: _dateCtrl.text.trim(),
            enabled: _enabled,
            note: _noteCtrl.text.trim(),
            expectedDeviceId: widget.expectedDeviceId,
            expectedEpoch: widget.expectedEpoch,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message)),
      );
      if (res.ok) {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final sessionChanged = !conn.isAuthenticated ||
        conn.activeDeviceId != widget.expectedDeviceId ||
        conn.sessionEpoch != widget.expectedEpoch;
    if (sessionChanged) {
      return Scaffold(
        appBar: AppBar(title: Text(_isEditing ? '编辑保号规则' : '新增保号规则')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('设备会话已切换，已隐藏原设备的保号规则表单。'),
                const SizedBox(height: 12),
                FilledButton.tonal(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('返回'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final voBundle = ref.watch(vowifiProvider).bundle;
    final candidates = <_CardPickOption>[];
    final seenKeys = <String>{};
    if (!_isEditing && voBundle != null) {
      for (final c in voBundle.multiCandidates) {
        final k = c.iccidMasked.trim();
        if (k.isNotEmpty && seenKeys.add(k)) {
          candidates.add(_CardPickOption(
            key: k,
            label: c.label.isNotEmpty ? c.label : k,
          ));
        }
      }
      for (final l in voBundle.lines) {
        final k = l.iccidMasked.trim();
        if (k.isNotEmpty && seenKeys.add(k)) {
          candidates.add(_CardPickOption(
            key: k,
            label: l.displayLabel,
          ));
        }
      }
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(_isEditing ? '编辑保号规则' : '新增保号规则'),
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            if (sessionChanged)
              Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFFB7185).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: const Color(0xFFFB7185).withValues(alpha: 0.4),
                  ),
                ),
                child: const Text(
                  '设备会话已切换，已禁止保存原设备保号规则，请返回重试。',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            if (!_isEditing && candidates.isNotEmpty) ...[
              Text(
                '快捷选择已知卡片（仅填充脱敏标识）',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final cand in candidates)
                    ActionChip(
                      label: Text(cand.label, style: const TextStyle(fontSize: 11)),
                      onPressed: _submitting || sessionChanged
                          ? null
                          : () {
                              setState(() {
                                _keyCtrl.text = cand.key;
                                if (_labelCtrl.text.trim().isEmpty) {
                                  _labelCtrl.text = cand.label.length > 48
                                      ? cand.label.substring(0, 48)
                                      : cand.label;
                                }
                              });
                            },
                    ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            TextFormField(
              controller: _keyCtrl,
              readOnly: _isEditing,
              enabled: !_submitting && !sessionChanged,
              maxLength: 100,
              decoration: InputDecoration(
                labelText: '卡片标识（脱敏 ICCID / 备注键）',
                helperText: _isEditing ? '编辑模式下卡片标识不可更改' : '支持脱敏 ICCID 或自定义卡标识（1~100 字符）',
                border: const OutlineInputBorder(),
              ),
              validator: (v) {
                final s = (v ?? '').trim();
                final bytes = utf8.encode(s).length;
                if (s.isEmpty || bytes > 100) {
                  return '请输入 1~100 UTF-8 字节以内的卡片标识';
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _labelCtrl,
              enabled: !_submitting && !sessionChanged,
              maxLength: 48,
              decoration: const InputDecoration(
                labelText: '卡片名称',
                hintText: '例如 英国主卡 / 备用保号卡',
                border: OutlineInputBorder(),
              ),
              validator: (v) {
                if ((v ?? '').trim().length > 48) return '名称不能超过 48 字符';
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _cycleCtrl,
              enabled: !_submitting && !sessionChanged,
              keyboardType: TextInputType.number,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '保号周期（天，7~730）',
                border: OutlineInputBorder(),
              ),
              validator: (v) {
                final n = int.tryParse((v ?? '').trim());
                if (n == null || n < 7 || n > 730) {
                  return '请输入 7 到 730 之间的整数天数';
                }
                return null;
              },
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              children: [
                for (final d in const [30, 90, 180, 365])
                  ChoiceChip(
                    label: Text('$d 天', style: const TextStyle(fontSize: 11)),
                    selected: _cycleCtrl.text.trim() == '$d',
                    onSelected: _submitting || sessionChanged
                        ? null
                        : (_) => setState(() => _cycleCtrl.text = '$d'),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _dateCtrl,
              enabled: !_submitting && !sessionChanged,
              decoration: InputDecoration(
                labelText: '上次活跃日期（YYYY-MM-DD）',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: '选择日期',
                  onPressed: _submitting || sessionChanged ? null : _pickDate,
                  icon: const Icon(Icons.calendar_today_outlined, size: 18),
                ),
              ),
              validator: (v) {
                if (!isValidKeepaliveDate((v ?? '').trim())) {
                  return '请输入有效的 YYYY-MM-DD 日期';
                }
                return null;
              },
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启用到期推送提醒'),
              value: _enabled,
              onChanged: _submitting || sessionChanged
                  ? null
                  : (v) => setState(() => _enabled = v),
            ),
            const SizedBox(height: 8),
            TextFormField(
              controller: _noteCtrl,
              enabled: !_submitting && !sessionChanged,
              maxLength: 160,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                helperText: '后端策略：备注留空时保留原有备注，不会清空旧备注',
                border: OutlineInputBorder(),
              ),
              validator: (v) {
                if ((v ?? '').trim().length > 160) return '备注不能超过 160 字符';
                return null;
              },
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: (_submitting || sessionChanged) ? null : _save,
              icon: _submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_outlined, size: 18),
              label: Text(_submitting ? '正在保存…' : '保存保号规则'),
            ),
          ],
        ),
      ),
    );
  }
}

class _CardPickOption {
  const _CardPickOption({required this.key, required this.label});
  final String key;
  final String label;
}
