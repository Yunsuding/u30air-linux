import 'dart:math';

int _eInt(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) {
    final parsed = int.tryParse(v.trim());
    if (parsed != null) return parsed;
    final dbl = double.tryParse(v.trim());
    if (dbl != null && dbl.isFinite) return dbl.toInt();
  }
  return fallback;
}

int? _eNullableInt(dynamic v) {
  if (v is int) return v;
  if (v is double) {
    return (v.isFinite && v == v.truncateToDouble()) ? v.toInt() : null;
  }
  if (v is String) {
    final s = v.trim();
    if (!RegExp(r'^[0-9]+$').hasMatch(s)) return null;
    return int.tryParse(s);
  }
  return null;
}

double _eDouble(dynamic v, [double fallback = 0]) {
  if (v is double) return v.isFinite ? v : fallback;
  if (v is num) return v.toDouble();
  if (v is String) {
    final parsed = double.tryParse(v.trim());
    if (parsed != null && parsed.isFinite) return parsed;
  }
  return fallback;
}

bool? _eBoolOrNull(dynamic v) {
  if (v is bool) return v;
  if (v is int) {
    if (v == 1) return true;
    if (v == 0) return false;
    return null;
  }
  if (v is double && v.isFinite) {
    if (v == 1.0) return true;
    if (v == 0.0) return false;
    return null;
  }
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1') return true;
    if (s == 'false' || s == '0') return false;
  }
  return null;
}

bool _eBool(dynamic v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no' || s.isEmpty) return false;
  }
  return fallback;
}

String _eStr(dynamic v) => v == null ? '' : v.toString();

Map<String, dynamic> _eMap(dynamic v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return Map<String, dynamic>.from(v);
  return const {};
}

List<Map<String, dynamic>> _eMapList(dynamic v) {
  if (v is! List) return const [];
  final out = <Map<String, dynamic>>[];
  for (final item in v) {
    if (item is Map<String, dynamic>) {
      out.add(item);
    } else if (item is Map) {
      out.add(Map<String, dynamic>.from(item));
    }
  }
  return out;
}

List<String> _eStringList(dynamic v) {
  if (v is! List) return const [];
  return v.map((e) => e?.toString() ?? '').where((s) => s.isNotEmpty).toList();
}

int? _eExactInt(dynamic v) {
  if (v is int) return v;
  if (v is double) {
    return (v.isFinite && v == v.truncateToDouble()) ? v.toInt() : null;
  }
  if (v is String) {
    final s = v.trim();
    if (!RegExp(r'^[0-9]+$').hasMatch(s)) return null;
    return int.tryParse(s);
  }
  return null;
}

final RegExp _euAddressRe = RegExp(r'^[A-Za-z0-9._-]+(:[0-9]{1,5})?$');
final RegExp _euSchemeRe = RegExp(r'^https?://', caseSensitive: false);
final RegExp _euEidRe = RegExp(r'^[0-9]{32}$');
final RegExp _euOpId32HexRe = RegExp(r'^[0-9a-f]{32}$');

/// Generates lowercase hexadecimal ID matching `euOperationID` (32) or `euOpIDRE` (8..32).
String generateHexId(int length) {
  final rng = Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < length; i++) {
    buf.write(rng.nextInt(16).toRadixString(16));
  }
  return buf.toString();
}

bool isValidEuiccEid(String raw) => _euEidRe.hasMatch(raw.trim());

String maskEuiccEid(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return '';
  if (s.length <= 10) return '***';
  return '${s.substring(0, 6)}...${s.substring(s.length - 4)}';
}

/// Download and reset strictly require confirmed opposite data slot (`euDownloadReady` / `euBlocked`).
bool canDownloadOrResetOnSlot({
  required int slot,
  required int activeDataSlot,
}) {
  if (slot != 1 && slot != 2) return false;
  return activeDataSlot == 3 - slot;
}

