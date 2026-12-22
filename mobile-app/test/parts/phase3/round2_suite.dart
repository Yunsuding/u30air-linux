part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round2Tests() {
  group('Phase 3 Round 2 regression tests', () {
    const lineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const lineB = 'bbbbbbbbbbbbbbbbbbbbbbbb';
    const callA = '11111111111111111111111111111111';
    const callB = '22222222222222222222222222222222';

    test('P1-01 mute triggered during drainMicPcm suppresses stale PCM upload', () async {
      final sentPcms = <String>[];
      final engine = _HookVoiceEngine();
      late ProviderContainer container;
      engine.onDrain = () async {
        // User hits mute while native mic read is in flight.
        await container.read(vowifiAudioProvider.notifier).toggleMute();
        return Uint8List.fromList(List<int>.filled(320, 7));
      };
      container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          if (body['method'] == 'vowifi.audio' && req['action'] == 'open') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (body['method'] == 'vowifi.audio' && req['action'] == 'exchange') {
            sentPcms.add(req['pcm']?.toString() ?? '');
            return _json({'ok': 1, 'rate': 8000, 'pcm': ''});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);
      final openRes = await audioCtrl.connect(
        callId: callA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(openRes.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(sentPcms, isNotEmpty);
      expect(sentPcms.first, isEmpty);
      await audioCtrl.disconnect(sendRemoteClose: false);
    });

    test('P1-02 delayed old openSession never closes newer session', () async {
      final firstOpenGate = Completer<void>();
      var openAttempt = 0;
      final engine = _HookVoiceEngine();
      engine.onOpen = (_) async {
        openAttempt++;
        if (openAttempt == 1) {
          await firstOpenGate.future;
        }
      };

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          if (body['method'] == 'vowifi.audio' && req['action'] == 'open') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (body['method'] == 'vowifi.audio' && req['action'] == 'exchange') {
            return _json({'ok': 1, 'rate': 8000, 'pcm': ''});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);
      final f1 = audioCtrl.connect(
        callId: callA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final f2 = audioCtrl.connect(
        callId: callB,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      firstOpenGate.complete();
      final r1 = await f1;
      final r2 = await f2;
      expect(r1.ok, isFalse);
      expect(r2.ok, isTrue);
      expect(engine.opened, isTrue);
      expect(engine.openCalls, 2);
      expect(engine.closeCalls, 1);
      await audioCtrl.disconnect(sendRemoteClose: false);
    });

    test('P1-04 and P1-07 native drain failure disconnects audio without hangup; route error keeps prior route', () async {
      var hangupCalls = 0;
      var failDrain = false;
      var failRoute = false;
      final engine = _HookVoiceEngine();
      engine.onDrain = () async {
        if (failDrain) {
          throw PlatformException(code: 'AUDIO_IO_FAILED', message: 'read err');
        }
        return Uint8List(0);
      };
      engine.onSetRoute = (route) async {
        if (failRoute) {
          throw PlatformException(code: 'ROUTE_FAILED', message: 'speaker stuck');
        }
        engine.route = route;
        return route;
      };

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          if (body['method'] == 'vowifi.call' && req['action'] == 'hangup') {
            hangupCalls++;
          }
          if (body['method'] == 'vowifi.audio' && req['action'] == 'open') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (body['method'] == 'vowifi.audio' && req['action'] == 'exchange') {
            return _json({'ok': 1, 'rate': 8000, 'pcm': ''});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);
      final openRes = await audioCtrl.connect(
        callId: callA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(openRes.ok, isTrue);

      expect(await audioCtrl.setRoute(AudioRoute.speaker), AudioRoute.speaker);
      failRoute = true;
      expect(await audioCtrl.setRoute(AudioRoute.earpiece), AudioRoute.speaker);
      expect(container.read(vowifiAudioProvider).route, AudioRoute.speaker);

      failDrain = true;
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(container.read(vowifiAudioProvider).isActive, isFalse);
      expect(engine.opened, isFalse);
      expect(hangupCalls, 0);
    });

    test('P1-08, P1-09, B-01 password single-flight, expected session check, late 401 isolation, and fail-safe vault error', () async {
      final vault = _ThrowingDeleteVault();
      final pwdGate = Completer<void>();
      final old401Gate = Completer<void>();
      var pwdMode = 'gate_rotate';
      var pwdCalls = 0;
      final container = await _createAuthed(
        customVault: vault,
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            pwdCalls++;
            if (pwdMode == 'gate_rotate') {
              await pwdGate.future;
              return _json({'ok': 1, 'token': 'tok-rotated-2'});
            }
            return _json({'ok': 0, 'error': 'server error'}, status: 500);
          }
          if (opts.uri.path == '/api/call') {
            final body = _decodeBody(opts);
            if (body['method'] == 'vowifi.audio') {
              await old401Gate.future;
              return _json({'ok': 0, 'error': 'unauthorized'}, status: 401);
            }
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final ctrl = container.read(connectionProvider.notifier);
      final connBefore = container.read(connectionProvider);

      // Mismatched expectedDeviceId rejected before HTTP call.
      final wrongDev = await ctrl.changePassword(
        oldPassword: 'oldPassword1',
        newPassword: 'newPassword2',
        confirmPassword: 'newPassword2',
        expectedDeviceId: 'other-dev',
        expectedEpoch: connBefore.sessionEpoch,
      );
      expect(wrongDev.ok, isFalse);
      expect(pwdCalls, 0);

      // Start an in-flight audio RPC carrying the initial token (will return late 401).
      final late401Fut = ctrl.executeRealtimeRpc(
        rpcMethod: 'vowifi.audio',
        params: const {'action': 'exchange'},
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Single-flight blocks concurrent second changePassword on same device.
      final firstPwdFut = ctrl.changePassword(
        oldPassword: 'oldPassword1',
        newPassword: 'newPassword2',
        confirmPassword: 'newPassword2',
        expectedDeviceId: connBefore.activeDeviceId,
        expectedEpoch: connBefore.sessionEpoch,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final dupPwd = await ctrl.changePassword(
        oldPassword: 'oldPassword1',
        newPassword: 'newPassword3',
        confirmPassword: 'newPassword3',
        expectedDeviceId: connBefore.activeDeviceId,
        expectedEpoch: connBefore.sessionEpoch,
      );
      expect(dupPwd.ok, isFalse);
      expect(dupPwd.message, contains('正在处理'));

      pwdGate.complete();
      final rotated = await firstPwdFut;
      expect(rotated.ok, isTrue);
      expect(container.read(connectionProvider).bearerToken, 'tok-rotated-2');

      // Release late 401 from pre-rotation token -> must NOT revoke rotated session.
      old401Gate.complete();
      await late401Fut;
      expect(container.read(connectionProvider).isAuthenticated, isTrue);
      expect(container.read(connectionProvider).bearerToken, 'tok-rotated-2');

      // Uncertain outcome when vault.deleteToken throws still revokes in-memory auth.
      pwdMode = 'fail500';
      vault.throwOnDelete = true;
      final failed = await ctrl.changePassword(
        oldPassword: 'newPassword2',
        newPassword: 'newPassword4',
        confirmPassword: 'newPassword4',
      );
      expect(failed.ok, isFalse);
      expect(failed.reloginRequired, isTrue);
      expect(container.read(connectionProvider).isAuthenticated, isFalse);
      expect(container.read(connectionProvider).bearerToken, isNull);
      expect(failed.message, contains('本地凭据清理失败'));
    });

    test('P2-06 throwing preDispatchGuard still cleans up PendingWriteStore entry', () async {
      var rpcSent = false;
      final container = await _createAuthed(
        handler: (opts) async {
          rpcSent = true;
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final ctrl = container.read(connectionProvider.notifier);
      final res = await ctrl.executeTrackedWrite(
        rpcMethod: 'vowifi.call',
        params: const {'action': 'hangup', 'call_id': callA},
        targetScope: 'vowifi:test',
        preDispatchGuard: () => throw StateError('guard exploded'),
      );
      expect(res?.preDispatchRejected, isTrue);
      expect(rpcSent, isFalse);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);
    });

    test('B-02, B-04, B-05, B-06, B-08, B-14, B-19 VoWiFi Round 2 guards', () async {
      final slowRefreshGate = Completer<void>();
      var statusCount = 0;
      var hangupSent = 0;
      Map<String, dynamic>? lastUssiReq;
      var serviceActive = true;
      var multiBlocked = false;
      var recording = false;
      String? callState = 'ringing';
      String callLineId = lineA;
      String callDir = 'incoming';
      final engine = _FakeVoiceEngine();

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          Map<String, dynamic> statusPayload() => {
                'ok': 1,
                'service_enabled': true,
                'service_active': serviceActive,
                'sim2_standby': {'active': true, 'radio': 'on'},
                'env': {'ims_go': {'available': true}},
                'config': {'multi_enabled': false, 'busy_call_mode': 'reject'},
                'multi_candidates': [
                  {'line_id': lineA, 'label': 'A', 'enabled': true, 'available': true},
                  {'line_id': lineB, 'label': 'B', 'enabled': false, 'available': true},
                ],
                'status': {
                  'multi_blocked': multiBlocked,
                  'lines': [
                    {
                      'line_id': lineA,
                      'slot': 2,
                      'registered': true,
                      'voice_call_active': recording,
                      'capabilities': ['browser_audio'],
                      'active_call': (callState != null && callLineId == lineA)
                          ? {
                              'call_id': callA,
                              'line_id': lineA,
                              'from': '+447700900001',
                              'to': '+447700900009',
                              'direction': callDir,
                              'state': callState,
                            }
                          : null,
                    },
                    {
                      'line_id': lineB,
                      'slot': 2,
                      'registered': true,
                      'voice_call_active': false,
                      'capabilities': ['browser_audio'],
                      'active_call': null,
                    },
                  ],
                },
              };
          if (method == 'vowifi.status') {
            statusCount++;
            if (statusCount == 2) {
              await slowRefreshGate.future;
            }
            return _json(statusPayload());
          }
          if (method == 'vowifi.voice_arm') {
            return _json(statusPayload());
          }
          if (method == 'call.status') {
            return _json({'ok': 1, 'slot': req['slot'], 'calls': []});
          }
          if (method == 'vowifi.call' && req['action'] == 'dial') {
            return _json({'ok': 0, 'pending': true}, status: 504);
          }
          if (method == 'vowifi.call' && req['action'] == 'hangup') {
            hangupSent++;
            return _json({'ok': 1});
          }
          if (method == 'vowifi.ussd') {
            lastUssiReq = req;
            return _json({'ok': 1, 'msg': 'closed'});
          }
          if (method == 'vowifi.audio' &&
              (req['action'] == 'open' || req['action'] == 'exchange')) {
            return _json({'ok': 1, 'rate': 8000, 'pcm': ''});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      // B-14: strict validators reject leading/trailing whitespace.
      expect(isValidVoLineId(' $lineA '), isFalse);

      final voCtrl = container.read(vowifiProvider.notifier);
      expect(await voCtrl.refreshStatus(), isTrue);

      // B-02: overlapping full-status write while refresh #2 is in flight must not stall refresh #3.
      final r2 = voCtrl.refreshStatus();
      expect((await voCtrl.armVoiceOtp(lineId: lineA)).ok, isTrue);
      slowRefreshGate.complete();
      await r2;
      expect(await voCtrl.refreshStatus(), isTrue);

      // B-05: rejectCall blocks mismatched line_id and active recording.
      expect((await voCtrl.rejectCall(callId: callA, lineId: lineB)).ok, isFalse);
      recording = true;
      await voCtrl.refreshStatus();
      expect((await voCtrl.rejectCall(callId: callA, lineId: lineA)).ok, isFalse);
      recording = false;

      // B-08: saveMultiConfig rejects dropping currently enabled lineA.
      expect(
        (await voCtrl.saveMultiConfig(
          multiEnabled: true,
          multiProfiles: [lineB, 'cccccccccccccccccccccccc'],
          busyCallMode: 'reject',
        )).ok,
        isFalse,
      );
      // B-08: multi_ack rejects while service active or unconfirmed.
      multiBlocked = true;
      await voCtrl.refreshStatus();
      expect(
        (await voCtrl.acknowledgeMultiBlocked(lineA, manualVerified: true)).ok,
        isFalse,
      );
      serviceActive = false;
      await voCtrl.refreshStatus();
      expect(
        (await voCtrl.acknowledgeMultiBlocked(lineA, manualVerified: false)).ok,
        isFalse,
      );

      // B-19: USSI close omits code.
      expect(
        (await voCtrl.sendVoWifiUssi(lineId: lineA, action: 'close', code: '*100#')).ok,
        isTrue,
      );
      expect(lastUssiReq?.containsKey('code'), isFalse);

      // B-06: unrelated incoming call does not clear pendingDial; redial blocked; dismiss clears.
      serviceActive = true;
      multiBlocked = false;
      callState = null;
      await voCtrl.refreshStatus();
      expect((await voCtrl.dialVoWifi(lineId: lineA, to: '+447700900123')).pending, isTrue);
      expect(container.read(vowifiProvider).pendingDial, isNotNull);
      callState = 'ringing';
      callDir = 'incoming';
      await voCtrl.refreshStatus();
      expect(container.read(vowifiProvider).pendingDial, isNotNull);
      expect((await voCtrl.dialVoWifi(lineId: lineA, to: '+447700900124')).ok, isFalse);
      voCtrl.dismissPendingDial();
      expect(container.read(vowifiProvider).pendingDial, isNull);

      // B-04: switching session while hangup disconnects audio aborts hangup RPC on new session.
      callState = 'active';
      callDir = 'outgoing';
      await voCtrl.refreshStatus();
      final conn = container.read(connectionProvider);
      await container.read(vowifiAudioProvider.notifier).connect(
            callId: callA,
            expectedDeviceId: conn.activeDeviceId!,
            expectedEpoch: conn.sessionEpoch,
            voiceCallActive: false,
            callEstablished: true,
            isCallStillAudioReady: () => voCtrl.isCallAudioReady(callA, lineId: lineA),
          );
      final hangupFut = voCtrl.hangupCall(callId: callA, lineId: lineA);
      await container.read(connectionProvider.notifier).logout();
      final hangupRes = await hangupFut;
      expect(hangupRes.ok, isFalse);
      expect(hangupSent, 0);
    });

    test('B-10, B-11, B-17, B-18 DeviceOps null standby block, read failure reset, async switch flag, exact slot, non-definitive post', () async {
      var simFail = false;
      dynamic standbyVal = false;
      var switchPollFail = false;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          if (method == 'sim.overview') {
            if (simFail) return _json({'ok': 0, 'error': 'busy'}, status: 500);
            return _json({
              'ok': 1,
              'sim2_standby': standbyVal == null ? {} : {'active': standbyVal},
              'slots': [
                {'slot': 1, 'active': true, 'cpin': 'READY'},
                {'slot': 1.5, 'active': false, 'cpin': 'READY'},
                {'slot': 99, 'active': false, 'cpin': 'READY'},
              ],
            });
          }
          if (method == 'sim.switch_status') {
            if (switchPollFail) return _json({'ok': 0, 'error': 'net'}, status: 500);
            return _json({'ok': 1, 'running': false});
          }
          if (method == 'sim.switch') {
            return _json({'ok': 1, 'accepted': true, 'started': true, 'msg': 'switching'});
          }
          if (opts.uri.path == '/api/wifi/clients') {
            return _json({'ok': 1, 'clients': []});
          }
          if (opts.uri.path == '/api/logs/status') {
            return _json({'ok': 1, 'disk': {}, 'logs': {}});
          }
          if (opts.uri.path == '/api/bluetooth/status') {
            return _json({'ok': 1, 'running': false, 'enabled': false});
          }
          if (opts.uri.path == '/api/logs/clean') {
            return _json({'ok': 1, 'pending': true});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final ctrl = container.read(deviceOpsProvider.notifier);
      await ctrl.refreshAll();
      // B-18: decimal & out-of-range slots ignored.
      expect(container.read(deviceOpsProvider).simSlots, hasLength(1));
      expect(container.read(deviceOpsProvider).simSlots.single.slot, 1);

      // B-11: accepted normal switch sets switchRunning=true & switchIsFlash=false and blocks dup.
      final swRes = await ctrl.switchSim(2, flash: false);
      expect(swRes.ok, isTrue);
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);
      expect((await ctrl.switchSim(2)).ok, isFalse);
      expect((await ctrl.cancelFlashSwitch()).ok, isFalse);

      // Poll failure preserves switchRunning=true & marks switchStatusUnknown=true.
      switchPollFail = true;
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);

      // Clear running switch via successful poll.
      switchPollFail = false;
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchRunning, isFalse);

      // B-10: failed sim.overview resets standby protection to null & blocks switch.
      simFail = true;
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).sim2StandbyProtected, isNull);
      expect((await ctrl.switchSim(2)).ok, isFalse);

      // B-10: missing standby field also stays null & blocks switch.
      simFail = false;
      standbyVal = null;
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).sim2StandbyProtected, isNull);
      expect((await ctrl.switchSim(2)).ok, isFalse);

      // B-17: non-definitive direct POST returns ok: false.
      expect((await ctrl.cleanLogs()).ok, isFalse);
    });
  });

}
