import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/vowifi_models.dart';
import '../../../core/platform/platform_adapters.dart';
import '../../../core/state/connection_controller.dart';
import '../vowifi_audio_session.dart';
import 'bilingual_config_store.dart';
import 'bilingual_models.dart';
import 'bilingual_speak_controller.dart';
import 'bilingual_speak_models.dart';
import 'gemini_live_client.dart';
import 'gemini_live_protocol.dart';
import 'pcm_resampler.dart';

part 'bilingual_config_ops_part.dart';
part 'bilingual_pipeline_part.dart';

final Provider<LiveTransportConnector> liveTransportConnectorProvider =
    Provider<LiveTransportConnector>(
  (ref) => const DartIoLiveTransportConnector().connect,
);
final Provider<MonotonicClock> monotonicClockProvider =
    Provider<MonotonicClock>((ref) => SystemMonotonicClock());
final Provider<BilingualConfigStore> bilingualConfigStoreProvider =
    Provider<BilingualConfigStore>(
  (ref) => BilingualConfigStore(ref.watch(secureVaultProvider)),
);

final NotifierProvider<BilingualController, BilingualState> bilingualProvider =
    NotifierProvider<BilingualController, BilingualState>(
  BilingualController.new,
);

const int _pacerFrameMs = 20;
const int _whisperPrebufferMs = 100;
const int _whisperCapMs = 1000;
const int _peerRawCapMs = 600;
const int _maxOverflowDropsBeforeDegrade = 4;

abstract class _BilingualControllerBase extends Notifier<BilingualState> {
  int _gen = 0;
  int _probeGen = 0;
  int _configGen = 0;
  int _configMutationCount = 0;
  String _probeOrigin = '';
  int _playTrackGen = 0;
  int _inFlightPlays = 0;
  int _backpressureStreak = 0;
  int _turnSeq = 0;
  int _bubbleSeq = 0;
  int _boundRouteEpoch = 0;
  int _boundCallRate = 0;
  int _nextTickMs = 0;
  int _overflowStreak = 0;
  bool _disposed = false;
  bool _pendingStart = false;
  bool _routeSafe = false;
  bool _prebufferReady = false;
  bool _turnCompletePendingDrain = false;
  bool _currentTurnHasBubble = false;
  bool _pacerRunning = false;

  AudioRoute? _lastObservedRoute;
  late VoiceAudioEngine _engineCached;
  BilingualSessionIdentity? _identity;
  GeminiLiveClient? _client;
  GeminiLiveClient? _probeClient;
  Timer? _pacerTimer;
  PcmResampler? _downlinkTo16k;
  PcmResampler? _whisperToCallRate;
  BoundedPcmRingBuffer? _peerRawRing;
  BoundedPcmRingBuffer? _whisperRing;
  DuckingPcmMixer? _mixer;

  LiveTransportConnector get _connector =>
      ref.read(liveTransportConnectorProvider);
  MonotonicClock get _clock => ref.read(monotonicClockProvider);
  BilingualConfigStore get _store => ref.read(bilingualConfigStoreProvider);

  int get activeGen => _gen;

  bool _isActiveGen(int myGen) =>
      !_disposed && myGen == _gen && _identity != null && state.isActive;

  static int _bytesForMs(int rateHz, int ms) => ((rateHz * ms) ~/ 1000) * 2;

  Future<void> _loadConfigInternal() async {
    if (_disposed || _configMutationCount > 0) return;
    final loadCfgGen = _configGen;
    try {
      final cfg = await _store.load();
      if (_disposed || _configMutationCount > 0 || _configGen != loadCfgGen) return;
      state = state.copyWith(configLoaded: true, config: cfg);
    } on Object {
      if (_disposed || _configMutationCount > 0 || _configGen != loadCfgGen) return;
      state = state.copyWith(configLoaded: true);
    }
  }

  Future<void> reloadConfig() => _loadConfigInternal();

  void stopSession({
    String? reason,
    BilingualErrorKind? errorKind,
    bool flushNative = true,
  });
}