/// Mirrors `euBlocked` in u30air-webui/euicc_api.go:608-628.
/// On the active data slot, ONLY delete of an explicitly disabled, verified-list profile
/// whose ICCID differs from `enabledIccid` is allowed.
bool canMutateProfileOnSlot({
  required int slot,
  required int activeDataSlot,
  required String verb,
  required bool profileEnabled,
  bool? enabledExplicit,
  bool profilesOk = true,
  String enabledIccid = '',
  String profileIccid = '',
}) {
  if ((slot != 1 && slot != 2) || (activeDataSlot != 1 && activeDataSlot != 2)) {
    return false;
  }
  if (slot != activeDataSlot) return true;
  if (verb == 'delete' &&
      profilesOk &&
      enabledExplicit == false &&
      !profileEnabled &&
      profileIccid.isNotEmpty &&
      (enabledIccid.isEmpty || profileIccid != enabledIccid)) {
    return true;
  }
  return false;
}

class LpaParseResult {
  const LpaParseResult({
    required this.smdp,
    required this.matchingId,
    required this.oid,
    required this.confirmationRequired,
    required this.confirmationCode,
    required this.lpaString,
  });

  final String smdp;
  final String matchingId;
  final String oid;
  final bool confirmationRequired;
  final String confirmationCode;
  final String lpaString;

  factory LpaParseResult.fromJson(Map<String, dynamic> json) {
    return LpaParseResult(
      smdp: _eStr(json['smdp']),
      matchingId: _eStr(json['matching_id']),
      oid: _eStr(json['oid']),
      confirmationRequired: _eBool(json['confirmation_required']),
      confirmationCode: _eStr(json['confirmation_code']),
      lpaString: _eStr(json['lpa_str']),
    );
  }
}

/// Offline LPA parser matching `euParse` in u30air-webui/euicc.go:94-141.
LpaParseResult? parseLpaLocally(
  String raw, {
  String fallbackSmdp = '',
  String fallbackMatchingId = '',
  String confirmationCode = '',
}) {
  var ac = raw.trim();
  while (ac.isNotEmpty && (ac.startsWith("'") || ac.startsWith('"'))) {
    ac = ac.substring(1);
  }
  while (ac.isNotEmpty && (ac.endsWith("'") || ac.endsWith('"'))) {
    ac = ac.substring(0, ac.length - 1);
  }
  ac = ac.trim();

  var smdp = fallbackSmdp.trim();
  var mid = fallbackMatchingId.trim();
  final cc = confirmationCode.trim();
  var oid = '';
  var required = false;

  if (ac.isNotEmpty) {
    var body = ac;
    if (body.length >= 4 && body.substring(0, 4).toUpperCase() == 'LPA:') {
      body = body.substring(4);
    }
    if (body.startsWith(r'1$')) {
      final fields = body.split(r'$');
      if (fields.length >= 2 && fields[1].trim().isNotEmpty) {
        smdp = fields[1].trim();
      }
      if (fields.length >= 3) {
        mid = fields[2].trim();
      }
      if (fields.length >= 4) {
        oid = fields[3].trim();
      }
      if (fields.length >= 5) {
        required = fields[4].trim() == '1';
      }
    } else if (smdp.isEmpty &&
        ac.contains('.') &&
        !ac.contains(r'$') &&
        !ac.contains(' ')) {
      smdp = ac;
    } else if (smdp.isNotEmpty && mid.isEmpty) {
      mid = ac;
    }
  }

  smdp = smdp.replaceFirst(_euSchemeRe, '').trim();
  while (smdp.endsWith('/')) {
    smdp = smdp.substring(0, smdp.length - 1).trim();
  }
  if (!_euAddressRe.hasMatch(smdp)) {
    return null;
  }
  if (mid.contains('\r') ||
      mid.contains('\n') ||
      mid.contains('\x00') ||
      cc.contains('\r') ||
      cc.contains('\n') ||
      cc.contains('\x00') ||
      oid.contains('\r') ||
      oid.contains('\n') ||
      oid.contains('\x00')) {
    return null;
  }

  final buf = StringBuffer('LPA:1\$$smdp\$$mid');
  if (oid.isNotEmpty || required) {
    buf.write('\$$oid');
  }
  if (required) {
    buf.write('\$1');
  }
  return LpaParseResult(
    smdp: smdp,
    matchingId: mid,
    oid: oid,
    confirmationRequired: required,
    confirmationCode: cc,
    lpaString: buf.toString(),
  );
}

