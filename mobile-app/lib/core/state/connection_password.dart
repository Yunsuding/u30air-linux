part of 'connection_controller.dart';

mixin _ConnectionPasswordMixin on _ConnectionControllerBase {
  /// Single-shot password update against `POST /api/auth/password` (`return_token: true`).
  /// NEVER auto-retries; any uncertain outcome revokes the local token and forces re-login.
  Future<({bool ok, bool reloginRequired, String message})> changePassword({
    required String oldPassword,
    required String newPassword,
    required String confirmPassword,
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final newLen = newPassword.runes.length;
    if (oldPassword.isEmpty ||
        newLen < 6 ||
        newLen > 128 ||
        newPassword.contains('\r') ||
        newPassword.contains('\n') ||
        newPassword.contains('\x00') ||
        newPassword == oldPassword) {
      return (
        ok: false,
        reloginRequired: false,
        message: '请输入当前密码和不同的 6 到 128 位新密码（不含换行符）',
      );
    }
    if (confirmPassword != newPassword) {
      return (
        ok: false,
        reloginRequired: false,
        message: '两次输入的新密码不一致',
      );
    }
    final dev = state.activeDevice;
    final ep = state.activeEndpoint;
    final token = state.bearerToken;
    if (dev == null || ep == null || token == null || token.isEmpty) {
      return (ok: false, reloginRequired: true, message: '未登录，请先登录设备');
    }
    if ((expectedDeviceId != null && expectedDeviceId != dev.id) ||
        (expectedEpoch != null && expectedEpoch != state.sessionEpoch)) {
      return (ok: false, reloginRequired: false, message: '设备会话已变化，未修改密码');
    }
    if (state.endpointSelectionRequired || !ep.canSendCredentials) {
      return (
        ok: false,
        reloginRequired: false,
        message: '请先在配置中心显式选择受信任的接入地址',
      );
    }
    if (_pendingPasswordChanges.containsKey(dev.id)) {
      return (
        ok: false,
        reloginRequired: false,
        message: '密码修改请求正在处理中，请勿重复提交',
      );
    }

    final snap = _epochGuard.snapshot();
    final credVer = _credentialVersion;
    final epVer = _endpointVersion(ep.id);
    final epOrigin = _originKey(ep);
    final pending = _PendingPasswordChange(
      deviceId: dev.id,
      epoch: snap.epoch,
      credVer: credVer,
      oldToken: token,
    );
    _pendingPasswordChanges[dev.id] = pending;

    Future<String?> forceRelogin(
      String reason, {
      String? secondaryRollbackToken,
    }) {
      return _revokeSessionFailSafe(
        deviceId: dev.id,
        snap: snap,
        targetToken: token,
        expectedCredVer: credVer,
        reason: reason,
        secondaryRollbackToken: secondaryRollbackToken,
      );
    }

    ({bool ok, bool reloginRequired, String message}) result;
    var dispatched = false;
    try {
      final check = await _verifyIdentityForCredentialEgress(dev, ep, snap);
      final liveDev = state.activeDevice;
      final liveEp = state.activeEndpoint;
      if (!_epochGuard.isCurrent(snap) ||
          _credentialVersion != credVer ||
          state.bearerToken != token ||
          liveDev == null ||
          liveDev.id != dev.id ||
          liveEp == null ||
          liveEp.id != ep.id ||
          _originKey(liveEp) != epOrigin ||
          _endpointVersion(liveEp.id) != epVer ||
          !liveEp.canSendCredentials ||
          state.endpointSelectionRequired ||
          state.deviceIdMismatchWarning != null ||
          _isEndpointDeviceMismatched(liveEp)) {
        result = (ok: false, reloginRequired: false, message: '设备会话或地址已变化，未修改密码');
      } else if (!check.ok) {
        result = (
          ok: false,
          reloginRequired: false,
          message: check.error ?? '设备身份校验失败，未修改密码',
        );
      } else {
        dispatched = true;
        final env = await _api.changePassword(
          ep,
          token,
          oldPassword: oldPassword,
          newPassword: newPassword,
          confirmPassword: confirmPassword,
        );
        final stillSameSession = _epochGuard.isCurrent(snap) &&
            _credentialVersion == credVer &&
            state.bearerToken == token;
        if (!stillSameSession) {
          final cleanupErr = await forceRelogin('改密请求已发出但会话已切换，请重新登录确认');
          result = (
            ok: false,
            reloginRequired: true,
            message: cleanupErr == null
                ? '改密请求已发出但会话已切换，已清理旧会话令牌，请重新登录确认'
                : '改密请求已发出但会话已切换；$cleanupErr',
          );
        } else if (env.httpStatus == 200 && env.ok) {
          final newToken = env.data['token'];
          if (newToken is String && newToken.isNotEmpty && newToken != token) {
            var saved = false;
            var persistFailed = false;
            String? rollbackErr;
            try {
              await _serializedStorage(() async {
                if (!_epochGuard.isCurrent(snap) ||
                    _credentialVersion != credVer ||
                    state.bearerToken != token) {
                  return;
                }
                await _vault.writeToken(dev.id, newToken);
                if (!_epochGuard.isCurrent(snap) ||
                    _credentialVersion != credVer ||
                    state.bearerToken != token) {
                  try {
                    if (await _vault.readToken(dev.id) == newToken) {
                      await _vault.deleteToken(dev.id);
                    }
                  } on Object catch (e) {
                    rollbackErr = '新令牌回滚失败（$e）';
                  }
                  return;
                }
                _credentialVersion++;
                state = state.copyWith(
                  authStatus: AuthStatus.authenticated,
                  bearerToken: newToken,
                  clearLastError: true,
                );
                saved = true;
              });
            } on Object {
              persistFailed = true;
            }
            if (saved) {
              result = (
                ok: true,
                reloginRequired: false,
                message: '密码已更新，其他设备会话已撤销',
              );
            } else {
              final cleanupErr = await forceRelogin(
                persistFailed ? '密码已更新但本地令牌持久化失败，请使用新密码重新登录' : '会话已变化，请使用新密码重新登录',
                secondaryRollbackToken: newToken,
              );
              final detail = [
                if (rollbackErr != null) rollbackErr!,
                if (cleanupErr != null) cleanupErr,
              ].join('；');
              result = (
                ok: false,
                reloginRequired: true,
                message: detail.isEmpty
                    ? '密码已更新但未能安全保存新会话令牌，请使用新密码重新登录'
                    : '密码已更新但本地令牌保存或回滚异常；$detail',
              );
            }
          } else {
            final cleanupErr = await forceRelogin(
              newToken == token
                  ? '密码已更新但服务端未轮换会话令牌，请使用新密码重新登录'
                  : '密码已更新，但未返回新会话令牌，请使用新密码重新登录',
            );
            result = (
              ok: false,
              reloginRequired: true,
              message: cleanupErr == null
                  ? (newToken == token
                      ? '密码可能已更新但服务端回显了旧令牌，请使用新密码重新登录，切勿重复提交改密'
                      : '密码可能已更新但未返回新令牌，请使用新密码重新登录，切勿重复提交改密')
                  : '密码可能已更新但未完成令牌轮换；$cleanupErr',
            );
          }
        } else if (env.httpStatus == 400 ||
            env.httpStatus == 403 ||
            env.httpStatus == 429) {
          result = (
            ok: false,
            reloginRequired: false,
            message: env.errorMessage ?? '修改密码失败',
          );
        } else {
          final cleanupErr = await forceRelogin(
            '改密结果待确认，请使用新密码（若未生效则用原密码）重新登录，切勿重复提交',
          );
          result = (
            ok: false,
            reloginRequired: true,
            message: cleanupErr == null
                ? '改密结果待确认或会话已失效，请重新登录，切勿重复提交改密'
                : '改密结果待确认或会话已失效；$cleanupErr',
          );
        }
      }
    } on Object catch (e) {
      if (!dispatched) {
        result = (
          ok: false,
          reloginRequired: false,
          message: '发送前设备身份校验异常，未修改密码：$e',
        );
      } else {
        final cleanupErr = await forceRelogin(
          '改密请求中断，结果待确认，请重新登录确认，切勿重复提交',
        );
        result = (
          ok: false,
          reloginRequired: true,
          message: cleanupErr == null
              ? '改密请求中断，结果待确认，请使用新密码（若未生效则用原密码）重新登录，切勿重复提交改密'
              : '改密请求中断，结果待确认；$cleanupErr',
        );
      }
    } finally {
      if (identical(_pendingPasswordChanges[dev.id], pending)) {
        _pendingPasswordChanges.remove(dev.id);
      }
    }

    if (pending.deferredUnauthorized &&
        _epochGuard.isCurrent(snap) &&
        _credentialVersion == credVer &&
        state.bearerToken == token) {
      final cleanupErr = await _revokeSessionFailSafe(
        deviceId: dev.id,
        snap: snap,
        targetToken: token,
        expectedCredVer: credVer,
        reason: '会话已失效，请重新登录',
      );
      return (
        ok: false,
        reloginRequired: true,
        message: cleanupErr == null
            ? '会话已失效，请重新登录'
            : '会话已失效；$cleanupErr',
      );
    }
    return result;
  }
}
