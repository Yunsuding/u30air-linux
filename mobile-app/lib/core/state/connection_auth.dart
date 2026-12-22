part of 'connection_controller.dart';

mixin _ConnectionAuthMixin on _ConnectionControllerBase {
  @override
  Future<void> _validateStoredSession(
    ({String deviceId, int epoch}) snap,
    String token,
  ) async {
    final dev = state.activeDevice;
    final ep = state.activeEndpoint;
    if (dev == null || ep == null || !ep.canSendCredentials) {
      if (_epochGuard.isCurrent(snap)) {
        state = state.copyWith(
          sessionVerification: SessionVerificationStatus.unverifiedOffline,
          sessionVerificationError: '当前接入地址尚未确认传输安全，暂未在线验证会话',
        );
      }
      return;
    }
    state = state.copyWith(
      sessionVerification: SessionVerificationStatus.verifying,
      clearSessionVerificationError: true,
    );
    final check = await _verifyIdentityForCredentialEgress(dev, ep, snap);
    if (!_epochGuard.isCurrent(snap)) {
      return;
    }
    if (!check.ok) {
      state = state.copyWith(
        sessionVerification: SessionVerificationStatus.unverifiedOffline,
        sessionVerificationError: check.error ?? '设备身份校验未通过，暂未在线验证会话',
      );
      return;
    }
    try {
      final env = await _api.authStatus(ep, bearerToken: token);
      if (!_epochGuard.isCurrent(snap)) {
        return;
      }
      if (env.errorKind == ApiErrorKind.unauthorized ||
          (env.ok && env.data['authenticated'] == false)) {
        await _handleUnauthorized(snap, usedToken: token);
      } else if (env.ok && env.data['authenticated'] == true) {
        state = state.copyWith(
          sessionVerification: SessionVerificationStatus.verified,
          clearSessionVerificationError: true,
        );
      } else {
        state = state.copyWith(
          sessionVerification: SessionVerificationStatus.unverifiedOffline,
          sessionVerificationError:
              env.errorMessage ?? '会话在线验证失败（HTTP ${env.httpStatus}）',
        );
      }
    } catch (_) {
      if (!_epochGuard.isCurrent(snap)) {
        return;
      }
      // Keep local token on transient offline startup; surface explicit retry state.
      state = state.copyWith(
        sessionVerification: SessionVerificationStatus.unverifiedOffline,
        sessionVerificationError: '当前离线或网络波动，尚未在线验证会话（保留本地凭据）',
      );
    }
  }

  /// Manually retries online probe and session verification for the active device.
  Future<bool> retrySessionVerification() async {
    final token = state.bearerToken;
    if (!state.isAuthenticated ||
        token == null ||
        token.isEmpty ||
        state.sessionVerification == SessionVerificationStatus.verifying) {
      return false;
    }
    final snap = _epochGuard.snapshot();
    state = state.copyWith(
      sessionVerification: SessionVerificationStatus.verifying,
      clearSessionVerificationError: true,
    );
    await probeActiveDevice();
    if (!_epochGuard.isCurrent(snap)) {
      return false;
    }
    await _validateStoredSession(snap, token);
    if (!_epochGuard.isCurrent(snap)) {
      return false;
    }
    return state.sessionVerification == SessionVerificationStatus.verified;
  }

  Future<bool> login({
    required String username,
    required String password,
    bool remember = true,
  }) async {
    final dev = state.activeDevice;
    final ep = state.activeEndpoint;
    if (dev == null || ep == null) {
      state = state.copyWith(lastError: '请先添加设备接入地址');
      return false;
    }
    if (state.endpointSelectionRequired) {
      state = state.copyWith(lastError: '请先显式选择一个可用接入地址');
      return false;
    }
    if (!ep.canSendCredentials) {
      state = state.copyWith(
        lastError: '当前接入地址尚未通过 HTTPS 验证或局域网明文确认，已阻止发送凭据',
      );
      return false;
    }
    if (state.deviceIdMismatchWarning != null) {
      state = state.copyWith(lastError: '存在未解决的设备 ID 冲突，已阻止登录');
      return false;
    }
    if (state.authStatus == AuthStatus.authenticating) {
      return false;
    }

    final snap = _epochGuard.snapshot();
    final epVer = _endpointVersion(ep.id);
    state = state.copyWith(
      authStatus: AuthStatus.authenticating,
      clearLastError: true,
    );

    final ping = await _api.pingEndpoint(ep);
    if (!_epochGuard.isCurrent(snap)) {
      return false;
    }
    if (!ping.ok) {
      _verifiedIdentities.remove(ep.id);
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        lastError: '无法连接目标设备：${ping.error ?? '探测失败'}',
      );
      return false;
    }
    final gotId = ping.deviceId?.trim() ?? '';
    final expected = dev.expectedDeviceId?.trim() ?? '';
    if (expected.isNotEmpty && gotId.isEmpty) {
      _verifiedIdentities.remove(ep.id);
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        lastError: '目标未返回 device_id，无法确认设备身份，已阻止发送密码',
      );
      return false;
    }
    _recordVerifiedIdentity(dev, ep, epVer, ping);
    // Re-check both binding and cross-endpoint conflict using the freshly recorded identity.
    final freshMismatch = _detectMismatch(dev);
    if (freshMismatch != null) {
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        deviceIdMismatchWarning: freshMismatch.warning,
        mismatchedNewDeviceId: freshMismatch.newDeviceId,
        lastError: '设备身份校验未通过，已阻止发送密码',
      );
      return false;
    }

    ApiResponseEnvelope env;
    try {
      env = await _api.login(ep, username, password, remember: remember);
    } catch (e) {
      if (!_epochGuard.isCurrent(snap)) {
        return false;
      }
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        lastError: '登录请求异常：${formatNetworkError(e)}',
      );
      return false;
    }
    if (!_epochGuard.isCurrent(snap)) {
      return false;
    }
    if (!env.ok) {
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        lastError: env.errorMessage ?? '登录失败',
      );
      return false;
    }
    final rawToken = env.data['token'];
    if (rawToken is! String || rawToken.isEmpty) {
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        lastError: '登录响应异常：未返回有效会话 Token',
      );
      return false;
    }
    final token = rawToken;
    try {
      final committed = await _serializedStorage<int?>(() async {
        if (!_epochGuard.isCurrent(snap)) {
          return null;
        }
        await _vault.writeToken(dev.id, token);
        var didCommit = false;
        try {
          if (!_epochGuard.isCurrent(snap)) {
            return null;
          }
          final latest = state.devices.where((d) => d.id == dev.id).firstOrNull;
          if (latest == null) {
            return null;
          }
          final bindId = expected.isEmpty &&
                  gotId.isNotEmpty &&
                  (ep.allowsAutoCredentialFailover || latest.endpoints.length == 1)
              ? gotId
              : latest.expectedDeviceId;
          final bumped = latest.copyWith(
            username: username.trim().isNotEmpty ? username.trim() : latest.username,
            expectedDeviceId: bindId,
            sessionEpoch: latest.sessionEpoch + 1,
          );
          final updated =
              state.devices.map((d) => d.id == bumped.id ? bumped : d).toList();
          await _writeDevicesUnlocked(updated, activeDeviceId: bumped.id);
          // Re-check snap AFTER the final metadata write before publishing auth state.
          if (!_epochGuard.isCurrent(snap)) {
            return null;
          }
          final nextGen = _bumpSessionGen(latest.id);
          final nextProbes = Map<String, PingResult>.from(state.probeResults)
            ..[ep.id] = ping;
          state = state.copyWith(
            devices: List<DeviceProfile>.unmodifiable(updated),
            authStatus: AuthStatus.authenticated,
            bearerToken: token,
            probeResults: Map<String, PingResult>.unmodifiable(nextProbes),
            clearMismatchWarning: true,
            clearLastError: true,
            sessionEpoch: nextGen,
            sessionVerification: SessionVerificationStatus.verified,
            clearSessionVerificationError: true,
          );
          didCommit = true;
          return nextGen;
        } finally {
          if (!didCommit) {
            try {
              if (await _vault.readToken(dev.id) == token) {
                await _vault.deleteToken(dev.id);
              }
            } catch (_) {
              // Best-effort rollback without masking original error.
            }
          }
        }
      });
      return committed != null;
    } catch (_) {
      if (!_epochGuard.isCurrent(snap)) {
        return false;
      }
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        lastError: '本地安全存储写入失败，请重试或检查应用存储权限',
      );
      return false;
    }
  }

  Future<void> logout() async {
    final dev = state.activeDevice;
    final ep = state.activeEndpoint;
    final token = state.bearerToken;
    if (dev == null) {
      return;
    }
    final expected = dev.expectedDeviceId?.trim() ?? '';
    final prevSelRequired = state.endpointSelectionRequired;
    final prevMismatch = state.deviceIdMismatchWarning;
    final prevIsEpMismatched = ep != null && _isEndpointDeviceMismatched(ep);
    final verified = ep != null ? _verifiedIdentities[ep.id] : null;
    final identityOk = expected.isEmpty ||
        (verified != null &&
            ep != null &&
            verified.deviceId == dev.id &&
            verified.origin == _originKey(ep) &&
            verified.endpointVersion == _endpointVersion(ep.id) &&
            verified.reportedDeviceId == expected);

    // Synchronously bump session generation and clear UI auth state before any await.
    final gen = _bumpSessionGen(dev.id);
    state = state.copyWith(
      authStatus: AuthStatus.unauthenticated,
      clearBearerToken: true,
      clearLastError: true,
      sessionEpoch: gen,
      sessionVerification: SessionVerificationStatus.unknown,
      clearSessionVerificationError: true,
    );

    // Queue local token deletion IMMEDIATELY so a newer login cannot be wiped later.
    final localDelete = _serializedStorage(() async {
      await _vault.deleteToken(dev.id);
      if (!_epochGuard.isCurrent((deviceId: dev.id, epoch: gen))) {
        return;
      }
      final updated = state.devices
          .map((d) => d.id == dev.id ? d.bumpSessionEpoch() : d)
          .toList();
      // Update state BEFORE awaiting write so concurrent selectEndpoint is never overwritten.
      state = state.copyWith(devices: List<DeviceProfile>.unmodifiable(updated));
      await _writeDevicesUnlocked(updated, activeDeviceId: state.activeDeviceId);
    });

    if (ep != null &&
        token != null &&
        token.isNotEmpty &&
        ep.canSendCredentials &&
        !prevSelRequired &&
        prevMismatch == null &&
        !prevIsEpMismatched &&
        identityOk) {
      try {
        await _api.logout(ep, token);
      } catch (_) {
        // Always proceed with local credential removal.
      }
    }
    await localDelete;
  }

  @override
  Future<String?> _revokeSessionFailSafe({
    required String deviceId,
    required ({String deviceId, int epoch}) snap,
    String? targetToken,
    int? expectedCredVer,
    required String reason,
    String? secondaryRollbackToken,
  }) async {
    ({String deviceId, int epoch})? revokedSnap;
    final tokenMatches = targetToken == null || state.bearerToken == targetToken;
    final credMatches =
        expectedCredVer == null || _credentialVersion == expectedCredVer;
    if (_epochGuard.isCurrent(snap) && credMatches && tokenMatches) {
      final nextGen = _bumpSessionGen(deviceId);
      revokedSnap = (deviceId: deviceId, epoch: nextGen);
      state = state.copyWith(
        authStatus: AuthStatus.unauthenticated,
        clearBearerToken: true,
        lastError: reason,
        sessionEpoch: nextGen,
        sessionVerification: SessionVerificationStatus.unknown,
        clearSessionVerificationError: true,
      );
    }
    String? cleanupError;
    try {
      await _serializedStorage(() async {
        try {
          final stored = await _vault.readToken(deviceId);
          final shouldDelete =
              (targetToken != null && stored == targetToken) ||
                  (secondaryRollbackToken != null &&
                      stored == secondaryRollbackToken) ||
                  (targetToken == null &&
                      revokedSnap != null &&
                      _epochGuard.isCurrent(revokedSnap));
          if (shouldDelete) {
            await _vault.deleteToken(deviceId);
          }
        } on Object {
          if (revokedSnap != null && _epochGuard.isCurrent(revokedSnap)) {
            await _vault.deleteToken(deviceId);
          } else {
            rethrow;
          }
        }
        final idx = state.devices.indexWhere((d) => d.id == deviceId);
        if (idx >= 0) {
          final bumped = state.devices[idx].bumpSessionEpoch();
          final updated =
              state.devices.map((d) => d.id == bumped.id ? bumped : d).toList();
          await _writeDevicesUnlocked(
            updated,
            activeDeviceId: state.activeDeviceId,
          );
          state = state.copyWith(
            devices: List<DeviceProfile>.unmodifiable(updated),
          );
        }
      });
    } on Object catch (e) {
      cleanupError = '本地凭据清理失败（$e），请手动退出并清除应用数据后重新登录';
      if (revokedSnap != null && _epochGuard.isCurrent(revokedSnap)) {
        state = state.copyWith(lastError: '$reason（$cleanupError）');
      }
    }
    return cleanupError;
  }

  @override
  Future<void> _handleUnauthorized(
    ({String deviceId, int epoch}) snap, {
    String? usedToken,
  }) async {
    final pending = _pendingPasswordChanges[snap.deviceId];
    if (pending != null &&
        usedToken != null &&
        pending.oldToken == usedToken &&
        pending.epoch == snap.epoch &&
        pending.credVer == _credentialVersion) {
      // Record deferred 401 so non-rotating password-change exits still revoke this session.
      pending.deferredUnauthorized = true;
      return;
    }
    await _revokeSessionFailSafe(
      deviceId: snap.deviceId,
      snap: snap,
      targetToken: usedToken,
      reason: '会话已失效，请重新登录',
    );
  }
}
