part of '../../phase2_sms_and_esim_test.dart';

void _registerPhase2EsimR3R4aTests() {
    test('Round 3 eSIM regressions: incomplete state lock, same-job stale overview, ACK fail clears proof, missing slot, ambiguous ICCID', () async {
      const testEid = '89012345678901234567890123456789';
      const driftedEid = '89999999999999999999999999999999';
      const testIccid = '8944000000000000123';
      const secretCode = r'LPA:1$smdp.example.test$CODE';
      String lastOpId = '';
      var ovMode = 'normal';
      var ackFail = true;
      final staleStarted = Completer<void>();
      final staleRelease = Completer<ResponseBody>();

      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'euicc.overview') {
            if (ovMode == 'hold_same') {
              ovMode = 'normal';
              staleStarted.complete();
              return staleRelease.future;
            }
            if (ovMode == 'missing_slot') {
              final p = _overviewPayload(
                eid: testEid,
                iccid: testIccid,
                download: {
                  'running': false,
                  'operation_id': lastOpId,
                  'slot': 2,
                  'needs_confirmation': true,
                  'compared': true,
                },
              )..remove('slot');
              return _jsonBody(p);
            }
            if (ovMode == 'eid_drift') {
              return _jsonBody(
                _overviewPayload(
                  eid: driftedEid,
                  iccid: testIccid,
                  download: {
                    'running': false,
                    'operation_id': lastOpId,
                    'slot': 2,
                    'needs_confirmation': true,
                    'compared': true,
                  },
                ),
              );
            }
            if (ovMode == 'terminal_ok') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'running': false,
                    'operation_id': lastOpId,
                    'slot': 2,
                    'phase': 'done',
                    'ok': true,
                    'needs_confirmation': false,
                  },
                ),
              );
            }
            if (ovMode == 'dup_iccid') {
              final p = _overviewPayload(eid: testEid, iccid: testIccid);
              p['profiles'] = [
                {
                  'iccid': testIccid,
                  'iccid_masked': '894400••••0123',
                  'isdp_aid': 'A0000005591010FFFFFFFF8900000100',
                  'enabled': false,
                },
                {
                  'iccid': testIccid,
                  'iccid_masked': '894400••••0123',
                  'isdp_aid': 'A0000005591010FFFFFFFF8900000200',
                  'enabled': false,
                },
              ];
              return _jsonBody(p);
            }
            if (req['force'] == true && lastOpId.isNotEmpty) {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'running': false,
                    'operation_id': lastOpId,
                    'slot': 2,
                    'needs_confirmation': true,
                    'compared': true,
                  },
                ),
              );
            }
            return _jsonBody(_overviewPayload(eid: testEid, iccid: testIccid));
          }
          if (method == 'euicc.download') {
            lastOpId = req['operation_id']?.toString() ?? '';
            return _jsonBody({
              'ok': 1,
              'accepted': true,
              'started': true,
              // Incomplete download object must NOT unlock UI.
              'download': {'operation_id': lastOpId, 'slot': 2},
            });
          }
          if (method == 'euicc.download_ack') {
            if (ackFail) {
              ackFail = false;
              return _jsonBody({'ok': 0, 'error': 'ack failed'});
            }
            return _jsonBody({'ok': 1});
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      // R3-P1-02 & R3-P2-01: incomplete state and non-32-hex ID rejected.
      final incomplete = EuiccDownloadJob.fromJson({
        'operation_id': '0123456789abcdef0123456789abcdef',
        'slot': 2,
      });
      expect(incomplete.hasValidIdentity, isTrue);
      expect(incomplete.hasRecognizableState, isFalse);
      final badId = EuiccDownloadJob.fromJson({'operation_id': 'short', 'slot': 2});
      expect(badId.hasValidIdentity, isFalse);

      final esimCtrl = container.read(esimProvider.notifier);
      await esimCtrl.loadOverview(force: false);

      final sub = await esimCtrl.startDownload(
        activationCode: secretCode,
        smdp: '',
        matchingId: '',
        confirmationCode: '',
        nickname: '',
        downloadProxy: 'default',
        installOnly: false,
        autoEnable: false,
        autoNotify: false,
        attachImei: false,
      );
      expect(sub.outcome, DownloadSubmitOutcome.accepted);
      expect(sub.operationId, isNotNull);
      expect(container.read(esimProvider).downloadJob?.running, isTrue);

      // R3-P1-03: same-job stale overview started before verify must NOT overwrite verified state.
      ovMode = 'hold_same';
      final staleOv = esimCtrl.loadOverview(force: false);
      await staleStarted.future;
      ovMode = 'normal';
      final verified = await esimCtrl.verifyDownloadSlot();
      expect(verified.ok, isTrue);
      staleRelease.complete(
        _jsonBody(
          _overviewPayload(
            eid: testEid,
            iccid: testIccid,
            download: {
              'running': true,
              'operation_id': lastOpId,
              'slot': 2,
              'phase': 'stale-running',
            },
          ),
        ),
      );
      await staleOv;
      expect(container.read(esimProvider).downloadJob?.running, isFalse);
      expect(container.read(esimProvider).downloadJob?.compared, isTrue);

      // R3-P1-04: ACK failure clears local ACK proof -> retry blocked until re-verified.
      final failedAck = await esimCtrl.acknowledgeDownload();
      expect(failedAck.ok, isFalse);
      final reuseAck = await esimCtrl.acknowledgeDownload();
      expect(reuseAck.ok, isFalse);

      // Missing top-level `slot` rejected by verifyDownloadSlot.
      ovMode = 'missing_slot';
      final missingSlotVer = await esimCtrl.verifyDownloadSlot();
      expect(missingSlotVer.ok, isFalse);

      // Valid verify -> EID drift in overview invalidates proof.
      ovMode = 'normal';
      expect((await esimCtrl.verifyDownloadSlot()).ok, isTrue);
      ovMode = 'eid_drift';
      await esimCtrl.loadOverview(force: false);
      expect(
        container.read(esimProvider).canAcknowledgeJob(
              deviceId: container.read(connectionProvider).activeDeviceId,
              epoch: container.read(connectionProvider).sessionEpoch,
            ),
        isFalse,
      );

      // R3-P1-03 Scenario B: overview discovering terminal ok reconciles ledger.
      ovMode = 'terminal_ok';
      await esimCtrl.loadOverview(force: false);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);
      expect(container.read(esimProvider).lastCompletedOpId, lastOpId);

      // R3-P1-07: ambiguous duplicate ICCID rejected when target isdpAid is empty.
      ovMode = 'dup_iccid';
      await esimCtrl.loadOverview(force: false);
      final dupDel = await esimCtrl.mutateProfile(
        verb: 'delete',
        profile: EuiccProfileItem.fromJson({
          'iccid': testIccid,
          'iccid_masked': '894400••••0123',
          'isdp_aid': '',
          'enabled': false,
        }),
      );
      expect(dupDel.ok, isFalse);
    });

    test('Round 4 Shard A regressions: R4-02 ICCID guard, R4-03 contradictory commBusy, R4-04 VoWiFi slot range & self-check, R4-15 dup item_keys', () async {
      // R4-03 unit check on allowCommBusyRefusal scoping.
      const commBusyEnv = ApiResponseEnvelope(
        httpStatus: 200,
        ok: false,
        busy: true,
        data: {'ok': 0, 'busy': true, 'messages': []},
        errorKind: ApiErrorKind.busy,
      );
      expect(
        ConnectionController.isDefinitiveWriteResponse(commBusyEnv),
        isFalse,
      );
      expect(
        ConnectionController.isDefinitiveWriteResponse(
          commBusyEnv,
          allowCommBusyRefusal: true,
        ),
        isTrue,
      );
      const nonEmptyMsgsBusy = ApiResponseEnvelope(
        httpStatus: 200,
        ok: false,
        busy: true,
        data: {
          'ok': 0,
          'busy': true,
          'messages': ['x'],
        },
        errorKind: ApiErrorKind.busy,
      );
      expect(
        ConnectionController.isDefinitiveWriteResponse(
          nonEmptyMsgsBusy,
          allowCommBusyRefusal: true,
        ),
        isFalse,
      );

      // R4-04: invalid VoWiFi slot (3, -1, 1.5) skipped across all 3 sources.
      final built = buildSmsSendLines(
        voStatusJson: {
          'sim2_standby': {'active': true},
          'status': {
            'lines': [
              {'line_id': 'bad-line-1', 'slot': 3, 'registered': true},
              {'line_id': 'good-line-1', 'registered': true},
            ],
            'line_id': 'bad-single',
            'slot': 1.5,
          },
          'multi_candidates': [
            {'line_id': 'bad-cand', 'slot': 9},
            {'line_id': 'good-cand', 'slot': 1},
          ],
        },
        simOverviewJson: {
          'slots': [
            {'slot': 1, 'iccid_masked': '8986****2222'},
          ],
        },
      );
      final voIds = built.lines.where((l) => l.isVoWifi).map((l) => l.lineId).toList();
      expect(voIds, equals(['good-line-1', 'good-cand']));
      expect(
        built.lines.firstWhere((l) => l.lineId == 'good-line-1').slot,
        2,
      );

      var sendCalls = 0;
      var inboxCalls = 0;
      var sendMode = 'partial_busy';
      var queryMode = 'busy_failed';
      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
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
                {'slot': 1, 'iccid_masked': '8986****2222'},
              ],
            });
          }
          if (method == 'vowifi.inbox') {
            inboxCalls++;
            return _jsonBody({
              'ok': 1,
              'count': 2,
              'item_keys': ['k1', 'k1'],
              'items': [
                {'id': '1', 'peer': '10086', 'text': 'first'},
                {'id': '2', 'peer': '10086', 'text': 'second'},
              ],
            });
          }
          if (method == 'sms.send') {
            if (req['query_only'] == true) {
              if (queryMode == 'busy_failed') {
                return _jsonBody({
                  'ok': 0,
                  'busy': true,
                  'delivery_status': 'failed',
                  'messages': [],
                });
              }
            }
            sendCalls++;
            if (sendMode == 'partial_busy') {
              return _jsonBody({
                'ok': 0,
                'busy': true,
                'messages': [],
                'partial': true,
              });
            }
            return _jsonBody({'ok': 1, 'delivery_status': 'sent'});
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final smsCtrl = container.read(smsInboxProvider.notifier);
      await smsCtrl.loadSendLines();

      // R4-02: missing or mismatched expectedIccidMasked aborts before dispatch.
      final liveCell1 = container
          .read(smsInboxProvider)
          .sendLines
          .firstWhere((l) => l.id == 'cell:1');
      final mismatchRes = await smsCtrl.sendSms(
        line: liveCell1,
        to: '10086',
        text: 'hi',
        expectedIccidMasked: '8986****1111',
      );
      expect(mismatchRes.outcome, SmsSendOutcome.notSent);
      expect(sendCalls, 0);

      final missingLiveRes = await smsCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'cell:9',
          label: 'SIM 9',
          isVoWifi: false,
          slot: 1,
          iccidMasked: '',
        ),
        to: '10086',
        text: 'hi',
        expectedIccidMasked: '8986****1111',
      );
      expect(missingLiveRes.outcome, SmsSendOutcome.notSent);
      expect(sendCalls, 0);

      // R4-04: tracker self-validation blocks writing slot 3 VoWiFi tracker.
      final badSlotVo = await smsCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'cell:1',
          label: 'VoBad',
          isVoWifi: true,
          slot: 3,
          lineId: 'vo-bad',
        ),
        to: '10086',
        text: 'hi',
      );
      expect(badSlotVo.outcome, SmsSendOutcome.notSent);
      expect(sendCalls, 0);
      expect(container.read(smsInboxProvider).trackerStoreCorrupted, isFalse);

      // R4-03: contradictory {ok:0, busy:true, messages:[], partial:true} stays pending!
      sendMode = 'partial_busy';
      final partialBusyRes = await smsCtrl.sendSms(
        line: liveCell1,
        to: '10086',
        text: 'hello',
      );
      expect(partialBusyRes.outcome, SmsSendOutcome.pending);
      expect(container.read(smsInboxProvider).pendingTrackers, hasLength(1));
      expect(container.read(connectionProvider).pendingWrites, isNotEmpty);

      // R4-03: query_only with busy:true + delivery_status:'failed' preserves tracker.
      final tracker = container.read(smsInboxProvider).pendingTrackers.first;
      await smsCtrl.queryPendingSms(tracker);
      expect(container.read(smsInboxProvider).pendingTrackers, hasLength(1));

      // R4-15: duplicate item_keys fails closed and triggers bypassCache retry.
      inboxCalls = 0;
      final ok = await smsCtrl.refreshInbox(resetCursor: true);
      expect(ok, isFalse);
      expect(inboxCalls, 2);
      expect(container.read(smsInboxProvider).refreshError, isNotNull);
    });

}
