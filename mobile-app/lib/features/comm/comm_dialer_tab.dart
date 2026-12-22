part of 'comm_page.dart';

mixin _CommDialerTabMixin on _CommPageStateBase {
  List<DialLineOption> _buildDialLines(VoWifiState voState) {
    final bundle = voState.bundle;
    final out = <DialLineOption>[];
    if (bundle != null) {
      for (final l in bundle.lines) {
        if (l.lineId.isEmpty && !bundle.serviceActive) continue;
        final blocked =
            !bundle.serviceActive || !l.registered || bundle.multiBlocked || l.multiBlocked;
        out.add(
          DialLineOption(
            id: l.lineId.isNotEmpty ? 'vo:${l.lineId}' : 'vo:primary',
            label: l.displayLabel,
            isVoWifi: true,
            slot: l.slot ?? 2,
            lineId: l.lineId,
            phone: l.msisdn,
            registered: l.registered,
            blocked: blocked,
            blockedReason: (bundle.multiBlocked || l.multiBlocked)
                ? '副卡切换待核对'
                : (!bundle.serviceActive
                    ? 'VoWiFi 服务已停止'
                    : (!l.registered ? 'VoWiFi 未注册' : '')),
          ),
        );
      }
    }
    out.add(
      const DialLineOption(
        id: 'cell:1',
        label: 'SIM 1 蜂窝',
        isVoWifi: false,
        slot: 1,
        registered: true,
      ),
    );
    final sim2Blocked = !voState.isSim2CellularAllowed;
    out.add(
      DialLineOption(
        id: 'cell:2',
        label: 'SIM 2 蜂窝',
        isVoWifi: false,
        slot: 2,
        registered: !sim2Blocked,
        blocked: sim2Blocked,
        blockedReason: bundle?.sim2StandbyActive == true
            ? 'SIM 2 处于双待仅接收保护模式'
            : '未能确认 SIM 2 双待保护状态',
      ),
    );
    return out;
  }

  Widget _buildVoWifiPlaceholder() {
    return VoWifiControlPanel(onOpenConfig: widget.onOpenConfig);
  }

  void _resetInCallDtmf() {
    if (!_showInCallDtmf && _dtmfHistory.isEmpty && _dtmfTargetKey == null) {
      return;
    }
    setState(() {
      _showInCallDtmf = false;
      _dtmfHistory = '';
      _dtmfTargetKey = null;
    });
  }

  Widget _buildSmartphoneDialer() {
    final conn = ref.watch(connectionProvider);
    final voState = ref.watch(vowifiProvider);
    final audioState = ref.watch(vowifiAudioProvider);
    final recState = ref.watch(localCallRecorderProvider);
    final voCtrl = ref.read(vowifiProvider.notifier);
    final audioCtrl = ref.read(vowifiAudioProvider.notifier);
    final bundle = voState.bundle;
    final lines = _buildDialLines(voState);
    final selectedMissing = _selectedDialLineId != null &&
        !lines.any((l) => l.id == _selectedDialLineId);
    final activeLine = _selectedDialLineId != null
        ? (selectedMissing
            ? null
            : lines.firstWhere((l) => l.id == _selectedDialLineId))
        : (lines.where((l) => !l.blocked).firstOrNull ?? lines.firstOrNull);

    final focused = ref.watch(focusedVoWifiCallProvider);
    VoWifiLineStatus? callLine;
    var suppressFallback = false;
    if (focused != null) {
      final matchedFocus =
          bundle?.findLineByCall(focused.callId, lineId: focused.lineId);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (ref.read(focusedVoWifiCallProvider) == focused) {
          ref.read(focusedVoWifiCallProvider.notifier).state = null;
          if (matchedFocus != null) {
            setState(() {
              _selectedVoCallId = focused.callId;
              _selectedVoLineId = matchedFocus.lineId;
              _suppressVoCallFallback = false;
            });
          } else {
            setState(() {
              _selectedVoCallId = null;
              _selectedVoLineId = null;
              _suppressVoCallFallback = true;
            });
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('目标来电已结束或状态已变化')),
            );
          }
        }
      });
      if (matchedFocus != null) {
        callLine = matchedFocus;
      } else {
        suppressFallback = true;
      }
    }
    if (!suppressFallback && !_suppressVoCallFallback && callLine == null) {
      if (_selectedVoCallId != null) {
        callLine = bundle?.findLineByCall(
          _selectedVoCallId!,
          lineId: _selectedVoLineId ?? '',
        );
      }
      callLine ??= bundle?.actionableRingingLine ?? bundle?.activeCallLine;
    } else if (!suppressFallback &&
        _suppressVoCallFallback &&
        callLine == null &&
        _selectedVoCallId != null) {
      callLine = bundle?.findLineByCall(
        _selectedVoCallId!,
        lineId: _selectedVoLineId ?? '',
      );
    }

    final activeCall = callLine?.activeCall;
    final allRinging =
        bundle?.actionableRingingLines ?? const <VoWifiLineStatus>[];
    bool isSameVoTarget(VoWifiLineStatus l) =>
        callLine != null &&
        activeCall != null &&
        l.lineId == callLine.lineId &&
        l.activeCall?.callId == activeCall.callId;
    final otherRingingCandidates = [
      for (final l in allRinging)
        if (!isSameVoTarget(l)) l,
    ];
    VoWifiLineStatus? otherRinging;
    if (otherRingingCandidates.isNotEmpty) {
      final curIdx = allRinging.indexWhere(isSameVoTarget);
      if (curIdx >= 0) {
        otherRinging = allRinging[(curIdx + 1) % allRinging.length];
        if (isSameVoTarget(otherRinging)) {
          otherRinging = otherRingingCandidates.first;
        }
      } else {
        otherRinging = otherRingingCandidates.first;
      }
    }

    final cellSnap = voState.cellularCalls;
    final hasCellularCall = cellSnap != null && cellSnap.calls.isNotEmpty;
    final cellSlotStale =
        cellSnap != null && voState.isCellularSlotStale(cellSnap.slot);
    CellularCallItem? activeCellCall;
    if (hasCellularCall &&
        cellSnap.calls.length == 1 &&
        cellSnap.hasUniqueValidIds) {
      activeCellCall = cellSnap.calls.first;
    }
    final hasVoCall = callLine != null && activeCall != null;
    final hasAnyCall = hasVoCall || hasCellularCall;
    final pending = voState.pendingDial;
    final pendingCell = voState.pendingCellularDial;

    final banners = <Widget>[
      if (!conn.isAuthenticated)
        _inlineBanner(
          color: const Color(0xFFF59E0B),
          icon: Icons.hub_outlined,
          text: '登录后即可使用 VoWiFi / 蜂窝拨号与语音通话',
          actionLabel: '配置连接',
          onAction: widget.onOpenConfig,
        ),
      if (selectedMissing && !hasAnyCall)
        _inlineBanner(
          color: const Color(0xFFF59E0B),
          icon: Icons.warning_amber_rounded,
          text: '之前选择的呼出线路已下线，请重新选择后再拨号。',
        ),
      if (pending != null && activeCall == null)
        _inlineBanner(
          color: pending.timedOut
              ? const Color(0xFFFB7185)
              : const Color(0xFFF59E0B),
          icon: pending.timedOut
              ? Icons.report_problem_outlined
              : Icons.hourglass_top_rounded,
          text: pending.timedOut
              ? '拨号核实超时（${pending.to}），请确认通话状态后再解除。'
              : '上次拨号待确认（${pending.to}），请勿重拨。',
          actionLabel: pending.timedOut ? '已知晓并解除' : '立即查询',
          onAction: pending.timedOut
              ? voCtrl.dismissPendingDial
              : voCtrl.refreshStatus,
        ),
      if (pendingCell != null && !hasCellularCall)
        _inlineBanner(
          color: pendingCell.timedOut
              ? const Color(0xFFFB7185)
              : const Color(0xFFF59E0B),
          icon: pendingCell.timedOut
              ? Icons.report_problem_outlined
              : Icons.hourglass_top_rounded,
          text: pendingCell.timedOut
              ? 'SIM ${pendingCell.slot} 拨号超时（${pendingCell.number}），请确认后解除。'
              : 'SIM ${pendingCell.slot} 拨号待确认（${pendingCell.number}）。',
          actionLabel: pendingCell.timedOut ? '已知晓并解除' : '立即查询',
          onAction: pendingCell.timedOut
              ? voCtrl.dismissPendingCellularDial
              : () => voCtrl.refreshCellularCalls(pendingCell.slot),
        ),
      if (otherRinging != null && otherRinging.activeCall != null)
        _inlineBanner(
          color: const Color(0xFF10B981),
          icon: Icons.ring_volume_rounded,
          text: otherRingingCandidates.length > 1
              ? '另有 ${otherRingingCandidates.length} 路来电振铃中，下一路：${otherRinging.activeCall!.peer}（${otherRinging.displayLabel}）'
              : '另一路来电振铃中：${otherRinging.activeCall!.peer}（${otherRinging.displayLabel}）',
          actionLabel: otherRingingCandidates.length > 1 ? '切换下一路' : '切换查看',
          onAction: () {
            final targetCallId = otherRinging!.activeCall!.callId;
            final targetLineId = otherRinging.lineId;
            ref.read(focusedVoWifiCallProvider.notifier).state = (
              callId: targetCallId,
              lineId: targetLineId,
            );
          },
        ),
    ];

    // Live explicit DTMF target validation prevents cross-channel misrouting on dual calls.
    final voTargetKey = hasVoCall &&
            activeCall.isEstablished &&
            !callLine.voiceCallActive &&
            conn.isAuthenticated
        ? 'vo:${callLine.lineId}:${activeCall.callId}'
        : null;
    final cellTargetKey = hasCellularCall &&
            cellSnap.calls.length == 1 &&
            cellSnap.hasUniqueValidIds &&
            activeCellCall != null &&
            activeCellCall.id != null &&
            activeCellCall.isEstablished &&
            !cellSlotStale &&
            conn.isAuthenticated
        ? 'cell:${cellSnap.slot}:${activeCellCall.id}'
        : null;
    final dtmfIsVo =
        _showInCallDtmf && _dtmfTargetKey != null && _dtmfTargetKey == voTargetKey;
    final dtmfIsCell = _showInCallDtmf &&
        !dtmfIsVo &&
        _dtmfTargetKey != null &&
        _dtmfTargetKey == cellTargetKey;

    if (_showInCallDtmf && !dtmfIsVo && !dtmfIsCell) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _showInCallDtmf) _resetInCallDtmf();
      });
    }

    if (dtmfIsVo || dtmfIsCell) {
      final peerLabel = dtmfIsVo
          ? (activeCall!.peer.isNotEmpty ? activeCall.peer : '未知号码')
          : activeCellCall!.number;
      final targetLabel =
          dtmfIsVo ? callLine!.displayLabel : 'SIM ${cellSnap!.slot} 蜂窝';
      final recSec = dtmfIsVo &&
              recState.isRecording &&
              recState.callId == activeCall!.callId
          ? recState.elapsedSec
          : null;
      return AdaptiveDialpadLayout(
        isDtmfMode: true,
        bannerCount: 0,
        topArea: InCallDtmfHeaderBar(
          peerLabel: peerLabel,
          targetLabel: targetLabel,
          recordingSec: recSec,
          onHangup: voState.actionBusy
              ? null
              : () async {
                  final r = dtmfIsVo
                      ? await voCtrl.hangupCall(
                          callId: activeCall!.callId,
                          lineId: callLine!.lineId,
                        )
                      : await voCtrl.hangupCellular(
                          slot: cellSnap!.slot,
                          expectedCallIds:
                              cellSnap.calls.map((c) => c.id!).toSet(),
                        );
                  if (!mounted) return;
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text(r.message)));
                },
          onClose: _resetInCallDtmf,
        ),
        displayText: _dtmfHistory,
        emptyPlaceholder: '点击下方发送按键音',
        subtitleText: '已发送 ${_dtmfHistory.length} 位（与待机号码隔离）',
        onDigitTap: (digit) async {
          final r = dtmfIsVo
              ? await voCtrl.sendVoWifiDtmf(
                  callId: activeCall!.callId,
                  lineId: callLine!.lineId,
                  digits: digit,
                )
              : await voCtrl.sendCellularDtmf(
                  slot: cellSnap!.slot,
                  digits: digit,
                  expectedCallId: activeCellCall!.id,
                );
          if (!mounted) return;
          if (r.ok) {
            final next = _dtmfHistory + digit;
            setState(() => _dtmfHistory =
                next.length > 24 ? next.substring(next.length - 24) : next);
          } else {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(r.message)));
          }
        },
        leftActionLabel: '清屏',
        onLeftAction: _dtmfHistory.isEmpty
            ? null
            : () => setState(() => _dtmfHistory = ''),
        centerButton: SizedBox(
          width: 60,
          height: 60,
          child: FloatingActionButton(
            heroTag: 'u30_dtmf_hangup_btn',
            backgroundColor: const Color(0xFFEF4444),
            foregroundColor: Colors.white,
            shape: const CircleBorder(),
            onPressed: voState.actionBusy
                ? null
                : () async {
                    final r = dtmfIsVo
                        ? await voCtrl.hangupCall(
                            callId: activeCall!.callId,
                            lineId: callLine!.lineId,
                          )
                        : await voCtrl.hangupCellular(
                            slot: cellSnap!.slot,
                            expectedCallIds:
                                cellSnap.calls.map((c) => c.id!).toSet(),
                          );
                    if (!mounted) return;
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text(r.message)));
                  },
            child: const Icon(Icons.call_end_rounded, size: 26),
          ),
        ),
        rightWidget: TextButton(
          onPressed: _resetInCallDtmf,
          child: const Text('返回', style: TextStyle(fontWeight: FontWeight.w600)),
        ),
      );
    }

    if (hasAnyCall) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
        child: Column(
          children: [
            ...banners,
            if (hasVoCall) ...[
              _buildActiveCallCard(
                context: context,
                conn: conn,
                voState: voState,
                audioState: audioState,
                callLine: callLine,
                call: activeCall,
                voCtrl: voCtrl,
                audioCtrl: audioCtrl,
              ),
              if (hasCellularCall) const SizedBox(height: 12),
            ],
            if (hasCellularCall)
              _buildCellularCallCard(
                context: context,
                voState: voState,
                snap: cellSnap,
                voCtrl: voCtrl,
              ),
          ],
        ),
      );
    }

    final dialBlocked = !conn.isAuthenticated ||
        voState.actionBusy ||
        voState.pendingDialCheck ||
        voState.pendingCellularDial != null ||
        activeLine == null;
    final subHint = activeLine == null
        ? '点击上方选择呼出线路'
        : (activeLine.blocked
            ? '当前线路不可用，点击上方切换'
            : '点击下方拨打 · 长按 0 输入 +');

    return AdaptiveDialpadLayout(
      isDtmfMode: false,
      bannerCount: banners.length,
      topArea: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ...banners,
          DialerLineCapsuleRow(
            activeLine: activeLine,
            lineCount: lines.length,
            recordingsCount: recState.items.length,
            onOpenLinePicker: () => showDialerLinePickerSheet(
              context: context,
              lines: lines,
              selectedLineId: activeLine?.id,
              expectedDeviceId: conn.activeDeviceId ?? '',
              expectedEpoch: conn.sessionEpoch,
              onSelectLine: (id) => setState(() => _selectedDialLineId = id),
              onManageVoWifi: () => _setSubTab(_CommTab.vowifi),
            ),
            onOpenRecordings: () => showLocalCallRecordingsSheet(context),
          ),
        ],
      ),
      displayText: _dialNumber,
      emptyPlaceholder: '输入号码',
      subtitleText: subHint,
      onDigitTap: _appendDigit,
      onZeroLongPress: () => _appendDigit('+'),
      leftActionLabel: _dialNumber.isEmpty ? '+ 国际' : '清空',
      onLeftAction: _dialNumber.isEmpty
          ? () => _appendDigit('+')
          : () => setState(() => _dialNumber = ''),
      centerButton: SizedBox(
        width: 60,
        height: 60,
        child: FloatingActionButton(
          heroTag: 'u30_dial_call_btn',
          backgroundColor: const Color(0xFF10B981),
          foregroundColor: const Color(0xFF052E16),
          shape: const CircleBorder(),
          onPressed: dialBlocked ? null : () => _onDialPressed(activeLine),
          child: const Icon(Icons.call_rounded, size: 28),
        ),
      ),
      rightWidget: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: _dialNumber.isEmpty ? null : _backspace,
        onLongPress:
            _dialNumber.isEmpty ? null : () => setState(() => _dialNumber = ''),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(
            Icons.backspace_outlined,
            size: 22,
            color: _dialNumber.isEmpty
                ? Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: 0.45)
                : null,
          ),
        ),
      ),
    );
  }
}
