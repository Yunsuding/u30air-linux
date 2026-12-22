import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/vowifi_models.dart';
import '../../core/state/connection_controller.dart';
import 'sms_controller.dart';
import 'vowifi_audio_session.dart';

part 'vowifi_state.dart';
part 'vowifi_polling.dart';
part 'vowifi_write_helpers.dart';
part 'vowifi_vo_calls.dart';
part 'vowifi_cellular_calls.dart';
part 'vowifi_service_control.dart';

final NotifierProvider<VoWifiController, VoWifiState> vowifiProvider =
    NotifierProvider<VoWifiController, VoWifiState>(VoWifiController.new);

/// One-shot navigation target when jumping from the cross-tab incoming banner.
final StateProvider<({String callId, String lineId})?>
    focusedVoWifiCallProvider =
    StateProvider<({String callId, String lineId})?>((ref) => null);

const int _commTabIndex = 2;
const List<int> _allCellularSlots = [1, 2];
const Duration _cellularFreshTtl = Duration(seconds: 15);
const Duration _fastPollDuration = Duration(seconds: 2);
const Duration _idlePollDuration = Duration(seconds: 6);
const Duration _pendingDialTimeout = Duration(seconds: 35);
const Duration _pendingCellularDialTimeout = Duration(seconds: 25);

abstract class _VoWifiControllerBase extends Notifier<VoWifiState> {
  Timer? _pollTimer;
  Timer? _pendingDialTimer;
  Timer? _pendingCellularDialTimer;
  Duration? _pollInterval;
  int _sessionGen = 0;
  int _lifecycleGen = 0;
  int _loadSeq = 0;
  int? _activeRefreshSeq;
  final Map<int, int> _cellularLoadSeqBySlot = {};
  final Map<int, int> _cellularInFlightCountBySlot = {};
  final Map<int, DateTime> _cellularFetchedAtBySlot = {};
  int _actionSeq = 0;
  int _serviceStopOpGen = 0;
  bool _serviceOpInFlight = false;
  final Set<String> _hangingUpCallIds = {};
  bool _serviceStopping = false;
  bool _clearStopLockOnRunning = false;
  bool _disposed = false;

  bool _isSessionValid(int gen) => !_disposed && gen == _sessionGen;

  bool _isCellularSlotFresh(int slot, {DateTime? now}) {
    if (state.isCellularSlotStale(slot)) return false;
    if (!state.cellularCallsBySlot.containsKey(slot)) return false;
    final fetchedAt = _cellularFetchedAtBySlot[slot];
    if (fetchedAt == null) return false;
    final age = (now ?? DateTime.now()).difference(fetchedAt);
    return !age.isNegative && age <= _cellularFreshTtl;
  }

  bool _hasFreshCellularCall() {
    for (final entry in state.cellularCallsBySlot.entries) {
      if (entry.value.calls.isNotEmpty && _isCellularSlotFresh(entry.key)) {
        return true;
      }
    }
    return false;
  }

  @visibleForTesting
  void debugSetCellularFetchedAt(int slot, DateTime ts) {
    _cellularFetchedAtBySlot[slot] = ts;
  }

