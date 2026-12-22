part of 'esim_controller.dart';

mixin _EsimDownloadPollMixin on _EsimControllerBase {
  @override
  Future<void> _handleDownloadTerminal(
    EuiccDownloadJob job, {
    required String devId,
    required int slot,
    required int sGen,
  }) async {
    if (!job.hasValidIdentity || !job.isTerminalResult) return;
    final ledgerOk = await ref
        .read(connectionProvider.notifier)
        .resolvePendingWritesByTrackingId(devId, job.operationId);
    if (!_isSessionValid(sGen) ||
        state.downloadJob?.operationId != job.operationId) {
      return;
    }
    if (state.selectedSlot == slot) {
      await loadOverview(force: false);
      if (!_isSessionValid(sGen) ||
          state.downloadJob?.operationId != job.operationId) {
        return;
      }
    }
    if (job.isCheckedAckComplete) {
      state = state.copyWith(
        clearVerifiedAck: true,
        lastMessage: ledgerOk
            ? (job.msg.isNotEmpty ? job.msg : '已确认人工核对完成')
            : '已确认人工核对完成，但本地写入锁解除失败，请刷新核对',
        clearRefreshError: ledgerOk,
        refreshError: ledgerOk ? null : '本地写入锁解除失败，请刷新核对',
      );
    } else if (job.ok == true) {
      state = state.copyWith(
        clearVerifiedAck: true,
        lastCompletedOpId: job.operationId,
        lastMessage: ledgerOk
            ? (job.msg.isNotEmpty ? job.msg : 'eSIM 写入完成')
            : 'eSIM 写入已完成，但本地写入锁解除失败，请刷新核对',
        clearRefreshError: ledgerOk,
        refreshError: ledgerOk ? null : '本地写入锁解除失败，请刷新核对',
      );
    } else {
      state = state.copyWith(
        clearVerifiedAck: true,
        clearLastMessage: true,
        refreshError: job.error.isNotEmpty ? job.error : '写卡失败',
      );
    }
  }

  @override
  void _ensureDlPoll(String operationId, int slot, String devId, int epoch) {
    if (operationId.isEmpty || (slot != 1 && slot != 2) || state.verifyingJob) {
      return;
    }
    if (_dlPollTimer != null &&
        _activeDlOpId == operationId &&
        _activeDlSlot == slot) {
      return;
    }
    _stopDlPoll();
    _activeDlOpId = operationId;
    _activeDlSlot = slot;
    final sGen = _sessionGen;
    final pSeq = ++_dlPollSeq;
    var consecutiveErrors = 0;

    void handlePollFailure(String detail) {
      consecutiveErrors++;
      final cur = state.downloadJob;
      if (cur == null || cur.operationId != operationId || cur.slot != slot) {
        _stopDlPoll();
        return;
      }
      if (consecutiveErrors >= _maxTransientPollErrors) {
        _stopDlPoll();
        _dlStateVersion++;
        state = state.copyWith(
          downloadJob: cur.copyWith(
            running: false,
            phase: 'unknown',
            needsConfirmation: true,
            compared: false,
            msg: detail,
          ),
          clearVerifiedAck: true,
        );
      } else {
        state = state.copyWith(
          downloadJob: cur.copyWith(
            msg: '$detail（重试 $consecutiveErrors/$_maxTransientPollErrors）…',
          ),
        );
      }
    }

    _dlPollTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) async {
      if (!_isSessionValid(sGen) || pSeq != _dlPollSeq || _dlPollInFlight) {
        return;
      }
      _dlPollInFlight = true;
      try {
        final env = await ref.read(connectionProvider.notifier).executeSafeRead(
              rpcMethod: 'euicc.download_status',
              params: {
                'operation_id': operationId,
                'slot': slot,
              },
              expectedDeviceId: devId,
              expectedEpoch: epoch,
              receiveTimeout: const Duration(seconds: 15),
            );
        if (!_isSessionValid(sGen) || pSeq != _dlPollSeq) return;
        final cur = state.downloadJob;
        if (cur == null || cur.operationId != operationId || cur.slot != slot) {
          _stopDlPoll();
          return;
        }
        if (env == null || env.httpStatus == 0 || env.httpStatus >= 500) {
          handlePollFailure('状态查询暂遇网络波动，已保持写卡锁定');
          return;
        }
        if (!env.ok) {
          final msg = env.errorMessage ?? env.data['error']?.toString() ?? '状态待确认';
          _dlStateVersion++;
          state = state.copyWith(
            downloadJob: cur.copyWith(
              running: false,
              phase: 'unconfirmed',
              msg: msg,
              needsConfirmation: true,
              compared: false,
            ),
            clearVerifiedAck: true,
          );
          _stopDlPoll();
          return;
        }
        final dlMap = env.data['download'];
        if (dlMap is! Map) {
          handlePollFailure('写卡状态响应缺少任务信息');
          return;
        }
        final job = EuiccDownloadJob.fromJson(Map<String, dynamic>.from(dlMap));
        if (!job.hasValidIdentity ||
            !job.hasRecognizableState ||
            job.operationId != operationId ||
            job.slot != slot) {
          handlePollFailure('写卡状态响应不完整或任务身份不匹配');
          return;
        }
        consecutiveErrors = 0;
        _dlStateVersion++;
        final clearAck = job.running || !job.needsConfirmation || !job.compared;
        state = state.copyWith(
          downloadJob: job,
          clearVerifiedAck: clearAck,
        );
        if (!job.running) {
          _stopDlPoll();
          if (job.isTerminalResult) {
            await _handleDownloadTerminal(
              job,
              devId: devId,
              slot: slot,
              sGen: sGen,
            );
          }
        }
      } finally {
        if (pSeq == _dlPollSeq) {
          _dlPollInFlight = false;
        }
      }
    });
  }

  /// Manually resumes polling for a stuck/unknown/unconfirmed download job using its original ID & slot.
  void resumeDownloadPoll() {
    final job = state.downloadJob;
    final conn = ref.read(connectionProvider);
    if (job == null ||
        !job.hasValidIdentity ||
        job.running ||
        state.busy ||
        state.verifyingJob ||
        !conn.isAuthenticated) {
      return;
    }
    _dlStateVersion++;
    state = state.copyWith(
      downloadJob: job.copyWith(
        running: true,
        needsConfirmation: false,
        phase: 'checking',
        compared: false,
        msg: '正在按原编号重新查询写卡状态…',
      ),
      clearVerifiedAck: true,
    );
    _ensureDlPoll(
      job.operationId,
      job.slot,
      conn.activeDeviceId ?? '',
      conn.sessionEpoch,
    );
  }

  Future<({bool ok, String message})> acknowledgeDownload({
    String? expectedDeviceId,
    int? expectedEpoch,
    String? expectedOpId,
    int? expectedSlot,
  }) async {
    final job = state.downloadJob;
    if (job == null || !job.hasValidIdentity) {
      return (ok: false, message: '没有待核对的写卡任务');
    }
    if (expectedOpId != null && expectedOpId != job.operationId) {
      return (ok: false, message: '写卡任务已变化，请重新核对');
    }
    if (expectedSlot != null && expectedSlot != job.slot) {
      return (ok: false, message: '目标卡槽已变化，请重新核对');
    }
    final conn = ref.read(connectionProvider);
    final devId = expectedDeviceId ?? conn.activeDeviceId ?? '';
    final epoch = expectedEpoch ?? conn.sessionEpoch;
    if (!conn.isAuthenticated ||
        devId.isEmpty ||
        conn.activeDeviceId != devId ||
        conn.sessionEpoch != epoch) {
      return (ok: false, message: '设备会话已变化，请重新核对');
    }
    if (!state.canAcknowledgeJob(deviceId: devId, epoch: epoch)) {
      return (ok: false, message: '请先在本机点击「强制刷新核对芯片」并确认列表完整后再解锁');
    }

    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    _loadSeq++;
    _dlStateVersion++;
    _stopDlPoll();
    state = state.copyWith(
      loading: false,
      busy: true,
      clearVerifiedAck: true,
      clearRefreshError: true,
    );
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'euicc.download_ack',
            params: {
              'operation_id': job.operationId,
              'slot': job.slot,
            },
            targetScope: 'euicc:ack:SIM${job.slot}',
            simSlot: job.slot,
            expectedDeviceId: devId,
            expectedEpoch: epoch,
          );
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (ok: false, message: '会话已切换');
      }
      if (env != null &&
          env.ok &&
          ConnectionController.isDefinitiveWriteResponse(env)) {
        final ledgerOk = await ref
            .read(connectionProvider.notifier)
            .resolvePendingWritesByTrackingId(devId, job.operationId);
        if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
          return (ok: true, message: '已解除锁定');
        }
        _dlStateVersion++;
        state = state.copyWith(
          clearDownloadJob: true,
          clearVerifiedAck: true,
          lastMessage: ledgerOk ? '已人工核对并解除写卡锁定' : '已解除设备锁定（本地锁待刷新）',
        );
        await loadOverview(force: false);
        return (ok: true, message: '已解除锁定');
      }
      final err = env?.errorMessage ?? '核对解除失败，请重新点击强制刷新核对芯片';
      state = state.copyWith(clearVerifiedAck: true, refreshError: err);
      return (ok: false, message: err);
    } finally {
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false);
      }
    }
  }
}
