part of 'vowifi_controller.dart';

class VoWifiState {
  const VoWifiState({
    this.loading = false,
    this.actionBusy = false,
    this.pendingDial,
    this.pendingCellularDial,
    this.sim2StandbyStale = false,
    this.serviceStatusStale = false,
    this.cellularCallsBySlot = const {},
    this.staleCellularSlots = const {},
    this.activeCellularSlot,
    this.bundle,
    this.lastUssdResult,
    this.error,
    this.refreshError,
    this.lastMessage,
  });

  final bool loading;
  final bool actionBusy;
  final PendingDialTarget? pendingDial;
  final PendingCellularDialTarget? pendingCellularDial;
  final bool sim2StandbyStale;
  final bool serviceStatusStale;
  final Map<int, CellularCallsSnapshot> cellularCallsBySlot;
  final Set<int> staleCellularSlots;
  final int? activeCellularSlot;
  final VoWifiStatusBundle? bundle;
  final String? lastUssdResult;
  final String? error;
  final String? refreshError;
  final String? lastMessage;

  bool get pendingDialCheck => pendingDial != null;
  bool get isSim2CellularAllowed =>
      !sim2StandbyStale && bundle?.sim2StandbyActive == false;

  bool isCellularSlotStale(int slot) => staleCellularSlots.contains(slot);

  bool get hasAnyCellularCall =>
      cellularCallsBySlot.values.any((s) => s.calls.isNotEmpty);

  CellularCallsSnapshot? get cellularCalls {
    final active = activeCellularSlot;
    if (active != null) {
      final snap = cellularCallsBySlot[active];
      if (snap != null && snap.calls.isNotEmpty) return snap;
    }
    for (final s in cellularCallsBySlot.values) {
      if (s.calls.isNotEmpty) return s;
    }
    if (active != null && cellularCallsBySlot.containsKey(active)) {
      return cellularCallsBySlot[active];
    }
    return cellularCallsBySlot.isNotEmpty
        ? cellularCallsBySlot.values.first
        : null;
  }

  bool get cellularCallsStale {
    final slot = activeCellularSlot ?? cellularCalls?.slot;
    if (slot != null) return staleCellularSlots.contains(slot);
    return staleCellularSlots.isNotEmpty;
  }

  VoWifiState copyWith({
    bool? loading,
    bool? actionBusy,
    PendingDialTarget? pendingDial,
    bool clearPendingDial = false,
    PendingCellularDialTarget? pendingCellularDial,
    bool clearPendingCellularDial = false,
    bool? sim2StandbyStale,
    bool? serviceStatusStale,
    Map<int, CellularCallsSnapshot>? cellularCallsBySlot,
    Set<int>? staleCellularSlots,
    int? activeCellularSlot,
    bool clearCellularCalls = false,
    VoWifiStatusBundle? bundle,
    bool clearBundle = false,
    String? lastUssdResult,
    bool clearLastUssdResult = false,
    String? error,
    bool clearError = false,
    String? refreshError,
    bool clearRefreshError = false,
    String? lastMessage,
    bool clearLastMessage = false,
  }) {
    return VoWifiState(
      loading: loading ?? this.loading,
      actionBusy: actionBusy ?? this.actionBusy,
      pendingDial: clearPendingDial ? null : (pendingDial ?? this.pendingDial),
      pendingCellularDial: clearPendingCellularDial
          ? null
          : (pendingCellularDial ?? this.pendingCellularDial),
      sim2StandbyStale: sim2StandbyStale ?? this.sim2StandbyStale,
      serviceStatusStale: serviceStatusStale ?? this.serviceStatusStale,
      cellularCallsBySlot: clearCellularCalls
          ? const {}
          : (cellularCallsBySlot ?? this.cellularCallsBySlot),
      staleCellularSlots: clearCellularCalls
          ? const {}
          : (staleCellularSlots ?? this.staleCellularSlots),
      activeCellularSlot: clearCellularCalls
          ? null
          : (activeCellularSlot ?? this.activeCellularSlot),
      bundle: clearBundle ? null : (bundle ?? this.bundle),
      lastUssdResult:
          clearLastUssdResult ? null : (lastUssdResult ?? this.lastUssdResult),
      error: clearError ? null : (error ?? this.error),
      refreshError:
          clearRefreshError ? null : (refreshError ?? this.refreshError),
      lastMessage: clearLastMessage ? null : (lastMessage ?? this.lastMessage),
    );
  }
}
