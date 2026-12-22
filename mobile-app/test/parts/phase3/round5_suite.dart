part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round5Tests() {
  group('Phase 3 Round 5 final regressions', () {
    const r5LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const r5CallA = '11111111111111111111111111111111';

    test('P1-N04 & P2-N02: echoed old token forces revoke; beginWrite throw during rotation returns null', () async {
      final pwGate = Completer<void>();
      final oldReadGate = Completer<void>();
      final container = await _createAuthed(
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            await pwGate.future;
            // Echo the SAME old token!
            return _json({'ok': 1, 'token': 'tok-p3-initial'});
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
      oldReadGate.complete();
      await oldReq;
      pwGate.complete();
      final pwRes = await pwFut;
      expect(pwRes.ok, isFalse);
      expect(pwRes.reloginRequired, isTrue);
      expect(container.read(connectionProvider).isAuthenticated, isFalse);

      // P2-N02: beginWrite() throws after password rotates token -> returns null (never stale error).
      final v2 = InMemorySecureVault();
      final storeGate = Completer<void>();
      final storeEntered = Completer<void>();
      final throwStore = _ThrowingGatedWriteStore(
        v2,
        onBeforeRecord: () {
          if (!storeEntered.isCompleted) {
            storeEntered.complete();
            return storeGate.future;
          }
          return null;
        },
      );
      final c2 = await _createAuthedWithStore(
        customVault: v2,
        customStore: throwStore,
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            return _json({'ok': 1, 'token': 'tok-p3-rotated-r5'});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(c2.dispose);
      final conn2 = c2.read(connectionProvider.notifier);
      final wFut = conn2.executeTrackedWrite(
        rpcMethod: 'system.drop_caches',
        params: const {},
        targetScope: 'sys:drop_caches',
      );
      await storeEntered.future;
      expect(
        (await conn2.changePassword(
          oldPassword: 'old-password',
          newPassword: 'new-password-2',
          confirmPassword: 'new-password-2',
        ))
            .ok,
        isTrue,
      );
      storeGate.completeError(StateError('disk full'));
      expect(await wFut, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(c2.read(connectionProvider).bearerToken, 'tok-p3-rotated-r5');
    });

    test('B-04 restart clears stale stop lock; R3-B-05/N-05 rejects spoofed line map & non-bool service_active', () async {
      var mode = 'active';
      var stopStatus = 504;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          if (method == 'vowifi.status') {
            if (mode == 'bogus_line') {
              return _json({
                'ok': 1,
                'service_active': true,
                'status': {
                  'lines': [
                    {'unexpected': 1},
                  ],
                },
              });
            }
            if (mode == 'str_bool_null_lines') {
              return _json({
                'ok': 1,
                'service_active': '0',
                'status': {'state': 'stopped', 'lines': null},
              });
            }
            return _json({
              'ok': 1,
              'service_active': true,
              'service_enabled': true,
              'sim2_standby': {'active': false},
              'status': {
                'state': 'registered',
                'lines': [
                  {
                    'line_id': r5LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'capabilities': ['browser_audio'],
                    'active_call': {
                      'line_id': r5LineA,
                      'call_id': r5CallA,
                      'from': '+447700900001',
                      'to': '+447700900002',
                      'direction': 'outgoing',
                      'state': 'active',
                    },
                  },
                ],
              },
            });
          }
          if (method == 'vowifi.stop') {
            return _json({'ok': 0, 'error': 'timeout'}, status: stopStatus);
          }
          if (method == 'vowifi.restart') {
            return _json({'ok': 1, 'msg': 'restarted'});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      expect(await voCtrl.refreshStatus(), isTrue);

      // R3-B-05 / N-05: reject spoofed line map and string service_active + lines:null; mark serviceStatusStale.
      mode = 'bogus_line';
      expect(await voCtrl.refreshStatus(), isFalse);
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect(container.read(vowifiProvider).bundle, isNotNull);

      mode = 'str_bool_null_lines';
      expect(await voCtrl.refreshStatus(), isFalse);
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);

      // B-04: uncertain stop locks audio, then successful restart with fresh running snapshot clears stale stop lock.
      mode = 'active';
      expect(await voCtrl.refreshStatus(), isTrue);
      expect(container.read(vowifiProvider).serviceStatusStale, isFalse);
      expect(voCtrl.isCallAudioReady(r5CallA, lineId: r5LineA), isTrue);

      final stopRes = await voCtrl.controlService('stop');
      expect(stopRes.ok, isFalse);
      expect(voCtrl.isCallAudioReady(r5CallA, lineId: r5LineA), isFalse);

      final restartRes = await voCtrl.controlService('restart');
      expect(restartRes.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(voCtrl.isCallAudioReady(r5CallA, lineId: r5LineA), isTrue);
    });

    test('R3-B-02 first switch_status failure locks switchSim; R4-B-01/02/03 cellular strictness, lifecycle & hangup freeze', () async {
      final opsContainer = await _createAuthed(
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
            return _json({'ok': 0, 'error': 'rpc err'}, status: 500);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(opsContainer.dispose);
      final opsCtrl = opsContainer.read(deviceOpsProvider.notifier);
      await opsCtrl.refreshAll();
      expect(opsContainer.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect((await opsCtrl.switchSim(2, flash: false)).ok, isFalse);

      // R4-B-01, R4-B-02, R4-B-03
      List<dynamic> rawCalls = [
        {'id': 1, 'state_code': 0, 'mode': 'voice', 'number': '10086'},
      ];
      var hangupSent = 0;
      final cellContainer = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          if (method == 'vowifi.status') {
            return _json({
              'ok': 1,
              'service_active': false,
              'sim2_standby': {'active': false},
              'status': {'state': 'stopped'},
            });
          }
          if (method == 'call.status') {
            return _json({'ok': 1, 'slot': 1, 'calls': rawCalls});
          }
          if (method == 'call.hangup') {
            hangupSent++;
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(cellContainer.dispose);
      final voCtrl = cellContainer.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);

      // R4-B-01: null element in `calls` marks slot stale & blocks DTMF.
      rawCalls = [
        {'id': 1, 'state_code': 0, 'mode': 'voice', 'number': '10086'},
        null,
      ];
      await voCtrl.refreshCellularCalls(1);
      expect(cellContainer.read(vowifiProvider).isCellularSlotStale(1), isTrue);
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1')).ok, isFalse);

      // R4-B-03: stale slot blocks hangupCellular.
      expect((await voCtrl.hangupCellular(slot: 1, expectedCallIds: {1})).ok, isFalse);
      expect(hangupSent, 0);

      // R4-B-01: missing mode blocks DTMF.
      rawCalls = [
        {'id': 1, 'state_code': 0, 'number': '10086'},
      ];
      await voCtrl.refreshCellularCalls(1);
      expect(cellContainer.read(vowifiProvider).isCellularSlotStale(1), isFalse);
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1')).ok, isFalse);

      // R4-B-03: changed expectedCallIds blocks hangupCellular.
      expect((await voCtrl.hangupCellular(slot: 1, expectedCallIds: {99})).ok, isFalse);
      expect(hangupSent, 0);

      // R4-B-02: background marks cellular slot stale & serviceStatusStale; resume refreshes slot 1.
      cellContainer.read(appLifecycleProvider.notifier).state = false;
      expect(cellContainer.read(vowifiProvider).isCellularSlotStale(1), isTrue);
      expect(cellContainer.read(vowifiProvider).serviceStatusStale, isTrue);
      rawCalls = [
        {'id': 2, 'state_code': 0, 'mode': 'voice', 'number': '10010'},
      ];
      cellContainer.read(appLifecycleProvider.notifier).state = true;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(cellContainer.read(vowifiProvider).isCellularSlotStale(1), isFalse);
      expect(
        cellContainer.read(vowifiProvider).cellularCallsBySlot[1]?.calls.first.id,
        2,
      );
      expect((await voCtrl.hangupCellular(slot: 1, expectedCallIds: {2})).ok, isTrue);
      expect(hangupSent, 1);
    });

    testWidgets('R4-B-04: VoWifiControlPanel shows 状态未知 when serviceStatusStale is true even with running bundle', (tester) async {
      final runningBundle = VoWifiStatusBundle.fromJson({
        'service_active': true,
        'service_enabled': true,
        'env': {'ims_go': {'available': true}},
        'status': {'state': 'registered', 'state_label': '已注册'},
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(_StubAuthedConnectionController.new),
            vowifiProvider.overrideWith(
              () => _StubVoWifiController(
                runningBundle,
                serviceStatusStale: true,
              ),
            ),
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
      expect(find.text('mu300-vowifi 运行中'), findsNothing);
      expect(find.textContaining('刷新失败，待核实'), findsOneWidget);
    });
  });

}