class EuiccCapacity {
  const EuiccCapacity({
    required this.freeBytes,
    required this.freeKb,
    required this.totalKbEst,
    required this.usedKbEst,
    required this.usedPctEst,
    required this.tierLabel,
    required this.estProfilesRemaining,
  });

  final int freeBytes;
  final double freeKb;
  final double totalKbEst;
  final double usedKbEst;
  final double usedPctEst;
  final String tierLabel;
  final int estProfilesRemaining;

  factory EuiccCapacity.fromJson(Map<String, dynamic> json) {
    return EuiccCapacity(
      freeBytes: _eInt(json['free_bytes']),
      freeKb: _eDouble(json['free_kb']),
      totalKbEst: _eDouble(json['total_kb_est']),
      usedKbEst: _eDouble(json['used_kb_est']),
      usedPctEst: _eDouble(json['used_pct_est']),
      tierLabel: _eStr(json['tier_label']).isNotEmpty
          ? _eStr(json['tier_label'])
          : '未知容量',
      estProfilesRemaining: _eInt(json['est_profiles_remaining']),
    );
  }
}

class EuiccChipInfo {
  const EuiccChipInfo({
    required this.eid,
    required this.eidMasked,
    required this.defaultSmdp,
    required this.rootSmds,
    required this.svn,
    required this.firmwareVer,
    required this.sasAccreditation,
    required this.freeRamBytes,
    required this.installedCount,
    required this.ciCount,
    required this.capacity,
  });

  final String eid;
  final String eidMasked;
  final String defaultSmdp;
  final String rootSmds;
  final String svn;
  final String firmwareVer;
  final String sasAccreditation;
  final int freeRamBytes;
  final int? installedCount;
  final int ciCount;
  final EuiccCapacity capacity;

  factory EuiccChipInfo.fromJson(Map<String, dynamic> json) {
    return EuiccChipInfo(
      eid: _eStr(json['eid']),
      eidMasked: _eStr(json['eid_masked']),
      defaultSmdp: _eStr(json['default_smdp']),
      rootSmds: _eStr(json['root_smds']),
      svn: _eStr(json['svn']),
      firmwareVer: _eStr(json['firmware_ver']),
      sasAccreditation: _eStr(json['sas_accreditation']),
      freeRamBytes: _eInt(json['free_ram_bytes']),
      installedCount: json['installed_count'] == null
          ? null
          : _eInt(json['installed_count']),
      ciCount: _eInt(json['ci_count']),
      capacity: EuiccCapacity.fromJson(_eMap(json['capacity'])),
    );
  }
}

class EuiccProfileItem {
  const EuiccProfileItem({
    required this.iccid,
    required this.iccidMasked,
    required this.isdpAid,
    required this.state,
    required this.enabled,
    required this.enabledExplicit,
    required this.nickname,
    required this.chipNickname,
    required this.provider,
    required this.profileName,
    required this.profileClass,
    required this.phone,
    required this.lineId,
    required this.iccidAmbiguous,
    required this.regionCode,
    required this.regionName,
    required this.regionFlag,
  });

  final String iccid;
  final String iccidMasked;
  final String isdpAid;
  final String state;
  final bool enabled;
  final bool? enabledExplicit;
  final String nickname;
  final String chipNickname;
  final String provider;
  final String profileName;
  final String profileClass;
  final String phone;
  final String lineId;
  final bool iccidAmbiguous;
  final String regionCode;
  final String regionName;
  final String regionFlag;

  String get displayTitle {
    if (nickname.isNotEmpty) return nickname;
    if (profileName.isNotEmpty) return profileName;
    if (provider.isNotEmpty) return provider;
    return iccidMasked.isNotEmpty ? iccidMasked : iccid;
  }

