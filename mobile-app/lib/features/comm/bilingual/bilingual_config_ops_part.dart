part of 'bilingual_controller.dart';

mixin _BilingualConfigOpsMixin on _BilingualControllerBase {
  bool get isConfigMutating => _configMutationCount > 0;

  void _cancelProbeOnly() {
    _probeGen++;
    _probeOrigin = '';
    final p = _probeClient;
    _probeClient = null;
    if (p != null) unawaited(p.close());
    if (!_disposed && state.probeBusy) {
      state = state.copyWith(probeBusy: false);
    }
  }

  void _notifySpeakConfigInvalidated() {
    if (_disposed || !ref.exists(bilingualSpeakProvider)) return;
    try {
      ref.read(bilingualSpeakProvider.notifier).onConfigInvalidated();
    } on Object {
      // Ignore during container teardown.
    }
  }

  Future<({bool ok, String? errorMessage})> saveConfig({
    required String baseUrl,
    required String modelSlug,
    required String peerLanguage,
    required String nativeLanguage,
    required double duckingRatio,
    String? speakTargetLanguage,
    bool? speakManualActivity,
    String? newApiKey,
    String? newApiKeyOrigin,
  }) async {
    final urlCheck = validateAndNormalizeBaseUrl(baseUrl);
    if (!urlCheck.ok) return (ok: false, errorMessage: urlCheck.errorMessage);
    if (!validateModelSlug(modelSlug.trim())) {
      return (
        ok: false,
        errorMessage: sanitizeBilingualError(BilingualErrorKind.invalidModel),
      );
    }
    if (speakTargetLanguage != null &&
        !isValidSpeakTargetLanguage(speakTargetLanguage)) {
      return (ok: false, errorMessage: '请选择有效的传译发声目标语种（不能为自动识别）');
    }
    final trimmedKey = newApiKey?.trim() ?? '';
    if (trimmedKey.isNotEmpty &&
        (newApiKeyOrigin == null || newApiKeyOrigin != urlCheck.normalized)) {
      return (ok: false, errorMessage: '目标地址已变化，请重新输入该地址对应的 API Key');
    }
    if (_configMutationCount > 0) {
      return (ok: false, errorMessage: '配置正在保存中，请稍候重试');
    }
    final prevCfg = state.config;
    // Block startSession & stop active session/probe BEFORE awaiting Vault write (R4 P0-1 / R5 P0).
    final myCfgGen = ++_configGen;
    _configMutationCount++;
    final credOrOriginChanged = prevCfg.baseUrl != urlCheck.normalized ||
        prevCfg.modelSlug != modelSlug.trim() ||
        trimmedKey.isNotEmpty;
    final speakCfgChanged = credOrOriginChanged ||
        (speakTargetLanguage != null &&
            speakTargetLanguage.trim() != prevCfg.speakTargetLanguage) ||
        (speakManualActivity != null &&
            speakManualActivity != prevCfg.speakManualActivity) ||
        nativeLanguage != prevCfg.nativeLanguage;
    if (credOrOriginChanged &&
        (state.probeBusy ||
            state.isActive ||
            _pendingStart ||
            _client != null ||
            _probeClient != null)) {
      stopSession(reason: '同传配置已变更，已断开当前会话', flushNative: true);
    } else if (state.probeBusy || _probeClient != null) {
      _cancelProbeOnly();
    }
    if (speakCfgChanged) _notifySpeakConfigInvalidated();
    final ({bool ok, BilingualConfig? config, String? errorMessage}) res;
    try {
      res = await _store.save(
        baseUrl: baseUrl,
        modelSlug: modelSlug,
        peerLanguage: peerLanguage,
        nativeLanguage: nativeLanguage,
        duckingRatio: duckingRatio,
        speakTargetLanguage: speakTargetLanguage,
        speakManualActivity: speakManualActivity,
        newApiKey: trimmedKey,
      );
    } on Object {
      return (ok: false, errorMessage: '本机安全存储写入失败，请重试');
    } finally {
      _configMutationCount--;
    }
    if (!res.ok || res.config == null) {
      return (ok: false, errorMessage: res.errorMessage);
    }
    if (!_disposed && _configGen == myCfgGen) {
      state = state.copyWith(
        configLoaded: true,
        config: res.config!,
        clearProbe: true,
      );
    }
    return (ok: true, errorMessage: null);
  }

  Future<bool> clearKeyForOrigin(String baseUrl) async {
    if (_configMutationCount > 0) return false;
    final check = validateAndNormalizeBaseUrl(baseUrl);
    final myCfgGen = ++_configGen;
    _configMutationCount++;
    if (check.ok &&
        state.config.baseUrl == check.normalized &&
        (state.isActive || _pendingStart || _client != null)) {
      stopSession(reason: '当前密钥已清除，已断开同传会话', flushNative: true);
    } else if ((state.probeBusy || _probeClient != null) &&
        (!check.ok ||
            _probeOrigin.isEmpty ||
            _probeOrigin == check.normalized)) {
      _cancelProbeOnly();
    }
    if (check.ok && state.config.baseUrl == check.normalized) {
      _notifySpeakConfigInvalidated();
    }
    try {
      final cfg = await _store.clearKeyForOrigin(baseUrl);
      if (!_disposed && _configGen == myCfgGen) {
        state = state.copyWith(configLoaded: true, config: cfg, clearProbe: true);
      }
      return true;
    } on Object {
      return false;
    } finally {
      _configMutationCount--;
    }
  }

  Future<void> testConnectivity({
    required String baseUrl,
    required String modelSlug,
    required String peerLanguage,
    required String nativeLanguage,
    required double duckingRatio,
    String? unsavedApiKey,
    String? unsavedApiKeyOrigin,
  }) async {
    if (_disposed || state.probeBusy) return;
    if (!ref.read(appLifecycleProvider)) {
      state = state.copyWith(
        lastProbeOk: false,
        lastProbeMessage: '应用处于后台，未发起测试',
      );
      return;
    }
    final urlCheck = validateAndNormalizeBaseUrl(baseUrl);
    if (!urlCheck.ok) {
      state = state.copyWith(
        lastProbeOk: false,
        lastProbeMessage: urlCheck.errorMessage,
      );
      return;
    }
    final cleanModel = modelSlug.trim();
    if (!validateModelSlug(cleanModel)) {
      state = state.copyWith(
        lastProbeOk: false,
        lastProbeMessage: sanitizeBilingualError(BilingualErrorKind.invalidModel),
      );
      return;
    }
    final typedKey = unsavedApiKey?.trim() ?? '';
    if (typedKey.isNotEmpty &&
        (unsavedApiKeyOrigin == null ||
            unsavedApiKeyOrigin != urlCheck.normalized)) {
      state = state.copyWith(
        lastProbeOk: false,
        lastProbeMessage: '目标地址已变化，请重新输入该地址对应的 API Key',
      );
      return;
    }

    if (_configMutationCount > 0) {
      state = state.copyWith(
        lastProbeOk: false,
        lastProbeMessage: '配置正在保存中，请稍候再试',
      );
      return;
    }
    final myProbeGen = ++_probeGen;
    final probeCfgGen = _configGen;
    _probeOrigin = urlCheck.normalized;
    state = state.copyWith(probeBusy: true, clearProbe: true);
    GeminiLiveClient? probeClient;
    try {
      final probeCfg = state.config.copyWith(
        baseUrl: urlCheck.normalized,
        modelSlug: cleanModel,
        peerLanguage: peerLanguage,
        nativeLanguage: nativeLanguage,
        duckingRatio: duckingRatio,
      );
      var key = typedKey;
      if (key.isEmpty) {
        key = await _store.resolveApiKeyForTarget(probeCfg) ?? '';
      }
      if (_disposed ||
          _probeGen != myProbeGen ||
          _configMutationCount > 0 ||
          _configGen != probeCfgGen ||
          !ref.read(appLifecycleProvider)) {
        return;
      }
      if (key.isEmpty) {
        state = state.copyWith(
          lastProbeOk: false,
          lastProbeMessage: sanitizeBilingualError(BilingualErrorKind.missingKey),
        );
        return;
      }
      probeClient = GeminiLiveClient(connector: _connector, clock: _clock);
      _probeClient = probeClient;
      final latency = await probeClient.connectAndSetup(
        config: probeCfg,
        apiKey: key,
        onEvent: (_) {},
        onFatalError: (_) {},
      );
      if (_disposed ||
          _probeGen != myProbeGen ||
          _configMutationCount > 0 ||
          _configGen != probeCfgGen ||
          _probeClient != probeClient) {
        return;
      }
      state = state.copyWith(
        lastProbeOk: true,
        lastProbeMessage: 'WebSocket 握手与 Setup 成功（${latency}ms）',
      );
    } on BilingualClientException catch (e) {
      if (_disposed || _probeGen != myProbeGen) return;
      state = state.copyWith(
        lastProbeOk: false,
        lastProbeMessage: sanitizeBilingualError(e.kind),
      );
    } on Object {
      if (_disposed || _probeGen != myProbeGen) return;
      state = state.copyWith(
        lastProbeOk: false,
        lastProbeMessage: sanitizeBilingualError(BilingualErrorKind.networkError),
      );
    } finally {
      if (probeClient != null) {
        if (_probeClient == probeClient) _probeClient = null;
        await probeClient.close();
      }
      if (_probeGen == myProbeGen) {
        _probeOrigin = '';
        if (!_disposed) {
          state = state.copyWith(probeBusy: false);
        }
      }
    }
  }
}
