import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/vowifi_models.dart';
import '../../../core/platform/platform_adapters.dart';
import '../../../core/state/connection_controller.dart';
import '../vowifi_audio_session.dart';
import 'bilingual_config_store.dart';
import 'bilingual_controller.dart';
import 'bilingual_models.dart';
import 'bilingual_speak_models.dart';
import 'bilingual_speak_pacer.dart';
import 'gemini_live_client.dart';
import 'gemini_live_protocol.dart';
import 'pcm_resampler.dart';

part 'bilingual_speak_capture_part.dart';
part 'bilingual_speak_events_part.dart';
part 'bilingual_speak_pipeline_part.dart';

final NotifierProvider<BilingualSpeakController, BilingualSpeakState>
    bilingualSpeakProvider =
    NotifierProvider<BilingualSpeakController, BilingualSpeakState>(
  BilingualSpeakController.new,
);

const int _maxSpeakBubbleChars = 2000;

abstract class _BilingualSpeakControllerBase
    extends Notifier<BilingualSpeakState> {
  int _wsConnGen = 0, _uplinkPolicyEpoch = 0, _speakTurnGen = 0;
  int _activePointerId = -1, _pressStartMs = 0, _turnSeq = 0, _bubbleSeq = 0;
  int _boundRouteEpoch = 0, _injectedBytesThisTurn = 0, _activeRouteSafeGen = 0;
  int _captureOpenDrainSeq = 0, _cutoffReleaseMs = 0, _maxPreRollEndMs = 0, _maxSentCaptureEndMs = 0;
  int? _pressEventTimeStampMs, _autoReleasedPressEventTsMs;
  int _autoReleasedPointerId = -1, _autoReleasedTurnGen = 0, _autoReleasedPressStartMs = 0, _autoReleasedCutoffMs = 0, _autoReleaseConfirmDeadlineMs = 0;
  final PointerClockCalibrator _pointerClock = PointerClockCalibrator();
  bool _disposed = false, _preRollCommitted = false, _turnCommitted = false, _turnCompleteReceived = false;
  bool _autoReleased = false, _speakerCaptureSuppressing = false, _speakerFlushConfirmed = false;
  bool _captureReady = false, _tailCutoffPending = false, _currentTurnHasBubble = false, _awaitingAutoReleaseConfirm = false;
  AudioRoute? _lastObservedRoute;
  Timer? _preRollTimer, _maxHoldTimer, _responseTimer, _autoReleaseConfirmTimer;
  late VoiceAudioEngine _engineCached;
  BilingualSpeakIdentity? _identity;
  BilingualConfig? _boundConfig;
  GeminiLiveClient? _client;
  PcmResampler? _micTo16k;
  PcmResampler? _speakToCallRate;
  StrictCapacityPcmQueue? _preRollQueue;
  StrictCapacityPcmQueue? _injectQueue;
  UplinkTokenBucket? _tokenBucket;

  LiveTransportConnector get _connector =>
      ref.read(liveTransportConnectorProvider);
  MonotonicClock get _clock => ref.read(monotonicClockProvider);
  BilingualConfigStore get _store => ref.read(bilingualConfigStoreProvider);

  bool get isArmed => !_disposed && state.isArmed;
  bool get isCaptureReady => !_disposed && _captureReady;
  int get uplinkPolicyEpoch => _uplinkPolicyEpoch;
  int get speakTurnGen => _speakTurnGen;
  BilingualSpeakPhase get phase => state.phase;
  bool get isSpeakerCaptureSuppressing =>
      !_disposed && _speakerCaptureSuppressing;

  void _bumpPolicyEpoch() {
    _uplinkPolicyEpoch = bumpGlobalUplinkPolicyEpoch();
  }

  void _cancelTimers() {
    _preRollTimer?.cancel(); _preRollTimer = null;
    _maxHoldTimer?.cancel(); _maxHoldTimer = null;
    _responseTimer?.cancel(); _responseTimer = null;
    _autoReleaseConfirmTimer?.cancel(); _autoReleaseConfirmTimer = null;
  }

  void _clearAndZeroBuffers() {
    _preRollQueue?.clearAndZero(); _injectQueue?.clearAndZero();
    _micTo16k?.reset(); _speakToCallRate?.reset(); _tokenBucket?.reset();
  }

  void _clearAutoReleasedMeta() {
    _awaitingAutoReleaseConfirm = false; _autoReleaseConfirmTimer?.cancel(); _autoReleaseConfirmTimer = null;
    _autoReleasedPointerId = -1; _autoReleasedTurnGen = 0; _autoReleaseConfirmDeadlineMs = 0;
    _autoReleasedPressStartMs = 0; _autoReleasedCutoffMs = 0; _autoReleasedPressEventTsMs = null;
  }

  void _releaseSpeakerPlaybackPause() {
    setSpeakerPttPlaybackPaused(false, _identity?.audioGeneration);
    if (!_disposed && ref.exists(bilingualProvider)) {
      ref.read(bilingualProvider.notifier).resumeAfterSpeakerPtt();
    }
  }

  void _finalizeCurrentBubble();
  void _handleServerEvent(int myConnGen, GeminiServerEvent event);
  void _discardSessionB({
    required bool keepArmed,
    String? statusText,
    BilingualErrorKind? errorKind,
    // ignore: unused_element_parameter
    bool clearSpeakerBlocked = false,
    // ignore: unused_element_parameter
    bool clearBubbles = false,
  });
  void _connectFreshSessionB();
  void _onResponseTimeout(int myTurnGen);
  bool _safeSendRaw(GeminiLiveClient c, String payload);
  bool _safeSendPcm(GeminiLiveClient c, Uint8List pcm);
}