  factory EuiccProfileItem.fromJson(Map<String, dynamic> json) {
    final region = _eMap(json['region']);
    final explicit =
        json['enabled'] is bool ? json['enabled'] as bool : null;
    return EuiccProfileItem(
      iccid: _eStr(json['iccid']).toUpperCase(),
      iccidMasked: _eStr(json['iccid_masked']),
      isdpAid: _eStr(json['isdp_aid']).toUpperCase(),
      state: _eStr(json['state']).toLowerCase(),
      enabled: explicit ?? false,
      enabledExplicit: explicit,
      nickname: _eStr(json['nickname']),
      chipNickname: _eStr(json['chip_nickname']),
      provider: _eStr(json['provider']),
      profileName: _eStr(json['profile_name']),
      profileClass: _eStr(json['profile_class']),
      phone: _eStr(json['phone']).isNotEmpty
          ? _eStr(json['phone'])
          : _eStr(json['msisdn']),
      lineId: _eStr(json['line_id']),
      iccidAmbiguous: _eBool(json['iccid_ambiguous']),
      regionCode: _eStr(region['code']),
      regionName: _eStr(region['name']),
      regionFlag: _eStr(region['flag']),
    );
  }
}

class EuiccNotificationItem {
  const EuiccNotificationItem({
    required this.seq,
    required this.operation,
    required this.address,
    required this.iccid,
    required this.iccidMasked,
    required this.cardLabel,
  });

  final int? seq;
  final String operation;
  final String address;
  final String iccid;
  final String iccidMasked;
  final String cardLabel;

  bool get hasValidSeq => seq != null && seq! >= 0;
  // Matches euNotify in euicc_write.go:148-150: seq 0 cannot be processed/removed individually,
  // and backend expects uint32 values (1..4294967295).
  bool get canOperateIndividually =>
      seq != null && seq! >= 1 && seq! <= 4294967295;

  factory EuiccNotificationItem.fromJson(Map<String, dynamic> json) {
    return EuiccNotificationItem(
      seq: _eNullableInt(json['seq']),
      operation: _eStr(json['operation']),
      address: _eStr(json['address']),
      iccid: _eStr(json['iccid']),
      iccidMasked: _eStr(json['iccid_masked']),
      cardLabel: _eStr(json['card_label']),
    );
  }
}

class EuiccDownloadProxyChoice {
  const EuiccDownloadProxyChoice({
    required this.id,
    required this.name,
    required this.isUkHint,
  });

  final String id;
  final String name;
  final bool isUkHint;

  factory EuiccDownloadProxyChoice.fromJson(Map<String, dynamic> json) {
    return EuiccDownloadProxyChoice(
      id: _eStr(json['id']),
      name: _eStr(json['name']),
      isUkHint: _eBool(json['uk']),
    );
  }
}

class EuiccDownloadJob {
  const EuiccDownloadJob({
    required this.running,
    required this.operationId,
    required this.slot,
    required this.smdp,
    required this.phase,
    required this.msg,
    required this.apduCount,
    required this.elapsedSec,
    required this.ok,
    required this.error,
    required this.newIccidMasked,
    required this.warning,
    required this.needsConfirmation,
    required this.compared,
    required this.recovered,
    required this.logs,
    this.hasRunningField = true,
    this.hasNeedsConfirmationField = true,
    this.hasExplicitOk = false,
    this.hasInvalidStateFields = false,
  });

  final bool running;
  final String operationId;
  final int slot;
  final String smdp;
  final String phase;
  final String msg;
  final int apduCount;
  final int elapsedSec;
  final bool? ok;
  final String error;
  final String newIccidMasked;
  final String warning;
  final bool needsConfirmation;
  final bool compared;
  final bool recovered;
  final List<String> logs;
  final bool hasRunningField;
  final bool hasNeedsConfirmationField;
  final bool hasExplicitOk;
  final bool hasInvalidStateFields;

  bool get hasValidIdentity =>
      _euOpId32HexRe.hasMatch(operationId) && (slot == 1 || slot == 2);

