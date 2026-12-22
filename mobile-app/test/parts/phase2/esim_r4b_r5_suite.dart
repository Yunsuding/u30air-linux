part of '../../phase2_sms_and_esim_test.dart';

void _registerPhase2EsimR4bR5Tests() {
    test('Round 4 Shard B regressions: R4-B-01 ok pending lock, R4-B-03 freshness & ACK consume, R4-B-04 slot mismatch, R4-B-05 profilesOk, R4-B-06 checked phase', () async {
      const testEid = '89012345678901234567890123456789';
      const testIccid = '8944000000000000123';
      const opId = '0123456789abcdef0123456789abcdef';

      // R4-B-01 model check: ok:'pending' yields null & unrecognizable state.
      final badOkJob = EuiccDownloadJob.fromJson({
        'operation_id': opId,
        'slot': 2,
        'running': false,
        'ok': 'pending',
      });
      expect(badOkJob.ok, isNull);
      expect(badOkJob.hasExplicitOk, isFalse);
      expect(badOkJob.hasRecognizableState, isFalse);

      var ovMode = 'bad_ok';
      var ackMode = 'throw';
      var notifCalls = 0;
      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final method = body['method']?.toString() ?? '';
          if (method == 'euicc.overview') {
            if (ovMode == 'bad_ok') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'operation_id': opId,
                    'slot': 2,
                    'running': false,
                    'ok': 'pending',
                  },
                ),
              );
            }
            if (ovMode == 'bad_id_running') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'operation_id': 'bad-id',
                    'slot': 9,
                    'running': true,
                  },
                ),
              );
            }
            if (ovMode == 'clear_null') {
              final p = _overviewPayload(eid: testEid, iccid: testIccid);
              p['download'] = null;
              return _jsonBody(p);
            }
            if (ovMode == 'wrong_slot') {
              return _jsonBody(
                _overviewPayload(eid: testEid, iccid: testIccid, slot: 1),
              );
            }
            if (ovMode == 'not_euicc') {
              final p = _overviewPayload(
                eid: testEid,
                iccid: testIccid,
                download: {
                  'operation_id': opId,
                  'slot': 2,
                  'running': false,
                  'needs_confirmation': true,
                  'compared': true,
                },
              );
              p['is_euicc'] = false;
              return _jsonBody(p);
            }
            if (ovMode == 'stale') {
              final p = _overviewPayload(
                eid: testEid,
                iccid: testIccid,
                download: {
                  'operation_id': opId,
                  'slot': 2,
                  'running': false,
                  'needs_confirmation': true,
                  'compared': true,
                },
              );
              p['stale'] = true;
              return _jsonBody(p);
            }
            if (ovMode == 'missing_running') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'operation_id': opId,
                    'slot': 2,
                    'needs_confirmation': true,
                    'compared': true,
                  },
                ),
              );
            }
            if (ovMode == 'valid_pending_ack') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'operation_id': opId,
                    'slot': 2,
                    'running': false,
                    'needs_confirmation': true,
                    'compared': true,
                  },
                ),
              );
            }
            if (ovMode == 'checked_null_ok') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'operation_id': opId,
                    'slot': 2,
                    'running': false,
                    'needs_confirmation': false,
                    'phase': 'checked',
                    'ok': null,
                    'msg': '已人工核对',
                  },
                ),
              );
            }
            if (ovMode == 'profiles_not_ok') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  profilesOk: false,
                ),
              );
            }
            return _jsonBody(_overviewPayload(eid: testEid, iccid: testIccid));
          }
          if (method == 'euicc.download_ack') {
            if (ackMode == 'throw') {
              throw DioException(
                requestOptions: opts,
                type: DioExceptionType.connectionError,
              );
            }
            return _jsonBody({'ok': 1});
          }
          if (method == 'euicc.notif_process' ||
              method == 'euicc.notif_remove') {
            notifCalls++;
            return _jsonBody({'ok': 1});
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final esimCtrl = container.read(esimProvider.notifier);

      // R4-B-01: ok:'pending' and running+bad identity lock writes until download:null.
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).corruptedDownloadLocked, isTrue);
      expect(container.read(esimProvider).isDownloadLocked, isTrue);

      ovMode = 'clear_null';
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).corruptedDownloadLocked, isFalse);
      expect(container.read(esimProvider).isDownloadLocked, isFalse);

      ovMode = 'bad_id_running';
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).corruptedDownloadLocked, isTrue);
      expect(container.read(esimProvider).isDownloadLocked, isTrue);

      ovMode = 'clear_null';
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).isDownloadLocked, isFalse);

      // R4-B-04: wrong top-level slot rejected without overwriting overview.
      final validOv = container.read(esimProvider).overview;
      ovMode = 'wrong_slot';
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).overview?.slot, validOv?.slot);
      expect(container.read(esimProvider).refreshError, isNotNull);

      final procWrong = await esimCtrl.processNotification(
        seq: '1',
        downloadProxy: 'default',
        expectedDeviceId: container.read(connectionProvider).activeDeviceId!,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
        expectedSlot: 1,
        expectedEid: testEid,
      );
      expect(procWrong.ok, isFalse);
      final rmWrong = await esimCtrl.removeNotification(
        '1',
        expectedDeviceId: container.read(connectionProvider).activeDeviceId!,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
        expectedSlot: 1,
        expectedEid: testEid,
      );
      expect(rmWrong.ok, isFalse);
      expect(notifCalls, 0);

      // R4-B-03: is_euicc:false / stale:true / missing running rejected by verifyDownloadSlot.
      ovMode = 'valid_pending_ack';
      await esimCtrl.loadOverview(force: false);
      for (final mode in ['not_euicc', 'stale', 'missing_running']) {
        ovMode = mode;
        final ver = await esimCtrl.verifyDownloadSlot();
        expect(ver.ok, isFalse, reason: 'mode=$mode must not issue ACK proof');
      }

      // Valid verify -> ACK throwing consumes proof immediately.
      ovMode = 'valid_pending_ack';
      expect((await esimCtrl.verifyDownloadSlot()).ok, isTrue);
      ackMode = 'throw';
      final ackRes = await esimCtrl.acknowledgeDownload();
      expect(ackRes.ok, isFalse);
      expect(
        container.read(esimProvider).canAcknowledgeJob(
              deviceId: container.read(connectionProvider).activeDeviceId,
              epoch: container.read(connectionProvider).sessionEpoch,
            ),
        isFalse,
      );

      // R4-B-06: phase == 'checked' with ok:null unlocks & reconciles cleanly.
      ovMode = 'checked_null_ok';
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).isDownloadLocked, isFalse);
      expect(container.read(esimProvider).lastMessage, contains('已人工核对'));

      // R4-B-05: profilesOk:false blocks empty-AID ICCID fallback delete.
      ovMode = 'profiles_not_ok';
      await esimCtrl.loadOverview(force: false);
      final partialDel = await esimCtrl.mutateProfile(
        verb: 'delete',
        profile: EuiccProfileItem.fromJson({
          'iccid': testIccid,
          'iccid_masked': '894400••••0123',
          'isdp_aid': '',
          'enabled': false,
        }),
      );
      expect(partialDel.ok, isFalse);
    });

    test('Round 5 regressions: R5-A-01 preDispatchGuard TOCTOU & empty sendLines, R5-B-01 invalid needs_confirmation, R5-B-02 overview corrupt invalidates verify', () async {
      // R5-A-01: custom container whose vault hook triggers a real loadSendLines() ICCID swap
      // right inside PendingWriteStore.beginWrite() (after tracker persist, before callRpc).
      var simIccid = '8986****1111';
      var smsSendCalls = 0;
      var hookFired = false;
      final vault = _HookVault();
      final client = U30ApiClient(
        dioFactory: (ep, _) => _makeFakeDio((opts) async {
          if (opts.uri.path == '/api/ping') {
            return _jsonBody({
              'ok': 1,
              'service': 'u30air-webui',
              'device_id': 'dev-uuid-1',
              'panel_version': '1.0.0',
            });
          }
          if (opts.uri.path == '/api/login') {
            return _jsonBody({
              'ok': 1,
              'token': 'tok-r5',
              'expires_at': 1999999999,
            });
          }
          if (opts.uri.path == '/api/call') {
            final body = _decodeBody(opts);
            final method = body['method']?.toString() ?? '';
            if (method == 'vowifi.status') {
              return _jsonBody({
                'ok': 1,
                'sim2_standby': {'active': true},
                'status': {'lines': []},
              });
            }
            if (method == 'sim.overview') {
              return _jsonBody({
                'ok': 1,
                'slots': [
                  {'slot': 1, 'iccid_masked': simIccid},
                ],
              });
            }
            if (method == 'sms.send') {
              smsSendCalls++;
              return _jsonBody({'ok': 1, 'delivery_status': 'sent'});
            }
            return _jsonBody({'ok': 1});
          }
          return _jsonBody({'ok': 0}, status: 404);
        }),
      );
      final container = ProviderContainer(
        overrides: [
          secureVaultProvider.overrideWithValue(vault),
          apiClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      final connCtrl = container.read(connectionProvider.notifier);
      await connCtrl.initialize();
      await connCtrl.addDevice(
        name: 'R5Router',
        username: 'root',
        initialEndpoint: const ServerEndpoint(
          id: 'ep-r5',
          label: 'HTTPS',
          baseUrl: 'https://router.example.test',
          trustLevel: EndpointTrustLevel.trustedHttps,
        ),
      );
      expect(await connCtrl.login(username: 'root', password: 'pw'), isTrue);

      final smsCtrl = container.read(smsInboxProvider.notifier);

      // R5-A-01 (1): requireLiveSendLine fails closed when sendLines is empty.
      final emptyRes = await smsCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'cell:1',
          label: 'SIM 1',
          isVoWifi: false,
          slot: 1,
          iccidMasked: '8986****1111',
        ),
        to: '10086',
        text: 'hello',
        requireLiveSendLine: true,
      );
      expect(emptyRes.outcome, SmsSendOutcome.notSent);
      expect(smsSendCalls, 0);

      // R5-A-01 (2): direct preDispatchGuard aborts before RPC and clears ledger.
      final guardRes = await connCtrl.executeTrackedWrite(
        rpcMethod: 'sms.send',
        params: const {'slot': 1, 'number': '10086', 'text': 'guard'},
        targetScope: 'sim1',
        preDispatchGuard: () => 'guard blocked',
      );
      expect(guardRes?.preDispatchRejected, isTrue);
      expect(guardRes?.errorMessage, 'guard blocked');
      expect(container.read(connectionProvider).pendingWrites, isEmpty);
      expect(smsSendCalls, 0);

      // R5-A-01 (3): ICCID mutates during /api/ping inside executeTrackedWrite -> aborts cleanly.
      await smsCtrl.loadSendLines();
      final cell1 = container
          .read(smsInboxProvider)
          .sendLines
          .firstWhere((l) => l.id == 'cell:1');
      vault.onWrite = (key) async {
        vault.onWrite = null;
        hookFired = true;
        simIccid = '8986****9999';
        await smsCtrl.loadSendLines();
      };
      final toctouRes = await smsCtrl.sendSms(
        line: cell1,
        to: '10086',
        text: 'toctou',
        expectedIccidMasked: '8986****1111',
        requireLiveSendLine: true,
      );
      expect(hookFired, isTrue);
      expect(toctouRes.outcome, SmsSendOutcome.notSent);
      expect(smsSendCalls, 0);
      expect(container.read(smsInboxProvider).pendingTrackers, isEmpty);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);

      // R5-B-01 model checks: malformed needs_confirmation:2 rejected; omitted field allowed.
      const opId = '0123456789abcdef0123456789abcdef';
      final invalidNeedsConf = EuiccDownloadJob.fromJson({
        'operation_id': opId,
        'slot': 2,
        'running': false,
        'needs_confirmation': 2,
        'ok': false,
      });
      expect(invalidNeedsConf.hasInvalidStateFields, isTrue);
      expect(invalidNeedsConf.hasRecognizableState, isFalse);
      expect(invalidNeedsConf.isTerminalResult, isFalse);

      final omittedNeedsConf = EuiccDownloadJob.fromJson({
        'operation_id': opId,
        'slot': 2,
        'running': false,
        'ok': true,
      });
      expect(omittedNeedsConf.hasInvalidStateFields, isFalse);
      expect(omittedNeedsConf.isTerminalResult, isTrue);

      // R5-B-01 + R5-B-02 controller race: loadOverview receiving corruptedLock invalidates in-flight verifyDownloadSlot.
      const testEid = '89012345678901234567890123456789';
      const testIccid = '8944000000000000123';
      var ovMode = 'valid_pending';
      final verifyStarted = Completer<void>();
      final verifyRelease = Completer<ResponseBody>();
      final esimContainer = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'euicc.overview') {
            if (req['force'] == true && !verifyStarted.isCompleted) {
              verifyStarted.complete();
              return verifyRelease.future;
            }
            if (ovMode == 'corrupt_needs_conf') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'operation_id': opId,
                    'slot': 2,
                    'running': false,
                    'needs_confirmation': 2,
                    'ok': false,
                  },
                ),
              );
            }
            return _jsonBody(
              _overviewPayload(
                eid: testEid,
                iccid: testIccid,
                download: {
                  'operation_id': opId,
                  'slot': 2,
                  'running': false,
                  'needs_confirmation': true,
                  'compared': true,
                },
              ),
            );
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(esimContainer.dispose);
      final esimCtrl = esimContainer.read(esimProvider.notifier);
      await esimCtrl.loadOverview(force: false);

      final verifyFuture = esimCtrl.verifyDownloadSlot();
      await verifyStarted.future;
      ovMode = 'corrupt_needs_conf';
      await esimCtrl.loadOverview(force: false);
      expect(esimContainer.read(esimProvider).corruptedDownloadLocked, isTrue);

      verifyRelease.complete(
        _jsonBody(
          _overviewPayload(
            eid: testEid,
            iccid: testIccid,
            download: {
              'operation_id': opId,
              'slot': 2,
              'running': false,
              'needs_confirmation': true,
              'compared': true,
            },
          ),
        ),
      );
      final verResult = await verifyFuture;
      expect(verResult.ok, isFalse);
      expect(esimContainer.read(esimProvider).corruptedDownloadLocked, isTrue);
      expect(
        esimContainer.read(esimProvider).canAcknowledgeJob(
              deviceId: esimContainer.read(connectionProvider).activeDeviceId,
              epoch: esimContainer.read(connectionProvider).sessionEpoch,
            ),
        isFalse,
      );
    });
}
