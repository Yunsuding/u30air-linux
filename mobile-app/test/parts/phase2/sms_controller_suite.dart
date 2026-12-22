part of '../../phase2_sms_and_esim_test.dart';

void _registerPhase2SmsTests() {
  group('Phase 2 SMS models & controller', () {
    test('strictly rejects "all", masks short phones, and keeps strict tri-state standby protection', () {
      expect(parseSingleSmsPartIds(null, 'all'), isEmpty);
      expect(parseSingleSmsPartIds('all', '5'), isEmpty);
      expect(parseSingleSmsPartIds(['1', 'all'], null), isEmpty);
      expect(parseSingleSmsPartIds(['12', '3', '12'], null), ['12', '3']);
      expect(parseSingleSmsPartIds('7', ['9', '10']), ['7']);
      expect(parseSingleSmsPartIds(null, ['10', '2']), ['10', '2']);

      expect(maskPhoneForSummary('86'), '**');
      expect(maskPhoneForSummary('1008'), '1**8');
      expect(maskPhoneForSummary('10086'), '10***86');

      final itemBad = RawSimSmsItem.fromJson(
        {'id': 'all', 'text': 'corrupt'},
        1,
      );
      expect(itemBad.canDeleteIndividually, isFalse);

      for (final ambiguous in [null, '', 'weird']) {
        final standby = buildSmsSendLines(
          voStatusJson: {
            'sim2_standby': {'active': ambiguous},
          },
        );
        expect(standby.sim2StandbyProtected, isNull, reason: 'active=$ambiguous');
        expect(
          standby.lines
              .firstWhere((l) => !l.isVoWifi && l.slot == 2)
              .receiveOnly,
          isTrue,
        );
      }

      final explicitFalse = buildSmsSendLines(
        voStatusJson: {
          'sim2_standby': {'active': false},
          'status': {'lines': []},
        },
      );
      expect(explicitFalse.sim2StandbyProtected, isFalse);
      expect(
        explicitFalse.lines
            .firstWhere((l) => !l.isVoWifi && l.slot == 2)
            .receiveOnly,
        isFalse,
      );
    });

    test('inbox cache integrity, query_only failed outcome, and tracker device guard', () async {
      final calls = <Map<String, dynamic>>[];
      var inboxCount = 0;

      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          calls.add({'method': body['method'], ...req});
          final method = body['method']?.toString() ?? '';
          if (method == 'vowifi.inbox') {
            inboxCount++;
            if (inboxCount == 2 && req['revision'] == 'rev-1') {
              return _jsonBody({
                'ok': 1,
                'unchanged': true,
                'cellular_ok': true,
                'revision': 'rev-1',
              });
            }
            if (req['before'] == 'rk1') {
              return _jsonBody({
                'ok': 1,
                'unchanged': false,
                'cellular_ok': true,
                'revision': 'rev-2',
                'item_keys': ['k1'],
                'items': [],
                'next': 'rk1',
              });
            }
            return _jsonBody({
              'ok': 1,
              'unchanged': false,
              'cellular_ok': true,
              'revision': 'rev-1',
              'total_unread': 1,
              'count': 1,
              'thread_count': 1,
              'thread_id': 't1',
              'next': 'rk1',
              'cards': [
                {
                  'key': 'line123',
                  'line_id': 'line123',
                  'label': 'UK Line',
                  'slot': 2,
                  'count': 1,
                  'unread': 1,
                }
              ],
              'threads': [
                {
                  'thread_id': 't1',
                  'peer': 'Bank',
                  'slot': 2,
                  'line_id': 'line123',
                  'card_label': 'UK Line',
                  'channels': ['vowifi'],
                  'total_count': 1,
                  'unread_count': 1,
                  'last_time': '2026-12-21 10:00:00',
                  'last_text': 'Your verification code is 123456',
                  'last_direction': 'inbound',
                  'last_kind': 'sms',
                  'last_otp': '123456',
                }
              ],
              'item_keys': ['k1'],
              'items': [
                {
                  'id': 'm1',
                  'read_key': 'rk1',
                  'slot': 2,
                  'line_id': 'line123',
                  'channel': 'vowifi',
                  'peer': 'Bank',
                  'text': 'Your verification code is 123456',
                  'kind': 'sms',
                  'direction': 'inbound',
                  'time': '2026-12-21 10:00:00',
                  'delivery_status': 'delivered',
                  'unread': true,
                  'card_label': 'UK Line',
                  'otp_code': '123456',
                }
              ],
            });
          }
          if (method == 'sms.send') {
            if (req['query_only'] == true) {
              return _jsonBody({
                'ok': 1,
                'delivery_status': 'failed',
                'error': 'rejected by carrier',
              });
            }
            return _jsonBody({
              'ok': 0,
              'pending': true,
              'delivery_status': 'unknown',
              'error': '结果待确认',
            });
          }
          if (method == 'vowifi.send_sms') {
            return _jsonBody({
              'ok': 1,
              'accepted': true,
              'started': true,
            });
          }
          if (method == 'vowifi.sms_status') {
            return _jsonBody({'ok': 1, 'delivery_status': 'ack'});
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final smsCtrl = container.read(smsInboxProvider.notifier);
      await smsCtrl.refreshInbox();
      expect(container.read(smsInboxProvider).totalUnread, 1);
      await smsCtrl.refreshInbox();
      expect(container.read(smsInboxProvider).items.length, 1);

      await smsCtrl.loadMore();
      expect(container.read(smsInboxProvider).nextCursor, isNull);

      final sendRes = await smsCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'cell:1',
          label: 'SIM 1',
          isVoWifi: false,
          slot: 1,
        ),
        to: '10086',
        text: 'CXLL',
      );
      expect(sendRes.outcome, SmsSendOutcome.pending);
      final tracker = container.read(smsInboxProvider).pendingTrackers.single;

      final beforeCross = calls.length;
      final crossMsg = await smsCtrl.queryPendingSms(
        PendingSmsTracker(
          operationId: tracker.operationId,
          deviceId: 'other-device',
          isVoWifi: false,
          slot: 1,
          lineId: '1',
          to: '10086',
          text: 'CXLL',
          statusText: 'pending',
        ),
      );
      expect(crossMsg, contains('原设备'));
      expect(calls.length, beforeCross);

      final failMsg = await smsCtrl.queryPendingSms(tracker);
      expect(failMsg, contains('失败'));
      expect(container.read(smsInboxProvider).pendingTrackers, isEmpty);

      final voRes = await smsCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'vo:line123',
          label: 'UK Line',
          isVoWifi: true,
          slot: 2,
          lineId: 'line123',
          registered: true,
        ),
        to: '+447700900123',
        text: 'hello',
      );
      expect(voRes.outcome, SmsSendOutcome.pending);
      final voTracker = container.read(smsInboxProvider).pendingTrackers.single;
      final voMsg = await smsCtrl.queryPendingSms(voTracker);
      expect(voMsg, contains('成功'));

      final badDel = await smsCtrl.deleteSimSmsSingle(
        slot: 1,
        target: RawSimSmsItem.fromJson({'id': 'all', 'slot': 1}, 1),
        expectedDeviceId: container.read(connectionProvider).activeDeviceId!,
        expectedEpoch: container.read(connectionProvider).sessionEpoch,
      );
      expect(badDel.ok, isFalse);
    });

    test('query errors (429/403/bare {}/{ok:0}) keep tracker & ledger; send pending/non-JSON/302/mismatch stay pending', () async {
      var sendMode = 'pending_status';
      var queryMode = '429';
      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'sms.send' && req['query_only'] == true) {
            if (queryMode == '429') {
              return _jsonBody({'ok': 0, 'error': 'rate limit'}, status: 429);
            }
            if (queryMode == '403') {
              return _jsonBody({'ok': 0, 'error': 'forbidden'}, status: 403);
            }
            if (queryMode == 'bare') {
              return _jsonBody({});
            }
            return _jsonBody({'ok': 0, 'error': 'lookup unavailable'});
          }
          if (method == 'sms.send') {
            if (sendMode == 'pending_status') {
              return _jsonBody({'ok': 1, 'delivery_status': 'pending'});
            }
            if (sendMode == 'non_json') {
              return _rawBody('<html>ok</html>', status: 200, contentType: 'text/html');
            }
            if (sendMode == 'redirect') {
              return _rawBody('', status: 302);
            }
            return _jsonBody({'ok': 1, 'operation_id': 'different-op-id'});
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

      for (final mode in ['pending_status', 'non_json', 'redirect', 'mismatch']) {
        sendMode = mode;
        final res = await smsCtrl.sendSms(line: line, to: '10086', text: mode);
        expect(res.outcome, SmsSendOutcome.pending, reason: 'mode=$mode');
      }
      expect(container.read(smsInboxProvider).pendingTrackers.length, 4);
      expect(container.read(connectionProvider).pendingWrites.length, 4);

      final tracker = container.read(smsInboxProvider).pendingTrackers.first;
      for (final qm in ['429', '403', 'bare', 'generic_err']) {
        queryMode = qm;
        await smsCtrl.queryPendingSms(tracker);
        expect(
          container.read(smsInboxProvider).pendingTrackers.length,
          4,
          reason: 'queryMode=$qm must preserve tracker',
        );
        expect(
          container.read(connectionProvider).pendingWrites.length,
          4,
          reason: 'queryMode=$qm must preserve ledger',
        );
      }
    });

    test('persists tracker BEFORE RPC completes and prevents corrupted vault overwrite', () async {
      final vault = InMemorySecureVault();
      final sendStarted = Completer<void>();
      final sendRelease = Completer<ResponseBody>();
      final container = await _createAuthedContainer(
        vaultOverride: vault,
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          if (body['method'] == 'sms.send') {
            sendStarted.complete();
            return sendRelease.future;
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final smsCtrl = container.read(smsInboxProvider.notifier);
      final sendFuture = smsCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'cell:1',
          label: 'SIM 1',
          isVoWifi: false,
          slot: 1,
        ),
        to: '10086',
        text: 'inflight',
      );
      await sendStarted.future;
      final savedRaw = await vault.readMetadata('pending_sms_trackers_v1');
      expect(savedRaw, isNotNull);
      final savedList = jsonDecode(savedRaw!) as List;
      expect(savedList.length, 1);

      sendRelease.complete(_jsonBody({'ok': 0, 'pending': true}));
      final res = await sendFuture;
      expect(res.outcome, SmsSendOutcome.pending);

      // Corrupted vault must refuse overwrite and block send.
      final badVault = InMemorySecureVault();
      await badVault.writeMetadata('pending_sms_trackers_v1', '{broken-json');
      final badContainer = await _createAuthedContainer(
        vaultOverride: badVault,
        rpcHandler: (_) async => _jsonBody({'ok': 1}),
      );
      addTearDown(badContainer.dispose);
      final badCtrl = badContainer.read(smsInboxProvider.notifier);
      final blocked = await badCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'cell:1',
          label: 'SIM 1',
          isVoWifi: false,
          slot: 1,
        ),
        to: '10086',
        text: 'should-block',
      );
      expect(blocked.outcome, SmsSendOutcome.notSent);
      expect(
        await badVault.readMetadata('pending_sms_trackers_v1'),
        '{broken-json',
      );
    });

    test('concurrent dismiss refuses late pending query resurrection and raw SIM single-delete checks fingerprint', () async {
      final queryStarted = Completer<void>();
      final queryRelease = Completer<ResponseBody>();
      var smsListVersion = 1;
      var deleteHits = 0;

      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final body = _decodeBody(opts);
          final req = _decodeReq(body);
          final method = body['method']?.toString() ?? '';
          if (method == 'sms.send' && req['query_only'] == true) {
            queryStarted.complete();
            return queryRelease.future;
          }
          if (method == 'sms.send') {
            return _jsonBody({'ok': 0, 'pending': true});
          }
          if (method == 'sms.list') {
            if (smsListVersion == 1) {
              return _jsonBody({
                'ok': 1,
                'slot': 1,
                'messages': [
                  {
                    'index': '7',
                    'slot': 1,
                    'sender': '10086',
                    'time': '2026-12-21 10:00:00',
                    'text': 'OLD',
                  },
                ],
              });
            }
            if (smsListVersion == 2) {
              return _jsonBody({
                'ok': 1,
                'slot': 1,
                'messages': [
                  {
                    'index': '7',
                    'slot': 1,
                    'sender': '10086',
                    'time': '2026-12-21 10:05:00',
                    'text': 'NEW-REUSED-ID',
                  },
                ],
              });
            }
            return _jsonBody({
              'ok': 1,
              'slot': 2,
              'messages': [
                {
                  'index': '7',
                  'slot': 2,
                  'sender': '10086',
                  'time': '2026-12-21 10:00:00',
                  'text': 'WRONG-SLOT',
                },
              ],
            });
          }
          if (method == 'sms.delete') {
            deleteHits++;
            return _jsonBody({'ok': 1});
          }
          return _jsonBody({'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final smsCtrl = container.read(smsInboxProvider.notifier);
      final devId = container.read(connectionProvider).activeDeviceId!;
      final epoch = container.read(connectionProvider).sessionEpoch;

      await smsCtrl.sendSms(
        line: const SmsSendLineOption(
          id: 'cell:1',
          label: 'SIM 1',
          isVoWifi: false,
          slot: 1,
        ),
        to: '10086',
        text: 'race',
      );
      final tracker = container.read(smsInboxProvider).pendingTrackers.single;
      final qFuture = smsCtrl.queryPendingSms(tracker);
      await queryStarted.future;
      final dismissWhileBusy = await smsCtrl.dismissTracker(tracker);
      expect(dismissWhileBusy.ok, isFalse);

      queryRelease.complete(_jsonBody({'ok': 0, 'pending': true}));
      await qFuture;
      final dismissed = await smsCtrl.dismissTracker(tracker);
      expect(dismissed.ok, isTrue);
      expect(container.read(smsInboxProvider).pendingTrackers, isEmpty);

      final initialList = await smsCtrl.loadRawSimSms(
        1,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(initialList.ok, isTrue);
      final oldItem = initialList.items.single;

      // Simulate reused part ID 7 with new text/time.
      smsListVersion = 2;
      final delRes = await smsCtrl.deleteSimSmsSingle(
        slot: 1,
        target: oldItem,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(delRes.ok, isFalse);
      expect(deleteHits, 0);

      // Mismatched response slot rejected.
      smsListVersion = 3;
      final mismatchSlot = await smsCtrl.loadRawSimSms(
        1,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
      );
      expect(mismatchSlot.ok, isFalse);
    });
  });

}
