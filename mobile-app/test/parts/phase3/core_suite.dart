part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3CoreTests() {
  group('Phase 3 transport & allowlist contracts', () {
    test('isSafeAutoRetry permits only Phase 3 reads and never mutating/audio RPCs', () {
      expect(isSafeAutoRetry('call.status', const {}), isTrue);
      expect(isSafeAutoRetry('vowifi.probe_status', const {}), isTrue);
      expect(isSafeAutoRetry('vowifi.keepalive_list', const {}), isTrue);
      expect(isSafeAutoRetry('vowifi.bot_status', const {}), isTrue);

      expect(isSafeAutoRetry('vowifi.audio', const {'action': 'exchange'}), isFalse);
      expect(isSafeAutoRetry('vowifi.call', const {'action': 'dial'}), isFalse);
      expect(isSafeAutoRetry('call.dial', const {'slot': 1}), isFalse);
      expect(isSafeAutoRetry('sim.switch', const {'slot': 2}), isFalse);
      expect(isSafeAutoRetry('/api/auth/password', const {}), isFalse);
    });

    test('executeRealtimeRpc restricts to vowifi.audio and skips PendingWriteStore', () async {
      final calls = <String>[];
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          calls.add(body['method']?.toString() ?? opts.uri.path);
          return _json({'ok': 1, 'rate': 8000});
        },
      );
      addTearDown(container.dispose);
      final ctrl = container.read(connectionProvider.notifier);

      final blocked = await ctrl.executeRealtimeRpc(
        rpcMethod: 'vowifi.call',
        params: const {'action': 'dial', 'to': '10086'},
      );
      expect(blocked?.preDispatchRejected, isTrue);
      expect(calls, isEmpty);

      final ok = await ctrl.executeRealtimeRpc(
        rpcMethod: 'vowifi.audio',
        params: const {'action': 'open'},
      );
      expect(ok?.ok, isTrue);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);
      expect(calls, equals(['vowifi.audio']));
    });

    test('changePassword handles validation, 403 keep-session, 200 rotate, and uncertain relogin', () async {
      var mode = 'forbidden';
      var pwdCalls = 0;
      final container = await _createAuthed(
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            pwdCalls++;
            if (mode == 'forbidden') {
              return _json({'ok': 0, 'error': '旧密码错误'}, status: 403);
            }
            if (mode == 'rotate') {
              return _json({'ok': 1, 'token': 'tok-p3-rotated'});
            }
            if (mode == 'no_token') {
              return _json({'ok': 1});
            }
            return _json({'ok': 0, 'error': 'boom'}, status: 500);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final ctrl = container.read(connectionProvider.notifier);

      // Local validation rejects invalid drafts with 0 RPC calls.
      final shortRes = await ctrl.changePassword(
        oldPassword: 'oldPassword1',
        newPassword: '123',
        confirmPassword: '123',
      );
      expect(shortRes.ok, isFalse);
      expect(pwdCalls, 0);

      // 403 wrong old password preserves session.
      final badOld = await ctrl.changePassword(
        oldPassword: 'wrong',
        newPassword: 'newPassword2',
        confirmPassword: 'newPassword2',
      );
      expect(badOld.ok, isFalse);
      expect(badOld.reloginRequired, isFalse);
      expect(container.read(connectionProvider).isAuthenticated, isTrue);

      // 200 with token rotates Bearer cleanly.
      mode = 'rotate';
      final rotated = await ctrl.changePassword(
        oldPassword: 'oldPassword1',
        newPassword: 'newPassword2',
        confirmPassword: 'newPassword2',
      );
      expect(rotated.ok, isTrue);
      expect(container.read(connectionProvider).bearerToken, 'tok-p3-rotated');

      // 200 missing token forces relogin without auto-replaying.
      mode = 'no_token';
      final prevCalls = pwdCalls;
      final missingTok = await ctrl.changePassword(
        oldPassword: 'newPassword2',
        newPassword: 'newPassword3',
        confirmPassword: 'newPassword3',
      );
      expect(missingTok.ok, isFalse);
      expect(missingTok.reloginRequired, isTrue);
      expect(container.read(connectionProvider).isAuthenticated, isFalse);
      expect(pwdCalls, prevCalls + 1);
    });

    test('external browser bridge rejects non-http/https schemes', () async {
      final bridge = MethodChannelExternalBrowserBridge();
      expect(await bridge.openUrl(Uri.parse('javascript:alert(1)')), isFalse);
      expect(await bridge.openUrl(Uri.parse('file:///etc/passwd')), isFalse);
      expect(await bridge.openUrl(Uri.parse('intent://evil')), isFalse);
    });
  });

  group('Phase 3 VoWiFi models, controller & real-time audio', () {
    const lineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const callA = '11111111111111111111111111111111';

    test('validators match Go regex contracts', () {
      expect(isValidVoControlId(callA), isTrue);
      expect(isValidVoControlId('short'), isFalse);
      expect(isValidVoLineId(lineA), isTrue);
      expect(isValidVoLineId('BAD'), isFalse);
      expect(isValidDialNumber('+447700900123'), isTrue);
      expect(isValidDialNumber('abc'), isFalse);
      expect(isValidVoDtmf('123*#A'), isTrue);
      expect(isValidCellDtmf('123456789'), isFalse);
      expect(isValidUssiCode('*100#'), isTrue);
    });

    test('VoWifiController handles dial call_id:"", pendingDialCheck, mutex, SIM2 tri-state, and hangup audio teardown', () async {
      var recording = false;
      String callState = 'ringing';
      var sim2Standby = true;
      final actions = <String>[];
      final engine = _FakeVoiceEngine();

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          actions.add(method == 'vowifi.call'
              ? 'call:${req['action']}:${req['call_id']}'
              : (method == 'vowifi.audio' ? 'audio:${req['action']}' : method));
          if (method == 'vowifi.status') {
            return _json({
              'ok': 1,
              'service_enabled': true,
              'service_active': true,
              'sim2_standby': {'active': sim2Standby, 'radio': 'on'},
              'env': {'ims_go': {'available': true}},
              'config': {'multi_enabled': false, 'busy_call_mode': 'reject'},
              'status': {
                'lines': [
                  {
                    'line_id': lineA,
                    'slot': 2,
                    'registered': true,
                    'voice_call_active': recording,
                    'capabilities': ['browser_audio', 'sms'],
                    'active_call': callState.isEmpty
                        ? null
                        : {
                            'call_id': callA,
                            'line_id': lineA,
                            'from': '+447700900001',
                            'direction': 'incoming',
                            'state': callState,
                          },
                  },
                ],
              },
            });
          }
          if (method == 'call.status') {
            return _json({'ok': 1, 'slot': req['slot'], 'calls': []});
          }
          if (method == 'vowifi.call' && req['action'] == 'dial') {
            return _json({'ok': 0, 'pending': true, 'error': 'timeout'}, status: 504);
          }
          if (method == 'vowifi.audio' && req['action'] == 'open') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (method == 'vowifi.audio' && req['action'] == 'exchange') {
            return _json({
              'ok': 1,
              'rate': 8000,
              'pcm': base64Encode(Uint8List(4)),
              'codec': 'PCMU',
              'rx_packets': 1,
              'tx_packets': 1,
            });
          }
          return _json({'ok': 1, 'msg': 'ok'});
        },
      );
      addTearDown(container.dispose);

      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();

      // SIM 2 cellular dial blocked while standby active.
      final blockedSim2 = await voCtrl.dialCellular(slot: 2, number: '10086');
      expect(blockedSim2.ok, isFalse);

      // Recording mutex blocks manual answer.
      recording = true;
      await voCtrl.refreshStatus();
      final blockedAns = await voCtrl.answerCall(callId: callA, lineId: lineA);
      expect(blockedAns.ok, isFalse);

      // Dial passes empty call_id and sets pendingDialCheck on timeout.
      recording = false;
      callState = '';
      await voCtrl.refreshStatus();
      final dialRes = await voCtrl.dialVoWifi(lineId: lineA, to: '+447700900123');
      expect(dialRes.pending, isTrue);
      expect(container.read(vowifiProvider).pendingDialCheck, isTrue);
      expect(actions, contains('call:dial:'));

      // Active established call -> open audio -> hangup disconnects audio FIRST.
      callState = 'active';
      await voCtrl.refreshStatus();
      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);
      final audioOpen = await audioCtrl.connect(
        callId: callA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => voCtrl.isCallAudioReady(callA),
      );
      expect(audioOpen.ok, isTrue);
      actions.clear();
      await voCtrl.hangupCall(callId: callA, lineId: lineA);
      expect(actions.indexOf('audio:close'), lessThan(actions.indexOf('call:hangup:$callA')));
      expect(container.read(vowifiAudioProvider).isActive, isFalse);

      // SIM 2 dial succeeds once standby is explicitly false and prior call + pendingDial are cleared.
      callState = '';
      voCtrl.dismissPendingDial();
      sim2Standby = false;
      await voCtrl.refreshStatus();
      final cellDial = await voCtrl.dialCellular(slot: 2, number: '10086');
      expect(cellDial.ok, isTrue);
    });

    test('VoWifiAudioController enforces mutex, rate mismatch close-only, and mute empty PCM', () async {
      final engine = _FakeVoiceEngine(grantPermission: true)
        ..nextMicBytes = Uint8List.fromList(List<int>.filled(320, 1));
      var exchangeCount = 0;
      var hangupCalls = 0;
      final sentPcms = <String>[];

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'vowifi.call' && req['action'] == 'hangup') {
            hangupCalls++;
            return _json({'ok': 1});
          }
          if (method == 'vowifi.audio' && req['action'] == 'open') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (method == 'vowifi.audio' && req['action'] == 'exchange') {
            exchangeCount++;
            sentPcms.add(req['pcm']?.toString() ?? '');
            if (exchangeCount == 1) {
              return _json({
                'ok': 1,
                'rate': 8000,
                'pcm': base64Encode(Uint8List.fromList([1, 0, 2, 0])),
                'codec': 'AMR-NB',
                'rx_packets': 2,
                'tx_packets': 1,
              });
            }
            // Simulate mid-call codec/rate switch -> must disconnect local audio ONLY.
            return _json({'ok': 1, 'rate': 16000});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);

      // Recording mutex blocks opening audio.
      final blocked = await audioCtrl.connect(
        callId: callA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: true,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(blocked.ok, isFalse);
      expect(engine.openCalls, 0);

      // Permission denied aborts before open RPC.
      engine.grantPermission = false;
      final denied = await audioCtrl.connect(
        callId: callA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(denied.ok, isFalse);

      // Normal connect -> exchange 1 (8kHz OK) -> exchange 2 (16kHz mismatch disconnects without hangup).
      engine.grantPermission = true;
      final opened = await audioCtrl.connect(
        callId: callA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(opened.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(exchangeCount, greaterThanOrEqualTo(2));
      expect(sentPcms.first, isNotEmpty);
      expect(engine.playedDownlink, isNotEmpty);
      expect(container.read(vowifiAudioProvider).isActive, isFalse);
      expect(container.read(vowifiAudioProvider).error, contains('格式已切换'));
      expect(hangupCalls, 0);
    });
  });

  group('Phase 3 DeviceOpsController', () {
    test('loads overview/clients/logs/bt, blocks SIM switch under standby, validates MAC & uses tracked direct POST', () async {
      final hitPaths = <String>[];
      final container = await _createAuthed(
        handler: (opts) async {
          hitPaths.add(opts.uri.path);
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          if (method == 'sim.overview') {
            return _json({
              'ok': 1,
              'sim2_standby': {'active': true},
              'slots': [
                {'slot': 1, 'active': true, 'cpin': 'READY', 'iface': 'sipa_eth0'},
                {'slot': 2, 'active': false, 'cpin': 'READY', 'is_euicc': true},
              ],
            });
          }
          if (method == 'sim.switch_status') {
            return _json({'ok': 1, 'running': false});
          }
          if (opts.uri.path == '/api/wifi/clients') {
            return _json({
              'ok': 1,
              'clients': [
                {
                  'mac': 'AA:BB:CC:DD:EE:FF',
                  'ip': '192.168.1.50',
                  'name': 'Phone',
                  'online': true,
                },
              ],
            });
          }
          if (opts.uri.path == '/api/logs/status') {
            return _json({
              'ok': 1,
              'disk': {'total_bytes': 4000, 'used_bytes': 2000, 'avail_bytes': 2000, 'used_pct': 50.0},
              'logs': {'journal_bytes': 100, 'logcat_bytes': 50, 'apt_cache_bytes': 0, 'total_cleanable_bytes': 150},
            });
          }
          if (opts.uri.path == '/api/bluetooth/status') {
            return _json({'ok': 1, 'running': false, 'enabled': false});
          }
          if (opts.uri.path == '/api/logs/clean') {
            return _json({'ok': 1, 'freed_str': '150 B'});
          }
          return _json({'ok': 1, 'msg': 'done'});
        },
      );
      addTearDown(container.dispose);

      final ctrl = container.read(deviceOpsProvider.notifier);
      await ctrl.refreshAll();
      final st = container.read(deviceOpsProvider);
      expect(st.simSlots, hasLength(2));
      expect(st.clients.single.mac, 'aa:bb:cc:dd:ee:ff');
      expect(st.storage?.usedPct, 50.0);

      // SIM switch blocked while standby protected.
      expect((await ctrl.switchSim(2)).ok, isFalse);

      // Invalid MAC rejected before RPC.
      expect((await ctrl.manageWifiClient('kick', 'invalid')).ok, isFalse);

      // Valid kick & cleanLogs succeed via executeTrackedDirectPost.
      expect((await ctrl.manageWifiClient('kick', 'AA:BB:CC:DD:EE:FF')).ok, isTrue);
      expect(hitPaths, contains('/api/wifi/kick'));
      expect((await ctrl.cleanLogs()).message, contains('150 B'));
      expect(container.read(connectionProvider).pendingWrites, isEmpty);
    });
  });

}