/// Phase 5A Riverpod controller (Peer -> Me real-time bilingual subtitles & local Ducking whisper).
class BilingualController extends _BilingualControllerBase
    with _BilingualConfigOpsMixin, _BilingualPipelineMixin {
  @override
  BilingualState build() {
    _disposed = false;
    _engineCached = ref.read(voiceAudioEngineProvider);
    ref.onDispose(() {
      _disposed = true;
      _teardownSync(flushNative: true, resetPanel: true);
    });

    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changed = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changed &&
          (state.probeBusy ||
              _pendingStart ||
              state.isActive ||
              _client != null ||
              _probeClient != null)) {
        stopSession(
          reason: sanitizeBilingualError(BilingualErrorKind.sessionExpired),
          errorKind: BilingualErrorKind.sessionExpired,
          flushNative: true,
        );
      }
    });

    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed &&
          (state.probeBusy ||
              _pendingStart ||
              state.isActive ||
              _client != null ||
              _probeClient != null)) {
        stopSession(reason: '应用切至后台，已断开同传并清空缓存', flushNative: true);
      }
    });

    ref.listen<VoWifiAudioState>(vowifiAudioProvider, (prev, next) {
      final id = _identity;
      if (id == null) {
        if (_pendingStart && !next.isActive) {
          stopSession(reason: '语音通话已断开，已取消同传启动', flushNative: false);
        }
        return;
      }
      if (!next.isActive ||
          next.callId != id.callId ||
          next.streamId != id.streamId ||
          (next.rate > 0 && _boundCallRate > 0 && next.rate != _boundCallRate)) {
        stopSession(reason: '语音通话已断开，同传已结束', flushNative: true);
      }
    });

    unawaited(_loadConfigInternal());
    return const BilingualState();
  }

  /// Starts a Phase 5A Peer -> Me bilingual session bound to the current voice stream.
  Future<({bool ok, String message})> startSession({
    required BilingualReceiveMode mode,
  }) async {
    if (_disposed) return (ok: false, message: '同传控制器已销毁');
    if (mode == BilingualReceiveMode.off) {
      stopSession(reason: '已关闭双语同传', flushNative: true);
      return (ok: true, message: '已关闭双语同传');
    }

    final conn = ref.read(connectionProvider);
    final audio = ref.read(vowifiAudioProvider);
    final audioCtrl = ref.read(vowifiAudioProvider.notifier);
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用当前处于后台，未开启同传');
    }
    if (!conn.isAuthenticated ||
        audio.phase != VoWifiAudioPhase.connected ||
        audio.callId.isEmpty ||
        audio.streamId.isEmpty) {
      return (ok: false, message: '请先连接手机语音后再开启双语同传');
    }
    if (audio.rate != 8000 && audio.rate != 16000) {
      return (
        ok: false,
        message: sanitizeBilingualError(BilingualErrorKind.unsupportedAudio),
      );
    }

    if (_configMutationCount > 0) {
      return (ok: false, message: '同传配置正在保存中，请稍候再试');
    }
    // Reserve generation synchronously BEFORE any Vault await (P0-2).
    _teardownSync(flushNative: true, resetPanel: false);
    final startGen = _gen;
    final startCfgGen = _configGen;
    _pendingStart = true;
    final initialAudioGen = audioCtrl.audioGen;
    final BilingualConfig cfg;
    final String? apiKey;
    try {
      cfg = state.configLoaded ? state.config : await _store.load();
      if (_disposed || _gen != startGen || !_pendingStart || _configMutationCount > 0 || _configGen != startCfgGen || !ref.read(appLifecycleProvider)) {
        if (!_disposed && _gen == startGen) _pendingStart = false;
        return (ok: false, message: '已取消同传启动');
      }
      apiKey = await _store.resolveApiKeyForTarget(cfg);
    } on Object {
      if (!_disposed && _gen == startGen) _pendingStart = false;
      return (
        ok: false,
        message: sanitizeBilingualError(BilingualErrorKind.protocolError),
      );
    }
    if (_disposed || _gen != startGen || !_pendingStart || _configMutationCount > 0 || _configGen != startCfgGen || !ref.read(appLifecycleProvider)) {
      if (!_disposed && _gen == startGen) _pendingStart = false;
      return (ok: false, message: '已取消同传启动');
    }
    if (apiKey == null || apiKey.isEmpty) {
      _pendingStart = false;
      state = state.copyWith(configLoaded: true, config: cfg);
      return (
        ok: false,
        message: sanitizeBilingualError(BilingualErrorKind.missingKey),
      );
    }

    final liveConn = ref.read(connectionProvider);
    final liveAudio = ref.read(vowifiAudioProvider);
    final liveAudioCtrl = ref.read(vowifiAudioProvider.notifier);
    if (!liveConn.isAuthenticated ||
        liveConn.activeDeviceId != conn.activeDeviceId ||
        liveConn.sessionEpoch != conn.sessionEpoch ||
        liveAudio.phase != VoWifiAudioPhase.connected ||
        liveAudio.callId != audio.callId ||
        liveAudio.streamId != audio.streamId ||
        liveAudioCtrl.audioGen != initialAudioGen) {
      _pendingStart = false;
      return (
        ok: false,
        message: sanitizeBilingualError(BilingualErrorKind.sessionExpired),
      );
    }

    _pendingStart = false;
    final myGen = startGen;
    final identity = BilingualSessionIdentity(
      deviceId: liveConn.activeDeviceId ?? '',
      sessionEpoch: liveConn.sessionEpoch,
      callId: liveAudio.callId,
      streamId: liveAudio.streamId,
      audioGeneration: liveAudioCtrl.audioGen,
      bilingualGeneration: myGen,
    );

    _identity = identity;
    _boundCallRate = liveAudio.rate;
    _boundRouteEpoch = audioCtrl.routeEpoch;
    _routeSafe = audioCtrl.isRouteSafe;
    _lastObservedRoute = liveAudio.route;
    _overflowStreak = 0;
    _prebufferReady = false;
    _turnCompletePendingDrain = false;
    _currentTurnHasBubble = false;
    _downlinkTo16k = PcmResampler(inputRate: liveAudio.rate, outputRate: 16000);
    _whisperToCallRate =
        PcmResampler(inputRate: 24000, outputRate: liveAudio.rate);
    _peerRawRing = BoundedPcmRingBuffer(
      _BilingualControllerBase._bytesForMs(liveAudio.rate, _peerRawCapMs),
    );
    _whisperRing = BoundedPcmRingBuffer(
      _BilingualControllerBase._bytesForMs(liveAudio.rate, _whisperCapMs),
    );
    _mixer = DuckingPcmMixer(sampleRateHz: liveAudio.rate);

    final client = GeminiLiveClient(connector: _connector, clock: _clock);
    _client = client;

    state = state.copyWith(
      configLoaded: true,
      config: cfg,
      receiveMode: mode,
      phase: BilingualConnectionPhase.connecting,
      panelExpanded: true,
      boundCallId: identity.callId,
      boundStreamId: identity.streamId,
      bubbles: const <BilingualBubble>[],
      statusText: '正在连接 Gemini Live…',
      clearLatency: true,
      clearError: true,
    );

    if (mode == BilingualReceiveMode.whisper && _routeSafe) {
      _startPacer(myGen);
    }

    try {
      final latency = await client.connectAndSetup(
        config: cfg,
        apiKey: apiKey,
        onEvent: (ev) => _handleServerEvent(myGen, ev),
        onFatalError: (kind) {
          if (!_isActiveGen(myGen)) return;
          stopSession(
            reason: sanitizeBilingualError(kind),
            errorKind: kind,
            flushNative: true,
          );
        },
      );
      if (!_isActiveGen(myGen)) {
        await client.close();
        return (ok: false, message: '已取消同传连接');
      }
      if (_configMutationCount > 0 || _configGen != startCfgGen) {
        stopSession(reason: '同传配置已变更，已断开当前会话', flushNative: true);
        return (ok: false, message: '同传配置已变更，已断开当前会话');
      }
      state = state.copyWith(
        phase: BilingualConnectionPhase.ready,
        latencyMs: latency,
        statusText: _routeSafe
            ? 'Gemini Live 已连接 · ${latency}ms'
            : sanitizeBilingualError(BilingualErrorKind.routeUnverified),
      );
      return (ok: true, message: '双语同传已开启');
    } on BilingualClientException catch (e) {
      if (_isActiveGen(myGen)) {
        stopSession(
          reason: sanitizeBilingualError(e.kind),
          errorKind: e.kind,
          flushNative: true,
        );
      }
      return (ok: false, message: sanitizeBilingualError(e.kind));
    } on Object {
      if (_isActiveGen(myGen)) {
        stopSession(
          reason: sanitizeBilingualError(BilingualErrorKind.networkError),
          errorKind: BilingualErrorKind.networkError,
          flushNative: true,
        );
      }
      return (
        ok: false,
        message: sanitizeBilingualError(BilingualErrorKind.networkError),
      );
    }
  }

  void setReceiveMode(BilingualReceiveMode next) {
    if (_disposed || !state.isActive) return;
    if (next == BilingualReceiveMode.off) {
      stopSession(reason: '已关闭双语同传', flushNative: true);
      return;
    }
    if (state.receiveMode == next) return;
    _overflowStreak = 0;
    state = state.copyWith(receiveMode: next, clearError: true);
    if (next == BilingualReceiveMode.subtitlesOnly) {
      _stopPacer();
      _clearAndZeroAudioBuffers();
      unawaited(_safeFlushNative());
    } else if (_routeSafe) {
      // Must start pacer AFTER state.receiveMode is updated to whisper (P1-1).
      _startPacer(_gen);
    }
  }

  void setPanelExpanded(bool expanded) {
    if (_disposed) return;
    state = state.copyWith(panelExpanded: expanded);
  }

  @override
  void stopSession({
    String? reason,
    BilingualErrorKind? errorKind,
    bool flushNative = true,
  }) {
    if (_disposed) return;
    _teardownSync(flushNative: flushNative, resetPanel: false);
    state = state.copyWith(
      receiveMode: BilingualReceiveMode.off,
      phase: errorKind != null
          ? BilingualConnectionPhase.error
          : BilingualConnectionPhase.idle,
      boundCallId: '',
      boundStreamId: '',
      bubbles: const <BilingualBubble>[],
      statusText: reason ?? '未开启同传',
      errorKind: errorKind,
      errorText:
          errorKind != null ? (reason ?? sanitizeBilingualError(errorKind)) : null,
      clearLatency: true,
      clearError: errorKind == null,
      panelExpanded: errorKind != null ? state.panelExpanded : false,
    );
  }

  void onAudioSessionStopped() {
    if (_disposed) return;
    if (state.probeBusy ||
        _pendingStart ||
        state.isActive ||
        _client != null ||
        _probeClient != null) {
      stopSession(reason: '语音已断开，同传已结束', flushNative: false);
    }
  }

  void onRouteStateChanged({
    required bool routeSafe,
    required int routeEpoch,
    AudioRoute? route,
  }) {
    if (_disposed) return;
    final routeChanged =
        route != null && _lastObservedRoute != null && route != _lastObservedRoute;
    _boundRouteEpoch = routeEpoch;
    _routeSafe = routeSafe;
    if (route != null) _lastObservedRoute = route;
    if (!state.isActive && !_pendingStart) return;

    if (!routeSafe || routeChanged) {
      // Close the live WebSocket session on unsafe route OR direct safe-to-safe
      // output switch so pre-switch Gemini audio never plays on the new device (P0-4, P1-5).
      stopSession(
        reason: routeSafe
            ? '音频输出已切换，已断开同传以防旧译音误播'
            : sanitizeBilingualError(BilingualErrorKind.routeUnverified),
        errorKind: routeSafe ? null : BilingualErrorKind.routeUnverified,
        flushNative: true,
      );
      return;
    }

    _clearAndZeroAudioBuffers();
    if (state.receiveMode == BilingualReceiveMode.whisper) {
      _startPacer(_gen);
    }
    state = state.copyWith(
      statusText: state.latencyMs != null
          ? 'Gemini Live 已连接 · ${state.latencyMs}ms'
          : 'Gemini Live 已就绪',
      clearError: true,
    );
  }

  bool handleDownlinkPcm({
    required String callId,
    required String streamId,
    required int audioGen,
    required int routeEpoch,
    required int sampleRate,
    required Uint8List rawPeerPcm,
    required bool routeSafe,
  }) {
    if (_disposed || !state.isActive) return false;
    final id = _identity;
    if (id == null ||
        !id.matchesAudio(
          callId: callId,
          streamId: streamId,
          audioGeneration: audioGen,
        ) ||
        sampleRate != _boundCallRate) {
      return false;
    }
    if (!routeSafe || !_routeSafe || routeEpoch != _boundRouteEpoch) {
      _clearAndZeroAudioBuffers();
      return state.receiveMode == BilingualReceiveMode.whisper;
    }

    final to16k = _downlinkTo16k;
    final client = _client;
    if (to16k != null && client != null && client.isReady) {
      final pcm16k = to16k.process(rawPeerPcm);
      if (pcm16k.isNotEmpty) client.sendPcm16k(pcm16k);
    }

    if (state.receiveMode != BilingualReceiveMode.whisper) return false;
    _peerRawRing?.write(rawPeerPcm);
    if (!_pacerRunning) _startPacer(_gen);
    return true;
  }
}
