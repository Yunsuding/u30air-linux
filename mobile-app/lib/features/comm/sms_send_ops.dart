part of 'sms_controller.dart';

mixin _SmsSendOpsMixin on _SmsInboxControllerBase {
  SmsSendOutcome _classifySendEnvelope(
    ApiResponseEnvelope env, {
    required String expectedOpId,
    required bool isVoWifi,
  }) {
    if (env.preDispatchRejected) {
      return SmsSendOutcome.notSent;
    }
    if (!ConnectionController.isDefinitiveWriteResponse(
      env,
      expectedTrackingId: expectedOpId,
      allowCommBusyRefusal: !isVoWifi,
    )) {
      return SmsSendOutcome.pending;
    }
    final delivery =
        env.data['delivery_status']?.toString().trim().toLowerCase() ?? '';
    if (delivery == 'failed' || !env.ok) {
      return SmsSendOutcome.failed;
    }
    return SmsSendOutcome.sent;
  }

  /// Dedicated classifier for `query_only` / `vowifi.sms_status`.
  /// NEVER unlocks anti-resend protection on HTTP errors (429/403/5xx), missing/null `ok`,
  /// contradictory `busy: true`, mismatched operation echoes, or ambiguous `{ok:0}` rejections.
  SmsSendOutcome _classifyQueryEnvelope(
    ApiResponseEnvelope env, {
    required String expectedOpId,
  }) {
    if (env.preDispatchRejected ||
        env.httpStatus != 200 ||
        env.busy ||
        env.data['busy'] == true ||
        env.errorKind == ApiErrorKind.busy) {
      return SmsSendOutcome.pending;
    }
    if (!ConnectionController.isDefinitiveWriteResponse(
      env,
      expectedTrackingId: expectedOpId,
    )) {
      return SmsSendOutcome.pending;
    }
    final delivery =
        env.data['delivery_status']?.toString().trim().toLowerCase() ?? '';
    if (!env.ok) {
      return delivery == 'failed'
          ? SmsSendOutcome.failed
          : SmsSendOutcome.pending;
    }
    if (delivery == 'failed') {
      return SmsSendOutcome.failed;
    }
    if (delivery == 'unknown' || delivery == 'pending') {
      return SmsSendOutcome.pending;
    }
    return SmsSendOutcome.sent;
  }

  /// Sends a single SMS ONCE using a generated `operation_id` persisted in the tracker store
  /// and `PendingWriteStore` BEFORE RPC dispatch. Never retries automatically.
  Future<({SmsSendOutcome outcome, String message})> sendSms({
    required SmsSendLineOption line,
    required String to,
    required String text,
    String? expectedIccidMasked,
    String? expectedDeviceId,
    int? expectedEpoch,
    bool requireLiveSendLine = false,
  }) async {
    final cleanTo = to.trim();
    final cleanText = text.trim();
    final expectedIccid = expectedIccidMasked?.trim() ?? '';
    final hadSendLinesAtStart = state.sendLines.isNotEmpty;
    final mustVerifyLiveLine =
        requireLiveSendLine || hadSendLinesAtStart || expectedIccid.isNotEmpty;
    if (_trackerStoreCorrupted) {
      return (
        outcome: SmsSendOutcome.notSent,
        message: '本地短信待核实记录存储损坏，已禁止发信以防重复发送',
      );
    }
    if (mustVerifyLiveLine && state.sendLines.isEmpty) {
      return (
        outcome: SmsSendOutcome.notSent,
        message: '当前线路列表未就绪或已清空，未发出短信，请刷新重试',
      );
    }
    if (state.sendLines.isNotEmpty) {
      final liveLine =
          state.sendLines.where((l) => l.id == line.id).firstOrNull;
      if (liveLine == null) {
        return (
          outcome: SmsSendOutcome.notSent,
          message: '所选发信线路已不可用，请重新选择',
        );
      }
      if (liveLine.receiveOnly) {
        return (
          outcome: SmsSendOutcome.notSent,
          message: liveLine.receiveOnlyReason.isNotEmpty
              ? liveLine.receiveOnlyReason
              : '当前线路为仅接收保护模式，禁止发信',
        );
      }
      if (expectedIccid.isNotEmpty &&
          (liveLine.iccidMasked.isEmpty ||
              liveLine.iccidMasked != expectedIccid)) {
        return (
          outcome: SmsSendOutcome.notSent,
          message: '当前线路卡身份（ICCID）已变化或无法核验，已中止发送',
        );
      }
    } else if (expectedIccid.isNotEmpty &&
        (line.iccidMasked.isEmpty || line.iccidMasked != expectedIccid)) {
      return (
        outcome: SmsSendOutcome.notSent,
        message: '当前线路卡身份（ICCID）已变化或无法核验，已中止发送',
      );
    }
    if (line.receiveOnly ||
        (!line.isVoWifi &&
            line.slot == 2 &&
            state.sim2StandbyProtected != false)) {
      return (
        outcome: SmsSendOutcome.notSent,
        message: line.receiveOnlyReason.isNotEmpty
            ? line.receiveOnlyReason
            : 'SIM 2 处于双待仅接收保护模式或状态未确认，禁止蜂窝发信',
      );
    }
    if (!isValidSmsRecipient(cleanTo, isVoWifi: line.isVoWifi)) {
      return (
        outcome: SmsSendOutcome.notSent,
        message: line.isVoWifi
            ? 'VoWiFi 收件号码需为 3~20 位数字（可选开头 +）'
            : '蜂窝收件号码需为 2~24 位数字/*/#（可选开头 +）',
      );
    }
    if (cleanText.isEmpty) {
      return (outcome: SmsSendOutcome.notSent, message: '短信内容不能为空');
    }
    if (line.isVoWifi && cleanText.runes.length > 600) {
      return (
        outcome: SmsSendOutcome.notSent,
        message: 'VoWiFi 短信长度不能超过 600 字',
      );
    }
    if (state.actionBusy) {
      return (outcome: SmsSendOutcome.notSent, message: '上一项操作正在执行，请稍候');
    }

    final conn = ref.read(connectionProvider);
    final targetDevId = expectedDeviceId ?? conn.activeDeviceId ?? '';
    final targetEpoch = expectedEpoch ?? conn.sessionEpoch;
    if (!conn.isAuthenticated ||
        targetDevId.isEmpty ||
        conn.activeDeviceId != targetDevId ||
        conn.sessionEpoch != targetEpoch) {
      return (
        outcome: SmsSendOutcome.notSent,
        message: '设备会话已变化，未发出短信，请重新确认',
      );
    }

    final opId = generateSmsOperationId();
    final opKey = '$targetDevId:$opId';
    if (!_inFlightTrackerOps.add(opKey)) {
      return (outcome: SmsSendOutcome.notSent, message: '操作编号冲突，请重试');
    }
    final sGen = _sessionGen;
    final opSeq = ++_actionSeq;
    String? checkLiveSendPreconditions() {
      if (!_isSessionValid(sGen) || opSeq != _actionSeq) {
        return '发送前会话或操作状态已变化，未发出短信';
      }
      final liveConn = ref.read(connectionProvider);
      if (!liveConn.isAuthenticated ||
          liveConn.activeDeviceId != targetDevId ||
          liveConn.sessionEpoch != targetEpoch) {
        return '发送前设备会话已变化，未发出短信';
      }
      if (!line.isVoWifi &&
          line.slot == 2 &&
          state.sim2StandbyProtected != false) {
        return 'SIM 2 处于双待仅接收保护模式或状态未确认，未发出短信';
      }
      if (mustVerifyLiveLine || state.sendLines.isNotEmpty) {
        final liveLine =
            state.sendLines.where((l) => l.id == line.id).firstOrNull;
        if (liveLine == null) {
          return '所选发信线路已不可用，未发出短信';
        }
        if (liveLine.receiveOnly) {
          return liveLine.receiveOnlyReason.isNotEmpty
              ? liveLine.receiveOnlyReason
              : '当前线路为仅接收保护模式，未发出短信';
        }
        if (expectedIccid.isNotEmpty &&
            (liveLine.iccidMasked.isEmpty ||
                liveLine.iccidMasked != expectedIccid)) {
          return '当前线路卡身份（ICCID）已变化或无法核验，未发出短信';
        }
      } else if (line.receiveOnly) {
        return line.receiveOnlyReason.isNotEmpty
            ? line.receiveOnlyReason
            : '当前线路为仅接收保护模式，未发出短信';
      }
      return null;
    }

    state = state.copyWith(actionBusy: true, clearLastMessage: true);
    final initialTracker = PendingSmsTracker(
      operationId: opId,
      deviceId: targetDevId,
      isVoWifi: line.isVoWifi,
      slot: line.slot,
      lineId: line.lineId,
      to: cleanTo,
      text: cleanText,
      statusText: '正在提交，请勿重复发送',
    );
    try {
      final persisted = await _upsertTrackerPersisted(initialTracker);
      if (!persisted.ok) {
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            trackerStoreCorrupted: _trackerStoreCorrupted,
            refreshError: persisted.error,
          );
        }
        return (outcome: SmsSendOutcome.notSent, message: persisted.error);
      }
      final postPersistError = checkLiveSendPreconditions();
      if (postPersistError != null) {
        final removed = await _removeTrackerPersisted(targetDevId, opId);
        if (!removed && _isSessionValid(sGen)) {
          state = state.copyWith(
            trackerStoreCorrupted: _trackerStoreCorrupted,
            pendingTrackers: [initialTracker, ...state.pendingTrackers],
            refreshError:
                opSeq == _actionSeq ? '$postPersistError，但本地记录清理失败，请重启核对' : null,
          );
        }
        return (
          outcome: SmsSendOutcome.notSent,
          message: removed
              ? postPersistError
              : '$postPersistError，但本地记录清理失败，请重启核对',
        );
      }

      state = state.copyWith(
        pendingTrackers: [initialTracker, ...state.pendingTrackers],
      );

      final rpcMethod = line.isVoWifi ? 'vowifi.send_sms' : 'sms.send';
      final params = line.isVoWifi
          ? <String, dynamic>{
              'line_id': line.lineId,
              'to': cleanTo,
              'text': cleanText,
              'operation_id': opId,
            }
          : <String, dynamic>{
              'slot': line.slot,
              'number': cleanTo,
              'text': cleanText,
              'operation_id': opId,
            };
      final scope = line.isVoWifi
          ? 'vowifi:${line.label}→${maskPhoneForSummary(cleanTo)}'
          : 'sim${line.slot}→${maskPhoneForSummary(cleanTo)}';

      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: rpcMethod,
                params: params,
                targetScope: scope,
                trackingId: opId,
                expectedDeviceId: targetDevId,
                expectedEpoch: targetEpoch,
                receiveTimeout: Duration(seconds: line.isVoWifi ? 45 : 40),
                preDispatchGuard: checkLiveSendPreconditions,
              );
      if (env == null) {
        // Post-dispatch session switch: keep persisted tracker for the original device!
        return (
          outcome: SmsSendOutcome.pending,
          message: '会话已切换，请在原设备核对发送状态',
        );
      }

      final outcome = _classifySendEnvelope(
        env,
        expectedOpId: opId,
        isVoWifi: line.isVoWifi,
      );
      if (outcome == SmsSendOutcome.notSent) {
        final removed = await _removeTrackerPersisted(targetDevId, opId);
        final msg = removed
            ? (env.errorMessage ?? '发送前校验未通过，未发出短信')
            : '${env.errorMessage ?? '未发出短信'}（但本地记录清理失败，请重启核对）';
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            trackerStoreCorrupted: _trackerStoreCorrupted,
            pendingTrackers: removed
                ? state.pendingTrackers
                    .where((t) => t.operationId != opId)
                    .toList()
                : state.pendingTrackers,
            refreshError: msg,
          );
        }
        return (outcome: outcome, message: msg);
      }
      if (outcome == SmsSendOutcome.pending) {
        final baseMsg = env.errorMessage ??
            env.data['error']?.toString() ??
            '短信结果待核实，请勿重复发送，可点击「查询发送状态」确认';
        final updatedTracker = initialTracker.copyWith(statusText: baseMsg);
        final saved = await _upsertTrackerPersisted(
          updatedTracker,
          requireExisting: true,
        );
        final msg = saved.ok ? baseMsg : '$baseMsg（状态更新落盘失败）';
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            trackerStoreCorrupted: _trackerStoreCorrupted,
            pendingTrackers: saved.ok
                ? state.pendingTrackers
                    .map((t) => t.operationId == opId ? updatedTracker : t)
                    .toList()
                : state.pendingTrackers,
            lastMessage: msg,
          );
        }
        return (outcome: outcome, message: msg);
      }
      final removed = await _removeTrackerPersisted(targetDevId, opId);
      if (outcome == SmsSendOutcome.sent) {
        final msg = removed ? '短信已发送' : '短信已发送（本地记录清理失败，可稍后忽略）';
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            trackerStoreCorrupted: _trackerStoreCorrupted,
            pendingTrackers: removed
                ? state.pendingTrackers
                    .where((t) => t.operationId != opId)
                    .toList()
                : state.pendingTrackers,
            revision: '',
            lastMessage: env.data['msg']?.toString() ?? msg,
          );
          await refreshInbox(resetCursor: true);
        }
        return (outcome: outcome, message: msg);
      }

      final errBase =
          env.errorMessage ?? env.data['error']?.toString() ?? '发送失败';
      final errMsg = removed ? errBase : '$errBase（本地记录清理失败，请手动忽略）';
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(
          trackerStoreCorrupted: _trackerStoreCorrupted,
          pendingTrackers: removed
              ? state.pendingTrackers
                  .where((t) => t.operationId != opId)
                  .toList()
              : state.pendingTrackers,
          refreshError: errMsg,
        );
      }
      return (outcome: outcome, message: errMsg);
    } finally {
      _inFlightTrackerOps.remove(opKey);
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  /// Queries a pending SMS using the exact original operation fingerprint.
  /// NEVER resubmits the SMS payload for sending.
  Future<String> queryPendingSms(PendingSmsTracker tracker) async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || conn.activeDeviceId != tracker.deviceId) {
      return '请先切换回原设备后再查询发送状态';
    }
    final opKey = '${tracker.deviceId}:${tracker.operationId}';
    if (!_inFlightTrackerOps.add(opKey)) {
      return '正在查询或处理该短信记录，请稍候';
    }
    final sGen = _sessionGen;
    final ctrl = ref.read(connectionProvider.notifier);
    try {
      final env = await ctrl.executeSafeRead(
        rpcMethod: tracker.isVoWifi ? 'vowifi.sms_status' : 'sms.send',
        params: tracker.isVoWifi
            ? <String, dynamic>{
                'line_id': tracker.lineId,
                'to': tracker.to,
                'text': tracker.text,
                'operation_id': tracker.operationId,
              }
            : <String, dynamic>{
                'slot': tracker.slot,
                'number': tracker.to,
                'text': tracker.text,
                'operation_id': tracker.operationId,
                'query_only': true,
              },
        expectedDeviceId: tracker.deviceId,
        expectedEpoch: conn.sessionEpoch,
        receiveTimeout: const Duration(seconds: 20),
      );
      if (!_isSessionValid(sGen)) return '会话已切换';
      if (env == null) return '查询未完成';

      final outcome =
          _classifyQueryEnvelope(env, expectedOpId: tracker.operationId);
      if (outcome == SmsSendOutcome.sent || outcome == SmsSendOutcome.failed) {
        final ledgerOk = await ctrl.resolvePendingWritesByTrackingId(
          tracker.deviceId,
          tracker.operationId,
        );
        if (!ledgerOk) {
          return '无法解除本地写入锁（存储异常），已保留待核实记录，请重试';
        }
        final removed =
            await _removeTrackerPersisted(tracker.deviceId, tracker.operationId);
        if (!removed) {
          if (_isSessionValid(sGen)) {
            state = state.copyWith(
              trackerStoreCorrupted: _trackerStoreCorrupted,
            );
          }
          return '本地待核实记录清理失败（存储异常），请重试';
        }
        if (!_isSessionValid(sGen)) {
          return outcome == SmsSendOutcome.sent ? '已确认' : '发送失败';
        }
        if (outcome == SmsSendOutcome.sent) {
          state = state.copyWith(
            pendingTrackers: state.pendingTrackers
                .where((t) => t.operationId != tracker.operationId)
                .toList(),
            revision: '',
            lastMessage: '已核实：短信发送成功',
          );
          await refreshInbox(resetCursor: true);
          return '已核实：短信发送成功';
        }
        final err = env.errorMessage ?? env.data['error']?.toString() ?? '发送失败';
        state = state.copyWith(
          pendingTrackers: state.pendingTrackers
              .where((t) => t.operationId != tracker.operationId)
              .toList(),
          refreshError: '已核实发送失败：$err',
        );
        return '已核实发送失败：$err';
      }

      final statusMsg = env.errorMessage ??
          env.data['error']?.toString() ??
          '暂无法确认送达结果，请核对收件方，勿重复发送';
      final updatedTracker = tracker.copyWith(statusText: statusMsg);
      final updated = await _upsertTrackerPersisted(
        updatedTracker,
        requireExisting: true,
      );
      if (updated.ok && _isSessionValid(sGen)) {
        state = state.copyWith(
          pendingTrackers: state.pendingTrackers
              .map((t) =>
                  t.operationId == tracker.operationId ? updatedTracker : t)
              .toList(),
        );
      }
      return statusMsg;
    } finally {
      _inFlightTrackerOps.remove(opKey);
    }
  }

  Future<({bool ok, String message})> dismissTracker(
    PendingSmsTracker tracker,
  ) async {
    final opKey = '${tracker.deviceId}:${tracker.operationId}';
    if (!_inFlightTrackerOps.add(opKey)) {
      return (ok: false, message: '正在查询或处理该短信记录，请稍候');
    }
    final sGen = _sessionGen;
    try {
      final ledgerOk = await ref
          .read(connectionProvider.notifier)
          .resolvePendingWritesByTrackingId(
            tracker.deviceId,
            tracker.operationId,
          );
      if (!ledgerOk) {
        return (ok: false, message: '无法解除本地写入锁（存储异常），请重试');
      }
      final removed =
          await _removeTrackerPersisted(tracker.deviceId, tracker.operationId);
      if (!removed) {
        if (_isSessionValid(sGen)) {
          state = state.copyWith(trackerStoreCorrupted: _trackerStoreCorrupted);
        }
        return (ok: false, message: '本地待核实记录清理失败（存储异常），请重试');
      }
      if (_isSessionValid(sGen)) {
        state = state.copyWith(
          pendingTrackers: state.pendingTrackers
              .where((t) => t.operationId != tracker.operationId)
              .toList(),
        );
      }
      return (ok: true, message: '已忽略待核实记录');
    } finally {
      _inFlightTrackerOps.remove(opKey);
    }
  }
}
