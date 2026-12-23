part of 'connection_controller.dart';

mixin _ConnectionReadsMixin on _ConnectionControllerBase {
  /// Executes a read-only GET or RPC call. Rejects write RPCs upfront so they
  /// can never bypass [PendingWriteStore]. Freezes request maps before checks.
  Future<ApiResponseEnvelope?> executeSafeRead({
    String? getPath,
    String? rpcMethod,
    Map<String, dynamic>? params,
    Map<String, dynamic>? query,
    String? expectedDeviceId,
    int? expectedEpoch,
    Duration? receiveTimeout,
  }) async {
    if ((getPath != null) == (rpcMethod != null)) {
      throw ArgumentError('executeSafeRead 必须且只能提供 getPath 或 rpcMethod 之一');
    }
    final frozenParams = params == null ? null : _freezeMap(params);
    final frozenQuery = query == null ? null : _freezeMap(query);
    final targetKey = getPath ?? rpcMethod!;
    if (!isSafeAutoRetry(targetKey, frozenParams)) {
      throw ArgumentError('非只读操作禁止通过 executeSafeRead 执行: $targetKey');
    }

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
    final primaryEpVer = _endpointVersion(activeEp.id);
    final primaryOrigin = _originKey(activeEp);
    ServerEndpoint? resolveLiveReadTarget(
      String targetId,
      int epVer,
      String origin, {
      bool requireAutoFailover = false,
    }) {
      if (_disposed ||
          !_epochGuard.isCurrent(snap) ||
          _credentialVersion != credVer ||
          state.bearerToken != token ||
          state.endpointSelectionRequired ||
          state.deviceIdMismatchWarning != null) {
        return null;
      }
      final liveDev = state.activeDevice;
      final livePrimary = state.activeEndpoint;
      if (liveDev == null ||
          liveDev.id != dev.id ||
          livePrimary == null ||
          livePrimary.id != activeEp.id ||
          _originKey(livePrimary) != primaryOrigin ||
          _endpointVersion(livePrimary.id) != primaryEpVer) {
        return null;
      }
      final liveTarget =
          liveDev.endpoints.where((e) => e.id == targetId).firstOrNull;
      if (liveTarget == null ||
          !liveTarget.canSendCredentials ||
          (requireAutoFailover && !liveTarget.allowsAutoCredentialFailover) ||
          _originKey(liveTarget) != origin ||
          _endpointVersion(liveTarget.id) != epVer ||
          _isEndpointDeviceMismatched(liveTarget)) {
        return null;
      }
      return liveTarget;
    }

    final epochCancel = _activeEpochCancelToken();
    Future<ApiResponseEnvelope> runOnce(ServerEndpoint ep) {
      if (getPath != null) {
        return _api.getDirect(
          ep,
          getPath,
          bearerToken: token,
          query: frozenQuery,
          receiveTimeout: receiveTimeout,
          cancelToken: epochCancel,
        );
      }
      return _api.callRpc(
        ep,
        rpcMethod!,
        frozenParams ?? const {},
        bearerToken: token,
        receiveTimeout: receiveTimeout,
        cancelToken: epochCancel,
      );
    }

    Future<ApiResponseEnvelope?> tryFallback(String primaryErr) async {
      final picked = await _pickTrustedFallback(dev, activeEp, snap);
      if (resolveLiveReadTarget(activeEp.id, primaryEpVer, primaryOrigin) ==
          null) {
        return null;
      }
      if (picked == null) {
        return ApiResponseEnvelope(
          httpStatus: 0,
          ok: false,
          data: const {},
          errorKind: ApiErrorKind.transportRejected,
          errorMessage: '网络连接失败，无可用受信任备选地址（$primaryErr）',
        );
      }
      final liveFallback = resolveLiveReadTarget(
        picked.ep.id,
        picked.version,
        picked.origin,
        requireAutoFailover: true,
      );
      if (liveFallback == null) {
        return null;
      }
      try {
        final env = await runOnce(liveFallback);
        if (resolveLiveReadTarget(
              picked.ep.id,
              picked.version,
              picked.origin,
              requireAutoFailover: true,
            ) ==
            null) {
          return null;
        }
        if (env.errorKind == ApiErrorKind.unauthorized) {
          await _handleUnauthorized(snap, usedToken: token);
        } else if (env.ok) {
          bool committed;
          try {
            committed = await _serializedStorage<bool>(() async {
              if (resolveLiveReadTarget(
                    picked.ep.id,
                    picked.version,
                    picked.origin,
                    requireAutoFailover: true,
                  ) ==
                  null) {
                return false;
              }
              final prevDevices = state.devices;
              final prevActiveDeviceId = state.activeDeviceId;
              final updated = prevDevices
                  .map((d) => d.id == dev.id
                      ? d.copyWith(
                          activeEndpointId: picked.ep.id,
                          endpointSelectionRequired: false,
                        )
                      : d)
                  .toList();
              await _writeDevicesUnlocked(updated, activeDeviceId: dev.id);
              if (resolveLiveReadTarget(
                    picked.ep.id,
                    picked.version,
                    picked.origin,
                    requireAutoFailover: true,
                  ) ==
                  null) {
                if (!_disposed && identical(state.devices, prevDevices)) {
                  try {
                    await _writeDevicesUnlocked(
                      prevDevices,
                      activeDeviceId: prevActiveDeviceId,
                    );
                  } on Object {
                    // Best-effort disk rollback; leave in-memory state untouched.
                  }
                }
                return false;
              }
              state = state.copyWith(
                devices: List<DeviceProfile>.unmodifiable(updated),
                endpointSelectionRequired: false,
                sessionVerification: SessionVerificationStatus.verified,
                clearSessionVerificationError: true,
              );
              return true;
            });
          } on Object {
            return null;
          }
          if (!committed || _disposed) {
            return null;
          }
          final liveNow = state.activeEndpoint;
          if (!_epochGuard.isCurrent(snap) ||
              _credentialVersion != credVer ||
              state.bearerToken != token ||
              state.endpointSelectionRequired ||
              state.deviceIdMismatchWarning != null ||
              liveNow == null ||
              liveNow.id != picked.ep.id ||
              !liveNow.canSendCredentials ||
              _originKey(liveNow) != picked.origin ||
              _endpointVersion(liveNow.id) != picked.version ||
              _isEndpointDeviceMismatched(liveNow)) {
            return null;
          }
        }
        return env;
      } on DioException catch (e2) {
        if (e2.type == DioExceptionType.cancel) {
          return null;
        }
        if (resolveLiveReadTarget(
              picked.ep.id,
              picked.version,
              picked.origin,
              requireAutoFailover: true,
            ) ==
            null) {
          return null;
        }
        return ApiResponseEnvelope(
          httpStatus: 0,
          ok: false,
          data: const {},
          errorKind: ApiErrorKind.transportRejected,
          errorMessage: '主备地址均连接失败：${e2.message ?? e2.type.name}',
        );
      } on FormatException catch (e2) {
        if (resolveLiveReadTarget(
              picked.ep.id,
              picked.version,
              picked.origin,
              requireAutoFailover: true,
            ) ==
            null) {
          return null;
        }
        return ApiResponseEnvelope(
          httpStatus: 0,
          ok: false,
          data: const {},
          errorKind: ApiErrorKind.transportRejected,
          errorMessage: e2.message,
        );
      }
    }

    final check = await _verifyIdentityForCredentialEgress(dev, activeEp, snap);
    final livePrimary =
        resolveLiveReadTarget(activeEp.id, primaryEpVer, primaryOrigin);
    if (livePrimary == null) {
      return null;
    }
    if (!check.ok) {
      if (check.unreachable) {
        return tryFallback('主地址不可达');
      }
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: check.error ?? '设备身份校验失败',
      );
    }

    try {
      final env = await runOnce(livePrimary);
      if (resolveLiveReadTarget(activeEp.id, primaryEpVer, primaryOrigin) ==
          null) {
        return null;
      }
      if (env.errorKind == ApiErrorKind.unauthorized) {
        await _handleUnauthorized(snap, usedToken: token);
      } else if (env.ok &&
          state.sessionVerification ==
              SessionVerificationStatus.unverifiedOffline) {
        state = state.copyWith(
          sessionVerification: SessionVerificationStatus.verified,
          clearSessionVerificationError: true,
        );
      }
      return env;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        return null;
      }
      if (resolveLiveReadTarget(activeEp.id, primaryEpVer, primaryOrigin) ==
          null) {
        return null;
      }
      return tryFallback(e.type.name);
    } on FormatException catch (e) {
      if (resolveLiveReadTarget(activeEp.id, primaryEpVer, primaryOrigin) ==
          null) {
        return null;
      }
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: e.message,
      );
    } on ArgumentError catch (e) {
      if (resolveLiveReadTarget(activeEp.id, primaryEpVer, primaryOrigin) ==
          null) {
        return null;
      }
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: e.message.toString(),
      );
    }
  }

  Future<({ServerEndpoint ep, String origin, int version})?> _pickTrustedFallback(
    DeviceProfile dev,
    ServerEndpoint activeEp,
    ({String deviceId, int epoch}) snap,
  ) async {
    final expected = dev.expectedDeviceId?.trim() ?? '';
    // Automatic credentialed failover requires a bound device identity.
    if (expected.isEmpty || state.deviceIdMismatchWarning != null) {
      return null;
    }
    final candidates = dev.endpoints
        .where((ep) =>
            ep.id != activeEp.id &&
            ep.allowsAutoCredentialFailover &&
            !_isEndpointDeviceMismatched(ep))
        .map((ep) => (ep: ep, origin: _originKey(ep), version: _endpointVersion(ep.id)))
        .toList();
    if (candidates.isEmpty) {
      return null;
    }

    final probeList = await Future.wait(
      candidates.map((item) async {
        final ping = await _api.pingEndpoint(item.ep);
        return (
          ep: item.ep,
          origin: item.origin,
          version: item.version,
          ping: ping,
        );
      }),
    );
    if (!_epochGuard.isCurrent(snap)) {
      return null;
    }
    final liveDev = state.activeDevice;
    if (liveDev == null || liveDev.id != dev.id || state.deviceIdMismatchWarning != null) {
      return null;
    }

    final ranked = <({
      ServerEndpoint ep,
      String origin,
      int version,
      int latencyMs,
    })>[];
    for (final item in probeList) {
      final liveEp = liveDev.endpoints.where((e) => e.id == item.ep.id).firstOrNull;
      if (liveEp == null ||
          !liveEp.allowsAutoCredentialFailover ||
          _originKey(liveEp) != item.origin ||
          _endpointVersion(liveEp.id) != item.version) {
        continue;
      }
      _recordVerifiedIdentity(liveDev, liveEp, item.version, item.ping);
      if (!item.ping.ok) {
        continue;
      }
      final gotId = item.ping.deviceId?.trim() ?? '';
      if (gotId != expected || _isEndpointDeviceMismatched(liveEp)) {
        continue;
      }
      ranked.add((
        ep: liveEp,
        origin: item.origin,
        version: item.version,
        latencyMs: item.ping.latencyMs,
      ));
    }
    if (ranked.isEmpty) {
      return null;
    }
    ranked.sort((a, b) => a.latencyMs.compareTo(b.latencyMs));
    final best = ranked.first;
    return (ep: best.ep, origin: best.origin, version: best.version);
  }
}
