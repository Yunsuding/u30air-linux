/// Frozen Phase 4D contracts shared across the parallel backend and UI tracks.
/// Do NOT modify during Phase 4D parallel execution.
library;

import '../../core/platform/platform_adapters.dart';

part 'phase4d_models_keepalive_rec.dart';

final RegExp _recordingIdRe = RegExp(r'^[A-Za-z0-9_-]{4,80}\.(wav|amr|awb)$');
final RegExp _keepaliveDateRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');

/// Matches backend `/api/vowifi/recording` validation (`panel.go`).
bool isValidRecordingId(String raw) => _recordingIdRe.hasMatch(raw.trim());

/// Returns true for local-only busy-call recordings that cannot be uploaded
/// for Gemini ASR retranscribe (`vowifi_asr.go`).
bool isBusyVoiceRecording(String audioId) =>
    audioId.trim().startsWith('busy-voice-');

/// Validates strict `YYYY-MM-DD` calendar dates (rejects e.g. `2026-02-31`).
bool isValidKeepaliveDate(String raw) {
  final m = _keepaliveDateRe.firstMatch(raw.trim());
  if (m == null) return false;
  final year = int.tryParse(m.group(1)!);
  final month = int.tryParse(m.group(2)!);
  final day = int.tryParse(m.group(3)!);
  if (year == null || month == null || day == null) return false;
  if (month < 1 || month > 12 || day < 1 || day > 31) return false;
  final dt = DateTime.utc(year, month, day);
  return dt.year == year && dt.month == month && dt.day == day;
}

int _p4Int(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num && v.isFinite) return v.toInt();
  if (v is String) {
    final parsed = int.tryParse(v.trim());
    if (parsed != null) return parsed;
    final dbl = double.tryParse(v.trim());
    if (dbl != null && dbl.isFinite) return dbl.toInt();
  }
  return fallback;
}

int? _p4IntOrNull(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num && v.isFinite) return v.toInt();
  if (v is String) {
    final s = v.trim();
    if (s.isEmpty) return null;
    final parsed = int.tryParse(s);
    if (parsed != null) return parsed;
    final dbl = double.tryParse(s);
    if (dbl != null && dbl.isFinite) return dbl.toInt();
  }
  return null;
}

double? _p4DoubleOrNull(dynamic v) {
  if (v == null) return null;
  if (v is double) return v.isFinite ? v : null;
  if (v is num && v.isFinite) return v.toDouble();
  if (v is String) {
    final parsed = double.tryParse(v.trim());
    return (parsed != null && parsed.isFinite) ? parsed : null;
  }
  return null;
}

bool _p4Bool(dynamic v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no' || s.isEmpty) return false;
  }
  return fallback;
}

String _p4Str(dynamic v) => v == null ? '' : v.toString().trim();

Map<String, dynamic> _p4Map(dynamic v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return Map<String, dynamic>.from(v);
  return const {};
}

