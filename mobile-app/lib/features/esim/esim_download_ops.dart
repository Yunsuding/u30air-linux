part of 'esim_controller.dart';

mixin _EsimDownloadOpsMixin on _EsimControllerBase {
  /// Forces a fresh `no_reset: true, force: true` check specifically against `downloadJob.slot`
  /// so `euCheckRecovered` runs on the actual target slot and issues a local ACK proof.
  Future<({bool ok, String message})> verifyDownloadSlot() async {
    final job = state.downloadJob;
    if (job == null || !job.hasValidIdentity) {
      return (ok: false, message: '没有待核对的写卡任务');
    }
    if (state.busy || state.verifyingJob) {
      return (ok: false, message: '正在执行其他操作或核对中，请稍候');
    }
    final conn = ref.read(connectionProvider);
    final devId = conn.activeDeviceId ?? '';
    final epoch = conn.sessionEpoch;
    final sGen = _sessionGen;
    _stopDlPoll();
    _loadSeq++;
    _dlStateVersion++;
    final verifyVer = _dlStateVersion;
    state = state.copyWith(
      loading: false,
      verifyingJob: true,
      clearRefreshError: true,
      clearVerifiedAck: true,
    );
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeSingleShotRead(
                rpcMethod: 'euicc.overview',
                params: <String, dynamic>{
                  'slot': job.slot,
                  'no_reset': true,
                  'force': true,
                },
                expectedDeviceId: devId,
                expectedEpoch: epoch,
                receiveTimeout: const Duration(seconds: 45),
              );
      if (!_isSessionValid(sGen) ||
          verifyVer != _dlStateVersion ||
          state.downloadJob?.operationId != job.operationId ||
          state.downloadJob?.slot != job.slot) {
        return (ok: false, message: '会话或任务状态已变化，请重新核对');
      }
      if (env == null || !env.ok) {
        final msg = env?.errorMessage ?? '核对芯片失败，请稍后重试';
        state = state.copyWith(refreshError: msg, clearVerifiedAck: true);
        return (ok: false, message: msg);
      }
      // Do NOT pass fallbackSlot so missing top-level `slot` fails verification cleanly.
      final data = EuiccOverviewData.fromJson(env.data, fallbackSlot: null);
      if (data.slot != job.slot) {
        const msg = '核对响应缺失卡槽或与任务不匹配，请重试';
        state = state.copyWith(refreshError: msg, clearVerifiedAck: true);
        return (ok: false, message: msg);
      }
      final dl = data.download;
      if (dl == null ||
          !dl.hasValidIdentity ||
          !dl.hasRecognizableState ||
          dl.operationId != job.operationId ||
          dl.slot != job.slot) {
        const msg = '未查到完整有效的原写卡任务，可能已被其他终端处理或芯片状态变化，请刷新核对';
        state = state.copyWith(
          overview: state.selectedSlot == job.slot ? data : state.overview,
          clearVerifiedAck: true,
          refreshError: msg,
        );
        return (ok: false, message: msg);
      }
      _dlStateVersion++;
      if (dl.running) {
        state = state.copyWith(
          verifyingJob: false,
          overview: state.selectedSlot == job.slot ? data : state.overview,
          downloadJob: dl,
          corruptedDownloadLocked: false,
          clearVerifiedAck: true,
          lastMessage: '原写卡任务仍在运行，已恢复进度轮询',
        );
        _ensureDlPoll(dl.operationId, dl.slot, devId, epoch);
        return (ok: false, message: '原写卡任务仍在运行，已恢复轮询');
      }
      if (dl.isTerminalResult) {
        _stopDlPoll();
        state = state.copyWith(
          overview: state.selectedSlot == job.slot ? data : state.overview,
          downloadJob: dl,
          corruptedDownloadLocked: false,
          clearVerifiedAck: true,
        );
        await _handleDownloadTerminal(
          dl,
          devId: devId,
          slot: job.slot,
          sGen: sGen,
        );
        return (
          ok: dl.isCheckedAckComplete || dl.ok == true,
          message: dl.isCheckedAckComplete
              ? '已确认人工核对完成'
              : (dl.ok == true
                  ? '已确认原写卡任务完成'
                  : (dl.error.isNotEmpty ? dl.error : '已确认原写卡任务失败')),
        );
      }
      if (data.isEuicc &&
          !data.stale &&
          !data.refreshing &&
          dl.hasRunningField &&
          !dl.running &&
          dl.needsConfirmation &&
          dl.compared &&
          data.profilesOk &&
          data.chip != null &&
          isValidEuiccEid(data.chip!.eid)) {
        state = state.copyWith(
          overview: state.selectedSlot == job.slot ? data : state.overview,
          downloadJob: dl,
          corruptedDownloadLocked: false,
          verifiedAckOpId: dl.operationId,
          verifiedAckSlot: dl.slot,
          verifiedAckDeviceId: devId,
          verifiedAckEpoch: epoch,
          verifiedAckEid: data.chip!.eid,
          verifiedSlotOverview: data,
          lastMessage: '已完成 SIM ${job.slot} 芯片比对，请核对号码列表后再确认解锁',
        );
        return (ok: true, message: '比对完成，请核对号码列表');
      }
      state = state.copyWith(
        overview: state.selectedSlot == job.slot ? data : state.overview,
        downloadJob: dl,
        clearVerifiedAck: true,
        refreshError: 'SIM ${job.slot} 芯片列表/EID 未完整校验或未完成比对，暂不能解锁',
      );
      return (ok: false, message: 'SIM ${job.slot} 芯片列表或 EID 未完整校验');
    } finally {
      if (_isSessionValid(sGen)) {
        state = state.copyWith(verifyingJob: false);
      }
    }
  }

  /// Launches the isolated native QR scanner adapter (`QrScannerBridge`).
  /// Parsing is intentionally decoupled so callers commit the code to the draft
  /// after checking `(deviceId, epoch, draftRev)` before invoking `parseActivationInput`.
  Future<({bool supported, String? code, String? error})> scanQrOnly() async {
    final bridge = ref.read(qrScannerBridgeProvider);
    if (!bridge.isSupported) {
      return (
        supported: false,
        code: null,
        error: '当前平台未启用原生相机扫码，请粘贴 LPA 激活码或接入 ScanKit 适配层',
      );
    }
    if (state.scanning) {
      return (supported: true, code: null, error: null);
    }
    final sGen = _sessionGen;
    state = state.copyWith(scanning: true, clearError: true);
    try {
      final scanned = await bridge.scanLpaCode();
      if (!_isSessionValid(sGen)) {
        return (supported: true, code: null, error: null);
      }
      final clean = scanned?.trim() ?? '';
      state = state.copyWith(
        scanning: false,
        lastScannedCode: clean.isNotEmpty ? clean : state.lastScannedCode,
      );
      return (supported: true, code: clean.isEmpty ? null : clean, error: null);
    } catch (e) {
      if (_isSessionValid(sGen)) {
        state = state.copyWith(
          scanning: false,
          refreshError: '扫码异常：$e',
        );
      }
      return (supported: true, code: null, error: '扫码异常：$e');
    }
  }

  Future<
      ({
        bool ok,
        bool superseded,
        bool confirmationRequired,
        LpaParseResult? result,
        String error,
      })> parseActivationInput({
    String activationCode = '',
    String smdp = '',
    String matchingId = '',
    String confirmationCode = '',
  }) async {
    final conn = ref.read(connectionProvider);
    final sGen = _sessionGen;
    final pSeq = ++_parseSeq;
    final hasFull = activationCode.trim().isNotEmpty;
    final local = parseLpaLocally(
      hasFull ? activationCode : '',
      fallbackSmdp: hasFull ? '' : smdp,
      fallbackMatchingId: hasFull ? '' : matchingId,
      confirmationCode: confirmationCode,
    );
    state = state.copyWith(
      parsing: true,
      parsedLpa: local,
      clearParsedLpa: local == null,
      clearRefreshError: true,
    );

    final env = await ref.read(connectionProvider.notifier).executeSafeRead(
          rpcMethod: 'euicc.parse_lpa',
          params: <String, dynamic>{
            if (hasFull) 'activation_code': activationCode.trim(),
            if (!hasFull && smdp.trim().isNotEmpty) 'smdp': smdp.trim(),
            if (!hasFull && matchingId.trim().isNotEmpty)
              'matching_id': matchingId.trim(),
            if (confirmationCode.trim().isNotEmpty)
              'confirmation_code': confirmationCode.trim(),
          },
          expectedDeviceId: conn.activeDeviceId,
          expectedEpoch: conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 15),
        );
    if (!_isSessionValid(sGen) || pSeq != _parseSeq) {
      if (_isSessionValid(sGen) && state.parsing && pSeq >= _parseSeq) {
        state = state.copyWith(parsing: false);
      }
      return (
        ok: false,
        superseded: true,
        confirmationRequired: false,
        result: null,
        error: '已由更新的解析请求替代',
      );
    }
    if (env != null && env.ok) {
      final parsed = LpaParseResult.fromJson(env.data);
      state = state.copyWith(parsing: false, parsedLpa: parsed);
      return (
        ok: true,
        superseded: false,
        confirmationRequired: parsed.confirmationRequired,
        result: parsed,
        error: '',
      );
    }
    final confReq = env?.data['confirmation_required'] == true ||
        (local?.confirmationRequired ?? false);
    final msg = env?.errorMessage ??
        (env?.data['error']?.toString() ??
            (local == null ? '激活码格式无效' : '服务器校验失败'));
    state = state.copyWith(parsing: false, refreshError: msg);
    return (
      ok: false,
      superseded: false,
      confirmationRequired: confReq,
      result: local,
      error: msg,
    );
  }

  /// Starts an asynchronous eSIM profile download with a 32-hex `operation_id`.
  /// NEVER stores the raw activation code, SM-DP+ input, or confirmation code in `PendingWriteRecord`.
  Future<({DownloadSubmitOutcome outcome, String? operationId, String message})>
      startDownload({
    required String activationCode,
    required String smdp,
    required String matchingId,
    required String confirmationCode,
    required String nickname,
    required String downloadProxy,
    required bool installOnly,
    required bool autoEnable,
    required bool autoNotify,
    required bool attachImei,
    String? expectedDeviceId,
    int? expectedEpoch,
    int? expectedSlot,
    String? expectedEid,
  }) async {
    final ov = state.overview;
    final slot = expectedSlot ?? state.selectedSlot;
    final conn = ref.read(connectionProvider);
    final devId = expectedDeviceId ?? conn.activeDeviceId ?? '';
    final epoch = expectedEpoch ?? conn.sessionEpoch;
    if (!conn.isAuthenticated ||
        devId.isEmpty ||
        conn.activeDeviceId != devId ||
        conn.sessionEpoch != epoch ||
        state.selectedSlot != slot) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: '设备会话或卡槽已变化，未提交激活码',
      );
    }
    if (state.busy || state.isDownloadLocked) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: '当前已有运行中或待核实的写卡任务，请先查看进度并核对',
      );
    }
    if (ov == null ||
        ov.slot != slot ||
        !ov.isEuicc ||
        ov.chip == null ||
        !isValidEuiccEid(ov.chip!.eid)) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: 'SIM $slot 芯片未就绪或未读取到有效 32 位 EID，请先刷新核实',
      );
    }
    if (!canDownloadOrResetOnSlot(
      slot: slot,
      activeDataSlot: ov.activeDataSlot,
    )) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: '需先确认另一张卡正在提供移动数据，当前禁止向 SIM $slot 写卡',
      );
    }
    if (!_isValidProxyId(downloadProxy, ov)) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: '所选下载代理已失效，请重新选择代理或明确选择默认直连',
      );
    }
    final eid = ov.chip!.eid;
    if (expectedEid != null && eid != expectedEid) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: '芯片 EID 已变化，请重新确认',
      );
    }

    final hasFull = activationCode.trim().isNotEmpty;
    final cleanSmdp = hasFull ? '' : smdp.trim();
    final cleanMid = hasFull ? '' : matchingId.trim();
    final local = parseLpaLocally(
      hasFull ? activationCode : '',
      fallbackSmdp: cleanSmdp,
      fallbackMatchingId: cleanMid,
      confirmationCode: confirmationCode,
    );
    if (local == null) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: '请输入有效的 LPA 激活码或 SM-DP+ 地址',
      );
    }
    if (local.confirmationRequired && confirmationCode.trim().isEmpty) {
      return (
        outcome: DownloadSubmitOutcome.rejected,
        operationId: null,
        message: '该激活码要求填写确认码 (Confirmation Code)',
      );
    }
    if (installOnly) {
      if (slot != 2) {
        return (
          outcome: DownloadSubmitOutcome.rejected,
          operationId: null,
          message: '仅安装模式仅支持 SIM 2 副卡槽',
        );
      }
      if (downloadProxy.isEmpty || downloadProxy == 'default') {
        return (
          outcome: DownloadSubmitOutcome.rejected,
          operationId: null,
          message: '仅安装模式必须明确选择已配置的代理',
        );
      }
    }

    final opId = generateHexId(32);
    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    _loadSeq++;
    _dlStateVersion++;
    state = state.copyWith(
      loading: false,
      busy: true,
      clearVerifiedAck: true,
      clearLastCompletedOpId: true,
      clearLastMessage: true,
      clearRefreshError: true,
    );

    try {
      final params = <String, dynamic>{
        'slot': slot,
        'operation_id': opId,
        'eid': eid,
        if (hasFull) 'activation_code': activationCode.trim(),
        if (!hasFull && cleanSmdp.isNotEmpty) 'smdp': cleanSmdp,
        if (!hasFull && cleanMid.isNotEmpty) 'matching_id': cleanMid,
        if (confirmationCode.trim().isNotEmpty)
          'confirmation_code': confirmationCode.trim(),
        if (nickname.trim().isNotEmpty) 'nickname': nickname.trim(),
        if (downloadProxy.isNotEmpty && downloadProxy != 'default')
          'download_proxy': downloadProxy,
        'install_only': installOnly,
        'auto_enable': installOnly ? false : autoEnable,
        'auto_notify': autoNotify,
        'attach_imei': installOnly ? false : attachImei,
      };
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'euicc.download',
                params: params,
                targetScope: 'euicc:download:SIM$slot',
                trackingId: opId,
                simSlot: slot,
                expectedDeviceId: devId,
                expectedEpoch: epoch,
                receiveTimeout: const Duration(seconds: 30),
              );
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (
          outcome: DownloadSubmitOutcome.uncertain,
          operationId: opId,
          message: '会话已切换，请在原设备核对写卡任务',
        );
      }
      if (env == null || env.preDispatchRejected) {
        final msg = env?.errorMessage ?? '发送前会话或身份变化，未提交激活码';
        state = state.copyWith(refreshError: msg);
        return (
          outcome: DownloadSubmitOutcome.rejected,
          operationId: null,
          message: msg,
        );
      }
      if (env.data['accepted'] == false) {
        await ref
            .read(connectionProvider.notifier)
            .resolvePendingWritesByTrackingId(devId, opId);
        if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
          return (
            outcome: DownloadSubmitOutcome.rejected,
            operationId: null,
            message: '写卡未受理',
          );
        }
        final err = env.errorMessage ?? env.data['error']?.toString() ?? '写卡未受理';
        state = state.copyWith(refreshError: err);
        return (
          outcome: DownloadSubmitOutcome.rejected,
          operationId: null,
          message: err,
        );
      }

      if (env.ok && env.data['accepted'] == true) {
        _parseSeq++;
        _dlStateVersion++;
        final dlMap = env.data['download'];
        EuiccDownloadJob? parsed;
        if (dlMap is Map) {
          final cand = EuiccDownloadJob.fromJson(Map<String, dynamic>.from(dlMap));
          if (cand.hasValidIdentity &&
              cand.hasRecognizableState &&
              cand.operationId == opId &&
              cand.slot == slot) {
            parsed = cand;
          }
        }
        final job = parsed ??
            EuiccDownloadJob(
              running: true,
              operationId: opId,
              slot: slot,
              smdp: local.smdp,
              phase: 'starting',
              msg: '写卡任务已受理，正在同步 APDU 进度…',
              apduCount: 0,
              elapsedSec: 0,
              ok: null,
              error: '',
              newIccidMasked: '',
              warning: '',
              needsConfirmation: false,
              compared: false,
              recovered: false,
              logs: const [],
            );
        state = state.copyWith(
          downloadJob: job,
          parsing: false,
          clearParsedLpa: true,
          clearVerifiedAck: true,
          lastScannedCode: '',
          lastMessage: job.running ? '写卡任务已启动，正在同步 APDU 进度' : job.msg,
        );
        if (job.running) {
          _ensureDlPoll(opId, slot, devId, epoch);
        } else if (job.isTerminalResult) {
          await _handleDownloadTerminal(job, devId: devId, slot: slot, sGen: sGen);
        }
        return (
          outcome: DownloadSubmitOutcome.accepted,
          operationId: opId,
          message: '写卡任务已启动',
        );
      }

      _dlStateVersion++;
      final uncertainJob = EuiccDownloadJob(
        running: true,
        operationId: opId,
        slot: slot,
        smdp: local.smdp,
        phase: 'checking',
        msg: env.errorMessage ?? '受理结果待核实，正在按原编号查询，请勿重复提交激活码…',
        apduCount: 0,
        elapsedSec: 0,
        ok: null,
        error: '',
        newIccidMasked: '',
        warning: '',
        needsConfirmation: false,
        compared: false,
        recovered: false,
        logs: const [],
      );
      state = state.copyWith(
        downloadJob: uncertainJob,
        clearVerifiedAck: true,
        refreshError: uncertainJob.msg,
      );
      _ensureDlPoll(opId, slot, devId, epoch);
      return (
        outcome: DownloadSubmitOutcome.uncertain,
        operationId: opId,
        message: uncertainJob.msg,
      );
    } catch (e) {
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        _dlStateVersion++;
        final uncertainJob = EuiccDownloadJob(
          running: true,
          operationId: opId,
          slot: slot,
          smdp: local.smdp,
          phase: 'checking',
          msg: '网络异常，受理结果未知，正在按原编号查询，请勿重复提交',
          apduCount: 0,
          elapsedSec: 0,
          ok: null,
          error: '$e',
          newIccidMasked: '',
          warning: '',
          needsConfirmation: false,
          compared: false,
          recovered: false,
          logs: const [],
        );
        state = state.copyWith(
          downloadJob: uncertainJob,
          clearVerifiedAck: true,
          refreshError: uncertainJob.msg,
        );
        _ensureDlPoll(opId, slot, devId, epoch);
      }
      return (
        outcome: DownloadSubmitOutcome.uncertain,
        operationId: opId,
        message: '网络异常，请刷新核对任务状态，勿重复提交',
      );
    } finally {
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false);
      }
    }
  }
}
