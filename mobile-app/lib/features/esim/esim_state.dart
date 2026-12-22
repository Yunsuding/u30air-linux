part of 'esim_controller.dart';

enum DownloadSubmitOutcome { rejected, accepted, uncertain }

class EsimState {
  const EsimState({
    this.selectedSlot = 2,
    this.loading = false,
    this.showingCachedSnapshot = false,
    this.busy = false,
    this.scanning = false,
    this.parsing = false,
    this.verifyingJob = false,
    this.corruptedDownloadLocked = false,
    this.overview,
    this.parsedLpa,
    this.downloadJob,
    this.opJob,
    this.verifiedAckOpId,
    this.verifiedAckSlot,
    this.verifiedAckDeviceId,
    this.verifiedAckEpoch,
    this.verifiedAckEid,
    this.verifiedSlotOverview,
    this.lastCompletedOpId,
    this.lastScannedCode = '',
    this.error,
    this.refreshError,
    this.lastMessage,
  });

  final int selectedSlot;
  final bool loading;
  final bool showingCachedSnapshot;
  final bool busy;
  final bool scanning;
  final bool parsing;
  final bool verifyingJob;
  final bool corruptedDownloadLocked;
  final EuiccOverviewData? overview;
  final LpaParseResult? parsedLpa;
  final EuiccDownloadJob? downloadJob;
  final EuiccOpJob? opJob;
  final String? verifiedAckOpId;
  final int? verifiedAckSlot;
  final String? verifiedAckDeviceId;
  final int? verifiedAckEpoch;
  final String? verifiedAckEid;
  final EuiccOverviewData? verifiedSlotOverview;
  final String? lastCompletedOpId;
  final String lastScannedCode;
  final String? error;
  final String? refreshError;
  final String? lastMessage;

  bool get isDownloadLocked =>
      corruptedDownloadLocked ||
      (downloadJob != null &&
          (downloadJob!.running || downloadJob!.needsConfirmation));

  /// Requires an in-session forced verification proof bound strictly to the current
  /// `(deviceId, epoch, operationId, slot, eid)` with `profilesOk == true` and `compared == true`.
  bool canAcknowledgeJob({required String? deviceId, required int epoch}) {
    final job = downloadJob;
    final ov = verifiedSlotOverview;
    final eid = verifiedAckEid;
    return job != null &&
        job.hasValidIdentity &&
        job.hasRunningField &&
        !job.running &&
        job.needsConfirmation &&
        job.compared &&
        !verifyingJob &&
        !busy &&
        deviceId != null &&
        deviceId.isNotEmpty &&
        verifiedAckOpId == job.operationId &&
        verifiedAckSlot == job.slot &&
        verifiedAckDeviceId == deviceId &&
        verifiedAckEpoch == epoch &&
        eid != null &&
        isValidEuiccEid(eid) &&
        ov != null &&
        ov.slot == job.slot &&
        ov.isEuicc &&
        !ov.stale &&
        !ov.refreshing &&
        ov.profilesOk &&
        ov.chip?.eid == eid;
  }

  EsimState copyWith({
    int? selectedSlot,
    bool? loading,
    bool? showingCachedSnapshot,
    bool? busy,
    bool? scanning,
    bool? parsing,
    bool? verifyingJob,
    bool? corruptedDownloadLocked,
    EuiccOverviewData? overview,
    bool clearOverview = false,
    LpaParseResult? parsedLpa,
    bool clearParsedLpa = false,
    EuiccDownloadJob? downloadJob,
    bool clearDownloadJob = false,
    EuiccOpJob? opJob,
    bool clearOpJob = false,
    String? verifiedAckOpId,
    int? verifiedAckSlot,
    String? verifiedAckDeviceId,
    int? verifiedAckEpoch,
    String? verifiedAckEid,
    EuiccOverviewData? verifiedSlotOverview,
    bool clearVerifiedAck = false,
    String? lastCompletedOpId,
    bool clearLastCompletedOpId = false,
    String? lastScannedCode,
    String? error,
    bool clearError = false,
    String? refreshError,
    bool clearRefreshError = false,
    String? lastMessage,
    bool clearLastMessage = false,
  }) {
    return EsimState(
      selectedSlot: selectedSlot ?? this.selectedSlot,
      loading: loading ?? this.loading,
      showingCachedSnapshot:
          showingCachedSnapshot ?? this.showingCachedSnapshot,
      busy: busy ?? this.busy,
      scanning: scanning ?? this.scanning,
      parsing: parsing ?? this.parsing,
      verifyingJob: verifyingJob ?? this.verifyingJob,
      corruptedDownloadLocked:
          corruptedDownloadLocked ?? this.corruptedDownloadLocked,
      overview: clearOverview ? null : (overview ?? this.overview),
      parsedLpa: clearParsedLpa ? null : (parsedLpa ?? this.parsedLpa),
      downloadJob: clearDownloadJob ? null : (downloadJob ?? this.downloadJob),
      opJob: clearOpJob ? null : (opJob ?? this.opJob),
      verifiedAckOpId:
          clearVerifiedAck ? null : (verifiedAckOpId ?? this.verifiedAckOpId),
      verifiedAckSlot:
          clearVerifiedAck ? null : (verifiedAckSlot ?? this.verifiedAckSlot),
      verifiedAckDeviceId: clearVerifiedAck
          ? null
          : (verifiedAckDeviceId ?? this.verifiedAckDeviceId),
      verifiedAckEpoch:
          clearVerifiedAck ? null : (verifiedAckEpoch ?? this.verifiedAckEpoch),
      verifiedAckEid:
          clearVerifiedAck ? null : (verifiedAckEid ?? this.verifiedAckEid),
      verifiedSlotOverview: clearVerifiedAck
          ? null
          : (verifiedSlotOverview ?? this.verifiedSlotOverview),
      lastCompletedOpId: clearLastCompletedOpId
          ? null
          : (lastCompletedOpId ?? this.lastCompletedOpId),
      lastScannedCode: lastScannedCode ?? this.lastScannedCode,
      error: clearError ? null : (error ?? this.error),
      refreshError:
          clearRefreshError ? null : (refreshError ?? this.refreshError),
      lastMessage: clearLastMessage ? null : (lastMessage ?? this.lastMessage),
    );
  }
}
