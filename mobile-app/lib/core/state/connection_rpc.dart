part of 'connection_controller.dart';

mixin _ConnectionRpcMixin on _ConnectionControllerBase {
  /// Executes an allow-listed read-only diagnostic RPC (e.g. delay or exit-IP probe)
  /// ONCE on the active endpoint with full identity/epoch guards, without auto-failover
  /// and without creating a PendingWriteRecord.
  Future<ApiResponseEnvelope?> executeSingleShotRead({
    required String rpcMethod,
    Map<String, dynamic>? params,
    String? expectedDeviceId,
    int? expectedEpoch,
    Duration? receiveTimeout,
  }) async {
    if (!_singleShotReadMethods.contains(rpcMethod)) {
      throw ArgumentError('不允许通过 executeSingleShotRead 执行: $rpcMethod');
    }
    final frozenParams = params == null ? const <String, dynamic>{} : _freezeMap(params);
    final dev = state.activeDevice;
    final activeEp = state.activeEndpoint;
    final token = state.bearerToken;
    if (dev == null || activeEp == null || token == null || token.isEmpty) {
      return const ApiResponseEnvelope(
        httpStatus: 401,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.unauthorized,
        errorMessage: '未登录',
        preDispatchRejected: true,
      );
    }
    if (expectedDeviceId != null && expectedDeviceId != dev.id) {
      return const ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '设备会话已变化，未发出请求',
        preDispatchRejected: true,
      );
    }
    if (expectedEpoch != null && expectedEpoch != state.sessionEpoch) {
      return const ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '设备会话已变化，未发出请求',
        preDispatchRejected: true,
      );
    }
    if (state.endpointSelectionRequired) {
      return const ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '请先在配置中心显式选择接入地址',
      );
    }
    final snap = _epochGuard.snapshot();
    final credVer = _credentialVersion;
    final epVer = _endpointVersion(activeEp.id);
    final epOrigin = _originKey(activeEp);
    bool isTargetStillLive() {
      if (_disposed) return false;
      final cur = state.activeEndpoint;
      return _epochGuard.isCurrent(snap) &&
          _credentialVersion == credVer &&
          state.bearerToken == token &&
          !state.endpointSelectionRequired &&
          state.deviceIdMismatchWarning == null &&
          cur != null &&
          cur.id == activeEp.id &&
          _originKey(cur) == epOrigin &&
          _endpointVersion(cur.id) == epVer &&
          cur.canSendCredentials &&
          !_isEndpointDeviceMismatched(cur);
    }

    final check = await _verifyIdentityForCredentialEgress(dev, activeEp, snap);
    if (!isTargetStillLive()) {
      return null;
    }
    if (!check.ok) {
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: check.error ?? '设备身份校验失败',
      );
    }
    try {
      final env = await _api.callRpc(
        activeEp,
        rpcMethod,
        frozenParams,
        bearerToken: token,
        receiveTimeout: receiveTimeout,
        cancelToken: _activeEpochCancelToken(),
      );
      if (!isTargetStillLive()) {
        return null;
      }
      if (env.errorKind == ApiErrorKind.unauthorized) {
        await _handleUnauthorized(snap, usedToken: token);
      }
      return env;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        return null;
      }
      if (!isTargetStillLive()) {
        return null;
      }
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '诊断请求失败：${e.message ?? e.type.name}',
      );
    } on FormatException catch (e) {
      if (!isTargetStillLive()) {
        return null;
      }
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: e.message,
      );
    }
  }

  /// Dedicated low-latency channel strictly limited to `vowifi.audio`.
  /// Zero auto-retry, zero failover, zero `PendingWriteStore` writes so 80ms PCM loops
  /// never stall Keystore, while preserving full auth, identity, epoch, and guard checks.
  Future<ApiResponseEnvelope?> executeRealtimeRpc({
    required String rpcMethod,
    required Map<String, dynamic> params,
    String? expectedDeviceId,
    int? expectedEpoch,
    Duration receiveTimeout = const Duration(milliseconds: 2000),
    String? Function()? preDispatchGuard,
    Map<String, dynamic> Function()? buildParamsBeforeSend,
  }) async {
    if (!_realtimeRpcMethods.contains(rpcMethod)) {
      return const ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '实时语音通道仅允许 vowifi.audio',
        preDispatchRejected: true,
      );
    }
    final frozenParams = _freezeMap(params);
    final dev = state.activeDevice;
    final ep = state.activeEndpoint;
    final token = state.bearerToken;
    if (dev == null || ep == null || token == null || token.isEmpty) {
      return const ApiResponseEnvelope(
        httpStatus: 401,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.unauthorized,
        errorMessage: '未登录',
        preDispatchRejected: true,
      );
    }
    if ((expectedDeviceId != null && expectedDeviceId != dev.id) ||
        (expectedEpoch != null && expectedEpoch != state.sessionEpoch)) {
      return const ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '设备会话已变化，未发出请求',
        preDispatchRejected: true,
      );
    }
    if (state.endpointSelectionRequired) {
      return const ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '请先在配置中心显式选择接入地址',
        preDispatchRejected: true,
      );
    }
    final snap = _epochGuard.snapshot();
    final credVer = _credentialVersion;
    final epVer = _endpointVersion(ep.id);
    final epOrigin = _originKey(ep);
    final check = await _verifyIdentityForCredentialEgress(dev, ep, snap);
    if (!_epochGuard.isCurrent(snap) ||
        _credentialVersion != credVer ||
        state.bearerToken != token) {
      return const ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: '发送前设备会话或凭据已变化，未发出请求',
        preDispatchRejected: true,
      );
    }
    if (!check.ok) {
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: check.error ?? '设备身份校验失败',
        preDispatchRejected: true,
      );
    }
    final liveEp = state.activeEndpoint;
    String? guardError;
    if (preDispatchGuard != null) {
      try {
        guardError = preDispatchGuard();
      } on Object catch (e) {
        guardError = '发送前状态检查异常：$e';
      }
    }
    if (guardError != null ||
        !_epochGuard.isCurrent(snap) ||
        _credentialVersion != credVer ||
        state.bearerToken != token ||
        state.endpointSelectionRequired ||
        liveEp == null ||
        liveEp.id != ep.id ||
        _originKey(liveEp) != epOrigin ||
        _endpointVersion(liveEp.id) != epVer ||
        !liveEp.canSendCredentials ||
        state.deviceIdMismatchWarning != null ||
        _isEndpointDeviceMismatched(liveEp)) {
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: guardError ?? '发送前检测到目标地址或通话状态变化，已中止操作',
        preDispatchRejected: true,
      );
    }
    Map<String, dynamic> sendParams;
    if (buildParamsBeforeSend != null) {
      try {
        sendParams = _freezeMap(buildParamsBeforeSend());
      } on Object catch (e) {
        return ApiResponseEnvelope(
          httpStatus: 0,
          ok: false,
          data: const {},
          errorKind: ApiErrorKind.transportRejected,
          errorMessage: '发送前构造音频参数失败：$e',
          preDispatchRejected: true,
        );
      }
    } else {
      sendParams = frozenParams;
    }
    bool isTargetStillLive() {
      if (_disposed) return false;
      final cur = state.activeEndpoint;
      return _epochGuard.isCurrent(snap) &&
          _credentialVersion == credVer &&
          state.bearerToken == token &&
          !state.endpointSelectionRequired &&
          state.deviceIdMismatchWarning == null &&
          cur != null &&
          cur.id == ep.id &&
          _originKey(cur) == epOrigin &&
          _endpointVersion(cur.id) == epVer &&
          cur.canSendCredentials &&
          !_isEndpointDeviceMismatched(cur);
    }
    try {
      final env = await _api.callRpc(
        ep,
        rpcMethod,
        sendParams,
        bearerToken: token,
        receiveTimeout: receiveTimeout,
        cancelToken: _activeEpochCancelToken(),
      );
      if (!isTargetStillLive()) {
        return null;
      }
      if (env.errorKind == ApiErrorKind.unauthorized) {
        await _handleUnauthorized(snap, usedToken: token);
      }
      return env;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        return null;
      }
      if (!isTargetStillLive()) {
        return null;
      }
      final status = e.response?.statusCode ?? 0;
      if (status == 401) {
        await _handleUnauthorized(snap, usedToken: token);
        return const ApiResponseEnvelope(
          httpStatus: 401,
          ok: false,
          data: {},
          errorKind: ApiErrorKind.unauthorized,
          errorMessage: '会话已失效，请重新登录',
        );
      }
      if (status == 403) {
        return const ApiResponseEnvelope(
          httpStatus: 403,
          ok: false,
          data: {},
          errorKind: ApiErrorKind.forbidden,
          errorMessage: '无权限或只读模式已拦截',
        );
      }
      return ApiResponseEnvelope(
        httpStatus: status,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: status > 0
            ? '实时语音 HTTP $status 异常：${e.message ?? e.type.name}'
            : '实时语音网络波动：${e.message ?? e.type.name}',
      );
    } on FormatException catch (e) {
      if (!isTargetStillLive()) {
        return null;
      }
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: e.message,
      );
    }
  }
}