List<Map<String, dynamic>> _p4MapList(dynamic v) {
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

String? _p4SafeHttpsUrl(dynamic raw) {
  final s = _p4Str(raw);
  if (s.isEmpty) return null;
  final uri = Uri.tryParse(s);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri.toString();
}

class VoWifiSimCheckResult {
  const VoWifiSimCheckResult({
    required this.slot,
    required this.activeDataSlot,
    required this.usimAid,
    required this.isimAid,
    required this.iccidMasked,
    required this.imsiMasked,
    required this.mcc,
    required this.mnc,
    required this.epdgFqdn,
    required this.imsDomain,
    required this.blankSeed,
    required this.readyForVoWifi,
    required this.reason,
    required this.networkIdentity,
  });

  final int slot;
  final int activeDataSlot;
  final String usimAid;
  final String isimAid;
  final String iccidMasked;
  final String imsiMasked;
  final String mcc;
  final String mnc;
  final String epdgFqdn;
  final String imsDomain;
  final bool blankSeed;
  final bool readyForVoWifi;
  final String reason;
  final String networkIdentity;

  factory VoWifiSimCheckResult.fromJson(Map<String, dynamic> json) {
    return VoWifiSimCheckResult(
      slot: _p4Int(json['slot']),
      activeDataSlot: _p4Int(json['active_data_slot']),
      usimAid: _p4Str(json['usim_aid']),
      isimAid: _p4Str(json['isim_aid']),
      iccidMasked: _p4Str(json['iccid_masked']),
      imsiMasked: _p4Str(json['imsi_masked']),
      mcc: _p4Str(json['mcc']),
      mnc: _p4Str(json['mnc']),
      epdgFqdn: _p4Str(json['epdg_fqdn']),
      imsDomain: _p4Str(json['ims_domain']),
      blankSeed: _p4Bool(json['blank_seed']),
      readyForVoWifi: _p4Bool(json['ready_for_vowifi']),
      reason: _p4Str(json['reason']),
      networkIdentity: _p4Str(json['network_identity']),
    );
  }
}

class VoWifiProbeRouteItem {
  const VoWifiProbeRouteItem({
    required this.ok,
    required this.routeMode,
    required this.port,
    required this.resolvedIp,
    required this.status,
    required this.rttMs,
    required this.detail,
  });

  final bool ok;
  final String routeMode;
  final int port;
  final String resolvedIp;
  final String status;
  final double? rttMs;
  final String detail;

  factory VoWifiProbeRouteItem.fromJson(Map<String, dynamic> json) {
    return VoWifiProbeRouteItem(
      ok: _p4Bool(json['ok']),
      routeMode: _p4Str(json['route_mode']),
      port: _p4Int(json['port']),
      resolvedIp: _p4Str(json['resolved_ip']),
      status: _p4Str(json['status']),
      rttMs: _p4DoubleOrNull(json['rtt_ms']),
      detail: _p4Str(json['detail']),
    );
  }
}

class VoWifiProbeResult {
  const VoWifiProbeResult({
    required this.host,
    required this.summary,
    required this.anyReplied,
    required this.bestRoute,
    required this.results,
  });

  final String host;
  final String summary;
  final bool anyReplied;
  final VoWifiProbeRouteItem? bestRoute;
  final List<VoWifiProbeRouteItem> results;

  factory VoWifiProbeResult.fromJson(Map<String, dynamic> json) {
    final best = _p4Map(json['best_route']);
    return VoWifiProbeResult(
      host: _p4Str(json['host']),
      summary: _p4Str(json['summary']),
      anyReplied: _p4Bool(json['any_replied']),
      bestRoute: best.isNotEmpty ? VoWifiProbeRouteItem.fromJson(best) : null,
      results: List<VoWifiProbeRouteItem>.unmodifiable(
        _p4MapList(json['results']).map(VoWifiProbeRouteItem.fromJson),
      ),
    );
  }
}

class VoWifiProbeSnapshot {
  const VoWifiProbeSnapshot({
    this.running = false,
    this.startedAt = '',
    this.finishedAt = '',
    this.error = '',
    this.result,
  });

  final bool running;
  final String startedAt;
  final String finishedAt;
  final String error;
  final VoWifiProbeResult? result;

  factory VoWifiProbeSnapshot.fromJson(Map<String, dynamic> json) {
    final rawRes = _p4Map(json['result']);
    return VoWifiProbeSnapshot(
      running: _p4Bool(json['running']),
      startedAt: _p4Str(json['started_at']),
      finishedAt: _p4Str(json['finished_at']),
      error: _p4Str(json['error']),
      result: rawRes.isNotEmpty ? VoWifiProbeResult.fromJson(rawRes) : null,
    );
  }
}

class VoWifiEntitlementResult {
  const VoWifiEntitlementResult({
    required this.scheme,
    required this.carrier,
    required this.entitled,
    required this.pending,
    required this.action,
    required this.msisdn,
    required this.detail,
    this.websheetUrl,
  });

  final String scheme;
  final String carrier;
  final bool entitled;
  final bool pending;
  final String action;
  final String msisdn;
  final String detail;
  final String? websheetUrl;

  factory VoWifiEntitlementResult.fromJson(Map<String, dynamic> json) {
    return VoWifiEntitlementResult(
      scheme: _p4Str(json['scheme']),
      carrier: _p4Str(json['carrier']),
      entitled: _p4Bool(json['entitled']),
      pending: _p4Bool(json['pending']),
      action: _p4Str(json['action']),
      msisdn: _p4Str(json['msisdn']),
      detail: _p4Str(json['detail']),
      websheetUrl: _p4SafeHttpsUrl(json['websheet_url']),
    );
  }
}

class VoWifiDiagnosticsState {
  const VoWifiDiagnosticsState({
    this.simChecking = false,
    this.simCheck,
    this.simCheckError,
    this.probeLoading = false,
    this.probeSubmitting = false,
    this.probeSnapshot,
    this.probeError,
    this.probeCorrelationAmbiguous = false,
    this.probeAmbiguousMessage,
    this.entitlementRunning = false,
    this.entitlement,
    this.entitlementError,
    this.lastMessage,
  });

  final bool simChecking;
  final VoWifiSimCheckResult? simCheck;
  final String? simCheckError;
  final bool probeLoading;
  final bool probeSubmitting;
  final VoWifiProbeSnapshot? probeSnapshot;
  final String? probeError;
  final bool probeCorrelationAmbiguous;
  final String? probeAmbiguousMessage;
  final bool entitlementRunning;
  final VoWifiEntitlementResult? entitlement;
  final String? entitlementError;
  final String? lastMessage;

  VoWifiDiagnosticsState copyWith({
    bool? simChecking,
    VoWifiSimCheckResult? simCheck,
    bool clearSimCheck = false,
    String? simCheckError,
    bool clearSimCheckError = false,
    bool? probeLoading,
    bool? probeSubmitting,
    VoWifiProbeSnapshot? probeSnapshot,
    bool clearProbeSnapshot = false,
    String? probeError,
    bool clearProbeError = false,
    bool? probeCorrelationAmbiguous,
    String? probeAmbiguousMessage,
    bool clearProbeAmbiguousMessage = false,
    bool? entitlementRunning,
    VoWifiEntitlementResult? entitlement,
    bool clearEntitlement = false,
    String? entitlementError,
    bool clearEntitlementError = false,
    String? lastMessage,
    bool clearLastMessage = false,
  }) {
    return VoWifiDiagnosticsState(
      simChecking: simChecking ?? this.simChecking,
      simCheck: clearSimCheck ? null : (simCheck ?? this.simCheck),
      simCheckError:
          clearSimCheckError ? null : (simCheckError ?? this.simCheckError),
      probeLoading: probeLoading ?? this.probeLoading,
      probeSubmitting: probeSubmitting ?? this.probeSubmitting,
      probeSnapshot:
          clearProbeSnapshot ? null : (probeSnapshot ?? this.probeSnapshot),
      probeError: clearProbeError ? null : (probeError ?? this.probeError),
      probeCorrelationAmbiguous:
          probeCorrelationAmbiguous ?? this.probeCorrelationAmbiguous,
      probeAmbiguousMessage: clearProbeAmbiguousMessage
          ? null
          : (probeAmbiguousMessage ?? this.probeAmbiguousMessage),
      entitlementRunning: entitlementRunning ?? this.entitlementRunning,
      entitlement: clearEntitlement ? null : (entitlement ?? this.entitlement),
      entitlementError: clearEntitlementError
          ? null
          : (entitlementError ?? this.entitlementError),
      lastMessage: clearLastMessage ? null : (lastMessage ?? this.lastMessage),
    );
  }
}
