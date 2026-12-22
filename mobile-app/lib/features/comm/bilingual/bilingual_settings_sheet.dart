import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'bilingual_config_store.dart';
import 'bilingual_controller.dart';
import 'bilingual_models.dart';
import 'bilingual_speak_models.dart';

Future<void> showBilingualSettingsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => const BilingualSettingsSheet(),
  );
}

class BilingualSettingsSheet extends ConsumerStatefulWidget {
  const BilingualSettingsSheet({super.key});

  @override
  ConsumerState<BilingualSettingsSheet> createState() =>
      _BilingualSettingsSheetState();
}

class _BilingualSettingsSheetState
    extends ConsumerState<BilingualSettingsSheet> {
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _modelCtrl;
  late String _peerLang;
  late String _nativeLang;
  late String _speakTargetLang;
  late double _duckRatio;
  bool _obscureKey = true;
  bool _saving = false;
  String? _localError;
  String _lastNormalizedOrigin = '';
  String _keyInputOrigin = '';

  @override
  void initState() {
    super.initState();
    final cfg = ref.read(bilingualProvider).config;
    _apiKeyCtrl = TextEditingController();
    _baseUrlCtrl = TextEditingController(text: cfg.baseUrl);
    _lastNormalizedOrigin = cfg.baseUrl;
    _modelCtrl = TextEditingController(text: cfg.modelSlug);
    _peerLang = cfg.peerLanguage;
    _nativeLang = cfg.nativeLanguage;
    _speakTargetLang = normalizeSpeakTargetLanguage(cfg.speakTargetLanguage);
    _duckRatio = cfg.duckingRatio;
  }

  @override
  void dispose() {
    _apiKeyCtrl.clear();
    _apiKeyCtrl.dispose();
    _baseUrlCtrl.dispose();
    _modelCtrl.dispose();
    super.dispose();
  }

  UrlValidationResult get _urlCheck =>
      validateAndNormalizeBaseUrl(_baseUrlCtrl.text);

  bool _hasSavedKeyForTypedOrigin(BilingualConfig cfg) {
    final check = _urlCheck;
    if (!check.ok) return false;
    if (check.isOfficial) return cfg.hasGoogleKey;
    return cfg.hasRelayKey && cfg.relayAuthorizedOrigin == check.normalized;
  }

  Future<void> _onProbe() async {
    setState(() => _localError = null);
    final check = _urlCheck;
    final typedKey = _apiKeyCtrl.text.trim();
    if (typedKey.isNotEmpty && (!check.ok || _keyInputOrigin != check.normalized)) {
      setState(() => _localError = '目标地址已变化，请重新输入该地址对应的 API Key');
      return;
    }
    await ref.read(bilingualProvider.notifier).testConnectivity(
          baseUrl: _baseUrlCtrl.text,
          modelSlug: _modelCtrl.text,
          peerLanguage: _peerLang,
          nativeLanguage: _nativeLang,
          duckingRatio: _duckRatio,
          unsavedApiKey: typedKey,
          unsavedApiKeyOrigin: _keyInputOrigin,
        );
  }

  Future<void> _onSave() async {
    if (_saving) return;
    final check = _urlCheck;
    final typedKey = _apiKeyCtrl.text.trim();
    if (typedKey.isNotEmpty && (!check.ok || _keyInputOrigin != check.normalized)) {
      setState(() => _localError = '目标地址已变化，请重新输入该地址对应的 API Key');
      return;
    }
    setState(() {
      _saving = true;
      _localError = null;
    });
    final res = await ref.read(bilingualProvider.notifier).saveConfig(
          baseUrl: _baseUrlCtrl.text,
          modelSlug: _modelCtrl.text,
          peerLanguage: _peerLang,
          nativeLanguage: _nativeLang,
          duckingRatio: _duckRatio,
          speakTargetLanguage: _speakTargetLang,
          speakManualActivity: true,
          newApiKey: typedKey,
          newApiKeyOrigin: _keyInputOrigin,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    if (!res.ok) {
      setState(() => _localError = res.errorMessage ?? '保存失败');
      return;
    }
    _apiKeyCtrl.clear();
    _keyInputOrigin = '';
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已加密保存至本机 SecureVault')),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final bs = ref.watch(bilingualProvider);
    final urlCheck = _urlCheck;
    final hasKeyHere = _hasSavedKeyForTypedOrigin(bs.config);
    final isRelay = urlCheck.ok && !urlCheck.isOfficial;
    final insets = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(16, 4, 16, 16 + insets),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Gemini Live 双语同传设置（Phase 5A / 5B）',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              '仅存于本机 SecureVault，与路由器设备令牌完全隔离，不上传路由器。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _baseUrlCtrl,
              onChanged: (val) {
                final next = validateAndNormalizeBaseUrl(val);
                final nextNorm = next.ok ? next.normalized : '';
                if (nextNorm != _lastNormalizedOrigin) {
                  _apiKeyCtrl.clear();
                  _obscureKey = true;
                  _keyInputOrigin = '';
                  _lastNormalizedOrigin = nextNorm;
                }
                setState(() => _localError = null);
              },
              decoration: InputDecoration(
                labelText: '服务地址 Origin（仅 wss:// 或 https://）',
                hintText: defaultGeminiBaseUrl,
                isDense: true,
                border: const OutlineInputBorder(),
                errorText: !urlCheck.ok && _baseUrlCtrl.text.trim().isNotEmpty
                    ? urlCheck.errorMessage
                    : null,
              ),
            ),
            if (isRelay) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
                  ),
                ),
                child: const Text(
                  '信任边界提示：自定义 Relay 会收到通话音频与该域名绑定的 API Key。系统不会自动复用 Google 官方密钥，请为该中转单独授权填写密钥。',
                  style: TextStyle(fontSize: 11.5, color: Color(0xFFF59E0B)),
                ),
              ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: _apiKeyCtrl,
              obscureText: _obscureKey,
              enableSuggestions: false,
              autocorrect: false,
              onChanged: (_) {
                final check = _urlCheck;
                _keyInputOrigin = check.ok ? check.normalized : '';
              },
              decoration: InputDecoration(
                labelText: isRelay ? '自定义 Relay API Key' : 'Google Gemini API Key',
                hintText: hasKeyHere ? '已加密保存（留空保留原密钥）' : '输入密钥（经 x-goog-api-key 请求头发送）',
                isDense: true,
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: _obscureKey ? '显示' : '隐藏',
                  onPressed: () => setState(() => _obscureKey = !_obscureKey),
                  icon: Icon(
                    _obscureKey ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                    size: 18,
                  ),
                ),
              ),
            ),
            if (hasKeyHere)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () => ref
                      .read(bilingualProvider.notifier)
                      .clearKeyForOrigin(_baseUrlCtrl.text),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16),
                  label: Text(isRelay ? '清除此中转密钥' : '清除官方密钥'),
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: presetGeminiLiveModels
                  .map(
                    (slug) => ChoiceChip(
                      label: Text(slug, style: const TextStyle(fontSize: 10.5)),
                      selected: _modelCtrl.text.trim() == slug,
                      onSelected: (_) => setState(() => _modelCtrl.text = slug),
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _modelCtrl,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '实时模型（可编辑，建议测试连通确认可用）',
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: bilingualPeerLanguages.any((e) => e.code == _peerLang)
                        ? _peerLang
                        : 'auto',
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '对方语种',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    items: bilingualPeerLanguages
                        .map((e) => DropdownMenuItem(value: e.code, child: Text(e.label)))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setState(() => _peerLang = v);
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: bilingualNativeLanguages.any((e) => e.code == _nativeLang)
                        ? _nativeLang
                        : 'zh-Hans',
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '我的母语',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    items: bilingualNativeLanguages
                        .map((e) => DropdownMenuItem(value: e.code, child: Text(e.label)))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setState(() => _nativeLang = v);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              value: isValidSpeakTargetLanguage(_speakTargetLang)
                  ? _speakTargetLang
                  : defaultSpeakTargetLanguage,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: '传译发声目标语种（PTT，不可为自动识别）',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: bilingualSpeakTargetLanguages
                  .map((e) => DropdownMenuItem(value: e.code, child: Text(e.label)))
                  .toList(),
              onChanged: (v) {
                if (v != null && isValidSpeakTargetLanguage(v)) {
                  setState(() => _speakTargetLang = v);
                }
              },
            ),
            const SizedBox(height: 6),
            Text(
              '轮次控制：手动按住说话（PTT Manual Activity，首版仅正式开放手动轮次以防截断）',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            Text(
              '同传耳语原声压低比例（Ducking）：${(_duckRatio * 100).round()}%',
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
            Slider(
              value: _duckRatio,
              min: 0.10,
              max: 0.50,
              divisions: 8,
              label: '${(_duckRatio * 100).round()}%',
              onChanged: (v) => setState(() => _duckRatio = v),
            ),
            if (_localError != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _localError!,
                  style: const TextStyle(fontSize: 12, color: Color(0xFFFB7185)),
                ),
              ),
            if (bs.lastProbeMessage != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  bs.lastProbeMessage!,
                  style: TextStyle(
                    fontSize: 12,
                    color: bs.lastProbeOk == true
                        ? const Color(0xFF10B981)
                        : const Color(0xFFFB7185),
                  ),
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: bs.probeBusy ? null : _onProbe,
                    child: Text(bs.probeBusy ? '测试中…' : '测试连通'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton(
                    onPressed: _saving ? null : _onSave,
                    child: Text(_saving ? '保存中…' : '保存配置'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
