part of 'comm_page.dart';

mixin _CommCallCardsMixin on _CommPageStateBase {
  @override
  Widget _buildCellularCallCard({
    required BuildContext context,
    required VoWifiState voState,
    required CellularCallsSnapshot snap,
    required VoWifiController voCtrl,
  }) {
    final shown = snap.calls.first;
    final slotStale = voState.isCellularSlotStale(snap.slot);
    final canDtmf = snap.calls.length == 1 &&
        snap.hasUniqueValidIds &&
        shown.id != null &&
        shown.isEstablished &&
        !slotStale &&
        ref.read(connectionProvider).isAuthenticated;

    return Card(
      color: const Color(0xFF06B6D4).withValues(alpha: 0.12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.sim_card_rounded, color: Color(0xFF22D3EE)),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${shown.number} · ${shown.stateText}',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                      Text(
                        'SIM ${snap.slot} 蜂窝通话（共 ${snap.calls.length} 路）${slotStale ? ' · 状态已过期' : ''}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '刷新蜂窝通话',
                  onPressed: () => voCtrl.refreshCellularCalls(snap.slot),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '蜂窝通话音频经由基带链路，暂不支持 App 侧本地 PCM 录音。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11),
            ),
            if (snap.calls.length > 1) ...[
              const SizedBox(height: 6),
              const Text(
                '当前卡槽存在多路蜂窝通话，后端仅支持按槽发送按键，为防误发已禁用蜂窝 DTMF。',
                style: TextStyle(fontSize: 11, color: Color(0xFFF59E0B)),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: snap.calls
                    .map(
                      (c) => Chip(
                        label: Text(
                          '#${c.id ?? '?'} ${c.number}（${c.stateText}）',
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    )
                    .toList(),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFEF4444),
                      foregroundColor: Colors.white,
                    ),
                    onPressed: (voState.actionBusy ||
                            slotStale ||
                            !snap.hasUniqueValidIds ||
                            (snap.slot == 2 && !voState.isSim2CellularAllowed))
                        ? null
                        : () async {
                            final r = await voCtrl.hangupCellular(
                              slot: snap.slot,
                              expectedCallIds: snap.calls.map((c) => c.id!).toSet(),
                            );
                            if (!mounted) return;
                            ScaffoldMessenger.of(this.context).showSnackBar(
                              SnackBar(content: Text(r.message)),
                            );
                          },
                    icon: const Icon(Icons.call_end_rounded, size: 16),
                    label: Text('挂断 SIM ${snap.slot} 通话'),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: !canDtmf
                      ? null
                      : () => setState(() {
                            _showInCallDtmf = true;
                            _dtmfTargetKey = 'cell:${snap.slot}:${shown.id}';
                            _dtmfHistory = '';
                          }),
                  icon: const Icon(Icons.dialpad_rounded, size: 16),
                  label: const Text('拨号键盘'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget _buildActiveCallCard({
    required BuildContext context,
    required U30ConnectionState conn,
    required VoWifiState voState,
    required VoWifiAudioState audioState,
    required VoWifiLineStatus callLine,
    required VoWifiCallSnapshot call,
    required VoWifiController voCtrl,
    required VoWifiAudioController audioCtrl,
  }) {
    final recState = ref.watch(localCallRecorderProvider);
    final recCtrl = ref.read(localCallRecorderProvider.notifier);
    final bilingualState = ref.watch(bilingualProvider);
    final bilingualCtrl = ref.read(bilingualProvider.notifier);
    final audioBoundHere = audioState.isActive && audioState.callId == call.callId;
    final recordingHere = recState.isRecording && recState.callId == call.callId;
    final bilingualHere = bilingualState.isBoundTo(call.callId);
    final canOpenAudio = !voState.actionBusy &&
        voCtrl.isCallAudioReady(call.callId, lineId: callLine.lineId);
    final canDtmf =
        call.isEstablished && !callLine.voiceCallActive && conn.isAuthenticated;

    Future<void> toggleRecord() async {
      if (recordingHere) {
        final r = await recCtrl.stopAndFinalize();
        if (!mounted) return;
        ScaffoldMessenger.of(this.context)
            .showSnackBar(SnackBar(content: Text(r.message)));
        return;
      }
      if (!audioBoundHere) {
        ScaffoldMessenger.of(this.context).showSnackBar(
          const SnackBar(content: Text('请先连接手机语音后再开始本地录音')),
        );
        return;
      }
      if (audioState.rate != 8000 && audioState.rate != 16000) {
        ScaffoldMessenger.of(this.context).showSnackBar(
          const SnackBar(content: Text('语音采样率尚未协商完成，请稍后重试')),
        );
        return;
      }
      final r = await recCtrl.startRecording(
        callId: call.callId,
        peer: call.peer,
        lineLabel: callLine.displayLabel,
        sampleRate: audioState.rate,
        deviceId: conn.activeDeviceId ?? '',
        epoch: conn.sessionEpoch,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(this.context)
          .showSnackBar(SnackBar(content: Text(r.message)));
    }

    Future<void> toggleBilingual() async {
      if (bilingualHere) {
        bilingualCtrl.setPanelExpanded(true);
        return;
      }
      if (!bilingualState.config.hasActiveKey) {
        await showBilingualSettingsSheet(this.context);
        return;
      }
      if (!audioBoundHere) {
        ScaffoldMessenger.of(this.context).showSnackBar(
          const SnackBar(content: Text('请先连接手机语音后再开启双语同传')),
        );
        return;
      }
      final r = await bilingualCtrl.startSession(
        mode: BilingualReceiveMode.subtitlesOnly,
      );
      if (!mounted || r.ok) return;
      ScaffoldMessenger.of(this.context)
          .showSnackBar(SnackBar(content: Text(r.message)));
    }

    if (bilingualState.panelExpanded &&
        bilingualHere &&
        call.isEstablished &&
        !callLine.voiceCallActive) {
      return Consumer(
        builder: (context, scopedRef, _) {
          final speakState = scopedRef.watch(bilingualSpeakProvider);
          final speakCtrl = scopedRef.read(bilingualSpeakProvider.notifier);
          return BilingualCallView(
            peerLabel: call.peer.isNotEmpty ? call.peer : '未知号码',
            bilingualState: bilingualState,
            speakState: speakState,
            muted: audioState.muted,
            recordingHere: recordingHere,
            recordBusy: recState.busy,
            recordElapsedSec: recState.elapsedSec,
            route: audioState.route,
            routeError: audioState.error,
            onSelectMode: bilingualCtrl.setReceiveMode,
            onToggleSpeakArmed: () {
              if (speakState.isArmed) {
                speakCtrl.disarmSpeak();
              } else {
                speakCtrl.armSpeak();
              }
            },
            onPttPress: speakCtrl.pttPress,
            onPttRelease: speakCtrl.pttRelease,
            onObservePointerTimeStamp: speakCtrl.observePointerTimeStamp,
            onPttCancel: speakCtrl.pttCancel,
            onPttCancelPointer: (id) => speakCtrl.pttCancel(pointerId: id),
            onInterruptSpeak: speakCtrl.interrupt,
            onRetrySpeakConnect: speakCtrl.interrupt,
            onOpenSettings: () => showBilingualSettingsSheet(this.context),
            onCollapse: () {
              if (speakState.isBusyTurn) {
                speakCtrl.interrupt();
              } else if (speakState.isArmed) {
                speakCtrl.pttCancel();
              }
              bilingualCtrl.setPanelExpanded(false);
            },
            onStop: () {
              if (speakState.isArmed) speakCtrl.onParentSessionStopped();
              bilingualCtrl.stopSession(
                reason: '已关闭双语同传',
                flushNative: true,
              );
            },
            onToggleMute: audioBoundHere ? audioCtrl.toggleMute : null,
            onToggleRecord: toggleRecord,
            onHangup: voState.actionBusy
                ? null
                : () async {
                    final r = await voCtrl.hangupCall(
                      callId: call.callId,
                      lineId: callLine.lineId,
                    );
                    if (!mounted) return;
                    ScaffoldMessenger.of(this.context)
                        .showSnackBar(SnackBar(content: Text(r.message)));
                  },
            onOpenDtmf: !canDtmf
                ? null
                : () => setState(() {
                      _showInCallDtmf = true;
                      _dtmfTargetKey = 'vo:${callLine.lineId}:${call.callId}';
                      _dtmfHistory = '';
                    }),
            onToggleSpeaker: audioBoundHere
                ? () => audioCtrl.setRoute(
                      audioState.route == AudioRoute.speaker
                          ? AudioRoute.earpiece
                          : AudioRoute.speaker,
                    )
                : null,
          );
        },
      );
    }

    return Column(
      children: [
        CallHeroHeader(
          call: call,
          lineLabel: callLine.displayLabel,
          audioBoundHere: audioBoundHere,
          recordingHere: recordingHere,
          elapsedSec: recState.elapsedSec,
        ),
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (callLine.voiceCallActive) ...[
                  const Text(
                    '当前通话正在自动录音，人工双向语音已互斥锁定。',
                    style: TextStyle(fontSize: 12, color: Color(0xFFF59E0B)),
                  ),
                  const SizedBox(height: 10),
                ],
                if (call.isEstablished && !callLine.voiceCallActive) ...[
                  CallRecordMuteHeader(
                    recordingHere: recordingHere,
                    recordBusy: recState.busy,
                    elapsedSec: recState.elapsedSec,
                    audioBoundHere: audioBoundHere,
                    muted: audioState.muted,
                    bilingualActive: bilingualHere,
                    onToggleBilingual: toggleBilingual,
                    onToggleRecord: toggleRecord,
                    onToggleMute: audioCtrl.toggleMute,
                  ),
                  if (audioBoundHere || audioState.error != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      audioState.statusText,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: audioState.error != null
                            ? const Color(0xFFFB7185)
                            : const Color(0xFF10B981),
                      ),
                    ),
                  ],
                  if (audioBoundHere) ...[
                    const SizedBox(height: 8),
                    AudioRouteRow(
                      audioState: audioState,
                      onSelectRoute: audioCtrl.setRoute,
                    ),
                  ],
                  const SizedBox(height: 12),
                ],
                if (call.isEstablished &&
                    !callLine.voiceCallActive &&
                    ref.exists(bilingualSpeakProvider))
                  SpeakLockedBannerSlot(callId: call.callId),
                if (call.isRinging && !callLine.voiceCallActive) ...[
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: voState.actionBusy
                              ? null
                              : () async {
                                  final r = await voCtrl.answerCall(
                                    callId: call.callId,
                                    lineId: callLine.lineId,
                                  );
                                  if (!mounted) return;
                                  ScaffoldMessenger.of(this.context)
                                      .showSnackBar(
                                    SnackBar(content: Text(r.message)),
                                  );
                                },
                          icon: const Icon(Icons.call_rounded, size: 16),
                          label: const Text('接听'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: voState.actionBusy
                              ? null
                              : () async {
                                  final r = await voCtrl.rejectCall(
                                    callId: call.callId,
                                    lineId: callLine.lineId,
                                  );
                                  if (!mounted) return;
                                  ScaffoldMessenger.of(this.context)
                                      .showSnackBar(
                                    SnackBar(content: Text(r.message)),
                                  );
                                },
                          icon: const Icon(Icons.call_end_rounded, size: 16),
                          label: const Text('拒接'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],
                Row(
                  children: [
                    if (call.isEstablished && !callLine.voiceCallActive) ...[
                      Expanded(
                        child: audioBoundHere
                            ? OutlinedButton(
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(horizontal: 6),
                                ),
                                onPressed: () => audioCtrl.disconnect(
                                  sendRemoteClose: true,
                                  reason: '已断开手机语音（运营商通话仍保持）',
                                ),
                                child: const Text('断开语音', style: TextStyle(fontSize: 12)),
                              )
                            : FilledButton.tonal(
                                style: FilledButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(horizontal: 6),
                                ),
                                onPressed: !canOpenAudio
                                    ? null
                                    : () async {
                                        final r = await audioCtrl.connect(
                                          callId: call.callId,
                                          expectedDeviceId: conn.activeDeviceId ?? '',
                                          expectedEpoch: conn.sessionEpoch,
                                          voiceCallActive: callLine.voiceCallActive,
                                          callEstablished: call.isEstablished,
                                          isCallStillAudioReady: () =>
                                              voCtrl.isCallAudioReady(
                                            call.callId,
                                            lineId: callLine.lineId,
                                          ),
                                        );
                                        if (!mounted || r.ok) return;
                                        ScaffoldMessenger.of(this.context)
                                            .showSnackBar(
                                          SnackBar(content: Text(r.message)),
                                        );
                                      },
                                child: const Text('连接语音', style: TextStyle(fontSize: 12)),
                              ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFFEF4444),
                          foregroundColor: Colors.white,
                          minimumSize: const Size(0, 44),
                        ),
                        onPressed: voState.actionBusy
                            ? null
                            : () async {
                                final r = await voCtrl.hangupCall(
                                  callId: call.callId,
                                  lineId: callLine.lineId,
                                );
                                if (!mounted) return;
                                ScaffoldMessenger.of(this.context).showSnackBar(
                                  SnackBar(content: Text(r.message)),
                                );
                              },
                        icon: const Icon(Icons.call_end_rounded, size: 17),
                        label: Text(callLine.voiceCallActive ? '结束此路录音' : '挂断通话'),
                      ),
                    ),
                    if (call.isEstablished && !callLine.voiceCallActive) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                          ),
                          onPressed: !canDtmf
                              ? null
                              : () => setState(() {
                                    _showInCallDtmf = true;
                                    _dtmfTargetKey =
                                        'vo:${callLine.lineId}:${call.callId}';
                                    _dtmfHistory = '';
                                  }),
                          child: const Text('拨号键盘', style: TextStyle(fontSize: 12)),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
