part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round6Tests() {
  group('Phase 3 Round 6 final regressions', () {
    const r6LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const r6LineB = 'bbbbbbbbbbbbbbbbbbbbbbbb';
    const r6CallA = '11111111111111111111111111111111';

    Map<String, dynamic> r6StatusPayload({
      bool serviceActive = true,
      bool multiEnabled = false,
      bool multiBlocked = false,
      bool sim2StandbyActive = false,
      List<Map<String, dynamic>>? lines,
      List<Map<String, dynamic>>? multiCandidates,
      String state = 'registered',
    }) {
      return {
        'ok': 1,
        'service_active': serviceActive,
        'sim2_standby': {'active': sim2StandbyActive},
        'multi_blocked': multiBlocked,
        'config': {
          'multi_enabled': multiEnabled,
          'multi_profiles': multiEnabled ? [r6LineA, r6LineB] : <String>[],
          'busy_call_mode': 'reject',
        },
        if (multiCandidates != null) 'multi_candidates': multiCandidates,
        'status': {
          'state': state,
          if (lines != null) 'lines': lines,
        },
      };
    }

    test('P2-A: disposed VoWifiAudioSessionController disconnect() does not clear route listener', () async {
      final engine = _HookVoiceEngine();
      final container1 = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          if (body['method'] == 'vowifi.audio') {
            return _json({'ok': 1, 'rate': 8000});
          }
          return _json({'ok': 1});
        },
      );
      final ctrl1 = container1.read(vowifiAudioProvider.notifier);
      container1.dispose();

      // Simulate a new controller registering a fresh route listener on a shared engine.
      var newListenerCalls = 0;
      engine.setRouteChangeListener((route, {required paused}) {
        newListenerCalls++;
      });

      await ctrl1.disconnect(sendRemoteClose: false);
      engine.emitRouteChange(AudioRoute.speaker, paused: true);
      expect(newListenerCalls, 1);
    });

    test('P2-NEW-01: older failing setRoute probe does not overwrite newer succeeding setRoute', () async {
      final engine = _HookVoiceEngine();
      final opAEntered = Completer<void>();
      final failAGate = Completer<void>();
      var routeCall = 0;

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          if (body['method'] == 'vowifi.audio') {
            return _json({'ok': 1, 'rate': 8000});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);
      final okConn = await audioCtrl.connect(
        callId: r6CallA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(okConn.ok, isTrue);

      var probeCalls = 0;
      engine.onSetRoute = (r) async {
        routeCall++;
        if (routeCall == 1) {
          if (!opAEntered.isCompleted) opAEntered.complete();
          await failAGate.future;
          throw StateError('route A failed');
        }
        engine.route = r;
        return r;
      };
      engine.onGetCurrentRoute = () async {
        probeCalls++;
        return AudioRoute.unknown;
      };

      final futA = audioCtrl.setRoute(AudioRoute.bluetooth);
      await opAEntered.future;
      final futB = audioCtrl.setRoute(AudioRoute.speaker);
      failAGate.complete();
      final resB = await futB;
      final resA = await futA;
      expect(resB, AudioRoute.speaker);
      expect(resA, AudioRoute.earpiece);
      expect(probeCalls, 0);
      expect(container.read(vowifiAudioProvider).route, AudioRoute.speaker);
      expect(container.read(vowifiAudioProvider).error, isNull);
    });

    test('P1-01: incomplete restart/stop preserves stop lock and marks status stale', () async {
      var mode = 'active';
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'vowifi.status') {
            return _json(
              r6StatusPayload(
                serviceActive: mode != 'stopped',
                state: mode == 'stopped' ? 'stopped' : 'registered',
                lines: [
                  {
                    'line_id': r6LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                    'active_call': {
                      'line_id': r6LineA,
                      'call_id': r6CallA,
                      'direction': 'outgoing',
                      'state': 'active',
                    },
                  },
                ],
              ),
            );
          }
          if (m == 'vowifi.stop') {
            if (mode == 'incomplete_stop') {
              return _json({'ok': 1, 'msg': 'stopping'});
            }
            return _json({'ok': 0, 'error': 'timeout'}, status: 504);
          }
          if (m == 'vowifi.restart') {
            return _json({'ok': 1, 'msg': 'restarting'});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      expect(voCtrl.isCallAudioReady(r6CallA, lineId: r6LineA), isTrue);

      // Pause auto-refresh so we observe state right after incomplete restart.
      container.read(appLifecycleProvider.notifier).state = false;
      mode = 'active';
      final stopUncertain = await voCtrl.controlService('stop');
      expect(stopUncertain.ok, isFalse);
      expect(voCtrl.isCallAudioReady(r6CallA, lineId: r6LineA), isFalse);

      // Background restart is rejected upfront (P1-02 residual); resume to test incomplete foreground restart.
      expect((await voCtrl.controlService('restart')).ok, isFalse);
      container.read(appLifecycleProvider.notifier).state = true;
      final restartIncomplete = await voCtrl.controlService('restart');
      expect(restartIncomplete.ok, isTrue);
      // Old cached running bundle MUST NOT lift stop lock.
      expect(voCtrl.isCallAudioReady(r6CallA, lineId: r6LineA), isFalse);
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);

      // Resume & get fresh stopped status, then test incomplete stop cannot trust cached stopped state.
      container.read(appLifecycleProvider.notifier).state = true;
      mode = 'stopped';
      await voCtrl.refreshStatus();
      container.read(appLifecycleProvider.notifier).state = false;
      mode = 'incomplete_stop';
      final stopInc = await voCtrl.controlService('stop');
      expect(stopInc.ok, isTrue);
      expect(voCtrl.isCallAudioReady(r6CallA, lineId: r6LineA), isFalse);
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
    });

    test('P1-02: background pause invalidates in-flight vowifi.status and blocks stale clearing', () async {
      final statusGate = Completer<void>();
      var blockStatus = false;
      var callActive = true;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'vowifi.status') {
            if (blockStatus) await statusGate.future;
            return _json(
              r6StatusPayload(
                sim2StandbyActive: false,
                lines: [
                  {
                    'line_id': r6LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                  },
                ],
              ),
            );
          }
          if (m == 'vowifi.voice_arm') {
            return _json(
              r6StatusPayload(
                sim2StandbyActive: false,
                lines: [
                  {
                    'line_id': r6LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                  },
                ],
              ),
            );
          }
          if (m == 'call.status') {
            return _json({
              'ok': 1,
              'slot': 1,
              'calls': callActive
                  ? [
                      {
                        'id': 1,
                        'direction': 'outgoing',
                        'mode': 'voice',
                        'state_code': 0,
                        'state_text': '通话中',
                        'number': '10086',
                      },
                    ]
                  : <Map<String, dynamic>>[],
            });
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).isSim2CellularAllowed, isTrue);

      blockStatus = true;
      final inFlightStatus = voCtrl.refreshStatus();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      container.read(appLifecycleProvider.notifier).state = false;
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect(container.read(vowifiProvider).sim2StandbyStale, isTrue);
      expect(container.read(vowifiProvider).isSim2CellularAllowed, isFalse);

      // Completing the pre-background status read must NOT clear stale flags.
      statusGate.complete();
      expect(await inFlightStatus, isFalse);
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect(container.read(vowifiProvider).sim2StandbyStale, isTrue);

      // P1-07: starting a snapshot-dependent write while backgrounded is rejected upfront.
      expect((await voCtrl.armVoiceOtp(lineId: r6LineA)).ok, isFalse);
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect(container.read(vowifiProvider).sim2StandbyStale, isTrue);

      // Hangup started before pause and finishing in background must NOT clear stale slot.
      final hangupGate = Completer<void>();
      final hangupEntered = Completer<void>();
      var blockHangup = false;
      final cBg = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'call.status') {
            return _json({
              'ok': 1,
              'slot': 1,
              'calls': callActive
                  ? [
                      {
                        'id': 1,
                        'direction': 'outgoing',
                        'mode': 'voice',
                        'state_code': 0,
                        'state_text': '通话中',
                        'number': '10086',
                      },
                    ]
                  : <Map<String, dynamic>>[],
            });
          }
          if (m == 'call.hangup') {
            if (blockHangup) {
              if (!hangupEntered.isCompleted) hangupEntered.complete();
              await hangupGate.future;
            }
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(cBg.dispose);
      final bgCtrl = cBg.read(vowifiProvider.notifier);
      await bgCtrl.refreshCellularCalls(1);
      expect(cBg.read(vowifiProvider).isCellularSlotStale(1), isFalse);
      blockHangup = true;
      final huFut = bgCtrl.hangupCellular(slot: 1, expectedCallIds: {1});
      await hangupEntered.future;
      cBg.read(appLifecycleProvider.notifier).state = false;
      callActive = false;
      hangupGate.complete();
      expect((await huFut).ok, isTrue);
      expect(cBg.read(vowifiProvider).isCellularSlotStale(1), isTrue);
    });

    test('P1-03, P1-04, P1-05, P2-03, P2-05: stale ack, multi target freeze, voice_call_active mutex, invalid legacy IDs & root fallback', () async {
      var multiEnabled = true;
      var lineALine = r6LineA;
      var lineAIccid = '894400001111';
      var serviceActive = true;
      var multiBlocked = false;
      var lineARecording = false;
      var returnBadRootVoiceFlag = false;
      final sentMethods = <String>[];
      final bVault = InMemorySecureVault();
      final bStore = _GatedPendingWriteStore(bVault);
      final container = await _createAuthedWithStore(
        customVault: bVault,
        customStore: bStore,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          sentMethods.add(m);
          if (m == 'vowifi.status') {
            if (returnBadRootVoiceFlag) {
              return _json({
                'ok': 1,
                'service_active': true,
                'status': {'state': 'registered', 'voice_call_active': 'invalid'},
              });
            }
            return _json(
              r6StatusPayload(
                serviceActive: serviceActive,
                multiEnabled: multiEnabled,
                multiBlocked: multiBlocked,
                multiCandidates: [
                  {
                    'line_id': r6LineA,
                    'iccid_masked': '894400001111',
                    'enabled': true,
                    'available': true,
                  },
                  {
                    'line_id': r6LineB,
                    'iccid_masked': '894400002222',
                    'enabled': false,
                    'available': true,
                  },
                ],
                lines: [
                  {
                    'line_id': lineALine,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': lineAIccid,
                    'voice_call_active': lineARecording,
                    'capabilities': ['browser_audio'],
                  },
                  if (multiEnabled)
                    {
                      'line_id': r6LineB,
                      'slot': 2,
                      'state': 'registered',
                      'registered': true,
                      'iccid_masked': '894400002222',
                      'capabilities': ['browser_audio'],
                    },
                ],
              ),
            );
          }
          if (m == 'vowifi.multi_ack') {
            return _json({'ok': 1});
          }
          if (m == 'vowifi.reregister') {
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);

      // P2-05: invalid root voice_call_active rejected by refreshStatus().
      returnBadRootVoiceFlag = true;
      expect(await voCtrl.refreshStatus(), isFalse);
      returnBadRootVoiceFlag = false;

      // P1-04: multi-mode empty target rejected for arm/disarm/reregister/ussi; global reregister allowed.
      await voCtrl.refreshStatus();
      expect((await voCtrl.armVoiceOtp(lineId: '')).ok, isFalse);
      expect((await voCtrl.disarmVoiceOtp(lineId: '')).ok, isFalse);
      expect((await voCtrl.reregister(lineId: '')).ok, isFalse);
      expect(
        (await voCtrl.sendVoWifiUssi(lineId: '', action: 'send', code: '*100#')).ok,
        isFalse,
      );
      expect((await voCtrl.reregister(global: true)).ok, isTrue);

      // P1-04 pre-dispatch identity freeze on reregister.
      final gate = Completer<void>();
      final entered = Completer<void>();
      bStore.onBeforeRecord = () {
        if (!entered.isCompleted) {
          entered.complete();
          return gate.future;
        }
        return null;
      };
      sentMethods.clear();
      final regFut = voCtrl.reregister(lineId: r6LineA);
      await entered.future;
      lineAIccid = '894400009999';
      await voCtrl.refreshStatus();
      gate.complete();
      expect((await regFut).ok, isFalse);
      expect(sentMethods.where((m) => m == 'vowifi.reregister'), isEmpty);
      bStore.onBeforeRecord = null;
      lineAIccid = '894400001111';

      // P1-05: voice_call_active=true with active_call=null blocks BOTH dialCellular and dialVoWifi.
      lineARecording = true;
      await voCtrl.refreshStatus();
      expect((await voCtrl.dialCellular(slot: 1, number: '10086')).ok, isFalse);
      expect((await voCtrl.dialVoWifi(lineId: r6LineB, to: '10086')).ok, isFalse);
      lineARecording = false;

      // P2-03: multiEnabled=false still rejects stale historical line IDs.
      expect(
        (await voCtrl.saveMultiConfig(
          multiEnabled: false,
          multiProfiles: const ['cccccccccccccccccccccccc'],
          busyCallMode: 'reject',
        ))
            .ok,
        isFalse,
      );
      expect(
        (await voCtrl.saveMultiConfig(
          multiEnabled: false,
          multiProfiles: const [],
          busyCallMode: 'reject',
        ))
            .ok,
        isTrue,
      );

      // P1-03: stale stopped status rejects acknowledgeMultiBlocked.
      serviceActive = false;
      multiBlocked = true;
      multiEnabled = false;
      lineALine = r6LineA;
      await voCtrl.refreshStatus();
      container.read(appLifecycleProvider.notifier).state = false;
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect(
        (await voCtrl.acknowledgeMultiBlocked(r6LineA, manualVerified: true)).ok,
        isFalse,
      );
    });

    test('P1-06: hangupCellular immediately marks slot stale on accepted and uncertain responses', () async {
      final refreshGate = Completer<void>();
      var blockRefresh = false;
      var hangupStatus = 200;
      var dtmfSent = 0;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'call.status') {
            if (blockRefresh) await refreshGate.future;
            return _json({
              'ok': 1,
              'slot': 1,
              'calls': [
                {
                  'id': 5,
                  'direction': 'outgoing',
                  'mode': 'voice',
                  'state_code': 0,
                  'state_text': '通话中',
                  'number': '10086',
                },
              ],
            });
          }
          if (m == 'call.hangup') {
            return _json(
              hangupStatus == 200 ? {'ok': 1} : {'ok': 0, 'error': 'timeout'},
              status: hangupStatus,
            );
          }
          if (m == 'call.dtmf') {
            dtmfSent++;
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshCellularCalls(1);
      blockRefresh = true;
      expect((await voCtrl.hangupCellular(slot: 1, expectedCallIds: {5})).ok, isTrue);
      expect(container.read(vowifiProvider).isCellularSlotStale(1), isTrue);
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1')).ok, isFalse);
      expect(dtmfSent, 0);

      refreshGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      blockRefresh = false;
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).isCellularSlotStale(1), isFalse);

      // Uncertain (504) hangup while slot is fresh also marks slot stale immediately before refresh returns.
      hangupStatus = 504;
      final refreshGate2 = Completer<void>();
      var blockRefresh2 = true;
      // Use a dedicated fresh container so refreshGate2 isolates the 504 hangup path cleanly.
      final c2 = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'call.status') {
            if (blockRefresh2) {
              blockRefresh2 = false;
              await refreshGate2.future;
            }
            return _json({
              'ok': 1,
              'slot': 1,
              'calls': [
                {
                  'id': 6,
                  'direction': 'outgoing',
                  'mode': 'voice',
                  'state_code': 0,
                  'state_text': '通话中',
                  'number': '10086',
                },
              ],
            });
          }
          if (m == 'call.hangup') {
            return _json({'ok': 0, 'error': 'timeout'}, status: 504);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(c2.dispose);
      final voCtrl2 = c2.read(vowifiProvider.notifier);
      blockRefresh2 = false;
      await voCtrl2.refreshCellularCalls(1);
      expect(c2.read(vowifiProvider).isCellularSlotStale(1), isFalse);
      blockRefresh2 = true;
      expect((await voCtrl2.hangupCellular(slot: 1, expectedCallIds: {6})).ok, isFalse);
      expect(c2.read(vowifiProvider).isCellularSlotStale(1), isTrue);
      refreshGate2.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test('P2-04: probeSimSlot rejects while switchRunning or switchStatusUnknown', () async {
      var probeCalls = 0;
      var swMode = 'missing';
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'sim.overview') {
            return _json({'ok': 1, 'slots': []});
          }
          if (m == 'sim.switch_status') {
            if (swMode == 'missing') return _json({'ok': 1});
            return _json({'ok': 1, 'running': swMode == 'running'});
          }
          if (m == 'sim.probe_slot') {
            probeCalls++;
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final opsCtrl = container.read(deviceOpsProvider.notifier);
      await opsCtrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect((await opsCtrl.probeSimSlot(2)).ok, isFalse);
      expect(probeCalls, 0);

      swMode = 'running';
      await opsCtrl.refreshAll();
      expect((await opsCtrl.probeSimSlot(2)).ok, isFalse);
      expect(probeCalls, 0);
    });

    testWidgets('P2-01: Bluetooth tile shows loading then disables switch when unknown', (tester) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final stubConn = _StubAuthedConnectionController();
      final stubOps = _StubDeviceOpsController(
        const DeviceOpsState(loading: true, btKnown: false),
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
      expect(find.text('加载中…'), findsOneWidget);
      final swLoading = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
      expect(swLoading.onChanged, isNull);

      stubOps.emit(const DeviceOpsState(loading: false, btKnown: false));
      await tester.pump();
      expect(find.text('状态未知'), findsOneWidget);
      final swUnknown = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
      expect(swUnknown.onChanged, isNull);
    });

    testWidgets('P2-02: CommPage keeps missing focused call suppressed on subsequent frames', (tester) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final bundle = VoWifiStatusBundle.fromJson(
        r6StatusPayload(
          lines: [
            {
              'line_id': r6LineA,
              'slot': 2,
              'state': 'registered',
              'registered': true,
              'iccid_masked': '894400001111',
              'active_call': {
                'line_id': r6LineA,
                'call_id': r6CallA,
                'from': '+447700900099',
                'direction': 'incoming',
                'state': 'ringing',
              },
            },
          ],
        ),
      );
      final stubConn = _StubAuthedConnectionController();
      final stubVo = _StubVoWifiController(bundle);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(() => stubConn),
            vowifiProvider.overrideWith(() => stubVo),
            commSubTabProvider.overrideWith((ref) => 1),
            focusedVoWifiCallProvider.overrideWith(
              (ref) => (callId: '99999999999999999999999999999999', lineId: r6LineB),
            ),
          ],
          child: MaterialApp(home: Scaffold(body: CommPage(onOpenConfig: () {}))),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      // The ended focus target must NOT auto-fall back to the unrelated ringing call card.
      expect(find.textContaining('目标来电已结束或状态已变化'), findsOneWidget);
      expect(find.text('接听'), findsNothing);
    });
  });

}
