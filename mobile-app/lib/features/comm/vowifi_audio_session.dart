import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/vowifi_models.dart';
import '../../core/network/api_client.dart';
import '../../core/platform/platform_adapters.dart';
import '../../core/state/connection_controller.dart';
import 'bilingual/bilingual.dart';
import 'local_call_recorder.dart';

part 'vowifi_audio_exchange.dart';

final NotifierProvider<VoWifiAudioController, VoWifiAudioState>
    vowifiAudioProvider =
    NotifierProvider<VoWifiAudioController, VoWifiAudioState>(
  VoWifiAudioController.new,
);

class VoWifiAudioState {
  const VoWifiAudioState({
    this.phase = VoWifiAudioPhase.idle,
    this.callId = '',
    this.streamId = '',
    this.rate = 0,
    this.muted = false,
    this.route = AudioRoute.earpiece,
    this.routeEpoch = 0,
    this.stats = const VoWifiAudioStats(),
    this.statusText = '未连接手机语音',
    this.error,
  });

  final VoWifiAudioPhase phase;
  final String callId;
  final String streamId;
  final int rate;
  final bool muted;
  final AudioRoute route;
  final int routeEpoch;
  final VoWifiAudioStats stats;
  final String statusText;
  final String? error;

  bool get isActive => phase != VoWifiAudioPhase.idle;

