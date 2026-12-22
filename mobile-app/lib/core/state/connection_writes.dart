part of 'connection_controller.dart';

mixin _ConnectionWritesMixin on _ConnectionControllerBase {
  /// Sends a non-idempotent write ONCE to the active endpoint with persisted
  /// `PendingWriteRecord` tracking. NEVER auto-retries or auto-fails-over.
  Future<ApiResponseEnvelope?> executeTrackedWrite({
    required String rpcMethod,
    required Map<String, dynamic> params,
    required String targetScope,
    String? trackingId,
    String? expectedDeviceId,
    int? expectedEpoch,
    Duration? receiveTimeout,
    String? Function()? preDispatchGuard,
    int? simSlot,
    String? iccidMasked,
    bool keepPendingUntilReadback = false,
  }) async {
    final frozenParams = _freezeMap(params);
    return _executeTrackedDispatch(
      action: rpcMethod,
      allowCommBusyRefusal: rpcMethod == 'sms.send',
      targetScope: targetScope,
      trackingId: trackingId,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      receiveTimeout: receiveTimeout,
      preDispatchGuard: preDispatchGuard,
      simSlot: simSlot,
      iccidMasked: iccidMasked,
      keepPendingUntilReadback: keepPendingUntilReadback,
      dispatchFn: (ep, token, timeout) => _api.callRpc(
        ep,
        rpcMethod,
        frozenParams,
        bearerToken: token,
        receiveTimeout: timeout,
      ),
    );
  }

  /// Sends a non-idempotent direct `POST /api/...` write ONCE with the exact same
  /// `PendingWriteRecord`, identity, epoch, and `preDispatchGuard` pipeline as [executeTrackedWrite].
  Future<ApiResponseEnvelope?> executeTrackedDirectPost({
    required String path,
    required Map<String, dynamic> body,
    required String targetScope,
    String? trackingId,
    String? expectedDeviceId,
    int? expectedEpoch,
    Duration? receiveTimeout,
    String? Function()? preDispatchGuard,
  }) async {
    final frozenBody = _freezeMap(body);
    return _executeTrackedDispatch(
      action: path,
      allowCommBusyRefusal: false,
      targetScope: targetScope,
      trackingId: trackingId,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
      receiveTimeout: receiveTimeout,
      preDispatchGuard: preDispatchGuard,
      dispatchFn: (ep, token, timeout) => _api.postDirect(
        ep,
        path,
        frozenBody,
        bearerToken: token,
        receiveTimeout: timeout,
      ),
    );
  }

  Future<ApiResponseEnvelope?> _executeTrackedDispatch({
    required String action,
    required bool allowCommBusyRefusal,
    required String targetScope,
    required Future<ApiResponseEnvelope> Function(
      ServerEndpoint ep,
      String token,
      Duration? timeout,
    ) dispatchFn,
    String? trackingId,
    String? expectedDeviceId,
    int? expectedEpoch,
    Duration? receiveTimeout,
    String? Function()? preDispatchGuard,
    int? simSlot,
    String? iccidMasked,
    bool keepPendingUntilReadback = false,
  }) async {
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

    final cleanClientTracking = trackingId?.trim();
    PendingWriteRecord record;
    try {
      record = await _writeStore.beginWrite(
        deviceId: dev.id,
        action: action,
        targetScope: targetScope,
        trackingId:
            (cleanClientTracking != null && cleanClientTracking.isNotEmpty)
                ? cleanClientTracking
                : null,
        sessionEpoch: snap.epoch,
        endpointVersion: epVer,
        simSlot: simSlot,
        iccidMasked: iccidMasked,
      );
    } on Object catch (e) {
      if (!_epochGuard.isCurrent(snap) ||
          _credentialVersion != credVer ||
          state.bearerToken != token) {
        if (_epochGuard.isCurrent(snap)) {
          unawaited(_syncPendingWritesForEpoch(snap));
        }
        return null;
      }
      state = state.copyWith(pendingLedgerCorrupted: _writeStore.isCorrupted);
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: e is StateError
            ? e.message
            : (e is ArgumentError ? e.message.toString() : '无法持久化写入记录，已中止操作'),
        preDispatchRejected: true,
      );
    }

    // Re-check epoch, credential version, endpoint identity, mismatch banner, and optional caller guard
    // AFTER ledger persist and BEFORE sending bytes.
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
      String? cleanupWarning;
      final store = _writeStore;
      try {
        final remaining = await store.markConfirmed(record.id);
        if (!_disposed && _epochGuard.isCurrent(snap)) {
          state = state.copyWith(
            pendingWrites: remaining,
            pendingLedgerCorrupted: store.isCorrupted,
          );
        }
      } catch (_) {
        cleanupWarning = '（本地写入记录清理失败，请先核对设备状态）';
        if (!_disposed && _epochGuard.isCurrent(snap)) {
          try {
            final synced = await store.load(promoteInFlight: false);
            if (!_disposed && _epochGuard.isCurrent(snap)) {
              state = state.copyWith(
                pendingWrites: synced,
                pendingLedgerCorrupted: store.isCorrupted,
              );
            }
          } catch (_) {
            if (!_disposed && _epochGuard.isCurrent(snap)) {
              final existing = state.pendingWrites.any((r) => r.id == record.id);
              state = state.copyWith(
                pendingWrites: existing
                    ? state.pendingWrites
                    : [...state.pendingWrites, record],
                pendingLedgerCorrupted: store.isCorrupted,
              );
            }
          }
        }
      }
      final baseMsg = guardError ?? '发送前检测到目标地址或设备身份变化，已中止操作';
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: cleanupWarning == null ? baseMsg : '$baseMsg$cleanupWarning',
        preDispatchRejected: true,
      );
    }
    final store = _writeStore;
    _activeWriteIds.add(record.id);
    state = state.copyWith(
      pendingWrites: [...state.pendingWrites, record],
      pendingLedgerCorrupted: store.isCorrupted,
    );

    var ledgerSyncFailed = false;
    Future<bool> handleLedgerUpdateFailure() async {
      ledgerSyncFailed = true;
      if (_disposed || !_epochGuard.isCurrent(snap)) {
        return false;
      }
      await _syncPendingWritesForEpoch(snap);
      if (_disposed ||
          !_epochGuard.isCurrent(snap) ||
          _credentialVersion != credVer ||
          state.bearerToken != token) {
        return false;
      }
      if (!state.pendingWrites.any((r) => r.id == record.id)) {
        state = state.copyWith(
          pendingWrites: [...state.pendingWrites, record],
          pendingLedgerCorrupted: store.isCorrupted,
        );
      }
      return true;
    }

    try {
      final env = await dispatchFn(ep, token, receiveTimeout);
      final treatAsyncAcceptAsPending = keepPendingUntilReadback ||
          action == 'sim.switch' ||
          action == 'sim.flash_switch';
      final assessment = classifyWriteOutcome(
        env,
        action: action,
        expectedTrackingId: cleanClientTracking,
        treatAsyncAcceptAsPending: treatAsyncAcceptAsPending,
        isDefinitiveCheck: (e) => ConnectionController.isDefinitiveWriteResponse(
          e,
          expectedTrackingId: cleanClientTracking,
          allowCommBusyRefusal: allowCommBusyRefusal,
          treatAsyncAcceptAsPending: treatAsyncAcceptAsPending,
        ),
      );
      if (assessment.kind == WriteOutcomeKind.succeeded ||
          assessment.kind == WriteOutcomeKind.failedDefinitive) {
        try {
          final remaining = await store.markConfirmed(record.id);
          if (!_epochGuard.isCurrent(snap) ||
              _credentialVersion != credVer ||
              state.bearerToken != token) {
            if (_epochGuard.isCurrent(snap)) {
              unawaited(_syncPendingWritesForEpoch(snap));
            }
            return null;
          }
          state = state.copyWith(
            pendingWrites: remaining,
            pendingLedgerCorrupted: store.isCorrupted,
          );
        } catch (_) {
          if (!await handleLedgerUpdateFailure()) {
            return null;
          }
        }
      } else {
        // Pin client-supplied trackingId so server echo cannot detach ledger resolution.
        final nextTrackingId =
            (cleanClientTracking != null && cleanClientTracking.isNotEmpty)
                ? cleanClientTracking
                : assessment.trackingId;
        try {
          final List<PendingWriteRecord> updated;
          if (assessment.kind == WriteOutcomeKind.partial) {
            updated = await store.markPartial(
              record.id,
              trackingId: nextTrackingId,
              detailSummary: assessment.detailSummary,
              pendingFields: assessment.pendingFields,
            );
          } else if (assessment.kind == WriteOutcomeKind.acceptedPending) {
            updated = await store.markAccepted(
              record.id,
              trackingId: nextTrackingId,
              detailSummary: assessment.detailSummary,
            );
          } else {
            updated = await store.markUnknown(
              record.id,
              trackingId: nextTrackingId,
              detailSummary: assessment.detailSummary,
            );
          }
          if (!_epochGuard.isCurrent(snap) ||
              _credentialVersion != credVer ||
              state.bearerToken != token) {
            if (_epochGuard.isCurrent(snap)) {
              unawaited(_syncPendingWritesForEpoch(snap));
            }
            return null;
          }
          state = state.copyWith(
            pendingWrites: updated,
            pendingLedgerCorrupted: store.isCorrupted,
          );
        } catch (_) {
          if (!await handleLedgerUpdateFailure()) {
            return null;
          }
        }
      }
      if (!_epochGuard.isCurrent(snap) ||
          _credentialVersion != credVer ||
          state.bearerToken != token) {
        return null;
      }
      if (env.errorKind == ApiErrorKind.unauthorized) {
        await _handleUnauthorized(snap, usedToken: token);
      }
      if (ledgerSyncFailed) {
        return ApiResponseEnvelope(
          httpStatus: env.httpStatus,
          ok: false,
          data: env.data,
          errorKind: env.errorKind,
          partial: true,
          errorMessage:
              '${env.errorMessage ?? (env.ok ? '设备已响应' : '操作结果待核实')}（本地写入账本持久化失败，请勿重复提交并刷新核对设备状态）',
        );
      }
      return env;
    } on Object {
      // Any exception thrown once RPC dispatch started leaves execution outcome unknown.
      try {
        final updated = await store.markUnknown(
          record.id,
          detailSummary: '网络中断或响应异常，结果待核实（勿重复提交）',
        );
        if (!_epochGuard.isCurrent(snap) ||
            _credentialVersion != credVer ||
            state.bearerToken != token) {
          if (_epochGuard.isCurrent(snap)) {
            unawaited(_syncPendingWritesForEpoch(snap));
          }
          return null;
        }
        state = state.copyWith(
          pendingWrites: updated,
          pendingLedgerCorrupted: store.isCorrupted,
        );
      } catch (_) {
        if (!await handleLedgerUpdateFailure()) {
          return null;
        }
      }
      if (!_epochGuard.isCurrent(snap) ||
          _credentialVersion != credVer ||
          state.bearerToken != token) {
        return null;
      }
      return ApiResponseEnvelope(
        httpStatus: 0,
        ok: false,
        data: const {},
        errorKind: ApiErrorKind.transportRejected,
        partial: ledgerSyncFailed,
        errorMessage: ledgerSyncFailed
            ? '网络中断或响应异常，操作结果待确认，请刷新核对设备状态（本地写入账本更新失败，请勿重复提交）'
            : '网络中断或响应异常，操作结果待确认，请刷新核对设备状态',
      );
    } finally {
      _activeWriteIds.remove(record.id);
    }
  }

  Future<void> _syncPendingWritesForEpoch(
    ({String deviceId, int epoch}) snap,
  ) async {
    if (_disposed || !_epochGuard.isCurrent(snap)) return;
    final store = _writeStore;
    try {
      final synced = await store.load(promoteInFlight: false);
      if (_disposed || !_epochGuard.isCurrent(snap)) return;
      state = state.copyWith(
        pendingWrites: synced,
        pendingLedgerCorrupted: store.isCorrupted,
      );
    } catch (_) {
      if (_disposed || !_epochGuard.isCurrent(snap)) return;
      state = state.copyWith(pendingLedgerCorrupted: store.isCorrupted);
    }
  }

  Future<void> dismissPendingWrite(String id) => archivePendingWrite(id);

  Future<bool> archivePendingWrite(String id) async {
    final devId = state.activeDeviceId;
    if (devId == null ||
        _activeWriteIds.contains(id) ||
        _activeReconcileIds.contains(id)) {
      return false;
    }
    PendingWriteRecord? existing;
    for (final r in state.pendingWrites) {
      if (r.id == id && r.deviceId == devId) {
        existing = r;
        break;
      }
    }
    if (existing == null ||
        existing.status == PendingWriteStatus.inFlight ||
        existing.phase == WriteLifecyclePhase.verifying) {
      return false;
    }
    if (!_activeReconcileIds.add(id)) {
      return false;
    }
    final snap = _epochGuard.snapshot();
    try {
      final remaining = await _writeStore.archiveUserAcknowledged(id);
      if (!_disposed && _epochGuard.isCurrent(snap)) {
        state = state.copyWith(
          pendingWrites: remaining,
          pendingLedgerCorrupted: _writeStore.isCorrupted,
        );
      }
      return true;
    } finally {
      _activeReconcileIds.remove(id);
    }
  }

  /// Strictly read-only reconciliation for a pending record (never replays writes).
  /// Protected by per-record mutex and `try/finally` so `verifying` never sticks.
  Future<ReconciliationResult> reconcilePendingWrite(String id) async {
    final devId = state.activeDeviceId;
    if (!state.isAuthenticated || devId == null) {
      return const ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '请先登录并验证设备后再核对',
      );
    }
    PendingWriteRecord? target;
    for (final r in state.pendingWrites) {
      if (r.id == id && r.deviceId == devId) {
        target = r;
        break;
      }
    }
    if (target == null) {
      return const ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '未找到对应的待确认记录',
      );
    }
    if (_activeWriteIds.contains(id) ||
        target.status == PendingWriteStatus.inFlight) {
      return const ReconciliationResult(
        decision: ReconciliationDecision.stillPending,
        phase: WriteLifecyclePhase.submitted,
        summary: '该操作仍在提交中，请稍后再核对',
      );
    }
    if (!_activeReconcileIds.add(id)) {
      return const ReconciliationResult(
        decision: ReconciliationDecision.stillPending,
        phase: WriteLifecyclePhase.verifying,
        summary: '该记录正在核对或归档中，请稍候',
      );
    }
    final prevPhase = target.phase;
    final snap = _epochGuard.snapshot();
    final credVer = _credentialVersion;
    final token = state.bearerToken;
    bool stillSameSession() =>
        !_disposed &&
        _epochGuard.isCurrent(snap) &&
        _credentialVersion == credVer &&
        state.bearerToken == token;
    var committed = false;
    try {
      final readMixin = this as _ConnectionReadsMixin;
      state = state.copyWith(
        pendingWrites: state.pendingWrites
            .map((r) => r.id == id
                ? r.copyWith(phase: WriteLifecyclePhase.verifying)
                : r)
            .toList(),
      );
      final res = await reconcilePendingWriteRecord(
        target,
        (method, params) => readMixin.executeSafeRead(
          rpcMethod: method,
          params: params,
          expectedDeviceId: devId,
          expectedEpoch: snap.epoch,
        ),
      );
      if (!stillSameSession()) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '设备会话已切换，已取消本次核对',
        );
      }
      if (res.decision == ReconciliationDecision.confirmed) {
        final remaining = await _writeStore.markConfirmed(id);
        if (stillSameSession()) {
          state = state.copyWith(
            pendingWrites: remaining,
            pendingLedgerCorrupted: _writeStore.isCorrupted,
          );
          committed = true;
        }
      } else if (res.decision == ReconciliationDecision.partial) {
        final updated = await _writeStore.markPartial(
          id,
          detailSummary: res.summary,
          pendingFields: res.pendingFields,
        );
        if (stillSameSession()) {
          state = state.copyWith(
            pendingWrites: updated,
            pendingLedgerCorrupted: _writeStore.isCorrupted,
          );
          committed = true;
        }
      } else {
        final updated = await _writeStore.markNeedsVerification(
          id,
          phase: res.phase,
          detailSummary: res.summary,
        );
        if (stillSameSession()) {
          state = state.copyWith(
            pendingWrites: updated,
            pendingLedgerCorrupted: _writeStore.isCorrupted,
          );
          committed = true;
        }
      }
      return res;
    } on Object {
      return const ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '核对期间发生本地异常，请稍后重试',
      );
    } finally {
      _activeReconcileIds.remove(id);
      if (!committed && !_disposed) {
        state = state.copyWith(
          pendingWrites: state.pendingWrites
              .map((r) => r.id == id && r.phase == WriteLifecyclePhase.verifying
                  ? r.copyWith(phase: prevPhase)
                  : r)
              .toList(),
        );
      }
    }
  }

  Future<bool> resolvePendingWritesByTrackingId(
    String deviceId,
    String trackingId,
  ) async {
    final cleanTracking = trackingId.trim();
    if (cleanTracking.isEmpty) {
      return false;
    }
    try {
      final current = await _writeStore.load(promoteInFlight: false);
      if (_writeStore.isCorrupted) {
        state = state.copyWith(pendingLedgerCorrupted: true);
        return false;
      }
      final matchingIds = current
          .where((r) => r.deviceId == deviceId && r.trackingId == cleanTracking)
          .map((r) => r.id)
          .toList();
      if (matchingIds.isEmpty) {
        return true;
      }
      var remaining = current;
      for (final id in matchingIds) {
        remaining = await _writeStore.markConfirmed(id);
      }
      state = state.copyWith(
        pendingWrites: remaining,
        pendingLedgerCorrupted: _writeStore.isCorrupted,
      );
      return !_writeStore.isCorrupted;
    } catch (_) {
      state = state.copyWith(pendingLedgerCorrupted: _writeStore.isCorrupted);
      return false;
    }
  }

  Future<bool> markPendingWriteUnknownByTrackingId(
    String deviceId,
    String trackingId, {
    required String detailSummary,
  }) async {
    final cleanTracking = trackingId.trim();
    if (cleanTracking.isEmpty) {
      return false;
    }
    try {
      final current = await _writeStore.load(promoteInFlight: false);
      if (_writeStore.isCorrupted) {
        if (!_disposed && state.activeDeviceId == deviceId) {
          state = state.copyWith(pendingLedgerCorrupted: true);
        }
        return false;
      }
      final matchingIds = current
          .where((r) => r.deviceId == deviceId && r.trackingId == cleanTracking)
          .map((r) => r.id)
          .toList();
      if (matchingIds.isEmpty) {
        return false;
      }
      var updated = current;
      for (final id in matchingIds) {
        updated = await _writeStore.markUnknown(
          id,
          detailSummary: detailSummary,
        );
      }
      if (!_disposed && state.activeDeviceId == deviceId) {
        state = state.copyWith(
          pendingWrites: updated,
          pendingLedgerCorrupted: _writeStore.isCorrupted,
        );
      }
      return !_writeStore.isCorrupted;
    } catch (_) {
      if (!_disposed && state.activeDeviceId == deviceId) {
        state = state.copyWith(pendingLedgerCorrupted: _writeStore.isCorrupted);
      }
      return false;
    }
  }

  Future<void> refreshPendingWrites() async {
    final records = await _writeStore.load(promoteInFlight: false);
    state = state.copyWith(
      pendingWrites: records,
      pendingLedgerCorrupted: _writeStore.isCorrupted,
    );
  }
}
