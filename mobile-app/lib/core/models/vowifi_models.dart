import 'dart:math';

int? _vExactInt(dynamic v) {
  if (v is int) return v;
  if (v is double) {
    return (v.isFinite && v == v.truncateToDouble()) ? v.toInt() : null;
  }
  if (v is String) {
    final s = v.trim();
    if (!RegExp(r'^-?[0-9]+$').hasMatch(s)) return null;
    return int.tryParse(s);
  }
  return null;
}

int _vInt(dynamic v, [int fallback = 0]) => _vExactInt(v) ?? fallback;

double? _vDoubleOrNull(dynamic v) {
  if (v is double) return v.isFinite ? v : null;
  if (v is num) return v.toDouble();
  if (v is String) {
    final d = double.tryParse(v.trim());
    return (d != null && d.isFinite) ? d : null;
  }
  return null;
}

bool? _vBoolOrNull(dynamic v) {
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

bool? parseVoBoolOrNull(dynamic v) => _vBoolOrNull(v);

bool _vBool(dynamic v, [bool fallback = false]) => _vBoolOrNull(v) ?? fallback;

String _vStr(dynamic v) => v == null ? '' : v.toString();

Map<String, dynamic> _vMap(dynamic v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return Map<String, dynamic>.from(v);
  return const {};
}

List<Map<String, dynamic>> _vMapList(dynamic v) {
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

List<String> _vStringList(dynamic v) {
  if (v is! List) return const [];
  return v.map((e) => e?.toString() ?? '').where((s) => s.isNotEmpty).toList();
}

final RegExp _voControlIdRe = RegExp(r'^[0-9a-f]{32}$');
final RegExp _voLineIdRe = RegExp(r'^[a-f0-9]{24}$');
final RegExp _dialNumberRe = RegExp(r'^\+?[0-9*#]{2,24}$');
final RegExp _voDtmfRe = RegExp(r'^[0-9A-Da-d*#]{1,16}$');
final RegExp _cellDtmfRe = RegExp(r'^[0-9A-Da-d*#]{1,8}$');
final RegExp _voUssiRe = RegExp(r'^[\x20-\x7e]{1,64}$');

bool isValidVoControlId(String raw) => _voControlIdRe.hasMatch(raw);
bool isValidVoLineId(String raw) => _voLineIdRe.hasMatch(raw);
bool isValidDialNumber(String raw) => _dialNumberRe.hasMatch(raw);
bool isValidVoDtmf(String raw) => _voDtmfRe.hasMatch(raw);
bool isValidCellDtmf(String raw) => _cellDtmfRe.hasMatch(raw);
bool isValidUssiCode(String raw) => _voUssiRe.hasMatch(raw);

String generateVoStreamId() {
  final rng = Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < 32; i++) {
    buf.write(rng.nextInt(16).toRadixString(16));
  }
  return buf.toString();
}

String normalizeDialNumber(String raw) =>
    raw.replaceAll(RegExp(r'[\s\-()]'), '').trim();

class VoWifiCallSnapshot {
  const VoWifiCallSnapshot({
    required this.lineId,
    required this.callId,
    required this.from,
    required this.to,
    required this.direction,
    required this.state,
    required this.startedAt,
  });

  final String lineId;
  final String callId;
  final String from;
  final String to;
  final String direction;
  final String state;
  final String startedAt;

  String get normalizedState => state.trim().toLowerCase();
  bool get isRinging => normalizedState == 'ringing';
  bool get isEstablished =>
      normalizedState == 'active' || normalizedState == 'confirmed';
  bool get isDialing =>
      normalizedState == 'dialing' ||
      normalizedState == 'calling' ||
      normalizedState == 'proceeding' ||
      normalizedState == 'alerting';
  bool get isEnding => normalizedState == 'ending';
  bool get isIncoming => direction.trim().toLowerCase() == 'incoming';
  String get peer => isIncoming
      ? (from.isNotEmpty ? from : to)
      : (to.isNotEmpty ? to : from);

  String get stateLabel {
    switch (normalizedState) {
      case 'ringing':
        return '来电振铃中';
      case 'dialing':
      case 'calling':
      case 'proceeding':
        return '正在呼叫…';
      case 'alerting':
        return '对方振铃中';
      case 'answering':
        return '正在接听…';
      case 'confirmed':
      case 'active':
        return '通话中';
      case 'ending':
        return '正在挂断…';
      default:
        return state.isNotEmpty ? state : '未知状态';
    }
  }

  factory VoWifiCallSnapshot.fromJson(
    Map<String, dynamic> json, {
    String fallbackLineId = '',
  }) {
    final lid = _vStr(json['line_id']).trim();
    return VoWifiCallSnapshot(
      lineId: lid.isNotEmpty ? lid : fallbackLineId,
      callId: _vStr(json['call_id']).trim(),
      from: _vStr(json['from']).trim(),
      to: _vStr(json['to']).trim(),
      direction: _vStr(json['direction']).trim().toLowerCase(),
      state: _vStr(json['state']).trim().toLowerCase(),
      startedAt: _vStr(json['started_at']).trim(),
    );
  }
}

class VoWifiLineStatus {
  const VoWifiLineStatus({
    required this.lineId,
    required this.slot,
    required this.state,
    required this.stateLabel,
    required this.carrier,
    required this.iccidMasked,
    required this.msisdn,
    required this.registered,
    required this.voiceOtpArmed,
    required this.voiceOtpRemainingSec,
    required this.voiceCallActive,
    required this.multiBlocked,
    required this.capabilities,
    required this.lastError,
    required this.epdgHost,
    required this.epdgIp,
    required this.innerIp4,
    required this.innerIp6,
    required this.routeMode,
    required this.activeCall,
  });

  final String lineId;
  final int? slot;
  final String state;
  final String stateLabel;
  final String carrier;
  final String iccidMasked;
  final String msisdn;
  final bool registered;
  final bool voiceOtpArmed;
  final int voiceOtpRemainingSec;
  final bool voiceCallActive;
  final bool multiBlocked;
  final List<String> capabilities;
  final String lastError;
  final String epdgHost;
  final String epdgIp;
  final String innerIp4;
  final String innerIp6;
  final String routeMode;
  final VoWifiCallSnapshot? activeCall;

  bool get supportsBrowserAudio => capabilities.contains('browser_audio');

  String get displayLabel {
    if (carrier.isNotEmpty && msisdn.isNotEmpty) return '$carrier · $msisdn';
    if (carrier.isNotEmpty) return carrier;
    if (msisdn.isNotEmpty) return msisdn;
    if (iccidMasked.isNotEmpty) return iccidMasked;
    return lineId.isNotEmpty
        ? 'VoWiFi #${lineId.length > 6 ? lineId.substring(0, 6) : lineId}'
        : 'VoWiFi 主线路';
  }

  factory VoWifiLineStatus.fromJson(
    Map<String, dynamic> json, {
    List<String> fallbackCapabilities = const [],
  }) {
    final lid = _vStr(json['line_id']).trim();
    final parsedSlot = _vExactInt(json['slot']);
    final validSlot = (parsedSlot != null && parsedSlot >= 0 && parsedSlot <= 2)
        ? parsedSlot
        : null;
    final caps = _vStringList(json['capabilities']);
    final callMap = _vMap(json['active_call']);
    final until = _vInt(json['voice_otp_until'], 0);
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final explicitRemain = _vExactInt(json['voice_otp_remaining_sec']);
    final remaining = explicitRemain != null
        ? max(0, explicitRemain)
        : (until > nowSec ? until - nowSec : 0);
    final armedExplicit = _vBoolOrNull(json['voice_otp_armed']);
    final armed = armedExplicit ?? (remaining > 0);
    return VoWifiLineStatus(
      lineId: lid,
      slot: validSlot,
      state: _vStr(json['state']).trim().toLowerCase(),
      stateLabel: _vStr(json['state_label']).trim(),
      carrier: _vStr(json['carrier']).trim(),
      iccidMasked: _vStr(json['iccid_masked']).trim(),
      msisdn: _vStr(json['msisdn']).trim(),
      registered: _vBool(json['registered']),
      voiceOtpArmed: armed,
      voiceOtpRemainingSec: remaining,
      voiceCallActive: _vBool(json['voice_call_active']),
      multiBlocked: _vBool(json['multi_blocked']),
      capabilities: caps.isNotEmpty ? caps : fallbackCapabilities,
      lastError: _vStr(json['last_error']).trim(),
      epdgHost: _vStr(json['epdg_host']).trim(),
      epdgIp: _vStr(json['epdg_ip']).trim(),
      innerIp4: _vStr(json['inner_ip4']).trim(),
      innerIp6: _vStr(json['inner_ip6']).trim(),
      routeMode: _vStr(json['route_mode']).trim(),
      activeCall: callMap.isNotEmpty
          ? VoWifiCallSnapshot.fromJson(callMap, fallbackLineId: lid)
          : null,
    );
  }
}

class VoWifiMultiCandidate {
  const VoWifiMultiCandidate({
    required this.lineId,
    required this.iccidMasked,
    required this.label,
    required this.phone,
    required this.enabled,
    required this.available,
  });

  final String lineId;
  final String iccidMasked;
  final String label;
  final String phone;
  final bool enabled;
  final bool available;

  factory VoWifiMultiCandidate.fromJson(Map<String, dynamic> json) {
    return VoWifiMultiCandidate(
      lineId: _vStr(json['line_id']).trim(),
      iccidMasked: _vStr(json['iccid_masked']).trim(),
      label: _vStr(json['label']).trim(),
      phone: _vStr(json['phone']).trim(),
      enabled: _vBool(json['enabled']),
      available: _vBool(json['available']),
    );
  }
}

class VoWifiConfigSummary {
  const VoWifiConfigSummary({
    required this.multiEnabled,
    required this.multiProfiles,
    required this.busyCallMode,
    required this.slot,
    required this.preset,
    required this.routeMode,
    required this.callMode,
    required this.rejectCalls,
    required this.voiceMaxDuration,
    required this.voiceSilenceHangup,
    required this.voiceAutoDisarm,
  });

  final bool multiEnabled;
  final List<String> multiProfiles;
  final String busyCallMode;
  final int slot;
  final String preset;
  final String routeMode;
  final String callMode;
  final bool rejectCalls;
  final int voiceMaxDuration;
  final int voiceSilenceHangup;
  final bool voiceAutoDisarm;

  factory VoWifiConfigSummary.fromJson(Map<String, dynamic> json) {
    final busy = _vStr(json['busy_call_mode']).trim().toLowerCase();
    return VoWifiConfigSummary(
      multiEnabled: _vBool(json['multi_enabled']),
      multiProfiles: _vStringList(json['multi_profiles'])
          .map((e) => e.trim())
          .where(isValidVoLineId)
          .toSet()
          .toList(),
      busyCallMode: busy == 'record' ? 'record' : 'reject',
      slot: _vInt(json['slot'], 2),
      preset: _vStr(json['preset']).trim(),
      routeMode: _vStr(json['route_mode']).trim(),
      callMode: _vStr(json['call_mode']).trim(),
      rejectCalls: _vBool(json['reject_calls'], true),
      voiceMaxDuration: _vInt(json['voice_max_duration'], 35),
      voiceSilenceHangup: _vInt(json['voice_silence_hangup'], 5),
      voiceAutoDisarm: _vBool(json['voice_auto_disarm'], true),
    );
  }
}

class VoWifiStatusBundle {
  const VoWifiStatusBundle({
    required this.serviceEnabled,
    required this.serviceActiveExplicit,
    required this.engineAvailable,
    required this.sim2StandbyActive,
    required this.sim2StandbyRadio,
    required this.multiBlocked,
    required this.statusState,
    required this.statusLabel,
    required this.lastError,
    required this.messageCount,
    required this.lines,
    required this.multiCandidates,
    required this.config,
  });

  final bool serviceEnabled;
  final bool? serviceActiveExplicit;
  final bool engineAvailable;
  final bool? sim2StandbyActive;
  final String sim2StandbyRadio;
  final bool multiBlocked;
  final String statusState;
  final String statusLabel;
  final String lastError;
  final int? messageCount;
  final List<VoWifiLineStatus> lines;
  final List<VoWifiMultiCandidate> multiCandidates;
  final VoWifiConfigSummary config;

  bool get serviceActive => serviceActiveExplicit == true;
  bool get isServiceConfirmedStopped => serviceActiveExplicit == false;
  bool get isMultiMode => config.multiEnabled || lines.length > 1;
  bool get anyVoiceOtpArmed => lines.any((l) => l.voiceOtpArmed);
  bool get anyVoiceRecording => lines.any((l) => l.voiceCallActive);
  bool get anyActiveOrRingingCall => lines.any((l) => l.activeCall != null);

  List<VoWifiLineStatus> get actionableRingingLines => lines
      .where((l) => l.activeCall?.isRinging == true && !l.voiceCallActive)
      .toList();

  VoWifiLineStatus? get actionableRingingLine {
    final list = actionableRingingLines;
    return list.isNotEmpty ? list.first : null;
  }

  VoWifiLineStatus? get ringingLine {
    for (final l in lines) {
      if (l.activeCall?.isRinging == true) return l;
    }
    return null;
  }

  VoWifiLineStatus? get establishedLine {
    for (final l in lines) {
      if (l.activeCall?.isEstablished == true) return l;
    }
    return null;
  }

  VoWifiLineStatus? get activeCallLine {
    for (final l in lines) {
      if (l.activeCall != null) return l;
    }
    return null;
  }

  bool _callMatchesLine(VoWifiLineStatus l, VoWifiCallSnapshot c) =>
      c.lineId.isEmpty || l.lineId.isEmpty || c.lineId == l.lineId;

  VoWifiLineStatus? findLineByCall(String callId, {String lineId = ''}) {
    final cleanCall = callId.trim();
    final cleanLine = lineId.trim();
    if (cleanCall.isEmpty) return null;
    if (cleanLine.isEmpty && isMultiMode) return null;
    for (final l in lines) {
      final c = l.activeCall;
      if (c == null || c.callId != cleanCall || !_callMatchesLine(l, c)) {
        continue;
      }
      if (cleanLine.isNotEmpty) {
        if (l.lineId == cleanLine) return l;
      } else if (!isMultiMode && lines.length == 1) {
        return l;
      }
    }
    return null;
  }

  VoWifiLineStatus? findUniqueLineByCallId(String callId) {
    final cleanCall = callId.trim();
    if (cleanCall.isEmpty) return null;
    VoWifiLineStatus? found;
    for (final l in lines) {
      final c = l.activeCall;
      if (c != null && c.callId == cleanCall && _callMatchesLine(l, c)) {
        if (found != null) return null;
        found = l;
      }
    }
    return found;
  }

  VoWifiLineStatus? findLineByCallId(String callId) =>
      findUniqueLineByCallId(callId);

  factory VoWifiStatusBundle.fromJson(Map<String, dynamic> json) {
    final status = _vMap(json['status']);
    final standby = _vMap(json['sim2_standby']);
    final env = _vMap(json['env']);
    final imsGo = _vMap(env['ims_go']);
    final cfg = VoWifiConfigSummary.fromJson(_vMap(json['config']));
    final rootCaps = _vStringList(status['capabilities']);
    final rawLines = _vMapList(status['lines']);
    final parsedLines = rawLines.isNotEmpty
        ? rawLines
            .map(
              (m) => VoWifiLineStatus.fromJson(
                m,
                fallbackCapabilities: rootCaps,
              ),
            )
            .toList()
        : [VoWifiLineStatus.fromJson(status, fallbackCapabilities: rootCaps)];
    final candidates = _vMapList(json['multi_candidates'])
        .map(VoWifiMultiCandidate.fromJson)
        .toList();
    final msgCount = json['message_count'] == null
        ? null
        : _vExactInt(json['message_count']);
    final standbyActive = standby.containsKey('active')
        ? _vBoolOrNull(standby['active'])
        : null;
    final svcActiveExplicit = json['service_active'] is bool
        ? json['service_active'] as bool
        : null;
    return VoWifiStatusBundle(
      serviceEnabled: _vBool(json['service_enabled']),
      serviceActiveExplicit: svcActiveExplicit,
      engineAvailable: _vBool(imsGo['available']),
      sim2StandbyActive: standbyActive,
      sim2StandbyRadio: _vStr(standby['radio']).trim().toLowerCase(),
      multiBlocked: _vBool(json['multi_blocked']) ||
          _vBool(status['multi_blocked']) ||
          parsedLines.any((l) => l.multiBlocked),
      statusState: _vStr(status['state']).trim().toLowerCase(),
      statusLabel: _vStr(status['state_label']).trim(),
      lastError: _vStr(status['last_error']).trim(),
      messageCount: msgCount,
      lines: List<VoWifiLineStatus>.unmodifiable(parsedLines),
      multiCandidates: List<VoWifiMultiCandidate>.unmodifiable(candidates),
      config: cfg,
    );
  }
}

class CellularCallItem {
  const CellularCallItem({
    required this.id,
    required this.direction,
    required this.mode,
    required this.stateCode,
    required this.stateText,
    required this.number,
  });

  final int? id;
  final String direction;
  final String mode;
  final int stateCode;
  final String stateText;
  final String number;

  bool get isEstablished =>
      stateCode == 0 && mode.trim().toLowerCase() == 'voice';
  bool get isIncoming {
    final d = direction.trim().toLowerCase();
    return d == 'incoming' || d == '1';
  }

  bool get isOutgoing {
    final d = direction.trim().toLowerCase();
    return d == 'outgoing' || d == '0';
  }

  factory CellularCallItem.fromJson(Map<String, dynamic> json) {
    final parsedId = _vExactInt(json['id']);
    final validId = (parsedId != null && parsedId > 0) ? parsedId : null;
    return CellularCallItem(
      id: validId,
      direction: _vStr(json['direction']),
      mode: _vStr(json['mode']),
      stateCode: _vInt(json['state_code'], -1),
      stateText: _vStr(json['state_text']).isNotEmpty
          ? _vStr(json['state_text'])
          : '未知',
      number: _vStr(json['number']).isNotEmpty
          ? _vStr(json['number'])
          : '未知号码',
    );
  }
}

class CellularCallsSnapshot {
  const CellularCallsSnapshot({
    required this.slot,
    required this.calls,
  });

  final int slot;
  final List<CellularCallItem> calls;

  bool get hasUniqueValidIds {
    final seen = <int>{};
    for (final c in calls) {
      final id = c.id;
      if (id == null || id <= 0 || !seen.add(id)) {
        return false;
      }
    }
    return true;
  }

  static CellularCallsSnapshot? tryParseStrict(
    Map<String, dynamic> json, {
    required int expectedSlot,
  }) {
    if (expectedSlot != 1 && expectedSlot != 2) return null;
    if (_vExactInt(json['slot']) != expectedSlot) return null;
    final rawCalls = json['calls'];
    if (rawCalls is! List) return null;
    final parsed = <CellularCallItem>[];
    for (final entry in rawCalls) {
      if (entry is! Map || entry.isEmpty) {
        return null;
      }
      parsed.add(CellularCallItem.fromJson(Map<String, dynamic>.from(entry)));
    }
    return CellularCallsSnapshot(
      slot: expectedSlot,
      calls: List<CellularCallItem>.unmodifiable(parsed),
    );
  }

  factory CellularCallsSnapshot.fromJson(Map<String, dynamic> json) {
    final parsedSlot = _vExactInt(json['slot']);
    final validSlot = (parsedSlot == 1 || parsedSlot == 2) ? parsedSlot! : 0;
    return CellularCallsSnapshot(
      slot: validSlot,
      calls: _vMapList(json['calls'])
          .map(CellularCallItem.fromJson)
          .toList(),
    );
  }
}

class PendingDialTarget {
  const PendingDialTarget({
    required this.lineId,
    required this.to,
    required this.startedAt,
    this.callId,
    this.timedOut = false,
  });

  final String lineId;
  final String to;
  final DateTime startedAt;
  final String? callId;
  final bool timedOut;

  PendingDialTarget copyWith({
    String? callId,
    bool? timedOut,
  }) {
    return PendingDialTarget(
      lineId: lineId,
      to: to,
      startedAt: startedAt,
      callId: callId ?? this.callId,
      timedOut: timedOut ?? this.timedOut,
    );
  }
}

class PendingCellularDialTarget {
  const PendingCellularDialTarget({
    required this.slot,
    required this.number,
    required this.startedAt,
    this.callId,
    this.timedOut = false,
  });

  final int slot;
  final String number;
  final DateTime startedAt;
  final int? callId;
  final bool timedOut;

  PendingCellularDialTarget copyWith({int? callId, bool? timedOut}) {
    return PendingCellularDialTarget(
      slot: slot,
      number: number,
      startedAt: startedAt,
      callId: callId ?? this.callId,
      timedOut: timedOut ?? this.timedOut,
    );
  }
}

class DialLineOption {
  const DialLineOption({
    required this.id,
    required this.label,
    required this.isVoWifi,
    required this.slot,
    this.lineId = '',
    this.phone = '',
    this.registered = false,
    this.blocked = false,
    this.blockedReason = '',
  });

  final String id;
  final String label;
  final bool isVoWifi;
  final int slot;
  final String lineId;
  final String phone;
  final bool registered;
  final bool blocked;
  final String blockedReason;
}

enum VoWifiAudioPhase { idle, connecting, connected, reconnecting }

class VoWifiAudioStats {
  const VoWifiAudioStats({
    this.codec = '',
    this.rate = 0,
    this.rxPackets = 0,
    this.txPackets = 0,
    this.rxGaps = 0,
    this.jitterMs,
  });

  final String codec;
  final int rate;
  final int rxPackets;
  final int txPackets;
  final int rxGaps;
  final double? jitterMs;

  factory VoWifiAudioStats.fromJson(Map<String, dynamic> json, int fallbackRate) {
    return VoWifiAudioStats(
      codec: _vStr(json['codec']),
      rate: _vInt(json['rate'], fallbackRate),
      rxPackets: _vInt(json['rx_packets']),
      txPackets: _vInt(json['tx_packets']),
      rxGaps: _vInt(json['rx_gaps']),
      jitterMs: _vDoubleOrNull(json['jitter_ms']),
    );
  }
}