  VoWifiAudioState copyWith({
    VoWifiAudioPhase? phase,
    String? callId,
    String? streamId,
    int? rate,
    bool? muted,
    AudioRoute? route,
    int? routeEpoch,
    VoWifiAudioStats? stats,
    String? statusText,
    String? error,
    bool clearError = false,
  }) {
    return VoWifiAudioState(
      phase: phase ?? this.phase,
      callId: callId ?? this.callId,
      streamId: streamId ?? this.streamId,
      rate: rate ?? this.rate,
      muted: muted ?? this.muted,
      route: route ?? this.route,
      routeEpoch: routeEpoch ?? this.routeEpoch,
      stats: stats ?? this.stats,
      statusText: statusText ?? this.statusText,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

const int _targetCycleMs = 80;
const int _maxTransientRetries = 3;
final RegExp _transientMsgRe = RegExp(
  r'超时|timeout|abort|network|波动|connection|reset|broken pipe|eof',
  caseSensitive: false,
);

abstract class _VoWifiAudioControllerBase extends Notifier<VoWifiAudioState> {
  Timer? _exchangeTimer;
  Future<void> _engineOpTail = Future<void>.value();
  int _audioGen = 0;
  int _muteVersion = 0;
  bool _mutedFlag = false;
  bool _routePaused = false;
  bool _disposed = false;
  bool _engineOpened = false;
  int? _engineOwnerGen;
  bool _remoteOpened = false;
  String _boundDeviceId = '';
  int _boundEpoch = 0;
  String _boundCallId = '';
  String _boundStreamId = '';
  int _boundRate = 0;
  int _failures = 0;
  int _routeOpSeq = 0;
  int _routeEpoch = 0;
  AudioRoute _lastConfirmedRoute = AudioRoute.earpiece;
  bool Function()? _callReadyGuard;
  VoiceAudioEngine _engine = const UnsupportedVoiceAudioEngine();

  bool _unverifiedRoute(AudioRoute route) =>
      route == AudioRoute.unknown || route == AudioRoute.systemDefault;

  bool _isCurrent(int gen) => !_disposed && gen == _audioGen;

  void _notifyBilingualRouteChanged() {
    if (_disposed || !ref.exists(bilingualProvider)) return;
    try {
      ref.read(bilingualProvider.notifier).onRouteStateChanged(
            routeSafe: !_routePaused && !_unverifiedRoute(state.route),
            routeEpoch: _routeEpoch,
            route: state.route,
          );
    } on Object {
      // Ignore during container teardown.
    }
  }

  void _notifyBilingualAudioStopped() {
    if (_disposed || !ref.exists(bilingualProvider)) return;
    try {
      ref.read(bilingualProvider.notifier).onAudioSessionStopped();
    } on Object {
      // Ignore during container teardown.
    }
  }

  void _fireAndForget(Future<void> future) {
    unawaited(future.catchError((Object _, StackTrace __) {}));
  }

  Future<T> _serializedEngine<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    final prev = _engineOpTail;
    _engineOpTail = prev.then((_) async {
      try {
        completer.complete(await op());
      } on Object catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  int? _parseExactRate(dynamic raw) {
    if (raw is int) {
      return (raw == 8000 || raw == 16000) ? raw : null;
    }
    if (raw is double && raw.isFinite && raw == raw.truncateToDouble()) {
      final v = raw.toInt();
      return (v == 8000 || v == 16000) ? v : null;
    }
    return null;
  }

  Future<void> disconnect({bool sendRemoteClose = true, String? reason});
}

/// Manages a single exclusive `vowifi.audio` bidirectional PCM16LE session.
/// Strictly serial target-80ms exchange loop (max 8x 20ms frames = 160ms per upload,
/// <= 200ms server cap). Disconnecting audio NEVER hangs up the carrier SIP call.
class VoWifiAudioController extends _VoWifiAudioControllerBase
    with _VoWifiAudioExchangeMixin {
  int get audioGen => _audioGen;
  int get routeEpoch => _routeEpoch;
  bool get isRouteSafe => !_routePaused && !_unverifiedRoute(state.route);

  /// Escalates a failed native playback flush to fail-closed pause (P0-3 / Round 4 P0-2).
  void onUnsafeFlushFailed(int expectedAudioGen) {
    if (_disposed || !state.isActive || expectedAudioGen != _audioGen) return;
    _routeOpSeq++;
    _routePaused = true;
    _routeEpoch++;
    state = state.copyWith(
      routeEpoch: _routeEpoch,
      statusText: '路由待确认（缓冲清理失败，下行已暂停）',
      error: '未能确认播放器缓冲已清空，已暂停下行并要求重新确认输出设备',
    );
    if (ref.exists(bilingualProvider)) {
      try {
        ref.read(bilingualProvider.notifier).stopSession(
              reason: sanitizeBilingualError(BilingualErrorKind.routeUnverified),
              errorKind: BilingualErrorKind.routeUnverified,
              flushNative: false,
            );
      } on Object {
        // Ignore during container teardown.
      }
    }
  }

  @override
  VoWifiAudioState build() {
    _disposed = false;
    _engine = ref.read(voiceAudioEngineProvider);
    ref.onDispose(() {
      _disposed = true;
      _audioGen++;
      _muteVersion++;
      _routeOpSeq++;
      _mutedFlag = true;
      _exchangeTimer?.cancel();
      _exchangeTimer = null;
      _callReadyGuard = null;
      _engine.setRouteChangeListener(null);
      _fireAndForget(
        _serializedEngine(() async {
          if (_engineOpened) {
            try {
              await _closeEngineSession();
            } on Object {
              // Best-effort teardown on dispose.
            } finally {
              _engineOpened = false;
              _engineOwnerGen = null;
            }
          }
        }),
      );
    });

    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changed = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changed && (state.isActive || _remoteOpened || _engineOpened)) {
        _fireAndForget(
          disconnect(sendRemoteClose: false, reason: '设备会话已切换，语音已断开'),
        );
      }
    });

    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed && (state.isActive || _remoteOpened || _engineOpened)) {
        _fireAndForget(
          disconnect(sendRemoteClose: true, reason: '应用切至后台，已断开手机语音'),
        );
      }
    });