  void _armPendingDialTimer();
  void _armPendingCellularDialTimer();
  void _syncPolling();
  PendingDialTarget? _reconcilePendingDial(VoWifiStatusBundle parsed);
  void _pruneHangingUp(VoWifiStatusBundle parsed);
  void _syncAudioWithBundle(VoWifiStatusBundle bundle);
  Future<bool> refreshStatus();
  Future<void> refreshCellularCalls(int slot, {bool fromTimer = false});
  bool _hasCompleteStatusPayload(Map<String, dynamic> data);
  VoWifiLineStatus? _resolveLineTarget(
    VoWifiStatusBundle? b, {
    required String wantLineId,
    bool requireServiceActive = false,
    bool requireRegistered = false,
    bool forbidMultiBlocked = false,
    bool forbidAnyCall = false,
    String? wantIccid,
    int? wantSlot,
    String? wantMsisdn,
    String? wantCarrier,
    bool strictFreeze = false,
  });
  bool _matchesPendingCellularDial(
    PendingCellularDialTarget pending,
    CellularCallsSnapshot parsed,
  );
  Future<({bool ok, String message})> _runVoWriteWithBundle({
    required String rpcMethod,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    String? expectedDeviceId,
    int? expectedEpoch,
    String? Function()? guard,
  });
  Future<
      ({
        bool ok,
        bool preDispatchRejected,
        bool definiteFailure,
        bool hasFreshStatus,
        bool? freshServiceActive,
        String message,
      })> _runVoWriteWithBundleLocked({
    required String rpcMethod,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    required String? expectedDeviceId,
    required int expectedEpoch,
    required int sGen,
    required int opSeq,
    int? expectedLifeGen,
    bool isServiceControl = false,
    String? Function()? guard,
  });
  Future<({bool ok, String message})> _runSimpleWrite({
    required String rpcMethod,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    bool captureUssdResult = false,
    String? expectedDeviceId,
    int? expectedEpoch,
    void Function()? onSuccess,
    void Function(bool lifecycleChanged)? onAcceptedOrUncertain,
    String? Function()? guard,
  });
}

class VoWifiController extends _VoWifiControllerBase
    with
        _VoWifiPollingMixin,
        _VoWifiWriteHelpersMixin,
        _VoWifiVoCallsMixin,
        _VoWifiCellularCallsMixin,
        _VoWifiServiceControlMixin {
  @override
  VoWifiState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _lifecycleGen++;
      _activeRefreshSeq = null;
      _hangingUpCallIds.clear();
      _serviceStopping = false;
      _clearStopLockOnRunning = false;
      _serviceOpInFlight = false;
      _serviceStopOpGen++;
      _cellularInFlightCountBySlot.clear();
      _cellularFetchedAtBySlot.clear();
      _cancelPendingTimers();
      _stopPolling();
    });

    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changed = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changed) {
        _resetForSession(next);
      }
      _syncPolling();
    });
    ref.listen<int>(activeTabIndexProvider, (_, __) => _syncPolling());
    ref.listen<int>(commSubTabProvider, (_, __) => _syncPolling());
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed) {
        _stopPolling();
        // Bump lifecycleGen so even delayed writes returning after resume cannot overwrite fresh state.
        _lifecycleGen++;
        _loadSeq++;
        _activeRefreshSeq = null;
        _cellularLoadSeqBySlot[1] = (_cellularLoadSeqBySlot[1] ?? 0) + 1;
        _cellularLoadSeqBySlot[2] = (_cellularLoadSeqBySlot[2] ?? 0) + 1;
        _cellularFetchedAtBySlot.clear();
        final staleSlots = <int>{
          ...state.staleCellularSlots,
          ...state.cellularCallsBySlot.keys,
          if (state.pendingCellularDial != null) state.pendingCellularDial!.slot,
        };
        state = state.copyWith(
          loading: false,
          sim2StandbyStale: true,
          serviceStatusStale: state.bundle != null ? true : state.serviceStatusStale,
          staleCellularSlots: Set<int>.unmodifiable(staleSlots),
        );
      } else if (prev == false && resumed) {
        _syncPolling(triggerImmediate: true, forceImmediate: true);
        final slotsToRefresh = <int>{
          ...state.cellularCallsBySlot.keys,
          ...state.staleCellularSlots,
          if (state.pendingCellularDial != null) state.pendingCellularDial!.slot,
        };
        for (final s in slotsToRefresh) {
          if (s == 1 || s == 2) {
            unawaited(refreshCellularCalls(s));
          }
        }
      } else {
        _syncPolling();
      }
    });

    final conn = ref.read(connectionProvider);
    if (conn.isAuthenticated) {
      final sGen = _sessionGen;
      Future.microtask(() {
        if (!_isSessionValid(sGen)) return;
        _syncPolling(triggerImmediate: true);
      });
    }
    return const VoWifiState();
  }

  void clearBanner() {
    state = state.copyWith(clearLastMessage: true, clearRefreshError: true);
  }
}
