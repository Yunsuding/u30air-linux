const List<({String value, String label})> kNrBandOptions = [
  (value: '41', label: 'N41 (2.6G)'),
  (value: '78', label: 'N78 (3.5G)'),
  (value: '28', label: 'N28 (700M)'),
  (value: '1', label: 'N1 (2.1G)'),
];

const List<({String value, String label})> kLteBandOptions = [
  (value: '1', label: 'B1'),
  (value: '3', label: 'B3'),
  (value: '5', label: 'B5'),
  (value: '8', label: 'B8'),
  (value: '34', label: 'B34'),
  (value: '39', label: 'B39'),
  (value: '40', label: 'B40'),
  (value: '41', label: 'B41'),
];

const List<({String value, String label})> kNetModeOptions = [
  (value: 'auto', label: '5G/4G 自动'),
  (value: 'sa', label: '仅 5G SA'),
  (value: 'nsa', label: '5G NSA'),
  (value: '4g', label: '仅 4G LTE'),
];

const List<String> kApnPdpOptions = ['IPV4V6', 'IP', 'IPV6'];
const List<String> kApnAuthOptions = ['none', 'pap', 'chap', 'both'];

class ApnSlotConfig {
  const ApnSlotConfig({
    this.slot = 1,
    this.loaded = false,
    this.apn = '',
    this.pdp,
    this.auth,
    this.user = '',
    this.passwordSet = false,
    this.roaming,
  });

  final int slot;
  final bool loaded;
  final String apn;
  final String? pdp;
  final String? auth;
  final String user;
  final bool passwordSet;
  final bool? roaming;

  bool get isComplete => loaded && pdp != null && auth != null && roaming != null;

  ApnSlotConfig copyWith({
    int? slot,
    bool? loaded,
    String? apn,
    String? pdp,
    String? auth,
    String? user,
    bool? passwordSet,
    bool? roaming,
  }) {
    return ApnSlotConfig(
      slot: slot ?? this.slot,
      loaded: loaded ?? this.loaded,
      apn: apn ?? this.apn,
      pdp: pdp ?? this.pdp,
      auth: auth ?? this.auth,
      user: user ?? this.user,
      passwordSet: passwordSet ?? this.passwordSet,
      roaming: roaming ?? this.roaming,
    );
  }
}

class BandLockState {
  const BandLockState({
    this.known = false,
    this.modeKnown = false,
    this.nrLocked = '',
    this.lteLocked = '',
    this.mode = 'auto',
  });

  final bool known;
  final bool modeKnown;
  final String nrLocked;
  final String lteLocked;
  final String mode;

  String get nrSummary => nrLocked.isEmpty
      ? 'NR 全频段自动'
      : '已锁 NR: n${nrLocked.replaceAll(',', '/n')}';

  String get lteSummary => lteLocked.isEmpty
      ? 'LTE 全频段自动'
      : '已锁 LTE: B${lteLocked.replaceAll(',', '/B')}';
}

/// Recorded when `lock.set(nr)` succeeded but `lock.set(lte)` failed or was unknown.
/// NEVER auto-rolls back; surfaces an explicit user-triggered restore button only
/// when LTE failure is definitive (never when LTE outcome is unknown).
class BandLockHalfApplied {
  const BandLockHalfApplied({
    required this.prevNr,
    required this.prevLte,
    required this.appliedNr,
    required this.error,
    required this.lteOutcomeUnknown,
  });

  final String prevNr;
  final String prevLte;
  final String appliedNr;
  final String error;
  final bool lteOutcomeUnknown;
}

class CellularPageState {
  const CellularPageState({
    this.loading = false,
    this.busy = false,
    this.dataUp,
    this.iface = '',
    this.ipv4 = '',
    this.publicIpv4 = '',
    this.ipv6 = '',
    this.selectedApnSlot = 1,
    this.apn = const ApnSlotConfig(),
    this.apnVersion = 0,
    this.bandLock = const BandLockState(),
    this.bandLockVersion = 0,
    this.bandLockHalfApplied,
    this.voStatusKnown = false,
    this.voBusy = false,
    this.jobStatusKnown = false,
    this.euJobRunning = false,
    this.error,
    this.notice,
  });