  bool get indicatesActiveOrPending => running || needsConfirmation;

  bool get isCheckedAckComplete =>
      !hasInvalidStateFields &&
      !running &&
      !needsConfirmation &&
      phase == 'checked';

  bool get isTerminalResult =>
      !hasInvalidStateFields &&
      (isCheckedAckComplete ||
          (!running && !needsConfirmation && (ok == true || ok == false)));

  /// Requires explicit protocol state fields so incomplete `{operation_id, slot}`
  /// payloads or malformed state fields can never silently release the download lock.
  bool get hasRecognizableState =>
      !hasInvalidStateFields &&
      (running ||
          needsConfirmation ||
          (hasRunningField &&
              !running &&
              (ok == true || ok == false || phase == 'checked')));

  EuiccDownloadJob copyWith({
    bool? running,
    String? phase,
    String? msg,
    String? error,
    bool? needsConfirmation,
    bool? compared,
  }) {
    return EuiccDownloadJob(
      running: running ?? this.running,
      operationId: operationId,
      slot: slot,
      smdp: smdp,
      phase: phase ?? this.phase,
      msg: msg ?? this.msg,
      apduCount: apduCount,
      elapsedSec: elapsedSec,
      ok: ok,
      error: error ?? this.error,
      newIccidMasked: newIccidMasked,
      warning: warning,
      needsConfirmation: needsConfirmation ?? this.needsConfirmation,
      compared: compared ?? this.compared,
      recovered: recovered,
      logs: logs,
      hasRunningField: running != null ? true : hasRunningField,
      hasNeedsConfirmationField: needsConfirmation != null
          ? true
          : hasNeedsConfirmationField,
      hasExplicitOk: hasExplicitOk,
      hasInvalidStateFields: hasInvalidStateFields,
    );
  }

  factory EuiccDownloadJob.fromJson(Map<String, dynamic> json) {
    final runningVal = _eBoolOrNull(json['running']);
    final needsConfVal = _eBoolOrNull(json['needs_confirmation']);
    final okVal = _eBoolOrNull(json['ok']);
    final hasInvalidRunning = json.containsKey('running') &&
        json['running'] != null &&
        runningVal == null;
    final hasInvalidNeedsConf = json.containsKey('needs_confirmation') &&
        json['needs_confirmation'] != null &&
        needsConfVal == null;
    final hasInvalidOk =
        json.containsKey('ok') && json['ok'] != null && okVal == null;
    return EuiccDownloadJob(
      running: runningVal ?? false,
      operationId: _eStr(json['operation_id']),
      slot: _eExactInt(json['slot']) ?? 0,
      smdp: _eStr(json['smdp']),
      phase: _eStr(json['phase']).isNotEmpty ? _eStr(json['phase']) : 'idle',
      msg: _eStr(json['msg']),
      apduCount: _eInt(json['apdu_count']),
      elapsedSec: _eInt(json['elapsed_s']),
      ok: okVal,
      error: _eStr(json['error']),
      newIccidMasked: _eStr(json['new_iccid_masked']),
      warning: _eStr(json['warning']),
      needsConfirmation: needsConfVal ?? false,
      compared: _eBool(json['compared']),
      recovered: _eBool(json['recovered']),
      logs: _eStringList(json['logs']),
      hasRunningField: runningVal != null,
      hasNeedsConfirmationField: needsConfVal != null,
      hasExplicitOk: okVal != null,
      hasInvalidStateFields:
          hasInvalidRunning || hasInvalidNeedsConf || hasInvalidOk,
    );
  }
}

class EuiccOpJob {
  const EuiccOpJob({
    required this.id,
    required this.running,
    required this.slot,
    required this.verb,
    required this.phase,
    required this.msg,
    required this.apduCount,
    required this.ok,
    required this.error,
    required this.logs,
  });

  final String id;
  final bool running;
  final int slot;
  final String verb;
  final String phase;
  final String msg;
  final int apduCount;
  final bool? ok;
  final String error;
  final List<String> logs;

