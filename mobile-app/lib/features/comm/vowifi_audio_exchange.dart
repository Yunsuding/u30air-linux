part of 'vowifi_audio_session.dart';

mixin _VoWifiAudioExchangeMixin on _VoWifiAudioControllerBase {
  void _scheduleNextExchange(int gen, Duration delay) {
    _exchangeTimer?.cancel();
    if (!_isCurrent(gen)) return;
    _exchangeTimer = Timer(delay, () {
      _fireAndForget(_runExchangeOnce(gen));
    });
  }

  Future<void> _runExchangeOnce(int gen) async {
    if (!_isCurrent(gen)) return;
    try {
      final guard = _callReadyGuard;
      if (guard != null && !guard()) {
        await disconnect(sendRemoteClose: false, reason: '通话已结束或进入录音状态，语音已断开');
        return;
      }

      final started = Stopwatch()..start();
      final rate = _boundRate;
      final maxBytes =
          (rate ~/ 50) * 2 * 8; // 8x 20ms frames = 160ms (<= 200ms server cap)
      final maxB64Len = rate == 8000 ? 4268 : 8536;
      final maxDownB64Len = rate == 8000 ? 12800 : 25600;
      final maxDownBytes = (rate ~/ 50) * 2 * 20;

      final muteVer = _muteVersion;
      final capturedRouteEpoch = _routeEpoch;
      final capturedRouteSafe = !_routePaused && !_unverifiedRoute(state.route);
      final capturedBilingualGen = ref.exists(bilingualProvider)
          ? ref.read(bilingualProvider.notifier).activeGen
          : null;
      final speakCtrlBefore = ref.exists(bilingualSpeakProvider)
          ? ref.read(bilingualSpeakProvider.notifier)
          : null;
      final capturedSpeakArmed = speakCtrlBefore?.isArmed ?? false;
      final capturedPolicyEpoch = currentGlobalUplinkPolicyEpoch();
      final capturedSpeakTurnGen = speakCtrlBefore?.speakTurnGen ?? -1;
      final capturedSpeakPhase =
          speakCtrlBefore?.phase ?? BilingualSpeakPhase.off;
      String pcmOut = '';
      Uint8List? candidateUplink;
      final drainSer = micDrainSerializerFor(_engine);
      final clock = ref.read(monotonicClockProvider);
      if (!_mutedFlag) {
        if (!capturedSpeakArmed) {
          final scrubGen = pendingMicFifoScrubGenFor(gen);
          if (scrubGen != null) {
            bool scrubValid() => _isCurrent(gen) && pendingMicFifoScrubGenFor(gen) == scrubGen && currentGlobalUplinkPolicyEpoch() == capturedPolicyEpoch && !(ref.exists(bilingualSpeakProvider) && ref.read(bilingualSpeakProvider.notifier).isArmed);
            final ok = await scrubNativeMicFifoBounded(drain: (cap) => _engine.drainMicPcm(maxBytes: cap), sampleRateHz: rate, serializer: drainSer, shouldContinue: scrubValid);
            if (!_isCurrent(gen)) return;
            if (ok && scrubValid()) clearPendingMicFifoScrub(gen, expectedScrubGen: scrubGen);
          } else {
            final rawMic = await drainSer.runSerialized(() => _engine.drainMicPcm(maxBytes: maxBytes), timeout: const Duration(milliseconds: 600));
            if (!_isCurrent(gen)) return;
            if (!_mutedFlag && _muteVersion == muteVer && rawMic.isNotEmpty) {
              final usable = min(rawMic.length - (rawMic.length % 2), maxBytes);
              if (usable > 0) {
                final slice = usable == rawMic.length ? rawMic : Uint8List.sublistView(rawMic, 0, usable);
                final encoded = base64Encode(slice);
                if (encoded.length <= maxB64Len) {
                  pcmOut = encoded;
                  candidateUplink = Uint8List.fromList(slice);
                }
              }
            }
          }
        } else if (capturedSpeakPhase == BilingualSpeakPhase.capturing && (speakCtrlBefore?.isCaptureReady ?? false)) {
          var myDrainSeq = 0, drainStartMs = 0;
          final rawMic = await drainSer.runSerialized(
            () => _engine.drainMicPcm(maxBytes: maxBytes),
            timeout: const Duration(milliseconds: 500),
            onStarted: (s) { myDrainSeq = s; drainStartMs = clock.elapsedMs; },
          );
          final drainEndMs = clock.elapsedMs;
          if (!_isCurrent(gen)) return;
          if (!_mutedFlag && _muteVersion == muteVer && rawMic.isNotEmpty) {
            try {
              speakCtrlBefore?.ingestMicPcm(
                callId: _boundCallId, streamId: _boundStreamId, audioGen: gen, turnGen: capturedSpeakTurnGen,
                policyEpoch: capturedPolicyEpoch, routeEpoch: capturedRouteEpoch, sampleRate: rate, rawMicPcm: rawMic,
                drainSeq: myDrainSeq, drainStartedMs: drainStartMs, drainEndedMs: drainEndMs,
              );
            } on Object {
              // Isolate Session B capture failures from carrier call audio.
            }
          }
        } else if (capturedSpeakPhase != BilingualSpeakPhase.capturing) {
          try {
            final discarded = await drainSer.runSerialized(() => _engine.drainMicPcm(maxBytes: maxBytes), timeout: const Duration(milliseconds: 400));
            zeroUint8List(discarded);
          } on PlatformException catch (e) {
            if (e.code == 'AUDIO_IO_FAILED') rethrow;
          } on Object {
            // Non-capturing armed uplink is always empty.
          }
          if (!_isCurrent(gen)) return;
        }
      } else {
        await drainSer.runSerialized(() => _engine.drainMicPcm(maxBytes: 0), timeout: const Duration(milliseconds: 600));
        if (!_isCurrent(gen)) return;
      }

      final boundCallId = _boundCallId;
      final boundStreamId = _boundStreamId;
      final boundDeviceId = _boundDeviceId;
      final boundEpoch = _boundEpoch;
      Uint8List? committedUplink;
      bool committedFromSpeak = false;

      final env = await ref.read(connectionProvider.notifier).executeRealtimeRpc(
            rpcMethod: 'vowifi.audio',
            params: {
              'action': 'exchange',
              'call_id': boundCallId,
              'stream_id': boundStreamId,
              'pcm': '',
            },
            expectedDeviceId: boundDeviceId,
            expectedEpoch: boundEpoch,
            receiveTimeout: const Duration(milliseconds: 1800),
            preDispatchGuard: () =>
                (!_isCurrent(gen) ||
                        (_callReadyGuard != null && !_callReadyGuard!()))
                    ? '通话已结束，停止音频交换'
                    : null,
            buildParamsBeforeSend: () {
              // Codex R1 P0-2: global uplinkPolicyEpoch closes off->armed->off ABA race.
              final baseOk = _isCurrent(gen) &&
                  !_mutedFlag &&
                  _muteVersion == muteVer &&
                  _routeEpoch == capturedRouteEpoch &&
                  currentGlobalUplinkPolicyEpoch() == capturedPolicyEpoch;
              final liveSpeak = ref.exists(bilingualSpeakProvider)
                  ? ref.read(bilingualSpeakProvider.notifier)
                  : null;
              final liveArmed = liveSpeak?.isArmed ?? false;
              String sendPcm = '';
              committedUplink = null;
              committedFromSpeak = false;
              if (baseOk) {
                if (!capturedSpeakArmed) {
                  if (!liveArmed && !hasPendingMicFifoScrubFor(gen) && pcmOut.isNotEmpty) {
                    sendPcm = pcmOut;
                    committedUplink = candidateUplink;
                  }
                } else if (capturedSpeakPhase == BilingualSpeakPhase.injecting &&
                    liveArmed &&
                    liveSpeak!.phase == BilingualSpeakPhase.injecting &&
                    liveSpeak.speakTurnGen == capturedSpeakTurnGen) {
                  // Codex R1 P1-5: dequeue strictly at commit time inside buildParamsBeforeSend.
                  try {
                    final inj = liveSpeak.takeInjectedUplinkPcm(
                      callId: boundCallId,
                      streamId: boundStreamId,
                      audioGen: gen,
                      turnGen: capturedSpeakTurnGen,
                      sampleRate: rate,
                      maxFrameBytes: maxBytes,
                    );
                    if (inj.isNotEmpty && inj.length.isEven && inj.length <= maxBytes) {
                      final encoded = base64Encode(inj);
                      if (encoded.length <= maxB64Len) {
                        sendPcm = encoded;
                        committedUplink = Uint8List.fromList(inj);
                        committedFromSpeak = true;
                      }
                    }
                  } on Object {
                    sendPcm = '';
                    committedUplink = null;
                    committedFromSpeak = false;
                  }
                }
              }
              return {
                'action': 'exchange',
                'call_id': boundCallId,
                'stream_id': boundStreamId,
                'pcm': sendPcm,
              };
            },
          );

      if (!_isCurrent(gen)) return;

      if (env != null && env.ok) {
        final guardAfterExchange = _callReadyGuard;
        if (guardAfterExchange != null && !guardAfterExchange()) {
          await disconnect(
            sendRemoteClose: false,
            reason: '通话已结束或进入录音状态，语音已断开',
          );
          return;
        }
        final respRate = _parseExactRate(env.data['rate']);
        if (respRate != rate) {
          await disconnect(
            sendRemoteClose: true,
            reason: '通话音频格式已切换（$rate → ${respRate ?? '未知'} Hz），请重新连接语音',
          );
          return;
        }
        _failures = 0;
        final downB64 = env.data['pcm']?.toString() ?? '';
        Uint8List? receivedDownlink;
        final routeWarningActive = !capturedRouteSafe ||
            _routePaused ||
            _unverifiedRoute(state.route) ||
            _routeEpoch != capturedRouteEpoch;
        if (!routeWarningActive &&
            downB64.isNotEmpty &&
            downB64.length <= maxDownB64Len) {
          try {
            final bytes = base64Decode(downB64);
            if (bytes.isNotEmpty &&
                bytes.length.isEven &&
                bytes.length <= maxDownBytes) {
              receivedDownlink = bytes;
            }
          } on FormatException {
            // Drop corrupt downlink packet without killing established voice stream.
          }
        }
        if (!_isCurrent(gen)) return;
        if (capturedSpeakArmed &&
            capturedSpeakPhase == BilingualSpeakPhase.injecting &&
            ref.exists(bilingualSpeakProvider)) {
          ref.read(bilingualSpeakProvider.notifier).recordCommittedUplink(
                turnGen: capturedSpeakTurnGen,
                sentBytes: committedFromSpeak ? (committedUplink?.length ?? 0) : 0,
              );
        }
        // Record immutable snapshot of what actually passed buildParamsBeforeSend (Codex P1-5).
        if (committedUplink != null || receivedDownlink != null) {
          ref.read(localCallRecorderProvider.notifier).appendFrame(
                callId: boundCallId,
                sampleRate: rate,
                uplinkPcm: committedUplink,
                downlinkPcm: receivedDownlink,
              );
        }
        if (!routeWarningActive &&
            !isSpeakerPttPlaybackPausedFor(gen) &&
            receivedDownlink != null) {
          var handledByWhisper = false;
          if (ref.exists(bilingualProvider) && capturedBilingualGen != null) {
            final bCtrl = ref.read(bilingualProvider.notifier);
            if (bCtrl.activeGen == capturedBilingualGen) {
              try {
                handledByWhisper = bCtrl.handleDownlinkPcm(
                  callId: boundCallId,
                  streamId: boundStreamId,
                  audioGen: gen,
                  routeEpoch: capturedRouteEpoch,
                  sampleRate: rate,
                  rawPeerPcm: receivedDownlink,
                  routeSafe: !_routePaused &&
                      !_unverifiedRoute(state.route) &&
                      _routeEpoch == capturedRouteEpoch,
                );
              } on Object {
                handledByWhisper = false;
                try {
                  bCtrl.stopSession(
                    reason: sanitizeBilingualError(
                      BilingualErrorKind.protocolError,
                    ),
                    errorKind: BilingualErrorKind.protocolError,
                    flushNative: false,
                  );
                } on Object {
                  // Never let bilingual failure interrupt the voice call exchange.
                }
              }
            }
          }
          if (!handledByWhisper &&
              !_routePaused &&
              !_unverifiedRoute(state.route) &&
              _routeEpoch == capturedRouteEpoch) {
            await _engine.playDownlinkPcm(receivedDownlink);
          }
        }
        if (!_isCurrent(gen)) return;
        final keepRouteWarning =
            _routePaused || _unverifiedRoute(state.route);
        final stats = VoWifiAudioStats.fromJson(env.data, rate);
        final parts = <String>[
          _mutedFlag ? '已静音' : '麦克风开启',
          '收${stats.rxPackets}/发${stats.txPackets}',
          if (stats.codec.isNotEmpty) stats.codec,
          if (stats.jitterMs != null) '抖动 ${stats.jitterMs}ms',
        ];
        state = state.copyWith(
          phase: VoWifiAudioPhase.connected,
          muted: _mutedFlag,
          stats: stats,
          statusText:
              keepRouteWarning ? '路由待确认（下行已暂停）' : parts.join(' · '),
          clearError: !keepRouteWarning,
        );
        final elapsed = started.elapsedMilliseconds;
        final waitMs = max(0, _targetCycleMs - elapsed);
        _scheduleNextExchange(gen, Duration(milliseconds: waitMs));
        return;
      }

      if (committedFromSpeak && ref.exists(bilingualSpeakProvider)) {
        ref.read(bilingualSpeakProvider.notifier).onInjectedUplinkOutcomeUnknown(
              turnGen: capturedSpeakTurnGen,
            );
      }

      if (env != null &&
          (env.preDispatchRejected ||
              env.httpStatus == 401 ||
              env.httpStatus == 403 ||
              env.errorKind == ApiErrorKind.unauthorized ||
              env.errorKind == ApiErrorKind.forbidden)) {
        await disconnect(
          sendRemoteClose: false,
          reason: env.errorMessage ?? '语音会话已失效',
        );
        return;
      }

      final errText = env?.errorMessage ?? '';
      final isTransient = (env != null && env.httpStatus > 0)
          ? (env.httpStatus >= 500 ||
              env.httpStatus == 408 ||
              env.httpStatus == 429)
          : (env == null || _transientMsgRe.hasMatch(errText));

      if (isTransient && _failures < _maxTransientRetries) {
        _failures++;
        state = state.copyWith(
          phase: VoWifiAudioPhase.reconnecting,
          statusText: '网络抖动，重试中 ($_failures/$_maxTransientRetries)…',
        );
        _scheduleNextExchange(gen, Duration(milliseconds: 120 * _failures));
        return;
      }

      await disconnect(
        sendRemoteClose: false,
        reason: isTransient
            ? '语音连接因网络连续超时已断开（运营商通话仍保持）'
            : (errText.isNotEmpty ? '语音已断开：$errText' : '语音已断开，请重新连接'),
      );
    } on Object catch (e) {
      if (_isCurrent(gen)) {
        await disconnect(
          sendRemoteClose: true,
          reason: '本地语音通道异常，已断开手机语音（运营商通话仍保持）：$e',
        );
      }
    }
  }

  Future<void> toggleMute() async {
    if (_disposed || !state.isActive) return;
    final gen = _audioGen;
    final next = !_mutedFlag;
    final targetVer = ++_muteVersion;
    if (next) {
      // Immediately inhibit uplink before awaiting the native engine.
      _mutedFlag = true;
      final keepRouteWarning =
          _routePaused || _unverifiedRoute(state.route);
      state = state.copyWith(
        muted: true,
        statusText:
            keepRouteWarning ? '路由待确认（下行已暂停）' : '已静音（仍保持下行接听）',
      );
    }
    try {
      await _serializedEngine(() async {
        if (!_isCurrent(gen) || _engineOwnerGen != gen || _muteVersion != targetVer) {
          return;
        }
        await _engine.setMuted(next);
      });
      if (!_isCurrent(gen) || _muteVersion != targetVer) return;
      if (!next) {
        _mutedFlag = false;
        final keepRouteWarning =
            _routePaused || _unverifiedRoute(state.route);
        state = state.copyWith(
          muted: false,
          statusText: keepRouteWarning ? '路由待确认（下行已暂停）' : '麦克风开启',
        );
      }
    } on Object catch (e) {
      if (_isCurrent(gen) && _muteVersion == targetVer) {
        state = state.copyWith(error: '静音切换失败：$e');
      }
    }
  }

  void _onNativeRouteChanged(
    int gen,
    AudioRoute route, {
    required bool paused,
  }) {
    if (!_isCurrent(gen) || !state.isActive) return;
    final routeChanged = route != _lastConfirmedRoute;
    if (!paused && !_unverifiedRoute(route) && !routeChanged) {
      return;
    }
    _routePaused = true;
    _routeEpoch++;
    _lastConfirmedRoute = route;
    state = state.copyWith(
      route: route,
      routeEpoch: _routeEpoch,
      statusText: '路由待确认（下行已暂停）',
      error: _unverifiedRoute(route)
          ? '音频输出路由已失效或无法确认，已暂停并清空下行播放以防外放泄露，请重新选择输出设备'
          : '系统音频输出已变更为 ${route.name}，已暂停下行播放以防误外放，请重新点击输出设备确认恢复',
    );
    _notifyBilingualRouteChanged();
  }

  Future<AudioRoute> setRoute(AudioRoute route) async {
    if (_disposed) return _lastConfirmedRoute;
    if (!state.isActive) return state.route;
    final gen = _audioGen;
    final opSeq = ++_routeOpSeq;
    try {
      final effective = await _serializedEngine<AudioRoute?>(() async {
        if (!_isCurrent(gen) ||
            _engineOwnerGen != gen ||
            opSeq != _routeOpSeq) {
          return null;
        }
        return _engine.setRoute(route);
      });
      if (!_isCurrent(gen) || opSeq != _routeOpSeq || effective == null) {
        return _lastConfirmedRoute;
      }
      _lastConfirmedRoute = effective;
      _routePaused = _unverifiedRoute(effective);
      _routeEpoch++;
      final restoredStatus = _boundRate > 0
          ? (_mutedFlag ? '已静音（$_boundRate Hz）' : '麦克风开启（$_boundRate Hz）')
          : '语音已连接';
      state = state.copyWith(
        route: effective,
        routeEpoch: _routeEpoch,
        statusText: _routePaused ? '路由待确认（下行已暂停）' : restoredStatus,
        error: _routePaused
            ? '无法确认当前音频输出设备，已暂停下行播放以防外放泄露'
            : null,
        clearError: !_routePaused,
      );
      _notifyBilingualRouteChanged();
      return effective;
    } on Object catch (e) {
      if (!_isCurrent(gen) || opSeq != _routeOpSeq) {
        return _lastConfirmedRoute;
      }
      AudioRoute probed = AudioRoute.unknown;
      try {
        probed = await _serializedEngine<AudioRoute>(() async {
          if (!_isCurrent(gen) ||
              _engineOwnerGen != gen ||
              opSeq != _routeOpSeq) {
            return AudioRoute.unknown;
          }
          return _engine.getCurrentRoute();
        });
      } on Object {
        probed = AudioRoute.unknown;
      }
      if (!_isCurrent(gen) || opSeq != _routeOpSeq) {
        return _lastConfirmedRoute;
      }
      // Native pauses & flushes playback before switching, so require explicit confirmation to resume.
      _routePaused = true;
      _routeEpoch++;
      _lastConfirmedRoute = probed;
      state = state.copyWith(
        route: probed,
        routeEpoch: _routeEpoch,
        statusText: '路由待确认（下行已暂停）',
        error: _unverifiedRoute(probed)
            ? '无法确认当前音频输出设备，已暂停下行播放以防外放泄露：$e'
            : '音频路由切换失败，下行已暂停（当前检测输出：${probed.name}），请重新确认输出设备：$e',
      );
      _notifyBilingualRouteChanged();
      return probed;
    }
  }

  Future<void> _closeEngineSession() async {
    await _engine.closeSession();
    micDrainSerializerFor(_engine).reset();
  }
}