    return const VoWifiAudioState();
  }

  Future<({bool ok, String message})> connect({
    required String callId,
    required String expectedDeviceId,
    required int expectedEpoch,
    required bool voiceCallActive,
    required bool callEstablished,
    required bool Function() isCallStillAudioReady,
  }) async {
    if (_disposed) {
      return (ok: false, message: '语音控制器已销毁');
    }
    if (!isValidVoControlId(callId)) {
      return (ok: false, message: '通话 ID 无效，请刷新通话状态');
    }
    if (voiceCallActive) {
      return (ok: false, message: '当前通话正在自动录音，服务端禁止接入人工双向语音');
    }
    if (!callEstablished) {
      return (ok: false, message: '通话尚未接通确认，接通后可连接手机语音');
    }
    if (!_engine.isSupported) {
      return (ok: false, message: '当前平台未接入原生语音引擎（需 Android/iOS 真机或 OHAudio 适配器）');
    }
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated ||
        conn.activeDeviceId != expectedDeviceId ||
        conn.sessionEpoch != expectedEpoch) {
      return (ok: false, message: '设备会话已变化，未打开语音通道');
    }
    if (!isCallStillAudioReady()) {
      return (ok: false, message: '通话状态已变化，请刷新确认');
    }

    // Take ownership synchronously before any await so concurrent opens/closes cannot race.
    final prevOpened = _remoteOpened;
    final prevCallId = _boundCallId;
    final prevStreamId = _boundStreamId;
    final prevDevId = _boundDeviceId;
    final prevEpoch = _boundEpoch;

    final gen = ++_audioGen;
    _exchangeTimer?.cancel();
    _exchangeTimer = null;
    final streamId = generateVoStreamId();
    _remoteOpened = false;
    _boundDeviceId = expectedDeviceId;
    _boundEpoch = expectedEpoch;
    _boundCallId = callId;
    _boundStreamId = streamId;
    _boundRate = 0;
    _failures = 0;
    _mutedFlag = false;
    _routePaused = false;
    _routeEpoch++;
    _muteVersion++;
    _callReadyGuard = isCallStillAudioReady;

    state = VoWifiAudioState(
      phase: VoWifiAudioPhase.connecting,
      callId: callId,
      streamId: streamId,
      statusText: '正在准备语音通道…',
    );

    if (prevOpened && prevCallId.isNotEmpty && prevStreamId.isNotEmpty) {
      _fireAndForget(
        _sendBestEffortClose(
          callId: prevCallId,
          streamId: prevStreamId,
          deviceId: prevDevId,
          epoch: prevEpoch,
        ),
      );
    }

    await _serializedEngine(() async {
      if (_engineOpened && (_engineOwnerGen == null || _engineOwnerGen! < gen)) {
        try {
          await _closeEngineSession();
        } on Object {
          // Best-effort close of previous native session.
        } finally {
          _engineOpened = false;
          _engineOwnerGen = null;
        }
      }
    });
    if (!_isCurrent(gen)) {
      return (ok: false, message: '已取消语音连接');
    }

    state = state.copyWith(statusText: '正在申请麦克风权限…');
    final bool granted;
    try {
      granted = await _engine.ensureMicPermission();
    } on Object catch (e) {
      if (_isCurrent(gen)) {
        state = VoWifiAudioState(
          statusText: '麦克风权限请求失败',
          error: '申请麦克风权限失败：$e',
        );
      }
      return (ok: false, message: '申请麦克风权限失败：$e');
    }
    if (!_isCurrent(gen)) {
      return (ok: false, message: '已取消语音连接');
    }
    if (!granted) {
      state = const VoWifiAudioState(
        statusText: '未授予麦克风权限',
        error: '请在系统设置中允许麦克风权限后再开启语音通话',
      );
      return (ok: false, message: '未授予麦克风权限');
    }

    bool readyNow = false;
    try {
      readyNow = isCallStillAudioReady();
    } on Object {
      readyNow = false;
    }
    if (!readyNow) {
      state = const VoWifiAudioState(
        statusText: '通话已结束或进入录音状态',
        error: '授权期间通话状态已变化，未开启语音',
      );
      return (ok: false, message: '通话状态已变化，未开启语音');
    }

    state = state.copyWith(statusText: '正在协商语音采样率…');
    ApiResponseEnvelope? openEnv;
    try {
      openEnv = await ref.read(connectionProvider.notifier).executeRealtimeRpc(
            rpcMethod: 'vowifi.audio',
            params: {
              'action': 'open',
              'call_id': callId,
              'stream_id': streamId,
            },
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: const Duration(milliseconds: 2200),
            preDispatchGuard: () =>
                (!_isCurrent(gen) || !isCallStillAudioReady())
                    ? '通话状态已变化，取消语音连接'
                    : null,
          );
    } on Object catch (e) {
      if (_isCurrent(gen)) {
        state = VoWifiAudioState(statusText: '语音连接失败', error: '语音协商异常：$e');
      }
      return (ok: false, message: '语音协商异常：$e');
    }

    if (!_isCurrent(gen)) {
      if (openEnv != null && openEnv.ok) {
        _fireAndForget(
          _sendBestEffortClose(
            callId: callId,
            streamId: streamId,
            deviceId: expectedDeviceId,
            epoch: expectedEpoch,
          ),
        );
      }
      return (ok: false, message: '已取消语音连接');
    }

    if (openEnv == null || !openEnv.ok) {
      final err = openEnv?.errorMessage ?? '无法打开服务端语音桥接（可能已被占用或通话已结束）';
      state = VoWifiAudioState(statusText: '语音连接失败', error: err);
      return (ok: false, message: err);
    }

    final rate = _parseExactRate(openEnv.data['rate']);
    if (rate == null) {
      _fireAndForget(
        _sendBestEffortClose(
          callId: callId,
          streamId: streamId,
          deviceId: expectedDeviceId,
          epoch: expectedEpoch,
        ),
      );
      const err = '服务端返回了不支持的音频采样率';
      state = const VoWifiAudioState(statusText: '语音连接失败', error: err);
      return (ok: false, message: err);
    }

    bool readyAfterOpen = false;
    try {
      readyAfterOpen = isCallStillAudioReady();
    } on Object {
      readyAfterOpen = false;
    }
    if (!readyAfterOpen) {
      _fireAndForget(
        _sendBestEffortClose(
          callId: callId,
          streamId: streamId,
          deviceId: expectedDeviceId,
          epoch: expectedEpoch,
        ),
      );
      const err = '协商期间通话状态已变化，未开启语音';
      state = const VoWifiAudioState(statusText: '通话已结束或进入录音状态', error: err);
      return (ok: false, message: err);
    }

    _remoteOpened = true;
    _boundRate = rate;
    _engine.setRouteChangeListener((route, {required paused}) {
      _onNativeRouteChanged(gen, route, paused: paused);
    });

    try {
      final appliedRoute = await _serializedEngine<AudioRoute?>(() async {
        if (!_isCurrent(gen)) return null;
        await _engine.openSession(rate);
        _engineOpened = true;
        _engineOwnerGen = gen;
        if (!_isCurrent(gen)) {
          await _closeEngineSession();
          _engineOpened = false;
          _engineOwnerGen = null;
          return null;
        }
        final route = await _engine.setRoute(AudioRoute.earpiece);
        if (!_isCurrent(gen)) {
          await _closeEngineSession();
          _engineOpened = false;
          _engineOwnerGen = null;
          return null;
        }
        if (route != AudioRoute.earpiece) {
          await _closeEngineSession();
          _engineOpened = false;
          _engineOwnerGen = null;
          throw StateError('无法确认听筒输出（当前路由：${route.name}）');
        }
        return route;
      });
      if (!_isCurrent(gen) || appliedRoute == null) {
        _fireAndForget(
          _sendBestEffortClose(
            callId: callId,
            streamId: streamId,
            deviceId: expectedDeviceId,
            epoch: expectedEpoch,
          ),
        );
        return (ok: false, message: '已取消语音连接');
      }
      _lastConfirmedRoute = appliedRoute;
      _routePaused = false;
      _routeEpoch++;
      state = VoWifiAudioState(
        phase: VoWifiAudioPhase.connected,
        callId: callId,
        streamId: streamId,
        rate: rate,
        muted: _mutedFlag,
        route: appliedRoute,
        routeEpoch: _routeEpoch,
        stats: VoWifiAudioStats(rate: rate),
        statusText: '语音已连接（$rate Hz）',
      );
      _scheduleNextExchange(gen, Duration.zero);
      return (ok: true, message: '手机语音已连接（$rate Hz）');
    } on Object catch (e) {
      await _serializedEngine(() async {
        if (_engineOpened && _engineOwnerGen == gen) {
          try {
            await _closeEngineSession();
          } on Object {
            // Best-effort cleanup.
          } finally {
            _engineOpened = false;
            _engineOwnerGen = null;
          }
        }
      });
      if (_isCurrent(gen)) {
        _remoteOpened = false;
        _engine.setRouteChangeListener(null);
      }
      _fireAndForget(
        _sendBestEffortClose(
          callId: callId,
          streamId: streamId,
          deviceId: expectedDeviceId,
          epoch: expectedEpoch,
        ),
      );
      final err = '本地音频通道启动失败：$e';
      if (_isCurrent(gen)) {
        state = VoWifiAudioState(statusText: '语音连接失败', error: err);
      }
      return (ok: false, message: err);
    }
  }

  @override
  /// Disconnects phone microphone/speaker bridge ONLY. NEVER hangs up the carrier call.
  Future<void> disconnect({
    bool sendRemoteClose = true,
    String? reason,
  }) async {
    if (_disposed) return;
    final prevOpened = _remoteOpened;
    final prevCallId = _boundCallId;
    final prevStreamId = _boundStreamId;
    final prevDevId = _boundDeviceId;
    final prevEpoch = _boundEpoch;

    final myCloseGen = ++_audioGen;
    _muteVersion++;
    _routeOpSeq++;
    _mutedFlag = true;
    _routePaused = false;
    _routeEpoch++;
    _exchangeTimer?.cancel();
    _exchangeTimer = null;
    _remoteOpened = false;
    _boundCallId = '';
    _boundStreamId = '';
    _boundRate = 0;
    _failures = 0;
    _callReadyGuard = null;
    _engine.setRouteChangeListener(null);
    _notifyBilingualAudioStopped();

    await _serializedEngine(() async {
      if (_engineOpened &&
          (_engineOwnerGen == null || _engineOwnerGen! < myCloseGen)) {
        try {
          await _closeEngineSession();
        } on Object {
          // Best-effort teardown.
        } finally {
          _engineOpened = false;
          _engineOwnerGen = null;
        }
      }
    });

    if (_isCurrent(myCloseGen)) {
      state = VoWifiAudioState(
        statusText: reason ?? '已断开手机语音（通话保持）',
        error: reason,
      );
    }

    if (sendRemoteClose &&
        prevOpened &&
        prevCallId.isNotEmpty &&
        prevStreamId.isNotEmpty) {
      await _sendBestEffortClose(
        callId: prevCallId,
        streamId: prevStreamId,
        deviceId: prevDevId,
        epoch: prevEpoch,
      );
    }
  }

  Future<void> _sendBestEffortClose({
    required String callId,
    required String streamId,
    required String deviceId,
    required int epoch,
  }) async {
    if (_disposed) return;
    try {
      final conn = ref.read(connectionProvider);
      if (!conn.isAuthenticated ||
          conn.activeDeviceId != deviceId ||
          conn.sessionEpoch != epoch) {
        return;
      }
      await ref.read(connectionProvider.notifier).executeRealtimeRpc(
            rpcMethod: 'vowifi.audio',
            params: {
              'action': 'close',
              'call_id': callId,
              'stream_id': streamId,
            },
            expectedDeviceId: deviceId,
            expectedEpoch: epoch,
            receiveTimeout: const Duration(milliseconds: 2000),
          );
    } on Object {
      // Server idle timeout (3s) reclaims closed streams safely; disposed ref is ignored.
    }
  }
}
