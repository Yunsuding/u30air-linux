part of 'esim_controller.dart';

mixin _EsimProfileOpsMixin on _EsimControllerBase {
  int _startOpPoll(String opId, String devId, int epoch) {
    _opPollSeqBump();
    final sGen = _sessionGen;
    final mySeq = _activeOpTimerSeq;
    _opPollTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) async {
      if (!_isSessionValid(sGen) ||
          mySeq != _activeOpTimerSeq ||
          _opPollInFlight) {
        return;
      }
      _opPollInFlight = true;
      try {
        final env = await ref.read(connectionProvider.notifier).executeSafeRead(
              rpcMethod: 'euicc.op_status',
              params: {'op_id': opId},
              expectedDeviceId: devId,
              expectedEpoch: epoch,
              receiveTimeout: const Duration(seconds: 10),
            );
        if (!_isSessionValid(sGen) ||
            mySeq != _activeOpTimerSeq ||
            env == null ||
            !env.ok) {
          return;
        }
        final opMap = env.data['op'];
        if (opMap is Map) {
          final parsed = EuiccOpJob.fromJson(Map<String, dynamic>.from(opMap));
          if (parsed.id == opId) {
            state = state.copyWith(opJob: parsed);
          }
        }
      } finally {
        if (mySeq == _activeOpTimerSeq) {
          _opPollInFlight = false;
        }
      }
    });
    return mySeq;
  }

  Future<({bool ok, String message})> mutateProfile({
    required String verb,
    required EuiccProfileItem profile,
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
        conn.activeDeviceId != devId ||
        conn.sessionEpoch != epoch ||
        state.selectedSlot != slot) {
      return (ok: false, message: '设备会话或卡槽已变化，操作已中止');
    }
    final checkEid = expectedEid ?? ov?.chip?.eid ?? '';
    if (!_hasValidChipForSlot(ov, slot, checkEid)) {
      return (ok: false, message: '芯片 EID 缺失或已变化，请刷新确认');
    }
    final freshProfile = _resolveUniqueProfile(ov!, profile);
    if (freshProfile == null) {
      return (ok: false, message: '号码列表已变化或存在重复 ICCID 歧义，请刷新后重新选择');
    }
    if (!canMutateProfileOnSlot(
      slot: slot,
      activeDataSlot: ov.activeDataSlot,
      verb: verb,
      profileEnabled: freshProfile.enabled,
      enabledExplicit: freshProfile.enabledExplicit,
      profilesOk: ov.profilesOk,
      enabledIccid: ov.enabledIccid,
      profileIccid: freshProfile.iccid,
    )) {
      return (ok: false, message: 'SIM $slot 正在提供移动数据，无法操作当前启用或状态未确认的号码');
    }
    if (state.busy || state.isDownloadLocked) {
      return (ok: false, message: '正在执行其他卡片操作或存在待核实写卡任务');
    }

    final opId = generateHexId(16);
    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    state = state.copyWith(
      busy: true,
      clearLastMessage: true,
      clearRefreshError: true,
    );
    final timerSeq = _startOpPoll(opId, devId, epoch);

    try {
      final params = <String, dynamic>{
        'slot': slot,
        'eid': ov.chip!.eid,
        'iccid': freshProfile.iccid,
        if (freshProfile.isdpAid.isNotEmpty) 'isdp_aid': freshProfile.isdpAid,
        'op_id': opId,
        'auto_notify': false,
      };
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'euicc.$verb',
            params: params,
            targetScope: 'euicc:$verb:${freshProfile.iccidMasked}',
            trackingId: opId,
            simSlot: slot,
            iccidMasked: freshProfile.iccidMasked,
            expectedDeviceId: devId,
            expectedEpoch: epoch,
            receiveTimeout: const Duration(seconds: 120),
          );
      _stopOpPollIfOwned(timerSeq);
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (ok: false, message: '会话已切换');
      }
      if (env == null) {
        state = state.copyWith(clearOpJob: true, refreshError: '操作被中断，请刷新核对芯片状态');
        return (ok: false, message: '操作被中断，请刷新核对芯片状态');
      }
      final ovMap = env.data['overview'];
      if (ovMap is Map && state.selectedSlot == slot) {
        _loadSeq++;
        state = state.copyWith(
          loading: false,
          overview: EuiccOverviewData.fromJson(
            Map<String, dynamic>.from(ovMap),
            fallbackSlot: slot,
          ),
        );
      }
      if (env.ok && ConnectionController.isDefinitiveWriteResponse(env)) {
        final msg = env.data['msg']?.toString() ?? '操作已完成';
        state = state.copyWith(lastMessage: msg, clearOpJob: true);
        if (ovMap is! Map && state.selectedSlot == slot) {
          await loadOverview(force: false);
        }
        return (ok: true, message: msg);
      }
      final err = env.errorMessage ?? env.data['error']?.toString() ?? '操作结果待核实';
      state = state.copyWith(refreshError: err, clearOpJob: true);
      return (ok: false, message: err);
    } finally {
      _stopOpPollIfOwned(timerSeq);
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false, clearOpJob: true);
      }
    }
  }

  Future<({bool ok, String message})> resetStandbySlot({
    String? expectedDeviceId,
    int? expectedEpoch,
    int? expectedSlot,
  }) async {
    final ov = state.overview;
    final slot = expectedSlot ?? state.selectedSlot;
    final conn = ref.read(connectionProvider);
    final devId = expectedDeviceId ?? conn.activeDeviceId ?? '';
    final epoch = expectedEpoch ?? conn.sessionEpoch;
    if (!conn.isAuthenticated ||
        conn.activeDeviceId != devId ||
        conn.sessionEpoch != epoch ||
        state.selectedSlot != slot) {
      return (ok: false, message: '会话或卡槽已变化，操作已中止');
    }
    if (ov == null ||
        ov.slot != slot ||
        !ov.canReset ||
        !canDownloadOrResetOnSlot(
          slot: slot,
          activeDataSlot: ov.activeDataSlot,
        )) {
      return (ok: false, message: '无法确认 SIM $slot 为可复位的空闲副卡，禁止复位');
    }
    if (state.busy || state.isDownloadLocked) {
      return (ok: false, message: '正在执行其他卡片操作或存在待核实写卡任务');
    }
    final opId = generateHexId(16);
    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    state = state.copyWith(
      busy: true,
      clearLastMessage: true,
      clearRefreshError: true,
    );
    final timerSeq = _startOpPoll(opId, devId, epoch);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'euicc.sim_reset',
            params: {'slot': slot, 'op_id': opId},
            targetScope: 'euicc:reset:SIM$slot',
            trackingId: opId,
            simSlot: slot,
            expectedDeviceId: devId,
            expectedEpoch: epoch,
            receiveTimeout: const Duration(seconds: 60),
          );
      _stopOpPollIfOwned(timerSeq);
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (ok: false, message: '会话已切换');
      }
      if (env != null &&
          env.ok &&
          ConnectionController.isDefinitiveWriteResponse(env)) {
        final msg = env.data['msg']?.toString() ?? '副卡槽已复位';
        state = state.copyWith(lastMessage: msg, clearOpJob: true);
        if (state.selectedSlot == slot) await loadOverview(force: false);
        return (ok: true, message: msg);
      }
      final err = env?.errorMessage ?? '复位失败或结果待核实';
      state = state.copyWith(refreshError: err, clearOpJob: true);
      return (ok: false, message: err);
    } finally {
      _stopOpPollIfOwned(timerSeq);
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false, clearOpJob: true);
      }
    }
  }

  Future<({bool ok, String message})> updateNickname(
    EuiccProfileItem profile,
    String nickname, {
    required String expectedDeviceId,
    required int expectedEpoch,
    required int expectedSlot,
    required String expectedEid,
  }) async {
    final ov = state.overview;
    if (state.selectedSlot != expectedSlot ||
        !_hasValidChipForSlot(ov, expectedSlot, expectedEid)) {
      return (ok: false, message: '芯片 EID 缺失或已变化，请刷新确认');
    }
    final fresh = _resolveUniqueProfile(ov!, profile);
    if (fresh == null) {
      return (ok: false, message: '目标号码不存在或 ICCID 存在歧义，请刷新后重试');
    }
    if (state.busy || state.isDownloadLocked) {
      return (ok: false, message: '正在执行其他操作');
    }
    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    state = state.copyWith(busy: true, clearRefreshError: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'euicc.nickname',
            params: {
              'slot': expectedSlot,
              'eid': expectedEid,
              'iccid': fresh.iccid,
              'nickname': nickname.trim(),
              'no_reset': true,
            },
            targetScope: 'euicc:nick:${fresh.iccidMasked}',
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: const Duration(seconds: 40),
          );
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (ok: false, message: '会话已切换');
      }
      if (env != null && env.ok) {
        final ovMap = env.data['overview'];
        if (ovMap is Map && state.selectedSlot == expectedSlot) {
          _loadSeq++;
          state = state.copyWith(
            loading: false,
            overview: EuiccOverviewData.fromJson(
              Map<String, dynamic>.from(ovMap),
              fallbackSlot: expectedSlot,
            ),
          );
        }
        final msg = env.data['msg']?.toString() ?? '备注已更新';
        state = state.copyWith(lastMessage: msg);
        return (ok: true, message: msg);
      }
      final err = env?.errorMessage ?? '备注更新失败';
      state = state.copyWith(refreshError: err);
      return (ok: false, message: err);
    } finally {
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false);
      }
    }
  }

  Future<({bool ok, String message})> updatePhone(
    EuiccProfileItem profile,
    String phone, {
    required String expectedDeviceId,
    required int expectedEpoch,
    required int expectedSlot,
    required String expectedEid,
  }) async {
    final ov = state.overview;
    if (state.selectedSlot != expectedSlot ||
        !_hasValidChipForSlot(ov, expectedSlot, expectedEid)) {
      return (ok: false, message: '芯片 EID 缺失或已变化，请刷新确认');
    }
    final fresh = _resolveUniqueProfile(ov!, profile);
    if (fresh == null) {
      return (ok: false, message: '目标号码不存在或 ICCID 存在歧义，请刷新后重试');
    }
    if (state.busy || state.isDownloadLocked) {
      return (ok: false, message: '正在执行其他操作');
    }
    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    state = state.copyWith(busy: true, clearRefreshError: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'euicc.set_phone',
            params: {
              'slot': expectedSlot,
              'iccid': fresh.iccid,
              'phone': phone.trim(),
            },
            targetScope: 'euicc:phone:${fresh.iccidMasked}',
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: const Duration(seconds: 30),
          );
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (ok: false, message: '会话已切换');
      }
      if (env != null && env.ok) {
        final ovMap = env.data['overview'];
        if (ovMap is Map && state.selectedSlot == expectedSlot) {
          _loadSeq++;
          state = state.copyWith(
            loading: false,
            overview: EuiccOverviewData.fromJson(
              Map<String, dynamic>.from(ovMap),
              fallbackSlot: expectedSlot,
            ),
          );
        }
        state = state.copyWith(lastMessage: '号码已保存');
        return (ok: true, message: '号码已保存');
      }
      final err = env?.errorMessage ?? '号码保存失败';
      state = state.copyWith(refreshError: err);
      return (ok: false, message: err);
    } finally {
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false);
      }
    }
  }

  bool _isValidNotifSeqArg(String seq) {
    if (seq == 'all') return true;
    if (!_digitsOnlyRe.hasMatch(seq)) return false;
    final parsed = int.tryParse(seq);
    return parsed != null && parsed >= 1 && parsed <= _maxUint32;
  }

  bool _sameNotifSeqSnapshot(
    List<EuiccNotificationItem> current,
    List<int?> expected,
  ) {
    if (current.length != expected.length) return false;
    for (var i = 0; i < current.length; i++) {
      if (current[i].seq != expected[i]) return false;
    }
    return true;
  }

  Future<({bool ok, String message})> processNotification({
    required String seq,
    required String downloadProxy,
    bool removeAfter = true,
    required String expectedDeviceId,
    required int expectedEpoch,
    required int expectedSlot,
    required String expectedEid,
  }) async {
    if (!_isValidNotifSeqArg(seq)) {
      return (ok: false, message: '当前 lpac 不支持单独处理序号 0 或无效序号，请使用「上报全部」');
    }
    final ov = state.overview;
    if ((expectedSlot != 1 && expectedSlot != 2) ||
        state.selectedSlot != expectedSlot) {
      return (ok: false, message: '目标卡槽与当前选中卡槽不一致，操作已中止');
    }
    if (!_hasValidChipForSlot(ov, expectedSlot, expectedEid)) {
      return (ok: false, message: '芯片 EID 缺失或已变化，请刷新确认');
    }
    if (seq == 'all' && removeAfter && !ov!.notificationsOk) {
      return (ok: false, message: '回执列表未完整校验，请先刷新后再上报全部');
    }
    if (!_isValidProxyId(downloadProxy, ov)) {
      return (ok: false, message: '所选回执代理已失效，请重新选择代理或明确选择默认直连');
    }
    if (state.busy || state.isDownloadLocked) {
      return (ok: false, message: '正在执行其他操作');
    }
    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    state = state.copyWith(busy: true, clearRefreshError: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'euicc.notif_process',
            params: {
              'slot': expectedSlot,
              'eid': expectedEid,
              'seq': seq,
              'remove_after': removeAfter,
              'no_reset': true,
              if (downloadProxy.isNotEmpty && downloadProxy != 'default')
                'download_proxy': downloadProxy,
            },
            targetScope: 'euicc:notif_proc:$seq',
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: const Duration(seconds: 70),
          );
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (ok: false, message: '会话已切换');
      }
      if (env != null &&
          env.ok &&
          ConnectionController.isDefinitiveWriteResponse(env)) {
        final msg = env.data['msg']?.toString() ?? '回执已上报';
        state = state.copyWith(lastMessage: msg);
        if (state.selectedSlot == expectedSlot) await loadOverview(force: false);
        return (ok: true, message: msg);
      }
      final err = env?.errorMessage ?? '回执上报失败或结果待核实';
      state = state.copyWith(refreshError: err);
      return (ok: false, message: err);
    } finally {
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false);
      }
    }
  }

  Future<({bool ok, String message})> removeNotification(
    String seq, {
    required String expectedDeviceId,
    required int expectedEpoch,
    required int expectedSlot,
    required String expectedEid,
    List<int?>? expectedNotifSeqs,
  }) async {
    if (!_isValidNotifSeqArg(seq)) {
      return (ok: false, message: '当前 lpac 不支持单独移除序号 0 或无效序号，请使用「清理全部」');
    }
    final ov = state.overview;
    if ((expectedSlot != 1 && expectedSlot != 2) ||
        state.selectedSlot != expectedSlot) {
      return (ok: false, message: '目标卡槽与当前选中卡槽不一致，操作已中止');
    }
    if (!_hasValidChipForSlot(ov, expectedSlot, expectedEid)) {
      return (ok: false, message: '芯片 EID 缺失或已变化，请刷新确认');
    }
    if (seq == 'all') {
      if (!ov!.notificationsOk) {
        return (ok: false, message: '回执列表未完整校验，请先刷新后再清理全部');
      }
      if (expectedNotifSeqs != null &&
          !_sameNotifSeqSnapshot(ov.notifications, expectedNotifSeqs)) {
        return (ok: false, message: '回执列表已变化，请重新刷新确认后再清理全部');
      }
    }
    if (state.busy || state.isDownloadLocked) {
      return (ok: false, message: '正在执行其他操作');
    }
    final sGen = _sessionGen;
    final wSeq = ++_writeSeq;
    state = state.copyWith(busy: true, clearRefreshError: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: 'euicc.notif_remove',
            params: {
              'slot': expectedSlot,
              'eid': expectedEid,
              'seq': seq,
              'no_reset': true,
            },
            targetScope: 'euicc:notif_rm:$seq',
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: const Duration(seconds: 40),
          );
      if (!_isSessionValid(sGen) || wSeq != _writeSeq) {
        return (ok: false, message: '会话已切换');
      }
      if (env != null &&
          env.ok &&
          ConnectionController.isDefinitiveWriteResponse(env)) {
        final msg = env.data['msg']?.toString() ?? '回执已移除';
        state = state.copyWith(lastMessage: msg);
        if (state.selectedSlot == expectedSlot) await loadOverview(force: false);
        return (ok: true, message: msg);
      }
      final err = env?.errorMessage ?? '回执移除失败或结果待核实';
      state = state.copyWith(refreshError: err);
      return (ok: false, message: err);
    } finally {
      if (_isSessionValid(sGen) && wSeq == _writeSeq) {
        state = state.copyWith(busy: false);
      }
    }
  }
}
