part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round3Tests() {
  group('Phase 3 Round 3 convergence tests', () {
    const lineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const lineB = 'bbbbbbbbbbbbbbbbbbbbbbbb';
    const callA = '11111111111111111111111111111111';
    const callB = '22222222222222222222222222222222';
    const callC = '33333333333333333333333333333333';

    test('P1-07 route failure returning unknown pauses downlink playback', () async {
      final engine = _HookVoiceEngine();
      engine.onSetRoute = (route) async {
        if (route == AudioRoute.speaker) {
          throw PlatformException(code: 'ROUTE_FAILED', message: 'failed');
        }
        return route;
      };
      engine.onGetCurrentRoute = () async => AudioRoute.unknown;

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          if (body['method'] == 'vowifi.audio' && req['action'] == 'open') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (body['method'] == 'vowifi.audio' && req['action'] == 'exchange') {
            return _json({
              'ok': 1,
              'rate': 8000,
              'pcm': base64Encode(Uint8List.fromList([1, 0, 2, 0])),
            });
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
      expect(await audioCtrl.setRoute(AudioRoute.speaker), AudioRoute.unknown);
      engine.playedDownlink.clear();
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(engine.playedDownlink, isEmpty);
      await audioCtrl.disconnect(sendRemoteClose: false);
    });

    test('P1-08 and P1-09 old-token 401 deferred during active changePassword; vault throw still clears auth', () async {
      final pwdGate = Completer<void>();
      final vault = _ThrowingDeleteVault();
      var mode = 'rotate';
      final container = await _createAuthed(
        customVault: vault,
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            await pwdGate.future;
            return _json({'ok': 1, 'token': 'tok-new-r3'});
          }
          if (opts.uri.path == '/api/call' &&
              (mode == 'rotate' || mode == 'normal401')) {
            return _json({'ok': 0, 'error': 'unauth'}, status: 401);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final ctrl = container.read(connectionProvider.notifier);
      final oldTok = container.read(connectionProvider).bearerToken!;

      final pwdFut = ctrl.changePassword(
        oldPassword: 'oldPassword1',
        newPassword: 'newPassword2',
        confirmPassword: 'newPassword2',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      // Late 401 using old token while password change is in flight must be deferred.
      await ctrl.executeRealtimeRpc(
        rpcMethod: 'vowifi.audio',
        params: const {'action': 'exchange'},
      );
      expect(container.read(connectionProvider).isAuthenticated, isTrue);
      expect(container.read(connectionProvider).bearerToken, oldTok);

      pwdGate.complete();
      final res = await pwdFut;
      expect(res.ok, isTrue);
      expect(container.read(connectionProvider).bearerToken, 'tok-new-r3');

      // Now normal 401 with vault delete throwing must STILL synchronously revoke in-memory auth.
      mode = 'normal401';
      vault.throwOnDelete = true;
      await ctrl.executeRealtimeRpc(
        rpcMethod: 'vowifi.audio',
        params: const {'action': 'exchange'},
      );
      expect(container.read(connectionProvider).isAuthenticated, isFalse);
      expect(container.read(connectionProvider).bearerToken, isNull);
    });

    test('B-04, B-05, B-06, B-07, B-08, B-10, B-12, N-01..N-05 VoWiFi Round 3 checks', () async {
      final engine = _FakeVoiceEngine();
      var serviceActiveExplicit = true;
      var rootMultiBlocked = false;
      var callARecording = true;
      var callAState = 'ringing';
      var callBAlive = true;
      var sim2Standby = true;
      int returnCellSlot = 1;
      List<Map<String, dynamic>> cellCalls = [
        {'id': 1, 'state_code': 2, 'state_text': '拨号中', 'mode': 'voice', 'number': '10086'},
      ];
      var armEmptyStatus = false;

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'vowifi.status') {
            return _json({
              'ok': 1,
              'service_enabled': true,
              if (serviceActiveExplicit) 'service_active': false,
              'multi_blocked': rootMultiBlocked,
              'sim2_standby': {'active': sim2Standby},
              'env': {'ims_go': {'available': true}},
              'config': {'multi_enabled': true, 'busy_call_mode': 'reject'},
              'multi_candidates': [
                {'line_id': lineA, 'label': 'A', 'enabled': false, 'available': false},
              ],
              'status': {
                'lines': [
                  {
                    'line_id': lineA,
                    'slot': 2,
                    'registered': true,
                    'voice_call_active': callARecording,
                    'capabilities': ['browser_audio'],
                    'active_call': {
                      'call_id': callA,
                      'line_id': lineA,
                      'from': '+441',
                      'direction': 'incoming',
                      'state': callAState,
                    },
                  },
                  {
                    'line_id': lineB,
                    'slot': 2,
                    'registered': true,
                    'voice_call_active': false,
                    'capabilities': ['browser_audio'],
                    'active_call': callBAlive
                        ? {
                            'call_id': callB,
                            'line_id': lineB,
                            'from': '+442',
                            'direction': 'incoming',
                            'state': 'ringing',
                          }
                        : null,
                  },
                ],
              },
            });
          }
          if (method == 'vowifi.audio' &&
              (req['action'] == 'open' || req['action'] == 'exchange')) {
            return _json({'ok': 1, 'rate': 8000, 'pcm': ''});
          }
          if (method == 'vowifi.voice_arm' && armEmptyStatus) {
            return _json({'ok': 1, 'status': {}, 'msg': 'armed'});
          }
          if (method == 'call.status') {
            return _json({'ok': 1, 'slot': returnCellSlot, 'calls': cellCalls});
          }
          return _json({'ok': 1, 'msg': 'ok'});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();

      // N-02: actionableRingingLine skips recording lineA and surfaces lineB.
      final bundle = container.read(vowifiProvider).bundle!;
      expect(bundle.actionableRingingLine?.lineId, lineB);

      // B-05: multi-mode empty lineId rejected.
      expect(bundle.findLineByCall(callB, lineId: ''), isNull);

      // B-07: outer multi_blocked parsed onto bundle.
      rootMultiBlocked = true;
      await voCtrl.refreshStatus();
      expect(container.read(vowifiProvider).bundle?.multiBlocked, isTrue);
      rootMultiBlocked = false;

      // B-08 + R3-B-05: missing service_active is rejected by refreshStatus and blocks acknowledgeMultiBlocked.
      serviceActiveExplicit = false;
      expect(await voCtrl.refreshStatus(), isFalse);
      expect(
        (await voCtrl.acknowledgeMultiBlocked(lineA, manualVerified: true)).ok,
        isFalse,
      );
      serviceActiveExplicit = true;

      // N-05: empty status:{} write response does not wipe bundle.
      armEmptyStatus = true;
      await voCtrl.armVoiceOtp(lineId: lineB);
      expect(container.read(vowifiProvider).bundle?.lines, hasLength(2));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // B-04 & N-01: hanging up callB does NOT disconnect callA's active audio.
      callARecording = false;
      callAState = 'active';
      await voCtrl.refreshStatus();
      final conn = container.read(connectionProvider);
      await container.read(vowifiAudioProvider.notifier).connect(
            callId: callA,
            expectedDeviceId: conn.activeDeviceId!,
            expectedEpoch: conn.sessionEpoch,
            voiceCallActive: false,
            callEstablished: true,
            isCallStillAudioReady: () =>
                voCtrl.isCallAudioReady(callA, lineId: lineA),
          );
      expect(container.read(vowifiAudioProvider).callId, callA);
      final huB = await voCtrl.hangupCall(callId: callB, lineId: lineB);
      expect(huB.ok, isTrue);
      expect(container.read(vowifiAudioProvider).isActive, isTrue);
      expect(container.read(vowifiAudioProvider).callId, callA);
      // callB stays locked out from audio reconnect while still present in bundle.
      expect(voCtrl.isCallAudioReady(callB, lineId: lineB), isFalse);
      callBAlive = false;
      await voCtrl.refreshStatus();
      expect(callC.length, 32);

      // B-12: wrong returned slot marks cellularCallsStale and ignores snapshot.
      returnCellSlot = 2;
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).cellularCallsStale, isTrue);

      // N-04: cellular DTMF rejected while dialing (state_code == 2).
      returnCellSlot = 1;
      await voCtrl.refreshCellularCalls(1);
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1')).ok, isFalse);

      // N-04: multi-call slot MUST refuse DTMF even with expectedCallId (Go call.dtmf is slot-only).
      cellCalls = [
        {'id': 1, 'state_code': 0, 'state_text': '通话中', 'mode': 'voice', 'number': '10086'},
        {'id': 2, 'state_code': 0, 'state_text': '通话中', 'mode': 'voice', 'number': '10010'},
      ];
      await voCtrl.refreshCellularCalls(1);
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1')).ok, isFalse);
      expect(
        (await voCtrl.sendCellularDtmf(slot: 1, digits: '1', expectedCallId: 2)).ok,
        isFalse,
      );
      // Single valid established call with positive ID succeeds.
      cellCalls = [
        {'id': 2, 'state_code': 0, 'state_text': '通话中', 'mode': 'voice', 'number': '10010'},
      ];
      await voCtrl.refreshCellularCalls(1);
      expect(
        (await voCtrl.sendCellularDtmf(slot: 1, digits: '1', expectedCallId: 2)).ok,
        isTrue,
      );

      // B-10: hangupCellular(slot: 2) blocked while standby active even with stale snapshot.
      returnCellSlot = 2;
      await voCtrl.refreshCellularCalls(2);
      expect((await voCtrl.hangupCellular(slot: 2)).ok, isFalse);
      await container.read(vowifiAudioProvider.notifier).disconnect(sendRemoteClose: false);
    });

    test('B-11 and B-17 older refreshAll cannot overwrite switchSim; uncertain 500 keeps switchRunning', () async {
      final slowRefreshGate = Completer<void>();
      var swCall = 0;
      var switchMode = 'accepted';
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          if (method == 'sim.overview') {
            return _json({
              'ok': 1,
              'sim2_standby': {'active': false},
              'slots': [
                {'slot': 1, 'active': true},
                {'slot': 2, 'active': false},
              ],
            });
          }
          if (method == 'sim.switch_status') {
            swCall++;
            if (swCall == 2) {
              await slowRefreshGate.future;
            }
            return _json({'ok': 1, 'running': false});
          }
          if (method == 'sim.switch') {
            if (switchMode == 'accepted') {
              return _json({'ok': 1, 'accepted': true, 'started': true});
            }
            return _json({'ok': 0, 'error': 'timeout'}, status: 504);
          }
          if (opts.uri.path == '/api/wifi/clients') {
            return _json({'ok': 0, 'error': 'fail'}, status: 500);
          }
          if (opts.uri.path == '/api/logs/status') {
            return _json({'ok': 1, 'disk': {}, 'logs': {}});
          }
          if (opts.uri.path == '/api/bluetooth/status') {
            return _json({'ok': 1, 'running': false, 'enabled': false});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final ctrl = container.read(deviceOpsProvider.notifier);
      await ctrl.refreshAll();
      // B-17: failed initial Wi-Fi read keeps wifiKnown == false.
      expect(container.read(deviceOpsProvider).wifiKnown, isFalse);

      // Start slow refreshAll, then accept switchSim -> slow refresh must NOT clear switchRunning.
      final slowRef = ctrl.refreshAll();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect((await ctrl.switchSim(2, flash: false)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);
      slowRefreshGate.complete();
      await slowRef;
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);

      // Reset via clean status poll, then test uncertain 504 switchSim sets switchStatusUnknown=true.
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchRunning, isFalse);
      switchMode = 'uncertain';
      expect((await ctrl.switchSim(2, flash: false)).ok, isFalse);
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
    });
  });

}