  final bool loading;
  final bool busy;
  final bool? dataUp;
  final String iface;
  final String ipv4;
  final String publicIpv4;
  final String ipv6;
  final int selectedApnSlot;
  final ApnSlotConfig apn;
  final int apnVersion;
  final BandLockState bandLock;
  final int bandLockVersion;
  final BandLockHalfApplied? bandLockHalfApplied;
  final bool voStatusKnown;
  final bool voBusy;
  final bool jobStatusKnown;
  final bool euJobRunning;
  final String? error;
  final String? notice;

  CellularPageState copyWith({
    bool? loading,
    bool? busy,
    bool? dataUp,
    bool clearDataUp = false,
    String? iface,
    String? ipv4,
    String? publicIpv4,
    String? ipv6,
    int? selectedApnSlot,
    ApnSlotConfig? apn,
    int? apnVersion,
    BandLockState? bandLock,
    int? bandLockVersion,
    BandLockHalfApplied? bandLockHalfApplied,
    bool clearHalfApplied = false,
    bool? voStatusKnown,
    bool? voBusy,
    bool? jobStatusKnown,
    bool? euJobRunning,
    String? error,
    bool clearError = false,
    String? notice,
    bool clearNotice = false,
  }) {
    return CellularPageState(
      loading: loading ?? this.loading,
      busy: busy ?? this.busy,
      dataUp: clearDataUp ? null : (dataUp ?? this.dataUp),
      iface: iface ?? this.iface,
      ipv4: ipv4 ?? this.ipv4,
      publicIpv4: publicIpv4 ?? this.publicIpv4,
      ipv6: ipv6 ?? this.ipv6,
      selectedApnSlot: selectedApnSlot ?? this.selectedApnSlot,
      apn: apn ?? this.apn,
      apnVersion: apnVersion ?? this.apnVersion,
      bandLock: bandLock ?? this.bandLock,
      bandLockVersion: bandLockVersion ?? this.bandLockVersion,
      bandLockHalfApplied: clearHalfApplied
          ? null
          : (bandLockHalfApplied ?? this.bandLockHalfApplied),
      voStatusKnown: voStatusKnown ?? this.voStatusKnown,
      voBusy: voBusy ?? this.voBusy,
      jobStatusKnown: jobStatusKnown ?? this.jobStatusKnown,
      euJobRunning: euJobRunning ?? this.euJobRunning,
      error: clearError ? null : (error ?? this.error),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}

bool _isOptionalBool(dynamic v) => v == null || v is bool;

bool _isOptionalFiniteNum(dynamic v) => v == null || (v is num && v.isFinite);

bool _isValidVoCallMap(dynamic raw) {
  if (raw == null) return true;
  if (raw is! Map) return false;
  if (raw.isEmpty) return true;
  final cid = raw['call_id'];
  final cst = raw['state'];
  return cid is String &&
      cid.trim().isNotEmpty &&
      cst is String &&
      cst.trim().isNotEmpty;
}

/// Fail-closed parser aligned with `u30air-webui/vowifi.go:35-84` and
/// `optional/mu300-ims-go/store.go:66-98`. Allows omitted/`[]` `lines`,
/// but rejects unrecognized empty `{}` line entries or malformed status flags.
({bool known, bool busy}) parseVoWifiMutualExclusion(
  Map<String, dynamic> data,
) {
  if (data['service_active'] is! bool) return (known: false, busy: false);
  final rawSt = data['status'];
  if (rawSt is! Map || rawSt.isEmpty) return (known: false, busy: false);
  final rawState = rawSt['state'];
  if (rawState is! String || rawState.trim().isEmpty) {
    return (known: false, busy: false);
  }
  if (!_isOptionalBool(rawSt['multi_blocked']) ||
      !_isOptionalBool(rawSt['pending']) ||
      !_isOptionalBool(rawSt['vo_pending']) ||
      !_isOptionalBool(rawSt['voice_call_active']) ||
      !_isOptionalBool(rawSt['voice_otp_armed']) ||
      !_isOptionalFiniteNum(rawSt['voice_otp_until']) ||
      !_isValidVoCallMap(rawSt['active_call'])) {
    return (known: false, busy: false);
  }
  final topActiveCall = rawSt['active_call'];
  final topOtpUntil = rawSt['voice_otp_until'];
  var busy = rawSt['multi_blocked'] == true ||
      rawSt['pending'] == true ||
      rawSt['vo_pending'] == true ||
      rawSt['voice_call_active'] == true ||
      rawSt['voice_otp_armed'] == true ||
      (topOtpUntil is num && topOtpUntil > 0) ||
      (topActiveCall is Map && topActiveCall.isNotEmpty);

  if (rawSt.containsKey('lines') && rawSt['lines'] != null) {
    final rawLines = rawSt['lines'];
    if (rawLines is! List) return (known: false, busy: false);
    for (final l in rawLines) {
      if (l is! Map || l.isEmpty) return (known: false, busy: false);
      final hasState =
          l['state'] is String && (l['state'] as String).trim().isNotEmpty;
      final hasRegistered = l['registered'] is bool;
      if (!hasState && !hasRegistered) return (known: false, busy: false);
      if (!_isValidVoCallMap(l['active_call']) ||
          !_isOptionalBool(l['voice_call_active']) ||
          !_isOptionalBool(l['voice_otp_armed']) ||
          !_isOptionalFiniteNum(l['voice_otp_until'])) {
        return (known: false, busy: false);
      }
      final ac = l['active_call'];
      final otpUntil = l['voice_otp_until'];
      if ((ac is Map && ac.isNotEmpty) ||
          l['voice_call_active'] == true ||
          l['voice_otp_armed'] == true ||
          (otpUntil is num && otpUntil > 0)) {
        busy = true;
      }
    }
  }
  return (known: true, busy: busy);
}

const Set<String> _validSysJobStates = {
  'none',
  'idle',
  'done',
  'running',
  'interrupted',
};

/// Fail-closed parser combining `euicc.download_status`, `euicc.op_status`,
/// and `job.status` (`job.state` per `mu300-api:1918-1977`).
({bool known, bool busy}) parseBackgroundJobsMutualExclusion({
  required bool dlOk,
  required Map<String, dynamic> dlData,
  required bool opOk,
  required Map<String, dynamic> opData,
  required bool sysJobOk,
  required Map<String, dynamic> sysJobData,
}) {
  final dl = dlOk && dlData['download'] is Map ? dlData['download'] as Map : null;
  final dlValid = dl != null &&
      dl['running'] is bool &&
      _isOptionalBool(dl['needs_confirmation']);
  final dlBusy =
      dlValid && (dl['running'] == true || dl['needs_confirmation'] == true);

  final op = opOk && opData['op'] is Map ? opData['op'] as Map : null;
  final opValid = op != null && op['running'] is bool;
  final opBusy = opValid && op['running'] == true;

  final job =
      sysJobOk && sysJobData['job'] is Map ? sysJobData['job'] as Map : null;
  final rawState = job?['state'];
  final normState = rawState is String ? rawState.trim().toLowerCase() : '';
  final runningKeyOk =
      job != null && (!job.containsKey('running') || job['running'] is bool);
  final sysValid =
      job != null && _validSysJobStates.contains(normState) && runningKeyOk;
  final sysBusy = sysValid && (normState == 'running' || job['running'] == true);

  return (
    known: dlValid && opValid && sysValid,
    busy: dlBusy || opBusy || sysBusy,
  );
}
