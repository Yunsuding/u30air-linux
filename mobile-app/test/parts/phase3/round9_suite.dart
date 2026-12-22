part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round9Tests() {
  group('Phase 3 Round 9 regressions', () {
    const r9LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const r9LineB = 'bbbbbbbbbbbbbbbbbbbbbbbb';
    const r9LineC = 'cccccccccccccccccccccccc';
    const r9CallA = '11111111111111111111111111111111';
    const r9CallB = '22222222222222222222222222222222';
    const r9CallC = '33333333333333333333333333333333';

    Map<String, dynamic> r9StatusPayload({
      bool serviceActive = true,
      bool sim2StandbyActive = false,
      bool multiBlocked = false,
      List<Map<String, dynamic>>? lines,
      List<Map<String, dynamic>>? multiCandidates,
      String state = 'registered',
    }) {
      return {
        'ok': 1,
        'service_active': serviceActive,
        'service_enabled': true,
        'env': {'ims_go': {'available': true}},
        'sim2_standby': {'active': sim2StandbyActive},
        'multi_blocked': multiBlocked,
        if (multiCandidates != null) 'multi_candidates': multiCandidates,
        'status': {
          'state': state,
          'state_label': state,
          if (lines != null) 'lines': lines,
        },
        'config': {
          'multi_enabled': (lines?.length ?? 0) > 1,
          'multi_profiles': const <String>[],
        },
      };
    }

    test('P2-R8-A03: muted + route-paused session probes drainMicPcm(0) and disconnects on AUDIO_IO_FAILED', () async {
      final engine = _HookVoiceEngine();
      final zeroProbes = <int>[];
      var throwHealthError = false;
      engine.onDrainWithMaxBytes = (maxBytes) async {
        zeroProbes.add(maxBytes);
        if (throwHealthError && maxBytes == 0) {
          throw PlatformException(code: 'AUDIO_IO_FAILED', message: 'track dead');
        }
        return Uint8List(0);
      };

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          if (method == 'vowifi.audio') {
            return _json({'ok': 1, 'rate': 8000, 'pcm': ''});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);
      final opened = await audioCtrl.connect(
        callId: r9CallA,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(opened.ok, isTrue);

      await audioCtrl.toggleMute();
      engine.emitRouteChange(AudioRoute.unknown, paused: true);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(zeroProbes, contains(0));
      expect(container.read(vowifiAudioProvider).isActive, isTrue);

      throwHealthError = true;
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(container.read(vowifiAudioProvider).isActive, isFalse);
      expect(container.read(vowifiAudioProvider).error, contains('AUDIO_IO_FAILED'));
    });

    test('P2-R7-A01 & P2-R8-A01: executeSafeRead fallback re-validates live endpoint and aborts return on cred change during storage write', () async {
      final vault = _HookSecureVault();
      final store = PendingWriteStore(vault);
      final writeEntered = Completer<void>();
      final writeGate = Completer<void>();
      var failPrimary = false;
      var gateDeviceWrite = false;
      var hitBackup = 0;

      final client = U30ApiClient(
        dioFactory: (ep, _) {
          final dio = Dio(
            BaseOptions(
              followRedirects: false,
              validateStatus: (s) => s != null && s < 600,
            ),
          );
          dio.httpClientAdapter = _FakeHttpAdapter((opts) async {
            final isPrimary = opts.uri.host == 'primary.example.test';
            if (isPrimary && failPrimary && opts.uri.path != '/api/login') {
              throw DioException(
                requestOptions: opts,
                type: DioExceptionType.connectionError,
              );
            }
            if (opts.uri.path == '/api/ping') {
              return _json({
                'ok': 1,
                'service': 'u30air-webui',
                'device_id': 'dev-r9-fb',
                'panel_version': '1.0.0',
              });
            }
            if (opts.uri.path == '/api/login') {
              return _json({
                'ok': 1,
                'token': 'tok-r9-old',
                'expires_at': 1999999999,
              });
            }
            if (!isPrimary) {
              hitBackup++;
              return _json({'ok': 1, 'status': 'ok'});
            }
            return _json({'ok': 1});
          });
          return dio;
        },
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          pendingWriteStoreProvider.overrideWithValue(store),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final connCtrl = container.read(connectionProvider.notifier);
      await connCtrl.initialize();
      await connCtrl.addDevice(
        name: 'FbRouter',
        username: 'root',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-primary',
          label: 'Primary',
          baseUrl: 'https://primary.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await connCtrl.upsertEndpoint(
        container.read(connectionProvider).activeDeviceId!,
        const ServerEndpoint(
          id: 'ep-backup',
          label: 'Backup',
          baseUrl: 'https://backup.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      expect(await connCtrl.login(username: 'root', password: 'pw'), isTrue);

      failPrimary = true;
      gateDeviceWrite = true;
      vault.onWriteMetadata = (key, _) async {
        if (gateDeviceWrite && key == 'devices_v1') {
          gateDeviceWrite = false;
          if (!writeEntered.isCompleted) writeEntered.complete();
          await writeGate.future;
        }
      };

      final readFut = connCtrl.executeSafeRead(
        getPath: '/api/overview',
        expectedDeviceId: container.read(connectionProvider).activeDeviceId,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
      );
      await writeEntered.future;
      // Rotate/clear session while storage write is suspended before in-memory state update.
      final logoutFut = connCtrl.logout();
      writeGate.complete();
      await logoutFut;

      final res = await readFut;
      expect(hitBackup, 1);
      expect(res, isNull);
      expect(
        container.read(connectionProvider).activeDevice?.activeEndpointId,
        'ep-primary',
      );
    });

    test('P2-R8-A02 / R8-B-P2-03: guard-rejection cleanup catch ignores stale epoch after session switch', () async {
      final vault = InMemorySecureVault();
      final storeEntered = Completer<void>();
      final storeGate = Completer<void>();
      final loadEntered = Completer<void>();
      final loadGate = Completer<void>();
      var gateNextLoad = false;
      final store = _CleanupFaultWriteStore(
        vault,
        onBeforeRecord: () {
          if (!storeEntered.isCompleted) {
            storeEntered.complete();
            return storeGate.future;
          }
          return null;
        },
        onMarkConfirmed: (_) async => throw StateError('markConfirmed failed'),
        onLoad: () async {
          if (!gateNextLoad) {
            return const [];
          }
          if (!loadEntered.isCompleted) {
            loadEntered.complete();
            await loadGate.future;
          }
          return [
            PendingWriteRecord(
              id: 'stale-old-rec',
              deviceId: 'old-dev',
              action: 'vowifi.call',
              targetScope: 'vowifi:dial',
              status: PendingWriteStatus.needsVerification,
              createdAtEpochSec: 1700000000,
            ),
          ];
        },
      );
      final container = await _createAuthedWithStore(
        customVault: vault,
        customStore: store,
        handler: (opts) async => _json({'ok': 1}),
      );
      addTearDown(container.dispose);

      final connCtrl = container.read(connectionProvider.notifier);
      final devId = container.read(connectionProvider).activeDeviceId!;
      final epoch = container.read(connectionProvider).sessionEpoch;
      gateNextLoad = true;

      final writeFut = connCtrl.executeTrackedWrite(
        rpcMethod: 'vowifi.call',
        params: const {'action': 'dial'},
        targetScope: 'vowifi:dial',
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        preDispatchGuard: () => 'abort for test',
      );
      await storeEntered.future;
      storeGate.complete();
      await loadEntered.future;

      // Switch session while catch fallback store.load is suspended.
      await connCtrl.logout();
      loadGate.complete();
      await writeFut;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        container.read(connectionProvider).pendingWrites.any((r) => r.id == 'stale-old-rec'),
        isFalse,
      );
    });

    test('R8-B-P1-01: pre-pause queued dial, cellular DTMF/hangup, and multi_ack abort after resume', () async {
      final vault = InMemorySecureVault();
      Completer<void>? gate;
      Completer<void>? entered;
      final store = _GatedPendingWriteStore(
        vault,
        onBeforeRecord: () {
          final e = entered;
          if (e != null && !e.isCompleted) {
            e.complete();
            return gate?.future;
          }
          return null;
        },
      );
      var lineCall = <String, dynamic>{};
      var cellCalls = <Map<String, dynamic>>[];
      var serviceActive = true;
      var multiBlocked = false;
      final sentWrites = <String>[];

      final container = await _createAuthedWithStore(
        customVault: vault,
        customStore: store,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (m == 'vowifi.status') {
            return _json(
              r9StatusPayload(
                serviceActive: serviceActive,
                multiBlocked: multiBlocked,
                multiCandidates: [
                  {'line_id': r9LineA, 'enabled': true, 'available': true},
                ],
                lines: [
                  {
                    'line_id': r9LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                    if (lineCall.isNotEmpty) 'active_call': lineCall,
                  },
                ],
              ),
            );
          }
          if (m == 'call.status') {
            return _json({'ok': 1, 'slot': req['slot'], 'calls': req['slot'] == 1 ? cellCalls : []});
          }
          if (m == 'vowifi.call' ||
              m == 'call.dial' ||
              m == 'call.dtmf' ||
              m == 'call.hangup' ||
              m == 'vowifi.multi_ack') {
            sentWrites.add(m);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);
      await voCtrl.refreshCellularCalls(2);

      Future<void> pauseAndResume() async {
        container.read(appLifecycleProvider.notifier).state = false;
        container.read(appLifecycleProvider.notifier).state = true;
        await voCtrl.refreshStatus();
        await voCtrl.refreshCellularCalls(1);
        await voCtrl.refreshCellularCalls(2);
      }

      // 1. dialVoWifi queued pre-pause -> aborted in preDispatchGuard after resume.
      final c1 = Completer<void>();
      final g1 = Completer<void>();
      entered = c1;
      gate = g1;
      final f1 = voCtrl.dialVoWifi(lineId: r9LineA, to: '10086');
      await c1.future;
      await pauseAndResume();
      g1.complete();
      expect((await f1).ok, isFalse);

      // 2. dialCellular queued pre-pause -> aborted after resume.
      final c2 = Completer<void>();
      final g2 = Completer<void>();
      entered = c2;
      gate = g2;
      final f2 = voCtrl.dialCellular(slot: 1, number: '10086');
      await c2.future;
      await pauseAndResume();
      g2.complete();
      expect((await f2).ok, isFalse);

      // 3. sendCellularDtmf queued pre-pause -> aborted after resume.
      cellCalls = [
        {'id': 7, 'direction': 'outgoing', 'mode': 'voice', 'state_code': 0, 'state_text': '通话中', 'number': '10086'},
      ];
      await voCtrl.refreshCellularCalls(1);
      final c3 = Completer<void>();
      final g3 = Completer<void>();
      entered = c3;
      gate = g3;
      final f3 = voCtrl.sendCellularDtmf(slot: 1, digits: '1', expectedCallId: 7);
      await c3.future;
      await pauseAndResume();
      g3.complete();
      expect((await f3).ok, isFalse);

      // 4. hangupCellular queued pre-pause -> aborted after resume.
      final c4 = Completer<void>();
      final g4 = Completer<void>();
      entered = c4;
      gate = g4;
      final f4 = voCtrl.hangupCellular(slot: 1, expectedCallIds: {7});
      await c4.future;
      await pauseAndResume();
      g4.complete();
      expect((await f4).ok, isFalse);

      // 5. acknowledgeMultiBlocked queued pre-pause -> aborted after resume.
      serviceActive = false;
      multiBlocked = true;
      await voCtrl.refreshStatus();
      final c5 = Completer<void>();
      final g5 = Completer<void>();
      entered = c5;
      gate = g5;
      final f5 = voCtrl.acknowledgeMultiBlocked(r9LineA, manualVerified: true);
      await c5.future;
      await pauseAndResume();
      g5.complete();
      expect((await f5).ok, isFalse);

      expect(sentWrites, isEmpty);
    });

    test('R8-B-P1-02: DeviceOps _runRpc and _runDirectPost enforce lifecycle entry and preDispatchGuard', () async {
      final vault = InMemorySecureVault();
      Completer<void>? gate;
      Completer<void>? entered;
      final store = _GatedPendingWriteStore(
        vault,
        onBeforeRecord: () {
          final e = entered;
          if (e != null && !e.isCompleted) {
            e.complete();
            return gate?.future;
          }
          return null;
        },
      );
      final sent = <String>[];
      final container = await _createAuthedWithStore(
        customVault: vault,
        customStore: store,
        handler: (opts) async {
          if (opts.uri.path == '/api/bluetooth/toggle' ||
              opts.uri.path == '/api/logs/clean' ||
              opts.uri.path == '/api/wifi/block') {
            sent.add(opts.uri.path);
            return _json({'ok': 1});
          }
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'sim.overview') {
            return _json({
              'ok': 1,
              'active': 1,
              'sim2_standby': {'active': false},
            });
          }
          if (m == 'sim.switch_status') {
            return _json({'ok': 1, 'running': false});
          }
          if (m == 'vpn.status' || m == 'vowifi.status' || m == 'tailscale.status') {
            return _json({'ok': 1, 'running': false});
          }
          if (m.isNotEmpty) {
            sent.add(m);
            return _json({'ok': 1, 'accepted': true});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final opsCtrl = container.read(deviceOpsProvider.notifier);
      await opsCtrl.refreshAll();

      // Background entry rejected immediately.
      container.read(appLifecycleProvider.notifier).state = false;
      expect((await opsCtrl.toggleBluetooth(true)).ok, isFalse);
      expect((await opsCtrl.cleanLogs()).ok, isFalse);
      expect((await opsCtrl.switchSim(2)).ok, isFalse);

      // Resume -> queue switchSim -> pause & resume before dispatch -> rejected.
      container.read(appLifecycleProvider.notifier).state = true;
      await opsCtrl.refreshAll();
      final swC = Completer<void>();
      final swG = Completer<void>();
      entered = swC;
      gate = swG;
      final swFut = opsCtrl.switchSim(2);
      await swC.future;
      container.read(appLifecycleProvider.notifier).state = false;
      container.read(appLifecycleProvider.notifier).state = true;
      await opsCtrl.refreshAll();
      swG.complete();
      expect((await swFut).ok, isFalse);

      // Queue direct POST (toggleBluetooth) -> pause & resume before dispatch -> rejected.
      final btC = Completer<void>();
      final btG = Completer<void>();
      entered = btC;
      gate = btG;
      final btFut = opsCtrl.toggleBluetooth(true);
      await btC.future;
      container.read(appLifecycleProvider.notifier).state = false;
      container.read(appLifecycleProvider.notifier).state = true;
      btG.complete();
      expect((await btFut).ok, isFalse);

      expect(sent, isEmpty);
    });

    test('R8-B-P1-03: unsampled & TTL-expired cellular slots trigger on-demand call.status and fail closed', () async {
      final queriedSlots = <int>[];
      var failSlot2 = true;
      var slot1Calls = <Map<String, dynamic>>[];
      var dialSent = 0;

      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (m == 'vowifi.status') {
            return _json(
              r9StatusPayload(
                lines: [
                  {
                    'line_id': r9LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                  },
                ],
              ),
            );
          }
          if (m == 'call.status') {
            final slot = req['slot'] as int;
            queriedSlots.add(slot);
            if (slot == 2 && failSlot2) {
              return _json({'ok': 0, 'error': 'sim busy'}, status: 500);
            }
            return _json({
              'ok': 1,
              'slot': slot,
              'calls': slot == 1 ? slot1Calls : [],
            });
          }
          if (m == 'vowifi.call' || m == 'call.dial') {
            dialSent++;
            return _json({'ok': 1, 'call_id': r9CallB});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();

      // Unsampled slots -> on-demand probe runs; slot 2 fails -> dial blocked!
      expect((await voCtrl.dialVoWifi(lineId: r9LineA, to: '10086')).ok, isFalse);
      expect(queriedSlots, containsAll([1, 2]));
      expect(dialSent, 0);

      // Both succeed -> dial succeeds once.
      queriedSlots.clear();
      failSlot2 = false;
      expect((await voCtrl.dialVoWifi(lineId: r9LineA, to: '10086')).ok, isTrue);
      expect(dialSent, 1);

      // Age slot 1 past 15s TTL -> next dialCellular re-probes slot 1 and blocks on discovered call.
      voCtrl.dismissPendingDial();
      queriedSlots.clear();
      slot1Calls = [
        {'id': 5, 'direction': 'incoming', 'mode': 'voice', 'state_code': 4, 'state_text': '来电', 'number': '10010'},
      ];
      voCtrl.debugSetCellularFetchedAt(
        1,
        DateTime.now().subtract(const Duration(seconds: 20)),
      );
      expect((await voCtrl.dialCellular(slot: 1, number: '10086')).ok, isFalse);
      expect(queriedSlots, contains(1));
      expect(dialSent, 1);
    });

    test('R8-B-P2-01 & R8-B-P2-02: flash ACK honors explicit false/partial/unknown and ledger parity matches accepted:true', () async {
      // Pure helper parity check for R8-B-P2-02.
      const acceptedOnly = ApiResponseEnvelope(
        httpStatus: 200,
        ok: true,
        data: {'ok': 1, 'accepted': true},
      );
      expect(
        ConnectionController.isDefinitiveWriteResponse(acceptedOnly),
        isTrue,
      );
      expect(
        ConnectionController.isDefinitiveWriteResponse(
          acceptedOnly,
          treatAsyncAcceptAsPending: true,
        ),
        isFalse,
      );

      var ackPayload = <String, dynamic>{'ok': 1, 'accepted': true, 'flash': false};
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'sim.overview') {
            return _json({
              'ok': 1,
              'active': 1,
              'sim2_standby': {'active': false},
            });
          }
          if (m == 'sim.switch_status') {
            return _json({'ok': 1, 'running': false});
          }
          if (m == 'vpn.status' || m == 'vowifi.status' || m == 'tailscale.status') {
            return _json({'ok': 1, 'running': false});
          }
          if (m == 'sim.flash_switch') {
            return _json(ackPayload);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final opsCtrl = container.read(deviceOpsProvider.notifier);
      await opsCtrl.refreshAll();

      // 1. Explicit flash:false + single accepted:true keeps switchIsFlash=false AND ledger pending verification!
      expect((await opsCtrl.switchSim(2, flash: true)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isFalse);
      expect((await opsCtrl.cancelFlashSwitch()).ok, isFalse);
      expect(
        container.read(connectionProvider).pendingWrites.any(
              (r) => r.status == PendingWriteStatus.needsVerification,
            ),
        isTrue,
      );

      // 2. partial:true keeps switchStatusUnknown=true & switchIsFlash=false.
      await opsCtrl.refreshAll();
      ackPayload = {'ok': 1, 'accepted': true, 'flash': true, 'partial': true};
      expect((await opsCtrl.switchSim(2, flash: true)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);
      expect((await opsCtrl.cancelFlashSwitch()).ok, isFalse);

      // 3. Omitted flash/mode keeps switchStatusUnknown=true & switchIsFlash=false.
      await opsCtrl.refreshAll();
      ackPayload = {'ok': 1, 'accepted': true};
      expect((await opsCtrl.switchSim(2, flash: true)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);
      expect((await opsCtrl.cancelFlashSwitch()).ok, isFalse);
    });

    test('R8-B-P2-04: second stop returning fresh service_active:false clears stale prevStopping lock', () async {
      var stopStatus = 504;
      var stopActive = false;
      var statusActive = true;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'vowifi.status') {
            return _json(
              r9StatusPayload(
                serviceActive: statusActive,
                lines: [
                  {
                    'line_id': r9LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                    'active_call': {
                      'line_id': r9LineA,
                      'call_id': r9CallA,
                      'direction': 'incoming',
                      'state': 'active',
                    },
                  },
                ],
              ),
            );
          }
          if (m == 'vowifi.stop') {
            if (stopStatus != 200) {
              return _json({'ok': 0, 'error': 'timeout'}, status: stopStatus);
            }
            return _json(r9StatusPayload(serviceActive: stopActive, state: 'stopped'));
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      expect(voCtrl.isCallAudioReady(r9CallA, lineId: r9LineA), isTrue);

      // First stop fails with 504 -> sets prevStopping lock.
      expect((await voCtrl.controlService('stop')).ok, isFalse);
      expect(voCtrl.isCallAudioReady(r9CallA, lineId: r9LineA), isFalse);

      // Second stop returns fresh service_active:false -> clears _serviceStopping lock!
      stopStatus = 200;
      stopActive = false;
      expect((await voCtrl.controlService('stop')).ok, isTrue);

      // Later external restart reflected in fresh status -> audio ready again!
      statusActive = true;
      await voCtrl.refreshStatus();
      expect(voCtrl.isCallAudioReady(r9CallA, lineId: r9LineA), isTrue);
    });

    testWidgets('R8-B-P2-05: otherRinging distinguishes composite (lineId, callId), cycles 3 calls, and suppresses vanished target', (tester) async {
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Same callId across lineA & lineB must still show otherRinging banner!
      final dupIdBundle = VoWifiStatusBundle.fromJson(
        r9StatusPayload(
          lines: [
            {
              'line_id': r9LineA,
              'slot': 2,
              'label': 'Line-A',
              'state': 'registered',
              'registered': true,
              'active_call': {
                'line_id': r9LineA,
                'call_id': r9CallA,
                'from': '+44111',
                'direction': 'incoming',
                'state': 'ringing',
              },
            },
            {
              'line_id': r9LineB,
              'slot': 2,
              'label': 'Line-B',
              'state': 'registered',
              'registered': true,
              'active_call': {
                'line_id': r9LineB,
                'call_id': r9CallA,
                'from': '+44222',
                'direction': 'incoming',
                'state': 'ringing',
              },
            },
          ],
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionProvider.overrideWith(() => _StubAuthedConnectionController()),
            vowifiProvider.overrideWith(() => _StubVoWifiController(dupIdBundle)),
            commSubTabProvider.overrideWith((ref) => 1),
          ],
          child: MaterialApp(home: Scaffold(body: CommPage(onOpenConfig: () {}))),
        ),
      );
      await tester.pump();
      expect(find.textContaining('另一路来电振铃中：+44222'), findsOneWidget);

      // 3 simultaneous ringing lines cycle A -> B -> C -> A.
      final threeBundle = VoWifiStatusBundle.fromJson(
        r9StatusPayload(
          lines: [
            {
              'line_id': r9LineA,
              'slot': 2,
              'label': 'Line-A',
              'state': 'registered',
              'registered': true,
              'active_call': {
                'line_id': r9LineA,
                'call_id': r9CallA,
                'from': '+44111',
                'direction': 'incoming',
                'state': 'ringing',
              },
            },
            {
              'line_id': r9LineB,
              'slot': 2,
              'label': 'Line-B',
              'state': 'registered',
              'registered': true,
              'active_call': {
                'line_id': r9LineB,
                'call_id': r9CallB,
                'from': '+44222',
                'direction': 'incoming',
                'state': 'ringing',
              },
            },
            {
              'line_id': r9LineC,
              'slot': 2,
              'label': 'Line-C',
              'state': 'registered',
              'registered': true,
              'active_call': {
                'line_id': r9LineC,
                'call_id': r9CallC,
                'from': '+44333',
                'direction': 'incoming',
                'state': 'ringing',
              },
            },
          ],
        ),
      );
      final mutableVo = _MutableVoWifiController(threeBundle);
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            connectionProvider.overrideWith(() => _StubAuthedConnectionController()),
            vowifiProvider.overrideWith(() => mutableVo),
            commSubTabProvider.overrideWith((ref) => 1),
          ],
          child: MaterialApp(home: Scaffold(body: CommPage(onOpenConfig: () {}))),
        ),
      );
      await tester.pump();
      expect(find.textContaining('下一路：+44222'), findsOneWidget);
      await tester.tap(find.text('切换下一路'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('下一路：+44333'), findsOneWidget);
      await tester.tap(find.text('切换下一路'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('下一路：+44111'), findsOneWidget);

      // Disappearing target after banner state update suppresses fallback & shows SnackBar.
      final shrunkBundle = VoWifiStatusBundle.fromJson(
        r9StatusPayload(
          lines: [
            {
              'line_id': r9LineB,
              'slot': 2,
              'label': 'Line-B',
              'state': 'registered',
              'registered': true,
              'active_call': {
                'line_id': r9LineB,
                'call_id': r9CallB,
                'from': '+44222',
                'direction': 'incoming',
                'state': 'ringing',
              },
            },
          ],
        ),
      );
      final tapBtn = tester.widget<TextButton>(
        find.widgetWithText(TextButton, '切换下一路'),
      );
      mutableVo.emitBundle(shrunkBundle);
      await tester.pump();
      tapBtn.onPressed?.call();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('目标来电已结束或状态已变化'), findsOneWidget);
      expect(find.text('接听'), findsNothing);
    });
  });

}
