part of '../../phase2_sms_and_esim_test.dart';

void _registerPhase2EsimCoreTests() {
    test('strictly gates active-slot delete, rejects fractional seq and missing slot defaults', () {
      expect(canDownloadOrResetOnSlot(slot: 2, activeDataSlot: 0), isFalse);
      expect(canDownloadOrResetOnSlot(slot: 2, activeDataSlot: 1), isTrue);

      expect(
        canMutateProfileOnSlot(
          slot: 2,
          activeDataSlot: 2,
          verb: 'delete',
          profileEnabled: false,
          enabledExplicit: null,
          profilesOk: true,
          profileIccid: '890002',
        ),
        isFalse,
      );
      expect(
        canMutateProfileOnSlot(
          slot: 2,
          activeDataSlot: 2,
          verb: 'delete',
          profileEnabled: false,
          enabledExplicit: false,
          profilesOk: true,
          enabledIccid: '890001',
          profileIccid: '',
        ),
        isFalse,
      );
      expect(
        canMutateProfileOnSlot(
          slot: 2,
          activeDataSlot: 2,
          verb: 'delete',
          profileEnabled: false,
          enabledExplicit: false,
          profilesOk: true,
          enabledIccid: '890001',
          profileIccid: '890002',
        ),
        isTrue,
      );

      final nFrac = EuiccNotificationItem.fromJson({'seq': 1.9, 'operation': 'install'});
      final nOver = EuiccNotificationItem.fromJson({'seq': 4294967296, 'operation': 'install'});
      final n0 = EuiccNotificationItem.fromJson({'seq': 0, 'operation': 'install'});
      final n5 = EuiccNotificationItem.fromJson({'seq': 5, 'operation': 'install'});
      expect(nFrac.seq, isNull);
      expect(nOver.canOperateIndividually, isFalse);
      expect(n0.hasValidSeq, isTrue);
      expect(n0.canOperateIndividually, isFalse);
      expect(n5.canOperateIndividually, isTrue);

      final jobNoSlot = EuiccDownloadJob.fromJson({'operation_id': 'x'});
      expect(jobNoSlot.slot, 0);
      expect(jobNoSlot.hasValidIdentity, isFalse);
      expect(maskEuiccEid('89012345678901234567890123456789'), '890123...6789');
    });

    test('ACK bypass blocked without local verify, stale overview protected, expired proxy rejected', () async {
      const testEid = '89012345678901234567890123456789';
      const testIccid = '8944000000000000123';
      const secretCode = r'LPA:1$smdp.example.test$SECRET-MATCH-CODE';
      String lastOpId = '';
      var dlMode = 'reject';
      var verifyMode = 'compared';
      final staleStarted = Completer<void>();
      final staleRelease = Completer<ResponseBody>();
      var holdNextQuietOverview = false;

      final fakeQr = _FakeQrScannerBridge(result: secretCode);
      final container = await _createAuthedContainer(
        qrBridge: fakeQr,
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'euicc.overview') {
            final force = req['force'] == true;
            if (!force && holdNextQuietOverview) {
              holdNextQuietOverview = false;
              staleStarted.complete();
              return staleRelease.future;
            }
            if (!force && lastOpId.isNotEmpty && verifyMode == 'server_compared') {
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'running': false,
                    'operation_id': lastOpId,
                    'slot': 2,
                    'smdp': 'smdp.example.test',
                    'phase': 'unconfirmed',
                    'needs_confirmation': true,
                    'compared': true,
                    'msg': 'server already compared',
                  },
                ),
              );
            }
            if (force && lastOpId.isNotEmpty) {
              if (verifyMode == 'running') {
                return _jsonBody(
                  _overviewPayload(
                    eid: testEid,
                    iccid: testIccid,
                    download: {
                      'running': true,
                      'operation_id': lastOpId,
                      'slot': 2,
                      'smdp': 'smdp.example.test',
                      'phase': 'downloading',
                      'needs_confirmation': false,
                      'compared': false,
                      'msg': 'still running',
                    },
                  ),
                );
              }
              if (verifyMode == 'terminal_ok') {
                return _jsonBody(
                  _overviewPayload(
                    eid: testEid,
                    iccid: testIccid,
                    download: {
                      'running': false,
                      'operation_id': lastOpId,
                      'slot': 2,
                      'smdp': 'smdp.example.test',
                      'phase': 'done',
                      'ok': true,
                      'needs_confirmation': false,
                      'compared': true,
                      'msg': 'done',
                    },
                  ),
                );
              }
              return _jsonBody(
                _overviewPayload(
                  eid: testEid,
                  iccid: testIccid,
                  download: {
                    'running': false,
                    'operation_id': lastOpId,
                    'slot': 2,
                    'smdp': 'smdp.example.test',
                    'phase': 'unconfirmed',
                    'needs_confirmation': true,
                    'compared': true,
                    'msg': '比对完成',
                  },
                ),
              );
            }
            return _jsonBody(_overviewPayload(eid: testEid, iccid: testIccid));
          }
          if (method == 'euicc.parse_lpa') {
            return _jsonBody({
              'ok': 1,
              'smdp': 'smdp.example.test',
              'matching_id': 'SECRET-MATCH-CODE',
              'oid': '',
              'confirmation_required': false,
              'lpa_str': secretCode,
            });
          }
          if (method == 'euicc.download') {
            lastOpId = req['operation_id']?.toString() ?? '';
            if (dlMode == 'reject') {
              dlMode = 'uncertain';
              return _jsonBody({'ok': 0, 'accepted': false, 'error': '预检失败'});
            }
            return _jsonBody({'ok': 0, 'error': 'missing accepted'}, status: 503);
          }
          if (method == 'euicc.download_status') {
            return _jsonBody({
              'ok': 1,
              'download': {
                'running': false,
                'operation_id': req['operation_id'],
                'slot': 2,
                'smdp': 'smdp.example.test',
                'phase': 'unconfirmed',
                'needs_confirmation': true,
                'compared': true,
                'msg': 'server compared',
              },
            });
          }
          if (method == 'euicc.download_ack') {
            return _jsonBody({'ok': 1});
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final esimCtrl = container.read(esimProvider.notifier);
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).overview!.downloadProxies.length, 1);

      // Expired proxy rejected on both startDownload and processNotification.
      final conn = container.read(connectionProvider);
      final badProxyDl = await esimCtrl.startDownload(
        activationCode: secretCode,
        smdp: '',
        matchingId: '',
        confirmationCode: '',
        nickname: '',
        downloadProxy: 'vpn:deleted-proxy',
        installOnly: false,
        autoEnable: false,
        autoNotify: false,
        attachImei: false,
      );
      expect(badProxyDl.outcome, DownloadSubmitOutcome.rejected);
      final badProxyNotif = await esimCtrl.processNotification(
        seq: '1',
        downloadProxy: 'vpn:deleted-proxy',
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        expectedSlot: 2,
        expectedEid: testEid,
      );
      expect(badProxyNotif.ok, isFalse);

      final scanRes = await esimCtrl.scanQrOnly();
      expect(fakeQr.calls, 1);
      expect(scanRes.code, secretCode);
      final parseRes = await esimCtrl.parseActivationInput(
        activationCode: scanRes.code!,
      );
      expect(parseRes.ok, isTrue);

      final rej = await esimCtrl.startDownload(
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
      expect(rej.outcome, DownloadSubmitOutcome.rejected);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);

      // Start an in-flight quiet overview BEFORE starting uncertain download.
      holdNextQuietOverview = true;
      final staleOvFuture = esimCtrl.loadOverview(force: false);
      await staleStarted.future;

      final unc = await esimCtrl.startDownload(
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
      expect(unc.outcome, DownloadSubmitOutcome.uncertain);
      final activeOpId = container.read(esimProvider).downloadJob!.operationId;

      // Late overview returning a DIFFERENT completed job must NOT unlock or overwrite activeOpId.
      staleRelease.complete(
        _jsonBody(
          _overviewPayload(
            eid: testEid,
            iccid: testIccid,
            download: {
              'running': false,
              'operation_id': 'old-other-op',
              'slot': 2,
              'phase': 'done',
              'ok': true,
              'needs_confirmation': false,
            },
          ),
        ),
      );
      await staleOvFuture;
      expect(container.read(esimProvider).downloadJob?.operationId, activeOpId);
      expect(container.read(esimProvider).isDownloadLocked, isTrue);

      // Server-side compared:true alone MUST NOT unlock ACK without local verifyDownloadSlot().
      verifyMode = 'server_compared';
      await esimCtrl.loadOverview(force: false);
      expect(container.read(esimProvider).downloadJob?.compared, isTrue);
      final bypassAck = await esimCtrl.acknowledgeDownload();
      expect(bypassAck.ok, isFalse);

      // verifyDownloadSlot discovering running:true restarts poll and denies ACK.
      verifyMode = 'running';
      final verRun = await esimCtrl.verifyDownloadSlot();
      expect(verRun.ok, isFalse);
      expect(container.read(esimProvider).downloadJob?.running, isTrue);

      // verifyDownloadSlot returning compared:true + profilesOk:true grants local ACK proof.
      verifyMode = 'compared';
      final verified = await esimCtrl.verifyDownloadSlot();
      expect(verified.ok, isTrue);
      final ackOk = await esimCtrl.acknowledgeDownload();
      expect(ackOk.ok, isTrue);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);

      // Terminal completion inside verifyDownloadSlot resolves ledger automatically.
      final unc2 = await esimCtrl.startDownload(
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
      expect(unc2.outcome, DownloadSubmitOutcome.uncertain);
      expect(container.read(connectionProvider).pendingWrites.length, 1);
      verifyMode = 'terminal_ok';
      final verDone = await esimCtrl.verifyDownloadSlot();
      expect(verDone.ok, isTrue);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);

      // Single remove of seq 0 refused client-side.
      final rm0 = await esimCtrl.removeNotification(
        '0',
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        expectedSlot: 2,
        expectedEid: testEid,
      );
      expect(rm0.ok, isFalse);
    });

    test('Round 3 regressions: strict ok/busy, pre-dispatch epoch, in-flight send dismiss, selectThread race, strict tracker/slot', () async {
      final sendStarted = Completer<void>();
      final sendRelease = Completer<ResponseBody>();
      final threadAStarted = Completer<void>();
      final threadARelease = Completer<ResponseBody>();
      var sendMode = 'bare_empty';
      var queryMode = 'ok_null';
      var holdSend = false;
      var holdThreadA = false;
      var smsSendCalls = 0;

      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'vowifi.inbox') {
            if (holdThreadA && req['thread_id'] == 'tA') {
              holdThreadA = false;
              threadAStarted.complete();
              return threadARelease.future;
            }
            return _jsonBody({
              'ok': 1,
              'unchanged': false,
              'cellular_ok': true,
              'revision': 'rev-${req['thread_id'] ?? 'home'}',
              'total_unread': 0,
              'count': 0,
              'thread_count': 1,
              'thread_id': req['thread_id'],
              'cards': [],
              'threads': [],
              'item_keys': [],
              'items': [],
            });
          }
          if (method == 'sms.send' && req['query_only'] == true) {
            if (queryMode == 'ok_null') return _jsonBody({'ok': null});
            if (queryMode == 'busy_ok') return _jsonBody({'ok': 1, 'busy': true});
            if (queryMode == 'err_no_ok') return _jsonBody({'error': 'upstream'});
            return _jsonBody({});
          }
          if (method == 'sms.send') {
            smsSendCalls++;
            if (holdSend) {
              holdSend = false;
              sendStarted.complete();
              return sendRelease.future;
            }
            if (sendMode == 'bare_empty') return _jsonBody({});
            if (sendMode == 'err_no_ok') return _jsonBody({'error': 'upstream'});
            if (sendMode == 'ok_null') return _jsonBody({'ok': null});
            if (sendMode == 'busy_ok') return _jsonBody({'ok': 1, 'busy': true});
            if (sendMode == 'comm_busy') {
              return _jsonBody({
                'ok': 0,
                'busy': true,
                'slot': 1,
                'error': 'SIM 通道暂未就绪',
                'messages': [],
              });
            }
            return _jsonBody({'ok': 0, 'pending': true});
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final smsCtrl = container.read(smsInboxProvider.notifier);
      const line = SmsSendLineOption(
        id: 'cell:1',
        label: 'SIM 1',
        isVoWifi: false,
        slot: 1,
      );

      // R3-01: abnormal 200 JSON payloads must stay pending.
      for (final mode in ['bare_empty', 'err_no_ok', 'ok_null', 'busy_ok']) {
        sendMode = mode;
        final res = await smsCtrl.sendSms(line: line, to: '10086', text: mode);
        expect(res.outcome, SmsSendOutcome.pending, reason: 'send mode=$mode');
      }
      final tracker = container.read(smsInboxProvider).pendingTrackers.first;
      final beforeCount = container.read(smsInboxProvider).pendingTrackers.length;
      for (final qm in ['ok_null', 'busy_ok', 'err_no_ok', 'bare']) {
        queryMode = qm;
        await smsCtrl.queryPendingSms(tracker);
        expect(
          container.read(smsInboxProvider).pendingTrackers.length,
          beforeCount,
          reason: 'query mode=$qm must preserve tracker',
        );
      }

      // R3-09: explicit commBusy() pre-operation refusal resolves cleanly as failed.
      sendMode = 'comm_busy';
      final busyRes = await smsCtrl.sendSms(line: line, to: '10086', text: 'busy');
      expect(busyRes.outcome, SmsSendOutcome.failed);

      // R3-03: dismissTracker blocked while sendSms is in flight.
      holdSend = true;
      final inFlightSend = smsCtrl.sendSms(line: line, to: '10086', text: 'hold');
      await sendStarted.future;
      final activeTracker = container.read(smsInboxProvider).pendingTrackers.first;
      final blockedDismiss = await smsCtrl.dismissTracker(activeTracker);
      expect(blockedDismiss.ok, isFalse);
      sendRelease.complete(_jsonBody({'ok': 0, 'pending': true}));
      expect((await inFlightSend).outcome, SmsSendOutcome.pending);

      // R3-02: pre-dispatch epoch change during identity verification -> notSent, 0 extra RPCs.
      final callsBeforeEpoch = smsSendCalls;
      final connCtrl = container.read(connectionProvider.notifier);
      final oldEpoch = container.read(connectionProvider).sessionEpoch;
      final preEpRes = await connCtrl.executeTrackedWrite(
        rpcMethod: 'sms.send',
        params: const {'slot': 1, 'number': '10086', 'text': 'old'},
        targetScope: 'sim1',
        expectedEpoch: oldEpoch - 1,
      );
      expect(preEpRes?.preDispatchRejected, isTrue);
      expect(smsSendCalls, callsBeforeEpoch);

      // R3-06 & R3-10: strict tracker JSON & lossless slot parsing.
      expect(
        PendingSmsTracker.fromJson({
          'operation_id': 'u30sms_12345678',
          'device_id': 'd1',
          'to': '10086',
        }),
        isNull,
      );
      expect(
        RawSimSmsItem.fromJson({'index': '1', 'slot': 1.9, 'text': 'x'}, 1).slot,
        0,
      );

      // R3-12: stale selectThread(tA) failing late must NOT clear newer selectThread(tB).
      holdThreadA = true;
      final selA = smsCtrl.selectThread('tA');
      await threadAStarted.future;
      final selBOk = await smsCtrl.selectThread('tB');
      expect(selBOk, isTrue);
      threadARelease.complete(_jsonBody({'ok': 0, 'error': 'late fail'}, status: 500));
      expect(await selA, isFalse);
      expect(container.read(smsInboxProvider).selectedThreadId, 'tB');
    });

}
