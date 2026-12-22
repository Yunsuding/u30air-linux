part of '../../phase2_sms_and_esim_test.dart';

void _registerPhase2RetryAndPendingTests() {
  group('Phase 2 retry allowlist', () {
    test('permits Phase 2 safe reads and guards sms.send strictly by query_only', () {
      expect(isSafeAutoRetry('vowifi.inbox', const {'compact': true}), isTrue);
      expect(isSafeAutoRetry('vowifi.messages', null), isTrue);
      expect(isSafeAutoRetry('vowifi.sms_status', null), isTrue);
      expect(isSafeAutoRetry('vowifi.status', null), isTrue);
      expect(isSafeAutoRetry('sms.list', const {'slot': 1}), isTrue);
      expect(isSafeAutoRetry('euicc.parse_lpa', null), isTrue);
      expect(isSafeAutoRetry('euicc.download_status', null), isTrue);
      expect(isSafeAutoRetry('euicc.op_status', null), isTrue);
      expect(isSafeAutoRetry('euicc.overview', const {'no_reset': true}), isTrue);
      expect(
        isSafeAutoRetry('euicc.overview', const {'no_reset': true, 'force': true}),
        isFalse,
      );

      expect(isSafeAutoRetry('sms.send', const {'query_only': true}), isTrue);
      expect(isSafeAutoRetry('sms.send', const {'query_only': 'true'}), isFalse);
      expect(isSafeAutoRetry('sms.send', const {'slot': 1, 'number': '10086'}), isFalse);
      expect(isSafeAutoRetry('sms.send', null), isFalse);

      for (final unsafe in [
        'sms.delete',
        'vowifi.send_sms',
        'vowifi.mark_read',
        'vowifi.messages_clear',
        'vowifi.export_messages',
        'euicc.download',
        'euicc.download_ack',
        'euicc.enable',
        'euicc.disable',
        'euicc.delete',
        'euicc.nickname',
        'euicc.set_phone',
        'euicc.notif_process',
        'euicc.notif_remove',
        'euicc.sim_reset',
        'euicc.set_smdp',
      ]) {
        expect(
          isSafeAutoRetry(unsafe, const {'no_reset': true}),
          isFalse,
          reason: '$unsafe must not be auto-retried',
        );
      }
    });
  });

  group('Phase 2 tracked write pending states', () {
    test('retains client trackingId even if server echoes mismatched ID and handles partial parts', () async {
      final responses = <String, Map<String, dynamic>>{
        'op-pending': {
          'ok': 0,
          'pending': true,
          'delivery_status': 'unknown',
          'operation_id': 'server-other-id',
        },
        'op-confirm': {'ok': 0, 'needs_confirmation': true, 'error': 'check'},
        'op-unknown': {'ok': 0, 'delivery_status': 'unknown'},
        'op-ds-pending': {'ok': 1, 'delivery_status': 'pending'},
        'op-started': {'ok': 1, 'accepted': true, 'started': true},
        'op-echo-mismatch': {'ok': 1, 'operation_id': 'wrong-id'},
        'op-parts': {
          'ok': 0,
          'parts': [
            {'id': '1', 'ok': 1},
            {'id': '2', 'ok': 0},
          ],
          'error': '仅确认删除 1/2',
        },
      };
      final container = await _createAuthedContainer(
        rpcHandler: (opts) async {
          final req = _decodeReq(_decodeBody(opts));
          final id = req['operation_id']?.toString() ?? '';
          return _jsonBody(responses[id] ?? {'ok': 1});
        },
      );
      addTearDown(container.dispose);

      final ctrl = container.read(connectionProvider.notifier);
      final devId = container.read(connectionProvider).activeDeviceId!;

      for (final key in responses.keys) {
        await ctrl.executeTrackedWrite(
          rpcMethod: 'test.op',
          params: {'operation_id': key},
          targetScope: key,
          trackingId: key,
        );
      }
      final pending = container.read(connectionProvider).pendingWrites;
      expect(pending.length, responses.length);
      expect(
        pending.every((r) => r.status == PendingWriteStatus.needsVerification),
        isTrue,
      );
      expect(pending.map((r) => r.trackingId).toSet(), responses.keys.toSet());

      final resolved =
          await ctrl.resolvePendingWritesByTrackingId(devId, 'op-pending');
      expect(resolved, isTrue);
      final after = container.read(connectionProvider).pendingWrites;
      expect(after.length, responses.length - 1);
      expect(after.any((r) => r.trackingId == 'op-pending'), isFalse);
      expect(after.any((r) => r.trackingId == 'op-parts'), isTrue);
    });
  });

}
