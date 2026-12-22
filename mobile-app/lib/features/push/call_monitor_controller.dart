import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/device_profile.dart';
import '../../core/platform/platform_adapters.dart';
import '../../core/state/connection_controller.dart';

final NotifierProvider<CallMonitorController, CallMonitorState>
    callMonitorProvider =
    NotifierProvider<CallMonitorController, CallMonitorState>(
  CallMonitorController.new,
);

class CallMonitorState {
  const CallMonitorState({
    this.supported = false,
    this.enabled = false,
    this.running = false,
    this.busy = false,
    this.permissionDenied = false,
    this.lockScreenPrivate = true,
    this.statusText = '未开启',
    this.error,
  });

  final bool supported;
  final bool enabled;
  final bool running;
  final bool busy;
  final bool permissionDenied;
  final bool lockScreenPrivate;
  final String statusText;
  final String? error;

  CallMonitorState copyWith({
    bool? supported,
    bool? enabled,
    bool? running,
    bool? busy,
    bool? permissionDenied,
    bool? lockScreenPrivate,
    String? statusText,
    String? error,
    bool clearError = false,
  }) {
    return CallMonitorState(
      supported: supported ?? this.supported,
      enabled: enabled ?? this.enabled,
      running: running ?? this.running,
      busy: busy ?? this.busy,
      permissionDenied: permissionDenied ?? this.permissionDenied,
      lockScreenPrivate: lockScreenPrivate ?? this.lockScreenPrivate,
      statusText: statusText ?? this.statusText,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

class CallMonitorController extends Notifier<CallMonitorState> {
  late CallMonitorBridge _bridge;
  int _generation = 0;
  bool _disposed = false;

  @override
  CallMonitorState build() {
    _disposed = false;
    _bridge = ref.read(callMonitorBridgeProvider);
    ref.listen(connectionProvider, (previous, next) {
      if (previous == null || !_bridge.isSupported) return;
      if (_invalidated(previous, next)) {
        final active = state.running || state.busy;
        unawaited(stopImmediately(
          reason: active ? '设备或登录状态已变更，来电监听已停止' : null,
        ));
      }
    });
    ref.onDispose(() {
      _disposed = true;
      _generation++;
      if (_bridge.isSupported) unawaited(_stopBridge());
    });
    return CallMonitorState(supported: _bridge.isSupported);
  }

  ServerEndpoint? _endpoint(U30ConnectionState conn) {
    final device = conn.activeDevice;
    if (device == null || device.endpointSelectionRequired) return null;
    for (final ep in device.endpoints) {
      if (ep.id == device.activeEndpointId) return ep;
    }
    return null;
  }

  bool _invalidated(U30ConnectionState old, U30ConnectionState next) {
    final before = _endpoint(old);
    final after = _endpoint(next);
    return (old.isAuthenticated && !next.isAuthenticated) ||
        next.deviceIdMismatchWarning != null ||
        old.activeDeviceId != next.activeDeviceId ||
        old.activeDevice?.id != next.activeDevice?.id ||
        old.activeDevice?.expectedDeviceId !=
            next.activeDevice?.expectedDeviceId ||
        old.sessionEpoch != next.sessionEpoch ||
        old.activeDevice?.sessionEpoch != next.activeDevice?.sessionEpoch ||
        old.bearerToken != next.bearerToken ||
        before?.id != after?.id ||
        before?.trustLevel != after?.trustLevel ||
        before?.pinnedCertSha256 != after?.pinnedCertSha256 ||
        before?.canSendCredentials != after?.canSendCredentials ||
        !mapEquals(before?.customHeaders, after?.customHeaders) ||
        (before != null &&
            after != null &&
            !ServerEndpoint.sameOrigin(before.baseUrl, after.baseUrl));
  }

  String? _blocked(U30ConnectionState conn, ServerEndpoint? ep) {
    if (!_bridge.isSupported) return '当前平台不支持后台来电监听';
    if (!conn.isAuthenticated || conn.bearerToken!.trim().isEmpty) {
      return '请先登录设备';
    }
    if (conn.deviceIdMismatchWarning != null ||
        (conn.activeDeviceId != null &&
            conn.activeDeviceId != conn.activeDevice?.id)) {
      return '设备身份不匹配，无法开启来电监听';
    }
    if (ep == null || !ep.canSendCredentials) return '请先选择可信的连接端点';
    return ConnectionController.validateEndpointInput(
      baseUrl: ep.baseUrl,
      trustLevel: ep.trustLevel,
      pinnedCertSha256: ep.pinnedCertSha256,
    );
  }

  Future<void> syncStatus() async {
    if (state.busy || !_bridge.isSupported) return;
    final generation = ++_generation;
    try {
      final status = await _bridge.getStatus();
      if (generation != _generation || state.busy) return;
      final conn = ref.read(connectionProvider);
      if (status.running &&
          (!status.supported ||
              status.permissionDenied ||
              _blocked(conn, _endpoint(conn)) != null)) {
        await stopImmediately(reason: '无法确认监听权限或设备身份');
        return;
      }
      state = state.copyWith(
        supported: status.supported,
        enabled: status.running,
        running: status.running,
        permissionDenied: status.permissionDenied,
        lockScreenPrivate: status.running
            ? status.lockScreenPrivate
            : state.lockScreenPrivate,
        statusText: status.running ? '监听中' : '未开启',
        error: status.lastError,
        clearError: status.lastError == null,
      );
    } catch (_) {
      if (generation == _generation) {
        await stopImmediately(reason: '无法获取来电监听状态');
      }
    }
  }

  Future<bool> _stopBridge() async {
    try {
      await _bridge.stop();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<({bool ok, String message})> setEnabled(bool enable) async {
    if (!enable) {
      final stopped = await _stop();
      return (ok: stopped, message: stopped ? '来电监听已关闭' : '无法确认来电监听已停止');
    }
    if (state.busy) return (ok: false, message: '正在更新来电监听');
    final conn = ref.read(connectionProvider);
    final ep = _endpoint(conn);
    final blocked = _blocked(conn, ep);
    if (blocked != null) {
      await stopImmediately(reason: blocked);
      return (ok: false, message: blocked);
    }
    if (state.running) return (ok: true, message: '来电监听已开启');

    final generation = ++_generation;
    state = state.copyWith(
      busy: true,
      permissionDenied: false,
      statusText: '正在开启',
      clearError: true,
    );
    const cancelled = (ok: false, message: '来电监听已取消');
    try {
      final granted = await _bridge.ensureNotificationPermission();
      if (generation != _generation) return cancelled;
      if (!granted) {
        const message = '未获得通知权限，请在系统设置中允许通知';
        state = state.copyWith(permissionDenied: true);
        await stopImmediately(reason: message);
        return (ok: false, message: message);
      }
      final started = await _bridge.start(CallMonitorConfig(
        baseUrl: ep!.baseUrl.trim(),
        bearerToken: conn.bearerToken!,
        trustLevel: ep.trustLevel.name,
        pinnedCertSha256: ep.pinnedCertSha256?.trim(),
        expectedDeviceId: conn.activeDevice!.expectedDeviceId,
        deviceName: conn.activeDevice!.name,
        customHeaders: ServerEndpoint.sanitizeCustomHeaders(ep.customHeaders),
        lockScreenPrivate: state.lockScreenPrivate,
      ));
      if (generation != _generation) {
        // A late native start must not revive a revoked session.
        if (_disposed || (!state.running && !state.busy)) await _stopBridge();
        return cancelled;
      }
      if (started) {
        state = state.copyWith(
          enabled: true,
          running: true,
          busy: false,
          statusText: '监听中',
        );
        return (ok: true, message: '来电监听已开启');
      }
    } catch (_) {
      if (generation != _generation) return cancelled;
    }
    const message = '无法开启来电监听，请检查通知权限和连接设置';
    await stopImmediately(reason: message);
    return (ok: false, message: message);
  }

  Future<void> setLockScreenPrivate(bool privateMode) async {
    if (state.lockScreenPrivate == privateMode) return;
    final restart = state.running;
    // Invalidate any in-flight status read before applying the user's preference.
    _generation++;
    state = state.copyWith(lockScreenPrivate: privateMode);
    if (!restart && !state.busy) return;
    if (await _stop(restarting: restart) && restart) await setEnabled(true);
  }

  Future<void> stopImmediately({String? reason}) async {
    await _stop(reason: reason);
  }

  Future<bool> _stop({String? reason, bool restarting = false}) async {
    final generation = ++_generation;
    state = state.copyWith(
      enabled: false,
      running: false,
      busy: restarting,
      statusText: '未开启',
      error: reason,
      clearError: reason == null,
    );
    final stopped = !_bridge.isSupported || await _stopBridge();
    if (generation != _generation) return false;
    if (restarting || !stopped) {
      state =
          state.copyWith(busy: false, error: stopped ? null : '无法确认来电监听已停止');
    }
    return stopped;
  }
}
