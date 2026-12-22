part of 'vpn_page.dart';

class _LanBindDraft {
  const _LanBindDraft({
    required this.name,
    required this.mac,
    required this.ip,
    required this.group,
    required this.staticDhcp,
    required this.reconnect,
  });

  final String name;
  final String mac;
  final String ip;
  final String group;
  final bool staticDhcp;
  final bool reconnect;
}

class _LanBindDialog extends StatefulWidget {
  const _LanBindDialog({
    required this.groups,
    required this.initialGroup,
    required this.initialName,
    required this.initialMac,
    required this.initialIp,
    required this.staticDhcp,
    required this.isEdit,
  });

  final List<String> groups;
  final String initialGroup;
  final String initialName;
  final String initialMac;
  final String initialIp;
  final bool staticDhcp;
  final bool isEdit;

  @override
  State<_LanBindDialog> createState() => _LanBindDialogState();
}

class _LanBindDialogState extends State<_LanBindDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _macCtrl;
  late final TextEditingController _ipCtrl;
  late String _group;
  late bool _staticDhcp;
  bool _reconnect = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialName);
    _macCtrl = TextEditingController(text: widget.initialMac);
    _ipCtrl = TextEditingController(text: widget.initialIp);
    _group = widget.initialGroup;
    _staticDhcp = widget.staticDhcp;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _macCtrl.dispose();
    _ipCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final mac = _macCtrl.text.trim().toLowerCase();
    final ip = _ipCtrl.text.trim();
    if (_staticDhcp && (mac.isEmpty || ip.isEmpty)) {
      setState(() => _error = '启用静态 DHCP 绑定需同时填写 MAC 与 IPv4 地址');
      return;
    }
    if (mac.isEmpty && ip.isEmpty) {
      setState(() => _error = 'MAC 地址与 IPv4 地址不能同时为空');
      return;
    }
    if (_group.trim().isEmpty) {
      setState(() => _error = '请选择目标策略组');
      return;
    }
    Navigator.of(context).pop(
      _LanBindDraft(
        name: _nameCtrl.text.trim(),
        mac: mac,
        ip: ip,
        group: _group,
        staticDhcp: _staticDhcp,
        reconnect: _reconnect,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.isEdit ? '编辑终端分流规则' : '新增终端分流绑定'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(labelText: '设备名称', isDense: true),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _macCtrl,
              decoration: const InputDecoration(
                labelText: 'MAC 地址（可选）',
                hintText: 'aa:bb:cc:dd:ee:ff',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _ipCtrl,
              decoration: const InputDecoration(
                labelText: '局域网固定 IPv4',
                hintText: '192.168.78.10',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              value: _group,
              decoration: const InputDecoration(labelText: '目标策略组', isDense: true),
              items: widget.groups
                  .map(
                    (g) => DropdownMenuItem(
                      value: g,
                      child: Text(g == 'DIRECT' ? '纯直连 (DIRECT)' : g),
                    ),
                  )
                  .toList(),
              onChanged: (v) {
                if (v != null) setState(() => _group = v);
              },
            ),
            const SizedBox(height: 6),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启用静态 DHCP 绑定', style: TextStyle(fontSize: 12)),
              value: _staticDhcp,
              onChanged: (v) => setState(() => _staticDhcp = v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('保存后踢重连以立即获取新 IP', style: TextStyle(fontSize: 12)),
              value: _reconnect,
              onChanged: (v) => setState(() => _reconnect = v),
            ),
            if (_error != null) ...[
              const SizedBox(height: 6),
              Text(
                _error!,
                style: const TextStyle(fontSize: 12, color: Color(0xFFFB7185)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