/// Phase 5B isolated Session B controller (Me -> Peer PTT speech translation).
class BilingualSpeakController extends _BilingualSpeakControllerBase
    with
        _BilingualSpeakEventsMixin,
        _BilingualSpeakPipelineMixin,
        _BilingualSpeakCaptureMixin {
  @override
  BilingualSpeakState build() {
    _disposed = false;
    _engineCached = ref.read(voiceAudioEngineProvider);
    ref.onDispose(() {
      _disposed = true;
      _discardSessionB(keepArmed: false, clearBubbles: true);
    });

    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changed = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changed && state.isArmed) {
        disarmSpeak(
          reason: sanitizeBilingualError(BilingualErrorKind.sessionExpired),
          markScrub: false,
        );
      }
    });

    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed && state.isArmed) {
        _discardSessionB(
          keepArmed: true,
          clearBubbles: true,
          statusText: '应用切至后台，已断开译音并锁定原声抑制',
        );
      }
    });

    ref.listen<VoWifiAudioState>(vowifiAudioProvider, (prev, next) {
      if (!state.isArmed) return;
      final id = _identity;
      if (!next.isActive ||
          (id != null &&
              (next.callId != id.callId ||
                  next.streamId != id.streamId ||
                  (next.rate > 0 && next.rate != id.callRateHz)))) {
        disarmSpeak(reason: '语音通话已断开，传译发声已结束', markScrub: false);
        return;
      }
      if (next.muted && !(prev?.muted ?? false)) {
        onCallMuted();
        return;
      }
      final routeChanged =
          _lastObservedRoute != null && next.route != _lastObservedRoute;
      final unsafe = next.route == AudioRoute.unknown ||
          next.route == AudioRoute.systemDefault ||
          !ref.read(vowifiAudioProvider.notifier).isRouteSafe;
      _lastObservedRoute = next.route;
      if (routeChanged || unsafe || next.routeEpoch != _boundRouteEpoch) {
        _boundRouteEpoch = next.routeEpoch;
        if (state.isBusyTurn || _client != null) {
          _discardSessionB(
            keepArmed: true,
            statusText: unsafe
                ? sanitizeBilingualError(BilingualErrorKind.routeUnverified)
                : '音频输出已切换，已中止当轮译音（原声仍抑制）',
            errorKind: unsafe ? BilingualErrorKind.routeUnverified : null,
            clearSpeakerBlocked: true,
          );
        }
      }
    });

    ref.listen<BilingualState>(bilingualProvider, (prev, next) {
      if (!next.isActive && state.isArmed) {
        _discardSessionB(
          keepArmed: true,
          clearBubbles: true,
          statusText: '双语同传已停止，原声仍保持抑制（请手动恢复原声）',
        );
      }
    });

    return const BilingualSpeakState();
  }

  /// Synchronously arms raw-voice suppression BEFORE any Vault/WS await.
  Future<({bool ok, String message})> armSpeak() async {
    if (_disposed) return (ok: false, message: '传译发声控制器已销毁');
    final conn = ref.read(connectionProvider);
    final audio = ref.read(vowifiAudioProvider);
    final audioCtrl = ref.read(vowifiAudioProvider.notifier);
    final sessionA = ref.read(bilingualProvider);
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用处于后台，未开启传译发声');
    }
    if (!sessionA.isActive) {
      return (ok: false, message: '请先开启双语同传后再开启传译发声');
    }
    if (ref.read(bilingualProvider.notifier).isConfigMutating) {
      return (ok: false, message: '同传配置正在保存中，请稍候再试');
    }
    if (!conn.isAuthenticated ||
        audio.phase != VoWifiAudioPhase.connected ||
        audio.callId.isEmpty ||
        audio.streamId.isEmpty) {
      return (ok: false, message: '请先连接手机语音后再开启传译发声');
    }
    if (audio.rate != 8000 && audio.rate != 16000) {
      return (
        ok: false,
        message: sanitizeBilingualError(BilingualErrorKind.unsupportedAudio),
      );
    }

    final cfg = sessionA.config;
    if (!isValidSpeakTargetLanguage(cfg.speakTargetLanguage)) {
      return (ok: false, message: '请先在设置中选择有效的目标发声语种');
    }

    _discardSessionB(keepArmed: false);
    _identity = BilingualSpeakIdentity(
      deviceId: conn.activeDeviceId ?? '',
      sessionEpoch: conn.sessionEpoch,
      callId: audio.callId,
      streamId: audio.streamId,
      audioGeneration: audioCtrl.audioGen,
      callRateHz: audio.rate,
    );
    _boundConfig = null;
    _boundRouteEpoch = audioCtrl.routeEpoch;
    _lastObservedRoute = audio.route;
    _micTo16k = PcmResampler(inputRate: audio.rate, outputRate: 16000);
    _speakToCallRate = PcmResampler(inputRate: 24000, outputRate: audio.rate);
    _preRollQueue = StrictCapacityPcmQueue(16000 * 2);
    _injectQueue = StrictCapacityPcmQueue(audio.rate * 2 * speakMaxRingSec);
    _tokenBucket = UplinkTokenBucket(sampleRateHz: audio.rate);
    _bumpPolicyEpoch();

    state = state.copyWith(
      phase: BilingualSpeakPhase.connecting,
      boundCallId: audio.callId,
      boundStreamId: audio.streamId,
      uplinkPolicyEpoch: _uplinkPolicyEpoch,
      speakTurnGen: _speakTurnGen,
      speakerPttBlocked: false,
      myBubbles: const <BilingualBubble>[],
      statusText: '正在连接发声通道…（原声已抑制）',
      clearError: true,
    );
    _connectFreshSessionB();
    return (ok: true, message: '已开启传译发声，原声上行已锁定抑制');
  }

  /// Disarms Session B; when [markScrub] is true marks a bounded native FIFO scrub.
  void disarmSpeak({String? reason, bool markScrub = true}) {
    if (_disposed) return;
    final audioGen = _identity?.audioGeneration;
    if (markScrub) {
      markPendingMicFifoScrub(audioGen);
    } else if (audioGen != null) {
      resetGlobalSpeakFlagsForAudioGen(audioGen);
    }
    _discardSessionB(keepArmed: false, clearBubbles: true);
    state = BilingualSpeakState(
      uplinkPolicyEpoch: _uplinkPolicyEpoch,
      speakTurnGen: _speakTurnGen,
      statusText: reason ?? '未开启传译发声',
    );
  }

  /// Stops AI upload and wipes spoken transcripts while keeping raw mic locked.
  void onParentSessionStopped() {
    if (_disposed || !state.isArmed) return;
    _discardSessionB(
      keepArmed: true,
      clearBubbles: true,
      statusText: '双语同传已关闭，原声仍保持抑制（请手动恢复原声）',
    );
  }

  /// Clears cached config so reconnect always reads the newly saved snapshot.
  void onConfigInvalidated() {
    if (_disposed || !state.isArmed) return;
    _boundConfig = null;
    _discardSessionB(
      keepArmed: true,
      clearBubbles: true,
      statusText: '同传配置已变更，发声通道已断开（原声仍抑制）',
    );
  }

  /// Hard invariant: call Mute always wins immediately.
  void onCallMuted() {
    if (_disposed || !state.isArmed) return;
    _discardSessionB(
      keepArmed: true,
      statusText: '通话已静音，已中止发声并清零缓冲',
    );
  }

  /// Instant Interrupt: discards Session B and opens a fresh connection.
  void interrupt() {
    if (_disposed || !state.isArmed) return;
    _discardSessionB(
      keepArmed: true,
      statusText: '已打断译音播报，正在重建安全通道…（原声仍抑制）',
    );
    _connectFreshSessionB();
  }

  /// Calibrates the pointer-event monotonic clock offset from any UI gesture.
  void observePointerTimeStamp(int eventTimeStampMs) {
    if (_disposed) return;
    _pointerClock.observe(eventTimeStampMs, _clock.elapsedMs, sameTimeline: _clock.sharesPointerTimeline);
  }

  /// Starts a PTT press bound strictly to [pointerId] (Codex P0-3 / P1-4).
  Future<void> pttPress(int pointerId, {int? eventTimeStampMs}) async {
    if (_disposed || !state.isArmed) return;
    if (_activePointerId != -1 ||
        state.phase == BilingualSpeakPhase.translating ||
        state.phase == BilingualSpeakPhase.injecting ||
        state.phase == BilingualSpeakPhase.connecting) {
      return;
    }
    final audio = ref.read(vowifiAudioProvider);
    final audioCtrl = ref.read(vowifiAudioProvider.notifier);
    if (audio.muted) {
      onCallMuted();
      return;
    }
    if (!audioCtrl.isRouteSafe) {
      state = state.copyWith(
        statusText: sanitizeBilingualError(BilingualErrorKind.routeUnverified),
        errorKind: BilingualErrorKind.routeUnverified,
        errorText: sanitizeBilingualError(BilingualErrorKind.routeUnverified),
      );
      return;
    }

    if (ref.read(bilingualProvider.notifier).isConfigMutating) return;
    if (_client == null || !_client!.isReady) {
      _connectFreshSessionB();
      return;
    }
    final nowMs = _clock.elapsedMs, sameTl = _clock.sharesPointerTimeline;
    final hasValidTs = eventTimeStampMs != null;
    int alignedPressMs = nowMs;
    if (hasValidTs) {
      final aligned = _pointerClock.alignOrNull(eventTimeStampMs, nowMs, sameTimeline: sameTl);
      if (aligned == null) return;
      alignedPressMs = aligned;
    }
    if (nowMs - alignedPressMs >= pttMaxHoldMs) return;

    _activePointerId = pointerId;
    _speakTurnGen++;
    _bumpPolicyEpoch();
    final myTurnGen = _speakTurnGen;
    _preRollCommitted = false; _turnCommitted = false; _turnCompleteReceived = false; _autoReleased = false;
    _clearAutoReleasedMeta();
    _captureReady = false; _tailCutoffPending = false; _captureOpenDrainSeq = 0; _cutoffReleaseMs = 0;
    _maxPreRollEndMs = 0; _maxSentCaptureEndMs = 0; _injectedBytesThisTurn = 0;
    _pressStartMs = alignedPressMs;
    _pressEventTimeStampMs = hasValidTs ? eventTimeStampMs : null;
    _clearAndZeroBuffers();
    _cancelTimers();

    final isSpeaker = audio.route == AudioRoute.speaker;
    _speakerCaptureSuppressing = isSpeaker;
    _speakerFlushConfirmed = !isSpeaker;
    if (isSpeaker) {
      setSpeakerPttPlaybackPaused(true, _identity?.audioGeneration);
      if (ref.exists(bilingualProvider)) {
        ref.read(bilingualProvider.notifier).pauseForSpeakerPtt();
      }
    }

    state = state.copyWith(
      phase: BilingualSpeakPhase.capturing,
      uplinkPolicyEpoch: _uplinkPolicyEpoch,
      speakTurnGen: _speakTurnGen,
      capturingPreRoll: true,
      holdElapsedMs: 0,
      injectedMs: 0,
      speakerPttBlocked: false,
      statusText: isSpeaker
          ? '免提模式：正在清空外放以防回声…'
          : '正在准备采集（松开发送 · 满 250ms 生效）',
      clearError: true,
    );

    final alreadyHeldMs = max(0, nowMs - _pressStartMs);
    _preRollTimer = _clock.schedule(Duration(milliseconds: max(1, pttMinHoldMs - alreadyHeldMs)), () => _onPreRollElapsed(myTurnGen));
    _maxHoldTimer = _clock.schedule(Duration(milliseconds: max(1, pttMaxHoldMs - alreadyHeldMs)), () => _onMaxHoldReached(myTurnGen));
    await _prepareCaptureStart(myTurnGen, pointerId, isSpeaker);
  }

  Future<void> _prepareCaptureStart(
    int myTurnGen,
    int pointerId,
    bool isSpeaker,
  ) async {
    final prepGen = ++_activeRouteSafeGen;
    if (isSpeaker) {
      bool ok = false;
      try {
        ok = await _engineCached.flushPlayback();
      } on Object {
        ok = false;
      }
      if (_disposed ||
          prepGen != _activeRouteSafeGen ||
          myTurnGen != _speakTurnGen ||
          _activePointerId != pointerId ||
          state.phase != BilingualSpeakPhase.capturing) {
        return;
      }
      if (!ok) {
        _releaseSpeakerPlaybackPause();
        _discardSessionB(
          keepArmed: true,
          statusText: '免提清空外放失败，请切换听筒或蓝牙后再按住说话',
          errorKind: BilingualErrorKind.routeUnverified,
        );
        state = state.copyWith(speakerPttBlocked: true);
        return;
      }
      _speakerFlushConfirmed = true;
    }
    final rate = _identity?.callRateHz ?? 8000;
    final drainSer = micDrainSerializerFor(_engineCached);
    bool isPrepValid() => !_disposed && prepGen == _activeRouteSafeGen && myTurnGen == _speakTurnGen && _activePointerId == pointerId && state.phase == BilingualSpeakPhase.capturing;
    final scrubbed = await scrubNativeMicFifoBounded(drain: (cap) => _engineCached.drainMicPcm(maxBytes: cap), sampleRateHz: rate, serializer: drainSer, shouldContinue: isPrepValid);
    if (!isPrepValid()) return;
    if (!scrubbed) {
      _discardSessionB(keepArmed: true, statusText: '麦克风缓存清理失败，已保持原声锁定并禁止采集', errorKind: BilingualErrorKind.protocolError);
      return;
    }
    _captureOpenDrainSeq = drainSer.latestSeq;
    _captureReady = true;
    state = state.copyWith(
      statusText: isSpeaker
          ? '免提半双工采集（已暂停外放防回声）'
          : '正在采集（松开发送 · 满 250ms 生效）',
    );
    _tryCommitPreRoll(myTurnGen);
  }

  /// Releases the active PTT press or reconciles a late auto-released pointer.
  void pttRelease(int pointerId, {int? eventHeldMs, int? eventTimeStampMs}) {
    if (_disposed) return;
    if (_autoReleased && pointerId == _autoReleasedPointerId && _speakTurnGen == _autoReleasedTurnGen &&
        (state.phase == BilingualSpeakPhase.translating || state.phase == BilingualSpeakPhase.injecting)) {
      _reconcileLateAutoRelease(eventHeldMs: eventHeldMs, eventTimeStampMs: eventTimeStampMs);
      return;
    }
    if (pointerId != _activePointerId || _autoReleased) return;
    _commitOrDiscardCapture(forcedAutoRelease: false, eventHeldMs: eventHeldMs, eventTimeStampMs: eventTimeStampMs);
  }

  /// Cancels an active or awaiting-confirm auto-released PTT press bound to [pointerId].
  void pttCancel({int? pointerId}) {
    if (_disposed || !state.isArmed) return;
    if (pointerId != null) {
      final isActive = pointerId == _activePointerId && state.phase == BilingualSpeakPhase.capturing;
      final isLateAuto = _autoReleased && pointerId == _autoReleasedPointerId && _speakTurnGen == _autoReleasedTurnGen &&
          (state.phase == BilingualSpeakPhase.translating || state.phase == BilingualSpeakPhase.injecting);
      if (!isActive && !isLateAuto) return;
      _discardSessionB(keepArmed: true, statusText: isLateAuto ? '触控被取消，已中止本轮译音并重置通道（原声仍抑制）' : '已取消本轮说话（原声仍抑制）');
      _connectFreshSessionB();
      return;
    }
    if (_activePointerId == -1 && state.phase != BilingualSpeakPhase.capturing && !_awaitingAutoReleaseConfirm) return;
    _discardSessionB(keepArmed: true, statusText: '已取消本轮说话（原声仍抑制）');
    _connectFreshSessionB();
  }
}
