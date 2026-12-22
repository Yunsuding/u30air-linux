part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round4Tests() {
  group('Phase 3 Round 4 regressions', () {
    const r4LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const r4LineB = 'bbbbbbbbbbbbbbbbbbbbbbbb';
    const r4CallA = '11111111111111111111111111111111';
    const r4CallB = '22222222222222222222222222222222';

    Map<String, dynamic> r4StatusPayload({
      bool? serviceActive = true,
      List<Map<String, dynamic>>? lines,
      String? state = 'registered',
      bool standbyActive = false,
      bool multiBlocked = false,
    }) {
      return {
        'ok': 1,
        if (serviceActive != null) 'service_active': serviceActive,
        'service_enabled': true,
        'env': {'ims_go': {'available': true}},
        'sim2_standby': {'active': standbyActive},
        'multi_blocked': multiBlocked,
        'status': {
          if (state != null) 'state': state,
          'state_label': state ?? '',
          if (lines != null) 'lines': lines,
        },
        'config': {
          'multi_enabled': (lines?.length ?? 0) > 1,
          'multi_profiles': const <String>[],
        },
      };
    }

    test('P1-08: deferred old-token 401 during failing changePassword (429) revokes session on exit', () async {
      final pwGate = Completer<void>();
      final oldReadGate = Completer<void>();
      final container = await _createAuthed(
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            await pwGate.future;
            return _json({'ok': 0, 'error': 'rate limited'}, status: 429);
          }
          if (opts.uri.path == '/api/call') {
            await oldReadGate.future;
            return _json({'ok': 0, 'error': 'unauthorized'}, status: 401);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final conn = container.read(connectionProvider.notifier);

      final oldReq = conn.executeSafeRead(rpcMethod: 'vowifi.status');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final pwFut = conn.changePassword(
        oldPassword: 'old-password',
        newPassword: 'new-password-1',
        confirmPassword: 'new-password-1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Old-token 401 arrives while changePassword is in flight -> deferred, not yet revoked.
      oldReadGate.complete();
      await oldReq;
      expect(container.read(connectionProvider).isAuthenticated, isTrue);

      // changePassword exits with 429 (non-rotating) -> deferred 401 must now revoke session.
      pwGate.complete();
      final pwRes = await pwFut;
      expect(pwRes.ok, isFalse);
      expect(pwRes.reloginRequired, isTrue);
      expect(container.read(connectionProvider).isAuthenticated, isFalse);
      expect(container.read(connectionProvider).bearerToken, isNull);
    });

    test('P1-08: tracked write exception during changePassword token rotation returns null and syncs ledger', () async {
      final pwGate = Completer<void>();
      final writeGate = Completer<void>();
      final container = await _createAuthed(
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            await pwGate.future;
            return _json({'ok': 1, 'token': 'tok-p3-rotated'});
          }
          if (opts.uri.path == '/api/call') {
            await writeGate.future;
            throw DioException.connectionError(
              requestOptions: opts,
              reason: 'socket closed',
            );
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final conn = container.read(connectionProvider.notifier);

      final writeFut = conn.executeTrackedWrite(
        rpcMethod: 'system.drop_caches',
        params: const {},
        targetScope: 'sys:drop_caches',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final pwRes = conn.changePassword(
        oldPassword: 'old-password',
        newPassword: 'new-password-2',
        confirmPassword: 'new-password-2',
      );
      pwGate.complete();
      expect((await pwRes).ok, isTrue);
      expect(container.read(connectionProvider).bearerToken, 'tok-p3-rotated');

      // Now the pre-rotation tracked write throws -> must return null (not stale envelope).
      writeGate.complete();
      final writeRes = await writeFut;
      expect(writeRes, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final memWrites = container.read(connectionProvider).pendingWrites;
      expect(memWrites.length, 1);
      expect(memWrites.first.status, PendingWriteStatus.needsVerification);
      expect(container.read(connectionProvider).bearerToken, 'tok-p3-rotated');
    });

    test('P1-07 & extra P2s: route-change pause persists across exchange, post-await open/exchange guards abort cleanly', () async {
      final engine = _HookVoiceEngine();
      final openGate = Completer<void>();
      final exchGate = Completer<void>();
      var closeCount = 0;
      var callReady = true;
      var blockOpen = false;
      var blockExchange = false;
      final samplePcm = base64Encode(Uint8List(320));

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (method == 'vowifi.audio') {
            final action = req['action']?.toString();
            if (action == 'open') {
              if (blockOpen) await openGate.future;
              return _json({'ok': 1, 'rate': 8000});
            }
            if (action == 'exchange') {
              if (blockExchange) await exchGate.future;
              return _json({
                'ok': 1,
                'rate': 8000,
                'pcm': samplePcm,
                'rx_packets': 1,
                'tx_packets': 1,
              });
            }
            if (action == 'close') {
              closeCount++;
              return _json({'ok': 1});
            }
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);

      // Post-await open guard: call ends while open RPC is in flight -> never opens native engine, closes remote.
      blockOpen = true;
      final openFut = audioCtrl.connect(
        callId: r4CallA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => callReady,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      callReady = false;
      openGate.complete();
      expect((await openFut).ok, isFalse);
      expect(engine.openCalls, 0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(closeCount, 1);

      // Connect cleanly, simulate Bluetooth disconnect/unknown route -> error persists across successful exchange and downlink is paused.
      blockOpen = false;
      callReady = true;
      final okConn = await audioCtrl.connect(
        callId: r4CallA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => callReady,
      );
      expect(okConn.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final playedBeforePause = engine.playedDownlink.length;
      engine.emitRouteChange(AudioRoute.unknown, paused: true);
      expect(container.read(vowifiAudioProvider).route, AudioRoute.unknown);
      expect(container.read(vowifiAudioProvider).error, isNotNull);

      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(container.read(vowifiAudioProvider).route, AudioRoute.unknown);
      expect(container.read(vowifiAudioProvider).error, isNotNull);
      expect(engine.playedDownlink.length, playedBeforePause);

      // Re-confirming earpiece clears warning and resumes playback.
      expect(await audioCtrl.setRoute(AudioRoute.earpiece), AudioRoute.earpiece);
      expect(container.read(vowifiAudioProvider).error, isNull);

      // Post-await exchange guard: call ends while exchange RPC is in flight -> disconnects without playing stale PCM.
      blockExchange = true;
      await Future<void>.delayed(const Duration(milliseconds: 110));
      final playedBeforeAbort = engine.playedDownlink.length;
      callReady = false;
      exchGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(container.read(vowifiAudioProvider).isActive, isFalse);
      expect(engine.playedDownlink.length, playedBeforeAbort);
    });

    test('Shard B P1s: B-04 uncertain hangup/stop, B-07 strict identity, R3-B-03 dial pending, R3-B-04 reverse mutex, R3-B-05 strict status', () async {
      final engine = _HookVoiceEngine();
      final dialGate = Completer<void>();
      var lineIccid = '894400001111';
      var lineId = r4LineA;
      var lineHasCall = true;
      var callMode = 'active';
      var hangupStatus = 504;
      var stopStatus = 504;
      var returnIncomplete = false;
      var returnDefiniteDialOk = false;
      var cellularDialSent = 0;

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (method == 'vowifi.status') {
            if (returnIncomplete) {
              return _json({
                'ok': 1,
                'service_active': true,
                'status': {'state': null},
              });
            }
            return _json(
              r4StatusPayload(
                lines: [
                  {
                    'line_id': lineId,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': lineIccid,
                    'capabilities': ['browser_audio'],
                    if (lineHasCall)
                      'active_call': {
                        'line_id': lineId,
                        'call_id': r4CallA,
                        'from': '+447700900001',
                        'to': '+447700900002',
                        'direction': 'outgoing',
                        'state': callMode,
                      },
                  },
                ],
              ),
            );
          }
          if (method == 'vowifi.audio') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (method == 'vowifi.call' && req['action'] == 'hangup') {
            return _json(
              hangupStatus == 200 ? {'ok': 1} : {'ok': 0, 'error': 'timeout'},
              status: hangupStatus,
            );
          }
          if (method == 'vowifi.call' && req['action'] == 'dial') {
            if (returnDefiniteDialOk) {
              return _json({'ok': 1, 'call_id': r4CallB});
            }
            await dialGate.future;
            return _json({'ok': 1, 'call_id': r4CallB});
          }
          if (method == 'vowifi.stop') {
            return _json({'ok': 0, 'error': 'timeout'}, status: stopStatus);
          }
          if (method == 'call.status') {
            return _json({'ok': 1, 'slot': req['slot'], 'calls': []});
          }
          if (method == 'call.dial') {
            cellularDialSent++;
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();

      // R3-B-05: incomplete status payload does NOT replace bundle, unlock hangup, or drop audio.
      final conn = container.read(connectionProvider);
      await container.read(vowifiAudioProvider.notifier).connect(
            callId: r4CallA,
            expectedDeviceId: conn.activeDeviceId!,
            expectedEpoch: conn.sessionEpoch,
            voiceCallActive: false,
            callEstablished: true,
            isCallStillAudioReady: () =>
                voCtrl.isCallAudioReady(r4CallA, lineId: r4LineA),
          );
      expect(container.read(vowifiAudioProvider).isActive, isTrue);
      returnIncomplete = true;
      expect(await voCtrl.refreshStatus(), isFalse);
      expect(container.read(vowifiProvider).bundle, isNotNull);
      expect(container.read(vowifiAudioProvider).isActive, isTrue);
      returnIncomplete = false;

      // B-04: uncertain hangup (504) keeps audio lock until refresh removes the call.
      final huRes = await voCtrl.hangupCall(callId: r4CallA, lineId: r4LineA);
      expect(huRes.ok, isFalse);
      expect(voCtrl.isCallAudioReady(r4CallA, lineId: r4LineA), isFalse);
      // Duplicate hangup on same call is rejected without releasing lock.
      final huDup = await voCtrl.hangupCall(callId: r4CallA, lineId: r4LineA);
      expect(huDup.ok, isFalse);
      expect(voCtrl.isCallAudioReady(r4CallA, lineId: r4LineA), isFalse);

      // R3-B-04: dialCellular blocked while VoWiFi call is active.
      expect((await voCtrl.dialCellular(slot: 1, number: '10086')).ok, isFalse);
      expect(cellularDialSent, 0);

      // Clear active call and test B-07 strict ICCID freeze inside pre-dispatch window.
      lineHasCall = false;
      await voCtrl.refreshStatus();
      // Hold dial right before preDispatchGuard using a gated PendingWriteStore on a fresh container.
      final b07Vault = InMemorySecureVault();
      final b07StoreGate = Completer<void>();
      final b07StoreEntered = Completer<void>();
      final b07Store = _GatedPendingWriteStore(
        b07Vault,
        onBeforeRecord: () {
          if (!b07StoreEntered.isCompleted) {
            b07StoreEntered.complete();
            return b07StoreGate.future;
          }
          return null;
        },
      );
      var b07LineId = r4LineA;
      var b07Iccid = '894400001111';
      var b07DialSent = 0;
      final b07Container = await _createAuthedWithStore(
        customVault: b07Vault,
        customStore: b07Store,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (method == 'vowifi.status') {
            return _json(
              r4StatusPayload(
                lines: [
                  {
                    'line_id': b07LineId,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': b07Iccid,
                    'capabilities': ['browser_audio'],
                  },
                ],
              ),
            );
          }
          if (method == 'call.status') {
            return _json({'ok': 1, 'slot': req['slot'], 'calls': []});
          }
          if (method == 'vowifi.call' && req['action'] == 'dial') {
            b07DialSent++;
            return _json({'ok': 1, 'call_id': r4CallB});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(b07Container.dispose);
      final b07Ctrl = b07Container.read(vowifiProvider.notifier);
      await b07Ctrl.refreshStatus();
      final badIccidDial = b07Ctrl.dialVoWifi(lineId: r4LineA, to: '10086');
      await b07StoreEntered.future;
      b07Iccid = '894400009999';
      await b07Ctrl.refreshStatus();
      b07StoreGate.complete();
      expect((await badIccidDial).ok, isFalse);
      expect(b07DialSent, 0);

      // B-07: empty lineId -> non-empty lineId mutation is also rejected inside pre-dispatch window.
      final b07Gate2 = Completer<void>();
      final b07Entered2 = Completer<void>();
      b07Store.onBeforeRecord = () {
        if (!b07Entered2.isCompleted) {
          b07Entered2.complete();
          return b07Gate2.future;
        }
        return null;
      };
      b07LineId = '';
      b07Iccid = '';
      await b07Ctrl.refreshStatus();
      final emptyDial = b07Ctrl.dialVoWifi(lineId: '', to: '10086');
      await b07Entered2.future;
      b07LineId = r4LineB;
      await b07Ctrl.refreshStatus();
      b07Gate2.complete();
      expect((await emptyDial).ok, isFalse);
      expect(b07DialSent, 0);

      // R3-B-03: definite ok dial without pending:true STILL creates pendingDial.
      dialGate.complete();
      lineId = r4LineA;
      lineIccid = '894400001111';
      returnDefiniteDialOk = true;
      await voCtrl.refreshStatus();
      final defDial = await voCtrl.dialVoWifi(lineId: r4LineA, to: '10086');
      expect(defDial.ok, isTrue);
      expect(container.read(vowifiProvider).pendingDial, isNotNull);

      // R3-B-04: dialCellular blocked while pendingDial != null.
      expect((await voCtrl.dialCellular(slot: 1, number: '10086')).ok, isFalse);
      expect(cellularDialSent, 0);

      // B-04: uncertain stop (504) keeps _serviceStopping lock active.
      lineHasCall = true;
      callMode = 'active';
      voCtrl.dismissPendingDial();
      await voCtrl.refreshStatus();
      final stopRes = await voCtrl.controlService('stop');
      expect(stopRes.ok, isFalse);
      expect(voCtrl.isCallAudioReady(r4CallA, lineId: r4LineA), isFalse);
    });

    test('B-12, N-03, N-04: unrelated incoming call keeps pending, slot isolation, in-flight count, invalid/dup IDs refused', () async {
      final t1Gate = Completer<void>();
      final m2Gate = Completer<void>();
      final slot2Gate = Completer<void>();
      var enableConcurrencyGates = false;
      var slot1CallsCount = 0;
      var slot1Payload = <Map<String, dynamic>>[];
      var slot2Payload = <Map<String, dynamic>>[];

      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (method == 'vowifi.status') {
            return _json(
              r4StatusPayload(serviceActive: false, state: 'stopped'),
            );
          }
          if (method == 'call.dial') {
            return _json({'ok': 1});
          }
          if (method == 'call.status') {
            final slot = req['slot'] as int;
            if (slot == 1) {
              if (enableConcurrencyGates) {
                slot1CallsCount++;
                if (slot1CallsCount == 2) await t1Gate.future;
                if (slot1CallsCount == 3) await m2Gate.future;
              }
              return _json({'ok': 1, 'slot': 1, 'calls': slot1Payload});
            }
            if (enableConcurrencyGates) {
              await slot2Gate.future;
            }
            return _json({'ok': 1, 'slot': 2, 'calls': slot2Payload});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      expect((await voCtrl.dialCellular(slot: 1, number: '10086')).ok, isTrue);
      // Initial auto refresh completes with empty list before enabling concurrency gates.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      enableConcurrencyGates = true;
      slot1CallsCount = 1;
      expect(container.read(vowifiProvider).pendingCellularDial, isNotNull);

      // N-03: timer T1 starts, manual M2 starts and finishes first -> timer T3 MUST still be blocked!
      final t1 = voCtrl.refreshCellularCalls(1, fromTimer: true);
      final m2 = voCtrl.refreshCellularCalls(1, fromTimer: false);
      m2Gate.complete();
      await m2;
      final countBeforeT3 = slot1CallsCount;
      await voCtrl.refreshCellularCalls(1, fromTimer: true);
      expect(slot1CallsCount, countBeforeT3);
      t1Gate.complete();
      await t1;

      // B-12: unrelated incoming call does NOT clear pendingCellularDial.
      slot1Payload = [
        {'id': 1, 'direction': 'incoming', 'mode': 'voice', 'state_code': 4, 'state_text': '来电', 'number': '10010'},
      ];
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).pendingCellularDial, isNotNull);

      // Late slot 2 response does NOT overwrite slot 1 snapshot.
      final s2Fut = voCtrl.refreshCellularCalls(2);
      slot2Payload = [
        {'id': 3, 'direction': 'incoming', 'mode': 'voice', 'state_code': 4, 'state_text': '来电', 'number': '99999'},
      ];
      slot2Gate.complete();
      await s2Fut;
      expect(container.read(vowifiProvider).cellularCallsBySlot[1]?.calls.first.number, '10010');
      expect(container.read(vowifiProvider).cellularCallsBySlot[2]?.calls.first.number, '99999');

      // Matching outgoing call clears pendingCellularDial.
      slot1Payload = [
        {'id': 2, 'direction': 'outgoing', 'mode': 'voice', 'state_code': 0, 'state_text': '通话中', 'number': '10086'},
      ];
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).pendingCellularDial, isNull);

      // N-04: id=0 / missing id parsed as null and refused for DTMF.
      slot1Payload = [
        {'id': 0, 'direction': 'outgoing', 'mode': 'voice', 'state_code': 0, 'state_text': '通话中', 'number': '10086'},
      ];
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).cellularCallsBySlot[1]?.calls.first.id, isNull);
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '5')).ok, isFalse);

      // N-04: duplicate IDs rejected too.
      final dupSnap = CellularCallsSnapshot.fromJson({
        'slot': 1,
        'calls': [
          {'id': 2, 'state_code': 0, 'mode': 'voice', 'number': '10086'},
          {'id': 2, 'state_code': 0, 'mode': 'voice', 'number': '10010'},
        ],
      });
      expect(dupSnap.hasUniqueValidIds, isFalse);
    });

    test('R3-B-01 & R3-B-02: manual refreshAll does not wedge switch poll; missing running stays locked', () async {
      var swMode = 'missing';
      var blockNextPoll = false;
      final pollStarted = Completer<void>();
      final pollGate = Completer<void>();
      var swCount = 0;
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
            swCount++;
            if (blockNextPoll) {
              blockNextPoll = false;
              if (!pollStarted.isCompleted) pollStarted.complete();
              await pollGate.future;
              return _json({'ok': 1, 'running': true});
            }
            if (swMode == 'missing') return _json({'ok': 1});
            if (swMode == 'true') return _json({'ok': 1, 'running': true});
            return _json({'ok': 1, 'running': false});
          }
          if (opts.uri.path == '/api/wifi/clients') {
            return _json({'ok': 0, 'error': 'err'}, status: 500);
          }
          if (opts.uri.path == '/api/logs/status') {
            return _json({'ok': 0, 'error': 'err'}, status: 500);
          }
          if (opts.uri.path == '/api/bluetooth/status') {
            return _json({'ok': 1, 'running': false, 'enabled': false});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final ctrl = container.read(deviceOpsProvider.notifier);

      // R3-B-02: missing `running` sets switchStatusUnknown=true, blocks switchSim, starts poll.
      await ctrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect((await ctrl.switchSim(2, flash: false)).ok, isFalse);

      // R3-B-01: wait for 2s poll to enter pollGate, run manual refreshAll (bumps _switchStateSeq), then release pollGate.
      blockNextPoll = true;
      await pollStarted.future.timeout(const Duration(seconds: 4));
      swMode = 'true';
      await ctrl.refreshAll();
      pollGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Next timer tick MUST still run (poll ownership token not wedged!).
      final countBefore = swCount;
      swMode = 'false';
      for (var i = 0; i < 30 && swCount == countBefore; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(swCount, greaterThan(countBefore));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(deviceOpsProvider).switchRunning, isFalse);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isFalse);
    });

    testWidgets('B-17: DeviceOpsPage shows loading state then explicit unknown cards for storage and Wi-Fi', (tester) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final stubConn = _StubAuthedConnectionController();
      final stubOps = _StubDeviceOpsController(
        const DeviceOpsState(
          loading: true,
          wifiKnown: false,
          storageKnown: false,
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(() => stubConn),
            deviceOpsProvider.overrideWith(() => stubOps),
          ],
          child: const MaterialApp(home: DeviceOpsPage()),
        ),
      );
      await tester.pump();
      expect(find.textContaining('正在读取 Wi-Fi 终端列表'), findsOneWidget);
      expect(find.textContaining('正在读取存储与日志状态'), findsOneWidget);

      stubOps.emit(
        const DeviceOpsState(
          loading: false,
          wifiKnown: false,
          storageKnown: false,
        ),
      );
      await tester.pump();
      expect(find.textContaining('未能读取存储与日志状态'), findsOneWidget);
      expect(find.textContaining('未能读取 Wi-Fi 终端列表'), findsOneWidget);
    });

    testWidgets('VoWifiControlPanel displays distinct unknown service state when service_active is omitted', (tester) async {
      final unknownBundle = VoWifiStatusBundle.fromJson({
        'service_enabled': true,
        'env': {'ims_go': {'available': true}},
        'status': {'state': 'unknown', 'state_label': '未知'},
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConnectionController.new),
            vowifiProvider.overrideWith(() => _StubVoWifiController(unknownBundle)),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: VoWifiControlPanel(onOpenConfig: () {}),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('mu300-vowifi 状态未知'), findsOneWidget);
      expect(find.text('mu300-vowifi 已停止'), findsNothing);
    });
  });

}
