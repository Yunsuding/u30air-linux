part of 'config_center_sheet.dart';

class _NewDeviceDraft {
  const _NewDeviceDraft({
    required this.deviceName,
    required this.username,
    required this.endpointLabel,
    required this.baseUrl,
    required this.trustLevel,
    required this.pin,
    required this.customHeaders,
    required this.userConfirmedLan,
  });

  final String deviceName;
  final String username;
  final String endpointLabel;
  final String baseUrl;
  final EndpointTrustLevel trustLevel;
  final String? pin;
  final Map<String, String> customHeaders;
  final bool userConfirmedLan;
}

class _AddDeviceDialog extends StatefulWidget {
  const _AddDeviceDialog();

  @override
  State<_AddDeviceDialog> createState() => _AddDeviceDialogState();
}

class _AddDeviceDialogState extends State<_AddDeviceDialog> {
  final _nameCtrl = TextEditingController(text: '我的 U30Air');
  final _userCtrl = TextEditingController(text: 'ubuntu');
  final _labelCtrl = TextEditingController(text: '自有域名 HTTPS');
  final _urlCtrl = TextEditingController(text: 'https://');
  final _pinCtrl = TextEditingController();
  final _hdrKeyCtrl = TextEditingController();
  final _hdrValCtrl = TextEditingController();
  EndpointTrustLevel _trust = EndpointTrustLevel.trustedHttps;
  bool _confirmLan = false;
  String _confirmedOrigin = '';
  late String _lastOriginUrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _lastOriginUrl = _urlCtrl.text.trim();
    _urlCtrl.addListener(_onUrlChanged);
  }

  void _onUrlChanged() {
    final nextUrl = _urlCtrl.text.trim();
    if (!ServerEndpoint.sameOrigin(_lastOriginUrl, nextUrl)) {
      _lastOriginUrl = nextUrl;
      final hadSecrets = _pinCtrl.text.isNotEmpty ||
          _hdrKeyCtrl.text.isNotEmpty ||
          _hdrValCtrl.text.isNotEmpty ||
          _confirmLan;
      _pinCtrl.clear();
      _hdrKeyCtrl.clear();
      _hdrValCtrl.clear();
      _confirmedOrigin = '';
      if (_confirmLan || hadSecrets) {
        setState(() => _confirmLan = false);
      }
    }
  }

  @override
  void dispose() {
    _urlCtrl.removeListener(_onUrlChanged);
    _nameCtrl.dispose();
    _userCtrl.dispose();
    _labelCtrl.dispose();
    _urlCtrl.dispose();
    _pinCtrl.dispose();
    _hdrKeyCtrl.dispose();
    _hdrValCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final pin = _trust == EndpointTrustLevel.pinnedHttps
        ? _pinCtrl.text.trim().toLowerCase()
        : null;
    final err = ConnectionController.validateEndpointInput(
      baseUrl: _urlCtrl.text,
      trustLevel: _trust,
      pinnedCertSha256: pin,
    );
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    final headers = <String, String>{};
    final hk = _hdrKeyCtrl.text;
    final hv = _hdrValCtrl.text;
    if (hk.trim().isNotEmpty) {
      if (!ServerEndpoint.isHeaderAllowed(hk, hv)) {
        setState(() => _error = '自定义请求头名称不合法或属于禁止覆盖的系统头');
        return;
      }
      headers[hk.trim()] = hv.trim();
    }
    final lanConfirmedForOrigin = _trust == EndpointTrustLevel.manualLanHttp &&
        _confirmLan &&
        _confirmedOrigin.isNotEmpty &&
        ServerEndpoint.sameOrigin(_confirmedOrigin, _urlCtrl.text);
    Navigator.of(context).pop(
      _NewDeviceDraft(
        deviceName: _nameCtrl.text.trim(),
        username: _userCtrl.text.trim(),
        endpointLabel: _labelCtrl.text.trim().isNotEmpty
            ? _labelCtrl.text.trim()
            : _urlCtrl.text.trim(),
        baseUrl: _urlCtrl.text.trim(),
        trustLevel: _trust,
        pin: pin,
        customHeaders: headers,
        userConfirmedLan: lanConfirmedForOrigin,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新增 U30Air 设备'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(labelText: '设备别名', isDense: true),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _userCtrl,
              decoration: const InputDecoration(labelText: '登录用户名', isDense: true),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<EndpointTrustLevel>(
              value: _trust,
              decoration: const InputDecoration(labelText: '安全传输模式', isDense: true),
              items: const [
                DropdownMenuItem(
                  value: EndpointTrustLevel.trustedHttps,
                  child: Text('自有域名 HTTPS（推荐）'),
                ),
                DropdownMenuItem(
                  value: EndpointTrustLevel.pinnedHttps,
                  child: Text('局域网 :8443 指纹钉扎'),
                ),
                DropdownMenuItem(
                  value: EndpointTrustLevel.trustedTailscale,
                  child: Text('Tailscale HTTPS'),
                ),
                DropdownMenuItem(
                  value: EndpointTrustLevel.manualLanHttp,
                  child: Text('局域网明文 HTTP（仅手动）'),
                ),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  _trust = v;
                  _error = null;
                });
              },
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _labelCtrl,
              decoration: const InputDecoration(labelText: '地址备注', isDense: true),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _urlCtrl,
              decoration: const InputDecoration(
                labelText: '服务器地址',
                hintText: 'https://panel.example.com',
                isDense: true,
              ),
            ),
            if (_trust == EndpointTrustLevel.pinnedHttps) ...[
              const SizedBox(height: 8),
              TextField(
                controller: _pinCtrl,
                decoration: const InputDecoration(
                  labelText: '64 位 SHA-256 证书指纹',
                  hintText: 'u30air-panel tls-fingerprint 获取',
                  isDense: true,
                ),
              ),
            ],
            if (_trust == EndpointTrustLevel.manualLanHttp) ...[
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('我确认这是可信局域网 HTTP', style: TextStyle(fontSize: 12)),
                value: _confirmLan,
                onChanged: (v) => setState(() {
                  _confirmLan = v;
                  _confirmedOrigin = v ? _urlCtrl.text.trim() : '';
                }),
              ),
            ],
            const SizedBox(height: 8),
            TextField(
              controller: _hdrKeyCtrl,
              decoration: const InputDecoration(
                labelText: '可选反代头名（如 X-Access-Key）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _hdrValCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: '可选反代头值',
                isDense: true,
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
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

class _EndpointDraft {
  const _EndpointDraft({
    required this.label,
    required this.baseUrl,
    required this.trustLevel,
    required this.pin,
    required this.customHeaders,
    required this.userConfirmedLan,
  });

  final String label;
  final String baseUrl;
  final EndpointTrustLevel trustLevel;
  final String? pin;
  final Map<String, String> customHeaders;
  final bool userConfirmedLan;
}

class _EndpointEditorDialog extends StatefulWidget {
  const _EndpointEditorDialog({this.existing});

  final ServerEndpoint? existing;

  @override
  State<_EndpointEditorDialog> createState() => _EndpointEditorDialogState();
}

class _EndpointEditorDialogState extends State<_EndpointEditorDialog> {
  late final TextEditingController _labelCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _pinCtrl;
  late final TextEditingController _hdrKeyCtrl;
  late final TextEditingController _hdrValCtrl;
  late Map<String, String> _baseHeaders;
  String? _initialHeaderKey;
  late String _lastOriginUrl;
  late String _confirmedOrigin;
  late EndpointTrustLevel _trust;
  late bool _confirmLan;
  String? _error;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _baseHeaders = Map<String, String>.from(e?.customHeaders ?? const {});
    _labelCtrl = TextEditingController(text: e?.label ?? '');
    _urlCtrl = TextEditingController(text: e?.baseUrl ?? 'https://');
    _lastOriginUrl = _urlCtrl.text.trim();
    _pinCtrl = TextEditingController(text: e?.pinnedCertSha256 ?? '');
    final entries = e?.customHeaders.entries;
    final firstHeader = (entries != null && entries.isNotEmpty) ? entries.first : null;
    _initialHeaderKey = firstHeader?.key;
    _hdrKeyCtrl = TextEditingController(text: firstHeader?.key ?? '');
    _hdrValCtrl = TextEditingController(text: firstHeader?.value ?? '');
    _trust = e?.trustLevel ?? EndpointTrustLevel.trustedHttps;
    _confirmLan = e?.userConfirmedLan ?? false;
    _confirmedOrigin = _confirmLan ? _lastOriginUrl : '';
    _urlCtrl.addListener(_onUrlChanged);
  }

  void _onUrlChanged() {
    final nextUrl = _urlCtrl.text.trim();
    if (!ServerEndpoint.sameOrigin(_lastOriginUrl, nextUrl)) {
      // Track EVERY origin change (including when adding a new endpoint).
      _lastOriginUrl = nextUrl;
      _baseHeaders = {};
      _initialHeaderKey = null;
      _pinCtrl.clear();
      _hdrKeyCtrl.clear();
      _hdrValCtrl.clear();
      _confirmedOrigin = '';
      if (_confirmLan) {
        setState(() => _confirmLan = false);
      }
    }
  }

  @override
  void dispose() {
    _urlCtrl.removeListener(_onUrlChanged);
    _labelCtrl.dispose();
    _urlCtrl.dispose();
    _pinCtrl.dispose();
    _hdrKeyCtrl.dispose();
    _hdrValCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final nextUrl = _urlCtrl.text.trim();
    final pin = _trust == EndpointTrustLevel.pinnedHttps
        ? _pinCtrl.text.trim().toLowerCase()
        : null;
    final err = ConnectionController.validateEndpointInput(
      baseUrl: nextUrl,
      trustLevel: _trust,
      pinnedCertSha256: pin,
    );
    if (err != null) {
      setState(() => _error = err);
      return;
    }

    final nextHeaders = Map<String, String>.from(_baseHeaders);
    final hk = _hdrKeyCtrl.text;
    final hv = _hdrValCtrl.text;
    if (hk.trim().isEmpty) {
      if (_initialHeaderKey != null) {
        nextHeaders.remove(_initialHeaderKey);
      }
    } else {
      if (!ServerEndpoint.isHeaderAllowed(hk, hv)) {
        setState(() => _error = '自定义请求头不合法或属于禁止覆盖的系统头');
        return;
      }
      if (_initialHeaderKey != null && _initialHeaderKey != hk.trim()) {
        nextHeaders.remove(_initialHeaderKey);
      }
      nextHeaders[hk.trim()] = hv.trim();
    }

    Navigator.of(context).pop(
      _EndpointDraft(
        label: _labelCtrl.text.trim().isNotEmpty
            ? _labelCtrl.text.trim()
            : nextUrl,
        baseUrl: nextUrl,
        trustLevel: _trust,
        pin: (pin != null && pin.isEmpty) ? null : pin,
        customHeaders: nextHeaders,
        userConfirmedLan: _trust == EndpointTrustLevel.manualLanHttp &&
            _confirmLan &&
            _confirmedOrigin.isNotEmpty &&
            ServerEndpoint.sameOrigin(_confirmedOrigin, nextUrl),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.existing == null ? '添加接入地址' : '编辑接入地址'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButtonFormField<EndpointTrustLevel>(
              value: _trust,
              decoration: const InputDecoration(labelText: '安全传输模式', isDense: true),
              items: const [
                DropdownMenuItem(
                  value: EndpointTrustLevel.trustedHttps,
                  child: Text('自有域名 HTTPS（推荐）'),
                ),
                DropdownMenuItem(
                  value: EndpointTrustLevel.pinnedHttps,
                  child: Text('局域网 :8443 指纹钉扎'),
                ),
                DropdownMenuItem(
                  value: EndpointTrustLevel.trustedTailscale,
                  child: Text('Tailscale HTTPS'),
                ),
                DropdownMenuItem(
                  value: EndpointTrustLevel.manualLanHttp,
                  child: Text('局域网明文 HTTP（仅手动）'),
                ),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  _trust = v;
                  _error = null;
                });
              },
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _labelCtrl,
              decoration: const InputDecoration(labelText: '备注名称', isDense: true),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _urlCtrl,
              decoration: const InputDecoration(
                labelText: '服务器地址',
                isDense: true,
              ),
            ),
            if (_trust == EndpointTrustLevel.pinnedHttps) ...[
              const SizedBox(height: 8),
              TextField(
                controller: _pinCtrl,
                decoration: const InputDecoration(
                  labelText: '64 位 SHA-256 证书指纹',
                  isDense: true,
                ),
              ),
            ],
            if (_trust == EndpointTrustLevel.manualLanHttp) ...[
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('确认允许发送凭据至局域网 HTTP', style: TextStyle(fontSize: 12)),
                value: _confirmLan,
                onChanged: (v) => setState(() {
                  _confirmLan = v;
                  _confirmedOrigin = v ? _urlCtrl.text.trim() : '';
                }),
              ),
            ],
            const SizedBox(height: 8),
            TextField(
              controller: _hdrKeyCtrl,
              decoration: const InputDecoration(labelText: '可选反代头名', isDense: true),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _hdrValCtrl,
              obscureText: true,
              decoration: const InputDecoration(labelText: '可选反代头值', isDense: true),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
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
