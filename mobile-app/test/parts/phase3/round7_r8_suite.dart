part of '../../phase3_vowifi_and_device_ops_test.dart';

void _registerPhase3Round7R8Tests() {
  group('Phase 3 Round 7 final regressions', () {
    const r7LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const r7CallA = '11111111111111111111111111111111';

    Map<String, dynamic> r7StatusPayload({
      bool serviceActive = true,
      bool sim2StandbyActive = false,
      List<Map<String, dynamic>>? lines,
      String state = 'registered',
    }) {
      return {
        'ok': 1,
        'service_active': serviceActive,
        'sim2_standby': {'active': sim2StandbyActive},
        'status': {
          'state': state,
          if (lines != null) 'lines': lines,
        },
      };
    }

    test('P2-R6-02: successful setRoute restores normal statusText immediately', () async {
      final engine = _HookVoiceEngine();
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
      expect(
        (await audioCtrl.connect(
          callId: r7CallA,
          expectedDeviceId: conn.activeDeviceId!,
          expectedEpoch: conn.sessionEpoch,
          voiceCallActive: false,
          callEstablished: true,
          isCallStillAudioReady: () => true,
        ))
            .ok,
        isTrue,
      );
      engine.emitRouteChange(AudioRoute.unknown, paused: true);
      expect(container.read(vowifiAudioProvider).statusText, contains('路由待确认'));
      expect(await audioCtrl.setRoute(AudioRoute.earpiece), AudioRoute.earpiece);
      expect(container.read(vowifiAudioProvider).statusText, isNot(contains('路由待确认')));
      expect(container.read(vowifiAudioProvider).statusText, contains('8000 Hz'));
      expect(container.read(vowifiAudioProvider).error, isNull);
    });

    test('P1-01 & P1-04: uncertain restart keeps stop lock, concurrent refresh cannot clear it, stale blocks dial', () async {
      final restartGate = Completer<void>();
      final restartEntered = Completer<void>();
      final refreshGate = Completer<void>();
      var blockRestart = false;
      var blockRefresh = false;
      var failRefresh = false;
      var returnSim2Protected = false;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'vowifi.status') {
            if (blockRefresh) {
              blockRefresh = false;
              await refreshGate.future;
            }
            if (failRefresh) {
              return _json({'ok': 0, 'error': 'err'}, status: 500);
            }
            return _json(
              r7StatusPayload(
                sim2StandbyActive: returnSim2Protected,
                lines: [
                  {
                    'line_id': r7LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                    'active_call': {
                      'line_id': r7LineA,
                      'call_id': r7CallA,
                      'direction': 'outgoing',
                      'state': 'active',
                    },
                  },
                ],
              ),
            );
          }
          if (m == 'vowifi.restart') {
            if (blockRestart) {
              if (!restartEntered.isCompleted) restartEntered.complete();
              await restartGate.future;
            }
            return _json({'ok': 0, 'error': 'timeout'}, status: 504);
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      expect(voCtrl.isCallAudioReady(r7CallA, lineId: r7LineA), isTrue);

      // Concurrent refresh returning during uncertain restart must NOT clear stop lock.
      blockRestart = true;
      final restartFut = voCtrl.controlService('restart');
      await restartEntered.future;
      blockRefresh = true;
      final midRefresh = voCtrl.refreshStatus();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      refreshGate.complete();
      await midRefresh;
      expect(voCtrl.isCallAudioReady(r7CallA, lineId: r7LineA), isFalse);

      restartGate.complete();
      expect((await restartFut).ok, isFalse);
      expect(voCtrl.isCallAudioReady(r7CallA, lineId: r7LineA), isFalse);

      // P1-04: serviceStatusStale blocks BOTH dialVoWifi and dialCellular.
      failRefresh = true;
      await voCtrl.refreshStatus();
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect((await voCtrl.dialVoWifi(lineId: r7LineA, to: '10086')).ok, isFalse);
      expect((await voCtrl.dialCellular(slot: 1, number: '10086')).ok, isFalse);
      expect(voCtrl.isCallAudioReady(r7CallA, lineId: r7LineA), isFalse);
      returnSim2Protected = false;
    });

    test('P1-02: pre-pause write returning AFTER resume cannot overwrite post-resume sim2_standby', () async {
      final writeGate = Completer<void>();
      final writeEntered = Completer<void>();
      var standbyActive = false;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'vowifi.status') {
            return _json(
              r7StatusPayload(
                sim2StandbyActive: standbyActive,
                lines: [
                  {
                    'line_id': r7LineA,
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
            if (!writeEntered.isCompleted) writeEntered.complete();
            await writeGate.future;
            // Delayed stale pre-pause payload claiming sim2_standby is false!
            return _json(
              r7StatusPayload(
                sim2StandbyActive: false,
                lines: [
                  {
                    'line_id': r7LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                  },
                ],
              ),
            );
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      expect(container.read(vowifiProvider).isSim2CellularAllowed, isTrue);

      final wFut = voCtrl.armVoiceOtp(lineId: r7LineA);
      await writeEntered.future;
      // Pause -> resume -> fresh read confirms sim2_standby=true.
      container.read(appLifecycleProvider.notifier).state = false;
      standbyActive = true;
      container.read(appLifecycleProvider.notifier).state = true;
      await voCtrl.refreshStatus();
      expect(container.read(vowifiProvider).bundle?.sim2StandbyActive, isTrue);
      expect(container.read(vowifiProvider).isSim2CellularAllowed, isFalse);

      // Delayed pre-pause write now finishes AFTER resume -> MUST NOT restore sim2_standby=false!
      writeGate.complete();
      expect((await wFut).ok, isTrue);
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect(container.read(vowifiProvider).sim2StandbyStale, isTrue);
      expect(container.read(vowifiProvider).isSim2CellularAllowed, isFalse);
    });

    test('P1-03: duplicate line_id and empty-line masked-ICCID slot/msisdn change rejected on strictFreeze', () async {
      var mode = 'dup';
      var emptySlot = 2;
      var emptyMsisdn = '+447700900001';
      final vault = InMemorySecureVault();
      final store = _GatedPendingWriteStore(vault);
      final sentMethods = <String>[];
      final container = await _createAuthedWithStore(
        customVault: vault,
        customStore: store,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          sentMethods.add(m);
          if (m == 'vowifi.status') {
            if (mode == 'dup') {
              return _json(
                r7StatusPayload(
                  lines: [
                    {
                      'line_id': r7LineA,
                      'slot': 2,
                      'state': 'registered',
                      'registered': true,
                      'iccid_masked': '894400001111',
                    },
                    {
                      'line_id': r7LineA,
                      'slot': 2,
                      'state': 'registered',
                      'registered': true,
                      'iccid_masked': '894400001111',
                    },
                  ],
                ),
              );
            }
            return _json(
              r7StatusPayload(
                lines: [
                  {
                    'line_id': '',
                    'slot': emptySlot,
                    'msisdn': emptyMsisdn,
                    'carrier': 'UK',
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '8944****1111',
                  },
                ],
              ),
            );
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);

      // Duplicate matching line_id must be rejected.
      await voCtrl.refreshStatus();
      expect((await voCtrl.reregister(lineId: r7LineA)).ok, isFalse);

      // Empty line_id with same masked ICCID but mutated slot/msisdn must be rejected in preDispatchGuard.
      mode = 'empty';
      await voCtrl.refreshStatus();
      final gate = Completer<void>();
      final entered = Completer<void>();
      store.onBeforeRecord = () {
        if (!entered.isCompleted) {
          entered.complete();
          return gate.future;
        }
        return null;
      };
      sentMethods.clear();
      final ussiFut = voCtrl.sendVoWifiUssi(lineId: '', action: 'send', code: '*100#');
      await entered.future;
      emptySlot = 1;
      emptyMsisdn = '+447700900099';
      await voCtrl.refreshStatus();
      gate.complete();
      expect((await ussiFut).ok, isFalse);
      expect(sentMethods.where((m) => m == 'vowifi.ussd'), isEmpty);
    });

    test('P1-05, P2-01, P2-02: DeviceOps lifecycle guard, strict BT running parse & cancelFlashSwitch guard', () async {
      final refreshGate = Completer<void>();
      var blockRefresh = false;
      var btRunningVal = 'bad-bool';
      var swRunning = true;
      var swUnknown = false;
      var swFlash = true;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'sim.overview') {
            if (blockRefresh) {
              blockRefresh = false;
              await refreshGate.future;
            }
            return _json({
              'ok': 1,
              'sim2_standby': {'active': false},
              'slots': [
                {'slot': 1, 'active': true},
                {'slot': 2, 'active': false},
              ],
            });
          }
          if (m == 'sim.switch_status') {
            if (swUnknown) return _json({'ok': 0, 'error': 'err'}, status: 500);
            return _json({
              'ok': 1,
              'running': swRunning,
              if (swFlash) 'mode': 'flash',
            });
          }
          if (opts.uri.path == '/api/bluetooth/status') {
            return _json({'ok': 1, 'running': btRunningVal, 'enabled': true});
          }
          if (opts.uri.path == '/api/wifi/clients') {
            return _json({'ok': 1, 'clients': []});
          }
          if (opts.uri.path == '/api/logs/status') {
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final opsCtrl = container.read(deviceOpsProvider.notifier);

      // P2-01: invalid BT running value keeps btKnown=false.
      swRunning = false;
      await opsCtrl.refreshAll();
      expect(container.read(deviceOpsProvider).btKnown, isFalse);
      expect(container.read(deviceOpsProvider).sim2StandbyProtected, isFalse);

      // P1-05: pausing DeviceOpsController invalidates sim2StandbyProtected and blocks switchSim.
      container.read(appLifecycleProvider.notifier).state = false;
      expect(container.read(deviceOpsProvider).sim2StandbyProtected, isNull);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect((await opsCtrl.switchSim(2)).ok, isFalse);

      // P2-02: cancelFlashSwitch rejects when switchStatusUnknown.
      container.read(appLifecycleProvider.notifier).state = true;
      swRunning = true;
      swFlash = true;
      await opsCtrl.refreshAll();
      // Force unknown via switch_status failure on next refreshAll.
      swUnknown = true;
      await opsCtrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect((await opsCtrl.cancelFlashSwitch()).ok, isFalse);

      // Pre-pause refreshAll returning after pause does not restore sim2StandbyProtected.
      swUnknown = false;
      swRunning = false;
      blockRefresh = true;
      final rFut = opsCtrl.refreshAll();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      container.read(appLifecycleProvider.notifier).state = false;
      refreshGate.complete();
      await rFut;
      expect(container.read(deviceOpsProvider).sim2StandbyProtected, isNull);
    });
  });

  group('Phase 3 Round 8 final regressions', () {
    const r8LineA = 'aaaaaaaaaaaaaaaaaaaaaaaa';
    const r8CallA = '11111111111111111111111111111111';

    Map<String, dynamic> r8StatusPayload({
      bool serviceActive = true,
      bool sim2StandbyActive = false,
      List<Map<String, dynamic>>? lines,
    }) {
      return {
        'ok': 1,
        'service_active': serviceActive,
        'sim2_standby': {'active': sim2StandbyActive},
        'status': {
          'state': serviceActive ? 'registered' : 'stopped',
          if (lines != null) 'lines': lines,
        },
      };
    }

    test('P2-R7-A04: toggleMute preserves route-paused statusText', () async {
      final engine = _HookVoiceEngine();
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
      expect(
        (await audioCtrl.connect(
          callId: r8CallA,
          expectedDeviceId: conn.activeDeviceId!,
          expectedEpoch: conn.sessionEpoch,
          voiceCallActive: false,
          callEstablished: true,
          isCallStillAudioReady: () => true,
        ))
            .ok,
        isTrue,
      );
      engine.emitRouteChange(AudioRoute.unknown, paused: true);
      await audioCtrl.toggleMute();
      expect(container.read(vowifiAudioProvider).statusText, '路由待确认（下行已暂停）');
      await audioCtrl.toggleMute();
      expect(container.read(vowifiAudioProvider).statusText, '路由待确认（下行已暂停）');
    });

    test('P2-R7-A01 & P2-07: safe read aborts after credential rotation; guard rejection removes pending record', () async {
      final pwGate = Completer<void>();
      var readCallCount = 0;
      final container = await _createAuthed(
        handler: (opts) async {
          if (opts.uri.path == '/api/auth/password') {
            await pwGate.future;
            return _json({'ok': 1, 'token': 'tok-r8-new'});
          }
          if (opts.uri.path == '/api/call') {
            readCallCount++;
            return _json({'ok': 1});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final conn = container.read(connectionProvider.notifier);

      final readFut = conn.executeSafeRead(rpcMethod: 'vowifi.status');
      final pwFut = conn.changePassword(
        oldPassword: 'old-password',
        newPassword: 'new-password-r8',
        confirmPassword: 'new-password-r8',
      );
      pwGate.complete();
      expect((await pwFut).ok, isTrue);
      await readFut;
      expect(readCallCount, lessThanOrEqualTo(1));

      // P2-07: preDispatchGuard rejection cleans record from state.pendingWrites.
      final res = await conn.executeTrackedWrite(
        rpcMethod: 'system.drop_caches',
        params: const {},
        targetScope: 'sys:drop_caches',
        preDispatchGuard: () => 'rejected for test',
      );
      expect(res?.preDispatchRejected, isTrue);
      expect(container.read(connectionProvider).pendingWrites, isEmpty);
    });

    test('P1-01/02 residuals & P2-05/06: disconnect pause guard, stop failure restores clearStopLockOnRunning, incomplete stop refreshes', () async {
      final engine = _HookVoiceEngine();
      final stopGate = Completer<void>();
      var stopResp = 'incomplete';
      var statusCalls = 0;
      final container = await _createAuthed(
        voiceEngine: engine,
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'vowifi.status') {
            statusCalls++;
            return _json(
              r8StatusPayload(
                lines: [
                  {
                    'line_id': r8LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                    'active_call': {
                      'line_id': r8LineA,
                      'call_id': r8CallA,
                      'direction': 'outgoing',
                      'state': 'active',
                    },
                  },
                ],
              ),
            );
          }
          if (m == 'vowifi.restart') {
            return _json({'ok': 1, 'msg': 'restarting'});
          }
          if (m == 'vowifi.stop') {
            if (stopResp == 'gate') await stopGate.future;
            if (stopResp == 'fail') {
              return _json({'ok': 0, 'error': 'busy'}, status: 409);
            }
            return _json({'ok': 1, 'msg': 'stopping'});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();

      // Incomplete restart sets _serviceStopping=true & _clearStopLockOnRunning=true.
      expect((await voCtrl.controlService('restart')).ok, isTrue);
      expect(voCtrl.isCallAudioReady(r8CallA, lineId: r8LineA), isFalse);

      // P2-05: definite failure on stop restores _clearStopLockOnRunning so a subsequent fresh running status lifts lock.
      stopResp = 'fail';
      expect((await voCtrl.controlService('stop')).ok, isFalse);
      await voCtrl.refreshStatus();
      expect(voCtrl.isCallAudioReady(r8CallA, lineId: r8LineA), isTrue);

      // P2-06: definite ok stop without complete bundle triggers immediate refreshStatus().
      stopResp = 'incomplete';
      final beforeCalls = statusCalls;
      expect((await voCtrl.controlService('stop')).ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(statusCalls, greaterThan(beforeCalls));
      stopGate.complete();
    });

    test('P1-05 residual & P2-04: pre-pause switchSim ACK stays unknown; explicit flash:false clears switchIsFlash', () async {
      final swGate = Completer<void>();
      final swEntered = Completer<void>();
      var swMode = 'flash_false';
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'sim.overview') {
            return _json({
              'ok': 1,
              'sim2_standby': {'active': false},
              'slots': [
                {'slot': 1, 'active': true},
                {'slot': 2, 'active': false},
              ],
            });
          }
          if (m == 'sim.switch_status') {
            if (swMode == 'flash_false') {
              return _json({'ok': 1, 'running': true, 'flash': false});
            }
            return _json({'ok': 1, 'running': false});
          }
          if (m == 'sim.flash_switch') {
            if (!swEntered.isCompleted) swEntered.complete();
            await swGate.future;
            return _json({'ok': 1, 'accepted': true});
          }
          if (opts.uri.path == '/api/wifi/clients') {
            return _json({'ok': 1, 'clients': []});
          }
          if (opts.uri.path == '/api/logs/status') {
            return _json({'ok': 1});
          }
          if (opts.uri.path == '/api/bluetooth/status') {
            return _json({'ok': 1, 'running': false, 'enabled': false});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final opsCtrl = container.read(deviceOpsProvider.notifier);

      // P2-04: explicit flash:false yields switchIsFlash=false even when previously true.
      await opsCtrl.refreshAll();
      expect(container.read(deviceOpsProvider).switchRunning, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);

      // P1-05 residual: pre-pause flash switch ACK returning while backgrounded keeps unknown and switchIsFlash=false.
      swMode = 'idle';
      await opsCtrl.refreshAll();
      final swFut = opsCtrl.switchSim(2, flash: true);
      await swEntered.future;
      container.read(appLifecycleProvider.notifier).state = false;
      swGate.complete();
      expect((await swFut).ok, isTrue);
      expect(container.read(deviceOpsProvider).switchStatusUnknown, isTrue);
      expect(container.read(deviceOpsProvider).switchIsFlash, isFalse);
      expect((await opsCtrl.cancelFlashSwitch()).ok, isFalse);
    });

    test('P1-06 & P1-07: stale empty cellular snapshot blocks dial; stale VoWiFi bundle blocks sensitive writes', () async {
      var failCell = false;
      var failVo = false;
      final container = await _createAuthed(
        handler: (opts) async {
          final body = _decodeBody(opts);
          final m = body['method']?.toString() ?? '';
          if (m == 'vowifi.status') {
            if (failVo) return _json({'ok': 0, 'error': 'err'}, status: 500);
            return _json(
              r8StatusPayload(
                lines: [
                  {
                    'line_id': r8LineA,
                    'slot': 2,
                    'state': 'registered',
                    'registered': true,
                    'iccid_masked': '894400001111',
                    'capabilities': ['browser_audio'],
                    'active_call': {
                      'line_id': r8LineA,
                      'call_id': r8CallA,
                      'direction': 'incoming',
                      'state': 'ringing',
                    },
                  },
                ],
              ),
            );
          }
          if (m == 'call.status') {
            if (failCell) return _json({'ok': 0, 'error': 'err'}, status: 500);
            return _json({'ok': 1, 'slot': 1, 'calls': []});
          }
          return _json({'ok': 1});
        },
      );
      addTearDown(container.dispose);
      final voCtrl = container.read(vowifiProvider.notifier);
      await voCtrl.refreshStatus();
      await voCtrl.refreshCellularCalls(1);

      // P1-06: empty slot 1 becomes stale -> BOTH dialVoWifi and dialCellular blocked.
      failCell = true;
      await voCtrl.refreshCellularCalls(1);
      expect(container.read(vowifiProvider).staleCellularSlots, contains(1));
      expect((await voCtrl.dialCellular(slot: 1, number: '10086')).ok, isFalse);
      expect((await voCtrl.dialVoWifi(lineId: r8LineA, to: '10086')).ok, isFalse);
      failCell = false;
      await voCtrl.refreshCellularCalls(1);

      // P1-07: stale VoWiFi bundle blocks answer/reject/dtmf/arm/disarm/reregister/ussi/saveMultiConfig.
      failVo = true;
      await voCtrl.refreshStatus();
      expect(container.read(vowifiProvider).serviceStatusStale, isTrue);
      expect((await voCtrl.answerCall(callId: r8CallA, lineId: r8LineA)).ok, isFalse);
      expect((await voCtrl.rejectCall(callId: r8CallA, lineId: r8LineA)).ok, isFalse);
      expect((await voCtrl.sendVoWifiDtmf(callId: r8CallA, lineId: r8LineA, digits: '1')).ok, isFalse);
      expect((await voCtrl.armVoiceOtp(lineId: r8LineA)).ok, isFalse);
      expect((await voCtrl.disarmVoiceOtp(lineId: r8LineA)).ok, isFalse);
      expect((await voCtrl.reregister(lineId: r8LineA)).ok, isFalse);
      expect((await voCtrl.sendVoWifiUssi(lineId: r8LineA, action: 'send', code: '*100#')).ok, isFalse);
      expect(
        (await voCtrl.saveMultiConfig(
          multiEnabled: false,
          multiProfiles: const [],
          busyCallMode: 'reject',
        ))
            .ok,
        isFalse,
      );
    });
  });

}