  factory EuiccOpJob.fromJson(Map<String, dynamic> json) {
    bool? okVal;
    if (json['ok'] != null) {
      okVal = _eBool(json['ok']);
    }
    return EuiccOpJob(
      id: _eStr(json['id']),
      running: _eBool(json['running']),
      slot: _eExactInt(json['slot']) ?? 0,
      verb: _eStr(json['verb']),
      phase: _eStr(json['phase']).isNotEmpty ? _eStr(json['phase']) : 'idle',
      msg: _eStr(json['msg']),
      apduCount: _eInt(json['apdu_count']),
      ok: okVal,
      error: _eStr(json['error']),
      logs: _eStringList(json['logs']),
    );
  }
}

class EuiccOverviewData {
  const EuiccOverviewData({
    required this.slot,
    required this.activeDataSlot,
    required this.isEuicc,
    required this.enabledIccid,
    required this.profilesOk,
    required this.notificationsOk,
    required this.partial,
    required this.cached,
    required this.stale,
    required this.refreshing,
    required this.cachedAt,
    required this.canReset,
    required this.hasDownloadField,
    required this.chip,
    required this.profiles,
    required this.notifications,
    required this.download,
    required this.downloadProxies,
    this.error = '',
  });

  final int slot;
  final int activeDataSlot;
  final bool isEuicc;
  final String enabledIccid;
  final bool profilesOk;
  final bool notificationsOk;
  final bool partial;
  final bool cached;
  final bool stale;
  final bool refreshing;
  final int cachedAt;
  final bool canReset;
  final bool hasDownloadField;
  final EuiccChipInfo? chip;
  final List<EuiccProfileItem> profiles;
  final List<EuiccNotificationItem> notifications;
  final EuiccDownloadJob? download;
  final List<EuiccDownloadProxyChoice> downloadProxies;
  final String error;

  factory EuiccOverviewData.fromJson(
    Map<String, dynamic> json, {
    int? fallbackSlot = 2,
  }) {
    final chipMap = _eMap(json['chip']);
    final hasDl = json.containsKey('download');
    final dlMap = _eMap(json['download']);
    final rawProxies = _eMapList(json['download_proxies'])
        .map(EuiccDownloadProxyChoice.fromJson)
        .toList();
    final seenProxyIds = <String>{};
    final dedupedProxies = <EuiccDownloadProxyChoice>[];
    for (final p in rawProxies) {
      if (p.id.isNotEmpty && seenProxyIds.add(p.id)) {
        dedupedProxies.add(p);
      }
    }
    final resolvedSlot = (json.containsKey('slot') && json['slot'] != null)
        ? (_eExactInt(json['slot']) ?? 0)
        : (fallbackSlot ?? 0);
    return EuiccOverviewData(
      slot: resolvedSlot,
      activeDataSlot: _eExactInt(json['active_data_slot']) ?? 0,
      isEuicc: _eBool(json['is_euicc']),
      enabledIccid: _eStr(json['enabled_iccid']).toUpperCase(),
      profilesOk: _eBool(json['profiles_ok']),
      notificationsOk: _eBool(json['notifications_ok']),
      partial: _eBool(json['partial']),
      cached: _eBool(json['cached']),
      stale: _eBool(json['stale']),
      refreshing: _eBool(json['refreshing']),
      cachedAt: _eInt(json['cached_at']),
      canReset: _eBool(json['can_reset']),
      hasDownloadField: hasDl,
      chip: chipMap.isNotEmpty ? EuiccChipInfo.fromJson(chipMap) : null,
      profiles:
          _eMapList(json['profiles']).map(EuiccProfileItem.fromJson).toList(),
      notifications: _eMapList(json['notifications'])
          .map(EuiccNotificationItem.fromJson)
          .toList(),
      download: dlMap.isNotEmpty ? EuiccDownloadJob.fromJson(dlMap) : null,
      downloadProxies: List<EuiccDownloadProxyChoice>.unmodifiable(dedupedProxies),
      error: _eStr(json['error']),
    );
  }
}
