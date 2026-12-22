part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round10R11Tests() {
  group('Phase 3 Round 10 regressions', () {
    const r10LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const r10CallA = '11111111111111111111111111111111';

    Map<String, dynamic> r10StatusPayload({
      bool serviceActive = true,
      bool sim2StandbyActive = false,
      List<Map<String, dynamic>>? lines,
      String state = 'registered',
    }) {
      return {
        'ok': 1,
        'service_active': serviceActive,
        'service_enabled': true,
        'env': {'ims_go': {'available': true}},
        'sim2_standby': {'active': sim2StandbyActive},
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

    test('P2-R8-A03: muted session encountering transient 500 still probes drainMicPcm(0) and disconnects on AUDIO_IO_FAILED', () async {
      final engine = _HookVoiceEngine();
      final probes = <int>[];
      var failProbe = false;
      var exchCount = 0;
      engine.onDrainWithMaxBytes = (maxBytes) async {
        probes.add(maxBytes);
        if (failProbe && maxBytes == 0) {
          throw PlatformException(code: 'AUDIO_IO_FAILED', message: 'rec died');
        }
        return Uint8List(0);
      };

      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (m == 'vowifi.audio' && req['action'] == 'open') {
            return _json({'ok': 1, 'rate': 8000});
          }
          if (m == 'vowifi.audio' && req['action'] == 'exchange') {
            exchCount++;
            return _json({'ok': 0, 'error': 'temporary'}, status: 500);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final conn = container.read(connectionProvider);
      final audioCtrl = container.read(vowifiAudioProvider.notifier);
      expect(
        (await audioCtrl.connect(
          callId: r10CallA,
          expectedDeviceId: conn.activeDeviceId!,
          expectedEpoch: conn.sessionEpoch,
          voiceCallActive: false,
          callEstablished: true,
          isCallStillAudioReady: () => true,
        ))
            .ok,
        isTrue,
      );
      await audioCtrl.toggleMute();
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(exchCount, greaterThan(0));
      expect(probes, contains(0));

      failProbe = true;
      await Future<void>.delayed(const Duration(milliseconds: 520));
      expect(container.read(vowifiAudioProvider).isActive, isFalse);
      expect(container.read(vowifiAudioProvider).error, contains('AUDIO_IO_FAILED'));
    });

    test('P2-R8-A01 & P2-R9-A01: fallback storage error returns null, post-write invalidation rolls back disk, stale primary 401 dropped', () async {
      final vault = _HookSecureVault();
      final store = PendingWriteStore(vault);
      var failPrimary = false;
      var throwOnDeviceWrite = false;
      var return401OnPrimary = false;
      final primaryGate = Completer<void>();
      final primaryEntered = Completer<void>();
      var gatePrimary = false;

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
                'device_id': 'dev-r10-fb',
                'panel_version': '1.0.0',
              });
            }
            if (opts.uri.path == '/api/login') {
              return _json({
                'ok': 1,
                'token': 'tok-r10',
                'expires_at': 1999999999,
              });
            }
            if (isPrimary && gatePrimary) {
              gatePrimary = false;
              if (!primaryEntered.isCompleted) primaryEntered.complete();
              await primaryGate.future;
              if (return401OnPrimary) {
                return _json({'ok': 0, 'error': 'expired'}, status: 401);
              }
            }
            return _json({'ok': 1, 'from': isPrimary ? 'primary' : 'backup'});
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
        name: 'R10Router',
        username: 'root',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-primary',
          label: 'Primary',
          baseUrl: 'https://primary.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      final devId = container.read(connectionProvider).activeDeviceId!;
      await connCtrl.upsertEndpoint(
        devId,
        const ServerEndpoint(
          id: 'ep-backup',
          label: 'Backup',
          baseUrl: 'https://backup.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      expect(await connCtrl.login(username: 'root', password: 'pw'), isTrue);

      // 1. Storage StateError during fallback commit returns null (not connection error).
      failPrimary = true;
      throwOnDeviceWrite = true;
      vault.onWriteMetadata = (key, _) async {
        if (throwOnDeviceWrite && key == 'devices_v1') {
          throw StateError('disk full');
        }
      };
      final errRes = await connCtrl.executeSafeRead(
        getPath: '/api/overview',
        expectedDeviceId: devId,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
      );
      expect(errRes, isNull);
      expect(
        container.read(connectionProvider).activeDevice?.activeEndpointId,
        'ep-primary',
      );

      // 2. Post-write invalidation rolls back persisted devices_v1 to ep-primary.
      throwOnDeviceWrite = false;
      final writeEntered = Completer<void>();
      final writeGate = Completer<void>();
      var gateFirst = true;
      final writtenActiveIds = <String?>[];
      vault.onWriteMetadata = (key, value) async {
        if (key == 'devices_v1') {
          final list = jsonDecode(value) as List<dynamic>;
          final devMap = list.first as Map<String, dynamic>;
          writtenActiveIds.add(devMap['active_endpoint_id']?.toString());
          if (gateFirst) {
            gateFirst = false;
            if (!writeEntered.isCompleted) writeEntered.complete();
            await writeGate.future;
          }
        }
      };
      final fbFut = connCtrl.executeSafeRead(
        getPath: '/api/overview',
        expectedDeviceId: devId,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
      );
      await writeEntered.future;
      // Bump endpoint version by mutating trust/label? Instead trigger logout (invalidates cred/epoch while state.devices stays identical).
      final logoutFut = connCtrl.logout();
      writeGate.complete();
      expect(await fbFut, isNull);
      await logoutFut;
      expect(writtenActiveIds, contains('ep-backup'));
      expect(writtenActiveIds.last, 'ep-primary');

      // 3. Re-login on primary; start read; switch activeEndpoint to backup; stale primary 401 is dropped without logout!
      vault.onWriteMetadata = null;
      failPrimary = false;
      expect(await connCtrl.login(username: 'root', password: 'pw'), isTrue);
      gatePrimary = true;
      return401OnPrimary = true;
      final staleRead = connCtrl.executeSafeRead(
        getPath: '/api/overview',
        expectedDeviceId: devId,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
      );
      await primaryEntered.future;
      await connCtrl.selectEndpoint('ep-backup');
      primaryGate.complete();
      expect(await staleRead, isNull);
      expect(container.read(connectionProvider).isAuthenticated, isTrue);
    });

    test('P2-R9-A02: post-dispatch markConfirmed failure syncs ledger and returns partial warning', () async {
      final vault = InMemorySecureVault();
      final store = _CleanupFaultWriteStore(
        vault,
        onMarkConfirmed: (_) async => throw StateError('disk write error'),
        onLoad: () async => const [],
      );
      final container = await _createAuthedWithStore(
        customVault: vault,
        customStore: store,
        handler: (opts) async => _json({'ok': 1, 'msg': 'done'}),
      );
      addTearDown(container.dispose);

      final connCtrl = container.read(connectionProvider.notifier);
      final res = await connCtrl.executeTrackedWrite(
        rpcMethod: 'vowifi.call',
        params: const {'action': 'dial'},
        targetScope: 'vowifi:dial',
        expectedDeviceId: container.read(connectionProvider).activeDeviceId,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
      );
      expect(res, isNotNull);
      expect(res!.ok, isFalse);
      expect(res.partial, isTrue);
      expect(res.errorMessage, contains('账本持久化失败'));
      expect(container.read(connectionProvider).pendingWrites, isNotEmpty);
    });

    test('P2-R9-A03: exception during pre-dispatch identity verification in changePassword does NOT revoke session', () async {
      final vault = InMemorySecureVault();
      var throwPing = false;
      var epFreshPings = 0;
      final client = _ThrowingPingApiClient(
        shouldThrow: (ep) {
          if (throwPing && ep.id == 'ep-fresh') {
            epFreshPings++;
            return true;
          }
          return false;
        },
        dioFactory: (ep, _) {
          final dio = Dio(
            BaseOptions(
              followRedirects: false,
              validateStatus: (s) => s != null && s < 600,
            ),
          );
          dio.httpClientAdapter = _FakeHttpAdapter((opts) async {
            if (opts.uri.path == '/api/ping') {
              return _json({
                'ok': 1,
                'service': 'u30air-webui',
                'device_id': 'dev-p3-1',
                'panel_version': '1.0.0',
              });
            }
            if (opts.uri.path == '/api/login') {
              return _json({
                'ok': 1,
                'token': 'tok-p3-initial',
                'expires_at': 1999999999,
              });
            }
            return _json({'ok': 1});
          });
          return dio;
        },
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          pendingWriteStoreProvider.overrideWithValue(PendingWriteStore(vault)),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final connCtrl = container.read(connectionProvider.notifier);
      await connCtrl.initialize();
      await connCtrl.addDevice(
        name: 'PwRouter',
        username: 'root',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-p3',
          label: 'HTTPS',
          baseUrl: 'https://router.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      expect(await connCtrl.login(username: 'root', password: 'oldPassword1'), isTrue);

      final devId = container.read(connectionProvider).activeDeviceId!;
      throwPing = false;
      await connCtrl.upsertEndpoint(
        devId,
        const ServerEndpoint(
          id: 'ep-fresh',
          label: 'Fresh',
          baseUrl: 'https://fresh.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      await connCtrl.selectEndpoint('ep-fresh');

      // Trigger an origin change inside upsertEndpoint that fails during probe so ep-fresh cache stays empty,
      // then invoke changePassword while throwPing remains true.
      throwPing = true;
      try {
        await connCtrl.upsertEndpoint(
          devId,
          const ServerEndpoint(
            id: 'ep-fresh',
            label: 'Fresh-2',
            baseUrl: 'https://fresh2.example.test',
            trustLevel: EndpointTrustLevel.trustedHttps,
          ),
        );
      } on StateError {
        // Expected: upsert updated devices/version before probe threw.
      }
      final pwRes = await connCtrl.changePassword(
        oldPassword: 'oldPassword1',
        newPassword: 'newPassword1',
        confirmPassword: 'newPassword1',
      );
      expect(epFreshPings, greaterThan(0));
      expect(pwRes.ok, isFalse);
      expect(pwRes.reloginRequired, isFalse);
      expect(pwRes.message, contains('身份校验异常'));
      expect(container.read(connectionProvider).isAuthenticated, isTrue);
    });

    test('R9-B-P1-01, R9-B-P2-01, R9-B-P2-02: cellular TTL/clock-rollback blocks DTMF/hangup; expired old call refreshes before dial', () async {
      var slot1Calls = <Map<String, dynamic>>[
        {'id': 9, 'direction': 'outgoing', 'mode': 'voice', 'state_code': 0, 'state_text': '通话中', 'number': '10086'},
      ];
      var sentActions = <String>[];
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (m == 'vowifi.status') {
            return _json(
              r10StatusPayload(
                lines: [
                  {
                    'line_id': r10LineA,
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
            return _json({
              'ok': 1,
              'slot': req['slot'],
              'calls': req['slot'] == 1 ? slot1Calls : [],
            });
          }
          if (m == 'call.dtmf' || m == 'call.hangup' || m == 'vowifi.call') {
            sentActions.add(m);
            return _json({'ok': 1, 'call_id': '22222222222222222222222222222222'});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);
      await voCtrl.refreshCellularCalls(2);

      // R9-B-P1-01: expired snapshot (>15s, NOT marked stale) rejects DTMF & hangup!
      voCtrl.debugSetCellularFetchedAt(
        1,
        DateTime.now().subtract(const Duration(seconds: 20)),
      );
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1', expectedCallId: 9)).ok, isFalse);
      expect((await voCtrl.hangupCellular(slot: 1, expectedCallIds: {9})).ok, isFalse);
      expect(sentActions, isEmpty);

      // R9-B-P2-01: future timestamp (clock rollback -60s) also rejects DTMF & hangup!
      voCtrl.debugSetCellularFetchedAt(
        1,
        DateTime.now().add(const Duration(seconds: 60)),
      );
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1', expectedCallId: 9)).ok, isFalse);
      expect((await voCtrl.hangupCellular(slot: 1, expectedCallIds: {9})).ok, isFalse);
      expect(sentActions, isEmpty);

      // R9-B-P2-02: expired snapshot showing old call does NOT block on-demand refresh; live empty list allows dial!
      slot1Calls = [];
      voCtrl.debugSetCellularFetchedAt(
        1,
        DateTime.now().subtract(const Duration(seconds: 20)),
      );
      expect((await voCtrl.dialVoWifi(lineId: r10LineA, to: '10086')).ok, isTrue);
      expect(sentActions, contains('vowifi.call'));
    });

    test('R9-B-P2-03 & R9-B-P2-04: flash ACK checks delivery_status/busy/contradiction; bare ok:1 switch keeps ledger pending', () async {
      // Bare HTTP 200 {"ok": 1} with treatAsyncAcceptAsPending:true MUST be non-definitive.
      const bareOk = ApiResponseEnvelope(httpStatus: 200, ok: true, data: {'ok': 1});
      expect(ConnectionController.isDefinitiveWriteResponse(bareOk), isTrue);
      expect(
        ConnectionController.isDefinitiveWriteResponse(
          bareOk,
          treatAsyncAcceptAsPending: true,
        ),
        isFalse,
      );

      var ackPayload = <String, dynamic>{
        'ok': 1,
        'accepted': true,
        'flash': true,
        'delivery_status': 'unknown',
      };
      final container = await _createAuthed(
        handler: (opts) async {
          final m = _decodeBody(opts)['method']?.toString() ?? '';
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
          if (m == 'sim.flash_switch' || m == 'sim.switch') {
            return _json(ackPayload);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final opsCtrl = container.read(deviceOpsProvider.notifier);
      await opsCtrl.refreshAll();

      // 1. delivery_status: unknown
      expect((await opsCtrl.switchSim(2, flash: true)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);
      expect((await opsCtrl.cancelFlashSwitch()).ok, isFalse);

      // 2. busy: true
      await opsCtrl.refreshAll();
      ackPayload = {'ok': 1, 'accepted': true, 'flash': true, 'busy': true};
      expect((await opsCtrl.switchSim(2, flash: true)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);

      // 3. Contradictory flash: true + mode: 'normal'
      await opsCtrl.refreshAll();
      ackPayload = {'ok': 1, 'accepted': true, 'flash': true, 'mode': 'normal'};
      expect((await opsCtrl.switchSim(2, flash: true)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);

      // 4. Bare {"ok": 1} leaves ledger needsVerification matching switchRunning=true.
      await opsCtrl.refreshAll();
      ackPayload = {'ok': 1};
      expect((await opsCtrl.switchSim(2, flash: false)).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);
      expect(
        container.read(connectionProvider).pendingWrites.any(
              (r) =>
                  r.action == 'sim.switch' &&
                  r.status == PendingWriteStatus.needsVerification,
            ),
        isTrue,
      );
    });

    test('R9-B-P2-05: cross-lifecycle dial reply preserves pending protection without clobbering newer message', () async {
      final dialEntered = Completer<void>();
      final dialGate = Completer<void>();
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (m == 'vowifi.status') {
            return _json(
              r10StatusPayload(
                lines: [
                  {
                    'line_id': r10LineA,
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
            return _json({'ok': 1, 'slot': req['slot'], 'calls': []});
          }
          if (m == 'vowifi.call') {
            if (!dialEntered.isCompleted) dialEntered.complete();
            await dialGate.future;
            return _json({'ok': 1, 'msg': 'OLD_DIAL_MSG'});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);
      await voCtrl.refreshCellularCalls(2);

      final dialFut = voCtrl.dialVoWifi(lineId: r10LineA, to: '10086');
      await dialEntered.future;
      container.read(appLifecycleProvider.notifier).state = false;
      container.read(appLifecycleProvider.notifier).state = true;
      dialGate.complete();
      await dialFut;

      final voState = container.read(vowifiProvider);
      expect(voState.pendingDial, isNotNull);
      expect(voState.lastMessage, isNot('OLD_DIAL_MSG'));
    });
  });

  group('Phase 3 Round 11 regressions', () {
    const r11LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';

    test('R10-B-P1-01: cross-lifecycle hangup ACK blocks DTMF and repeat hangup until post-ACK refresh succeeds', () async {
      final hangupEntered = Completer<void>();
      final hangupGate = Completer<void>();
      final postAckRefreshGate = Completer<void>();
      var blockPostAckRefresh = false;
      var failPostAckRefresh = false;
      var hangupCount = 0;
      var dtmfCount = 0;
      var slot1Calls = <Map<String, dynamic>>[
        {'id': 7, 'direction': 'outgoing', 'mode': 'voice', 'state_code': 0, 'state_text': '通话中', 'number': '10086'},
      ];

      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
          if (m == 'vowifi.status') {
            return _json({
              'ok': 1,
              'service_active': true,
              'sim2_standby': {'active': false},
              'status': {'state': 'registered', 'lines': const []},
              'config': {'multi_enabled': false, 'multi_profiles': const []},
            });
          }
          if (m == 'call.status') {
            if (req['slot'] == 1 && blockPostAckRefresh) {
              await postAckRefreshGate.future;
              if (failPostAckRefresh) {
                return _json({'ok': 0, 'error': 'sim err'}, status: 500);
              }
            }
            return _json({
              'ok': 1,
              'slot': req['slot'],
              'calls': req['slot'] == 1 ? slot1Calls : [],
            });
          }
          if (m == 'call.hangup') {
            hangupCount++;
            if (!hangupEntered.isCompleted) hangupEntered.complete();
            await hangupGate.future;
            return _json({'ok': 1});
          }
          if (m == 'call.dtmf') {
            dtmfCount++;
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);
      await voCtrl.refreshCellularCalls(2);

      // Start hangup, pause & resume; resume auto-refresh returns stale old call BEFORE hangup ACK.
      final huFut = voCtrl.hangupCellular(slot: 1, expectedCallIds: {7});
      await hangupEntered.future;
      container.read(appLifecycleProvider.notifier).state = false;
      container.read(appLifecycleProvider.notifier).state = true;
      await voCtrl.refreshCellularCalls(1);
      // Now block the upcoming post-ACK refresh so we inspect the post-ACK barrier window.
      blockPostAckRefresh = true;
      failPostAckRefresh = true;
      hangupGate.complete();
      await huFut;

      expect(container.read(vowifiProvider).staleCellularSlots, contains(1));
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1', expectedCallId: 7)).ok, isFalse);
      expect((await voCtrl.hangupCellular(slot: 1, expectedCallIds: {7})).ok, isFalse);
      expect(hangupCount, 1);
      expect(dtmfCount, 0);

      // Failing post-ACK refresh keeps slot 1 blocked.
      postAckRefreshGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(vowifiProvider).staleCellularSlots, contains(1));
      expect((await voCtrl.sendCellularDtmf(slot: 1, digits: '1', expectedCallId: 7)).ok, isFalse);
      expect(dtmfCount, 0);

      // Succeeding post-ACK refresh clears the barrier.
      blockPostAckRefresh = false;
      failPostAckRefresh = false;
      slot1Calls = [];
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).staleCellularSlots, isNot(contains(1)));
    });

    test('R10-B-P2-01: HTTP 409 with started:true or accepted:true stays non-definitive for async switch', () {
      const c409Started = ApiResponseEnvelope(
        httpStatus: 409,
        ok: false,
        data: {'ok': 0, 'started': true},
        errorKind: ApiErrorKind.businessError,
      );
      const c409Accepted = ApiResponseEnvelope(
        httpStatus: 409,
        ok: false,
        data: {'ok': 0, 'accepted': true},
        errorKind: ApiErrorKind.businessError,
      );
      expect(
        ConnectionController.isDefinitiveWriteResponse(
          c409Started,
          treatAsyncAcceptAsPending: true,
        ),
        isFalse,
      );
      expect(
        ConnectionController.isDefinitiveWriteResponse(
          c409Accepted,
          treatAsyncAcceptAsPending: true,
        ),
        isFalse,
      );
    });

    test('R10-B-P2-02: markNeedsVerification failure preserves switch/dial lock AND surfaces persistence warning', () async {
      final vault = InMemorySecureVault();
      final store = _CleanupFaultWriteStore(
        vault,
        onMarkNeedsVerification: (_) async => throw StateError('ledger down'),
        onLoad: () async => const [],
      );
      final container = await _createAuthedWithStore(
        customVault: vault,
        customStore: store,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          final req = _decodeReq(body);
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
          if (m == 'sim.flash_switch') {
            return _json({'ok': 1, 'accepted': true, 'flash': true, 'msg': 'SWITCH_OK'});
          }
          if (m == 'vowifi.status') {
            return _json({
              'ok': 1,
              'service_active': true,
              'service_enabled': true,
              'env': {'ims_go': {'available': true}},
              'sim2_standby': {'active': false},
              'status': {
                'state': 'registered',
                'lines': [
                  {
                    'line_id': r11LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                  },
                ],
              },
              'config': {'multi_enabled': false, 'multi_profiles': const []},
            });
          }
          if (m == 'call.status') {
            return _json({'ok': 1, 'slot': req['slot'], 'calls': []});
          }
          if (m == 'vowifi.call') {
            return _json({'ok': 1, 'pending': true, 'msg': 'DIAL_OK'});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      // Async switch keeps switchRunning=true & switchStatusUnknown=true while surfacing warning.
      final opsCtrl = container.read(deviceOpsProvider.notifier);
      await opsCtrl.refreshAll();
      final swRes = await opsCtrl.switchSim(2, flash: true);
      expect(swRes.ok, isFalse);
      expect(swRes.message, contains('账本持久化失败'));
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);
      expect(container.read(deviceOpsProvider).error, contains('账本持久化失败'));

      // VoWiFi dial pending keeps pendingDial!=null while surfacing warning.
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);
      await voCtrl.refreshCellularCalls(2);
      final dialRes = await voCtrl.dialVoWifi(lineId: r11LineA, to: '10086');
      expect(dialRes.ok, isFalse);
      expect(dialRes.pending, isTrue);
      expect(dialRes.message, contains('账本持久化失败'));
      expect(container.read(vowifiProvider).pendingDial, isNotNull);
      expect(container.read(vowifiProvider).refreshError, contains('账本持久化失败'));
    });

    test('P2-R9-A02 double-fault & P2-R10-A01: dispatch throw + ledger failure returns partial:true; dispose returns null cleanly', () async {
      final vault = InMemorySecureVault();
      final store = _CleanupFaultWriteStore(
        vault,
        onMarkNeedsVerification: (_) async => throw StateError('ledger write err'),
        onLoad: () async => const [],
      );
      final container = await _createAuthedWithStore(
        customVault: vault,
        customStore: store,
        handler: (opts) async {
          if (opts.uri.path == '/api/overview') {
            throw StateError('network crash');
          }
          throw DioException(
            requestOptions: opts,
            type: DioExceptionType.connectionError,
          );
        },
      );
      addTearDown(container.dispose);

      final connCtrl = container.read(connectionProvider.notifier);
      final res = await connCtrl.executeTrackedWrite(
        rpcMethod: 'vowifi.call',
        params: const {'action': 'dial'},
        targetScope: 'vowifi:dial',
        expectedDeviceId: container.read(connectionProvider).activeDeviceId,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
      );
      expect(res, isNotNull);
      expect(res!.ok, isFalse);
      expect(res.partial, isTrue);
      expect(res.errorMessage, contains('账本更新失败'));

      // P2-R10-A01: disposing container while in-flight single-shot read returns null without StateError.
      final readEntered = Completer<void>();
      final readGate = Completer<void>();
      final c2 = await _createAuthed(
        handler: (opts) async {
          if (!readEntered.isCompleted) readEntered.complete();
          await readGate.future;
          return _json({'ok': 1});
        },
      );
      final c2Ctrl = c2.read(connectionProvider.notifier);
      final readFut = c2Ctrl.executeSingleShotRead(
        rpcMethod: 'vpn.node_delay',
        expectedDeviceId: c2.read(connectionProvider).activeDeviceId,
        expectedEpoch: c2.read(connectionProvider).sessionEpoch,
      );
      await readEntered.future;
      c2.dispose();
      readGate.complete();
      expect(await readFut, isNull);
    });
  });
}
