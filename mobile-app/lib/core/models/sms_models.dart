import 'dart:math';

int _toInt(dynamic v, [int fallback = 0]) {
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

double _toDouble(dynamic v, [double fallback = 0]) {
  if (v is double) return v.isFinite ? v : fallback;
  if (v is num) return v.toDouble();
  if (v is String) {
    final parsed = double.tryParse(v.trim());
    if (parsed != null && parsed.isFinite) return parsed;
  }
  return fallback;
}

bool _toBool(dynamic v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no' || s.isEmpty) return false;
  }
  return fallback;
}

bool? _toBoolOrNull(dynamic v) {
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
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
  }
  return null;
}

String _toStr(dynamic v) => v == null ? '' : v.toString();

Map<String, dynamic> _asMap(dynamic v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return Map<String, dynamic>.from(v);
  return const {};
}

List<Map<String, dynamic>> _asMapList(dynamic v) {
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

List<String> _asStringList(dynamic v) {
  if (v is! List) return const [];
  return v.map((e) => e?.toString() ?? '').where((s) => s.isNotEmpty).toList();
}

int? _toIntExact(dynamic v) {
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

final RegExp _voWifiRecipientRe = RegExp(r'^\+?[0-9]{3,20}$');
final RegExp _cellularRecipientRe = RegExp(r'^\+?[0-9*#]{2,24}$');
final RegExp _smsPartIdRe = RegExp(r'^[0-9]{1,6}$');
final RegExp _smsOpIdRe = RegExp(r'^[A-Za-z0-9_-]{8,80}$');

/// Matches backend recipient checks in u30air-webui/comm.go.
bool isValidSmsRecipient(String raw, {required bool isVoWifi}) {
  final clean = raw.trim();
  if (isVoWifi) {
    return _voWifiRecipientRe.hasMatch(clean);
  }
  return _cellularRecipientRe.hasMatch(clean);
}

bool isValidSmsPartId(String raw) => _smsPartIdRe.hasMatch(raw.trim());

/// Masks digits for safe ledger persistence and UI summaries, including short numbers.
String maskPhoneForSummary(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return '';
  if (s.length <= 2) return '*' * s.length;
  if (s.length <= 4) {
    return '${s[0]}${'*' * (s.length - 2)}${s[s.length - 1]}';
  }
  if (s.length <= 7) {
    return '${s.substring(0, 2)}***${s.substring(s.length - 2)}';
  }
  return '${s.substring(0, 3)}****${s.substring(s.length - 3)}';
}

/// Generates an operation ID matching `commOp` (`^[A-Za-z0-9_-]{8,80}$`).
String generateSmsOperationId() {
  final rng = Random.secure();
  final buf = StringBuffer('u30sms_');
  for (var i = 0; i < 24; i++) {
    buf.write(rng.nextInt(16).toRadixString(16));
  }
  return buf.toString();
}

class SmsCardBucket {
  const SmsCardBucket({
    required this.key,
    required this.lineId,
    required this.label,
    required this.iccidMasked,
    required this.slot,
    required this.cardPhone,
    required this.count,
    required this.unread,
  });

  final String key;
  final String lineId;
  final String label;
  final String iccidMasked;
  final int slot;
  final String cardPhone;
  final int count;
  final int unread;

  factory SmsCardBucket.fromJson(Map<String, dynamic> json) {
    return SmsCardBucket(
      key: _toStr(json['key']),
      lineId: _toStr(json['line_id']),
      label: _toStr(json['label']).isNotEmpty
          ? _toStr(json['label'])
          : 'SIM ${_toInt(json['slot'], 1)}',
      iccidMasked: _toStr(json['iccid_masked']),
      slot: _toInt(json['slot'], 1),
      cardPhone: _toStr(json['card_phone']),
      count: _toInt(json['count']),
      unread: _toInt(json['unread']),
    );
  }
}

class SmsMessageItem {
  const SmsMessageItem({
    required this.id,
    required this.readKey,
    required this.slot,
    required this.lineId,
    required this.iccidMasked,
    required this.iccidSuffix,
    required this.channel,
    required this.peer,
    required this.text,
    required this.kind,
    required this.direction,
    required this.time,
    required this.deliveryStatus,
    required this.error,
    required this.unread,
    required this.cardLabel,
    required this.cardPhone,
    required this.otpCode,
    this.parts = 0,
    this.deliveredParts = 0,
    this.ackedParts = 0,
    this.deliveryConfirmed = false,
    this.audioId = '',
    this.transcript = '',
    this.translation = '',
    this.voiceStatus = '',
    this.durationSec = 0,
  });

  final String id;
  final String readKey;
  final int slot;
  final String lineId;
  final String iccidMasked;
  final String iccidSuffix;
  final String channel;
  final String peer;
  final String text;
  final String kind;
  final String direction;
  final String time;
  final String deliveryStatus;
  final String error;
  final bool unread;
  final String cardLabel;
  final String cardPhone;
  final String otpCode;
  final int parts;
  final int deliveredParts;
  final int ackedParts;
  final bool deliveryConfirmed;
  final String audioId;
  final String transcript;
  final String translation;
  final String voiceStatus;
  final double durationSec;

  bool get isVoWifi => channel == 'vowifi';
  bool get isOutbound => direction == 'outbound';
  bool get isCall => kind == 'call';

  String get deliveryLabel {
    switch (deliveryStatus.toLowerCase()) {
      case 'ack':
        return deliveryConfirmed ? '已送达回执' : '已提交回执';
      case 'delivered':
      case 'sent':
        return isOutbound ? '已发送' : '已送达';
      case 'pending':
        return '发送中/待确认';
      case 'unknown':
        return '结果未知';
      case 'failed':
        return '发送失败';
      default:
        return deliveryStatus;
    }
  }

  factory SmsMessageItem.fromJson(Map<String, dynamic> json) {
    return SmsMessageItem(
      id: _toStr(json['id']),
      readKey: _toStr(json['read_key']),
      slot: _toInt(json['slot'], 1),
      lineId: _toStr(json['line_id']),
      iccidMasked: _toStr(json['iccid_masked']),
      iccidSuffix: _toStr(json['iccid_suffix']),
      channel: _toStr(json['channel']).isNotEmpty
          ? _toStr(json['channel'])
          : 'vowifi',
      peer: _toStr(json['peer']).isNotEmpty ? _toStr(json['peer']) : '未知号码',
      text: _toStr(json['text']),
      kind: _toStr(json['kind']).isNotEmpty ? _toStr(json['kind']) : 'sms',
      direction: _toStr(json['direction']).isNotEmpty
          ? _toStr(json['direction'])
          : 'inbound',
      time: _toStr(json['time']),
      deliveryStatus: _toStr(json['delivery_status']),
      error: _toStr(json['error']),
      unread: _toBool(json['unread']),
      cardLabel: _toStr(json['card_label']).isNotEmpty
          ? _toStr(json['card_label'])
          : 'SIM ${_toInt(json['slot'], 1)}',
      cardPhone: _toStr(json['card_phone']),
      otpCode: _toStr(json['otp_code']),
      parts: _toInt(json['parts']),
      deliveredParts: _toInt(json['delivered_parts']),
      ackedParts: _toInt(json['acked_parts']),
      deliveryConfirmed: _toBool(json['delivery_confirmed']),
      audioId: _toStr(json['audio_id']),
      transcript: _toStr(json['transcript']),
      translation: _toStr(json['translation']),
      voiceStatus: _toStr(json['voice_status']),
      durationSec: _toDouble(json['duration_sec']),
    );
  }
}

class SmsThreadSummary {
  const SmsThreadSummary({
    required this.threadId,
    required this.peer,
    required this.slot,
    required this.lineId,
    required this.iccidMasked,
    required this.cardLabel,
    required this.cardPhone,
    required this.channels,
    required this.totalCount,
    required this.unreadCount,
    required this.lastTime,
    required this.lastText,
    required this.lastDirection,
    required this.lastKind,
    required this.lastOtp,
    this.messageIndexes = const [],
  });

  final String threadId;
  final String peer;
  final int slot;
  final String lineId;
  final String iccidMasked;
  final String cardLabel;
  final String cardPhone;
  final List<String> channels;
  final int totalCount;
  final int unreadCount;
  final String lastTime;
  final String lastText;
  final String lastDirection;
  final String lastKind;
  final String lastOtp;
  final List<int> messageIndexes;

  factory SmsThreadSummary.fromJson(Map<String, dynamic> json) {
    final rawIdx = json['message_indexes'];
    final indexes = <int>[];
    if (rawIdx is List) {
      for (final x in rawIdx) {
        indexes.add(_toInt(x));
      }
    }
    return SmsThreadSummary(
      threadId: _toStr(json['thread_id']),
      peer: _toStr(json['peer']).isNotEmpty ? _toStr(json['peer']) : '未知号码',
      slot: _toIntExact(json['slot']) ?? 0,
      lineId: _toStr(json['line_id']),
      iccidMasked: _toStr(json['iccid_masked']),
      cardLabel: _toStr(json['card_label']).isNotEmpty
          ? _toStr(json['card_label'])
          : 'SIM ${_toInt(json['slot'], 1)}',
      cardPhone: _toStr(json['card_phone']),
      channels: _asStringList(json['channels']),
      totalCount: _toInt(json['total_count']),
      unreadCount: _toInt(json['unread_count']),
      lastTime: _toStr(json['last_time']),
      lastText: _toStr(json['last_text']),
      lastDirection: _toStr(json['last_direction']),
      lastKind: _toStr(json['last_kind']),
      lastOtp: _toStr(json['last_otp']),
      messageIndexes: indexes,
    );
  }
}

class SmsInboxPageData {
  const SmsInboxPageData({
    required this.totalUnread,
    required this.count,
    required this.threadCount,
    required this.cellularOk,
    required this.unchanged,
    required this.revision,
    required this.selectedThreadId,
    required this.beforeEcho,
    required this.nextCursor,
    required this.cards,
    required this.threads,
    required this.itemKeys,
    required this.changedItems,
  });

  final int totalUnread;
  final int count;
  final int threadCount;
  final bool cellularOk;
  final bool unchanged;
  final String revision;
  final String? selectedThreadId;
  final String? beforeEcho;
  final String? nextCursor;
  final List<SmsCardBucket> cards;
  final List<SmsThreadSummary> threads;
  final List<String> itemKeys;
  final List<SmsMessageItem> changedItems;

  factory SmsInboxPageData.fromJson(Map<String, dynamic> json) {
    final nextRaw = _toStr(json['next']).trim();
    final beforeRaw = _toStr(json['before']).trim();
    final threadRaw = _toStr(json['thread_id']).trim();
    return SmsInboxPageData(
      totalUnread: _toInt(json['total_unread']),
      count: _toInt(json['count']),
      threadCount: _toInt(json['thread_count']),
      cellularOk:
          json.containsKey('cellular_ok') ? _toBool(json['cellular_ok']) : true,
      unchanged: _toBool(json['unchanged']),
      revision: _toStr(json['revision']),
      selectedThreadId: threadRaw.isEmpty ? null : threadRaw,
      beforeEcho: beforeRaw.isEmpty ? null : beforeRaw,
      nextCursor: nextRaw.isEmpty ? null : nextRaw,
      cards: _asMapList(json['cards']).map(SmsCardBucket.fromJson).toList(),
      threads:
          _asMapList(json['threads']).map(SmsThreadSummary.fromJson).toList(),
      itemKeys: _asStringList(json['item_keys']),
      changedItems:
          _asMapList(json['items']).map(SmsMessageItem.fromJson).toList(),
    );
  }
}

class SmsSendLineOption {
  const SmsSendLineOption({
    required this.id,
    required this.label,
    required this.isVoWifi,
    required this.slot,
    this.lineId = '',
    this.iccidMasked = '',
    this.phone = '',
    this.registered = false,
    this.receiveOnly = false,
    this.receiveOnlyReason = '',
  });

  final String id;
  final String label;
  final bool isVoWifi;
  final int slot;
  final String lineId;
  final String iccidMasked;
  final String phone;
  final bool registered;
  final bool receiveOnly;
  final String receiveOnlyReason;

  String get displaySubtitle {
    final bits = <String>[];
    if (isVoWifi) {
      bits.add(registered ? 'VoWiFi 已注册' : 'VoWiFi 未注册');
    } else {
      bits.add('SIM $slot 蜂窝');
    }
    if (phone.isNotEmpty) bits.add(phone);
    if (receiveOnly) bits.add('仅接收');
    return bits.join(' · ');
  }
}

class PendingSmsTracker {
  const PendingSmsTracker({
    required this.operationId,
    required this.deviceId,
    required this.isVoWifi,
    required this.slot,
    required this.lineId,
    required this.to,
    required this.text,
    required this.statusText,
    this.isUnknownPending = true,
  });

  final String operationId;
  final String deviceId;
  final bool isVoWifi;
  final int slot;
  final String lineId;
  final String to;
  final String text;
  final String statusText;
  final bool isUnknownPending;

  PendingSmsTracker copyWith({String? statusText, bool? isUnknownPending}) {
    return PendingSmsTracker(
      operationId: operationId,
      deviceId: deviceId,
      isVoWifi: isVoWifi,
      slot: slot,
      lineId: lineId,
      to: to,
      text: text,
      statusText: statusText ?? this.statusText,
      isUnknownPending: isUnknownPending ?? this.isUnknownPending,
    );
  }

  Map<String, dynamic> toJson() => {
        'operation_id': operationId,
        'device_id': deviceId,
        'is_vowifi': isVoWifi,
        'slot': slot,
        'line_id': lineId,
        'to': to,
        'text': text,
        'status_text': statusText,
        'is_unknown_pending': isUnknownPending,
      };

  static PendingSmsTracker? fromJson(Map<String, dynamic> json) {
    final opId = json['operation_id'] is String
        ? (json['operation_id'] as String).trim()
        : '';
    final devId =
        json['device_id'] is String ? (json['device_id'] as String).trim() : '';
    final to = json['to'] is String ? (json['to'] as String).trim() : '';
    final rawText = json['text'];
    final rawIsVo = json['is_vowifi'];
    final slotVal = _toIntExact(json['slot']);
    final lineId =
        json['line_id'] is String ? (json['line_id'] as String).trim() : '';
    if (!_smsOpIdRe.hasMatch(opId) ||
        devId.isEmpty ||
        to.isEmpty ||
        rawIsVo is! bool ||
        rawText is! String ||
        rawText.trim().isEmpty ||
        slotVal == null) {
      return null;
    }
    if (!rawIsVo && slotVal != 1 && slotVal != 2) {
      return null;
    }
    if (rawIsVo &&
        (lineId.isEmpty || (slotVal != 0 && slotVal != 1 && slotVal != 2))) {
      return null;
    }
    if (json.containsKey('status_text') && json['status_text'] is! String) {
      return null;
    }
    if (json.containsKey('is_unknown_pending') &&
        json['is_unknown_pending'] is! bool) {
      return null;
    }
    final statusRaw =
        json['status_text'] is String ? (json['status_text'] as String) : '';
    return PendingSmsTracker(
      operationId: opId,
      deviceId: devId,
      isVoWifi: rawIsVo,
      slot: slotVal,
      lineId: lineId,
      to: to,
      text: rawText,
      statusText: statusRaw.isNotEmpty ? statusRaw : '短信结果待核实，勿重复发送',
      isUnknownPending: json['is_unknown_pending'] is bool
          ? json['is_unknown_pending'] as bool
          : true,
    );
  }
}

/// Strictly parses numeric SMS part IDs matching `comm.go:402-419`.
/// Prioritizes `index` over `id`, supports scalar or list, sorts & deduplicates,
/// and ALWAYS rejects `'all'` or non-numeric values so single delete can never clear a slot.
List<String> parseSingleSmsPartIds(dynamic indexValue, dynamic idValue) {
  final source = indexValue ?? idValue;
  if (source == null) return const [];
  final rawList = <String>[];
  if (source is List) {
    for (final item in source) {
      if (item == null) return const [];
      rawList.add(item.toString().trim());
    }
  } else {
    rawList.add(source.toString().trim());
  }
  if (rawList.isEmpty || rawList.length > 255) return const [];
  for (final token in rawList) {
    if (!_smsPartIdRe.hasMatch(token)) {
      return const [];
    }
  }
  final unique = rawList.toSet().toList()..sort();
  return List<String>.unmodifiable(unique);
}

class RawSimSmsItem {
  const RawSimSmsItem({
    required this.id,
    required this.deletePartIds,
    required this.sender,
    required this.text,
    required this.time,
    required this.slot,
    required this.otpCode,
  });

  final String id;
  final List<String> deletePartIds;
  final String sender;
  final String text;
  final String time;
  final int slot;
  final String otpCode;

  bool get canDeleteIndividually => deletePartIds.isNotEmpty;

  factory RawSimSmsItem.fromJson(Map<String, dynamic> json, int defaultSlot) {
    final partIds = parseSingleSmsPartIds(json['index'], json['id']);
    final idStr = _toStr(json['id']).isNotEmpty
        ? _toStr(json['id'])
        : (partIds.isNotEmpty ? partIds.first : '');
    final peer = _toStr(json['sender']).isNotEmpty
        ? _toStr(json['sender'])
        : (_toStr(json['number']).isNotEmpty
            ? _toStr(json['number'])
            : _toStr(json['peer']));
    return RawSimSmsItem(
      id: idStr,
      deletePartIds: partIds,
      sender: peer.isNotEmpty ? peer : '未知号码',
      text: _toStr(json['text']),
      time: _toStr(json['time']),
      slot: (json.containsKey('slot') && json['slot'] != null)
          ? (_toIntExact(json['slot']) ?? 0)
          : defaultSlot,
      otpCode: _toStr(json['otp_code']),
    );
  }
}

int? _parseVoWifiSlot(Map<String, dynamic> src) {
  if (!src.containsKey('slot') || src['slot'] == null) {
    return 2;
  }
  final slot = _toIntExact(src['slot']);
  if (slot == null || (slot != 0 && slot != 1 && slot != 2)) {
    return null;
  }
  return slot;
}

/// Parses available sending lines and tri-state SIM 2 standby protection.
/// When `sim2StandbyProtected` is `null` (unknown) or `true`, SIM 2 cellular send/delete is blocked.
({List<SmsSendLineOption> lines, bool? sim2StandbyProtected}) buildSmsSendLines({
  Map<String, dynamic>? voStatusJson,
  Map<String, dynamic>? simOverviewJson,
}) {
  final out = <SmsSendLineOption>[];
  final seenVoIds = <String>{};

  bool? sim2StandbyProtected;
  final rawStandby = voStatusJson?['sim2_standby'];
  if (rawStandby is Map && rawStandby.containsKey('active')) {
    sim2StandbyProtected = _toBoolOrNull(rawStandby['active']);
  }

  final status = _asMap(voStatusJson?['status']);
  for (final line in _asMapList(status['lines'])) {
    final lineId = _toStr(line['line_id']).trim();
    final slot = _parseVoWifiSlot(line);
    if (lineId.isEmpty || slot == null || !seenVoIds.add(lineId)) continue;
    final label = _toStr(line['label']).isNotEmpty
        ? _toStr(line['label'])
        : (_toStr(line['card_label']).isNotEmpty
            ? _toStr(line['card_label'])
            : 'VoWiFi SIM $slot');
    out.add(
      SmsSendLineOption(
        id: 'vo:$lineId',
        label: label,
        isVoWifi: true,
        slot: slot,
        lineId: lineId,
        iccidMasked: _toStr(line['iccid_masked']),
        phone: _toStr(line['phone']),
        registered: _toBool(line['registered']) ||
            _toStr(line['state']).toLowerCase() == 'registered',
      ),
    );
  }

  final singleLineId = _toStr(status['line_id']).trim();
  final singleSlot = _parseVoWifiSlot(status);
  if (singleLineId.isNotEmpty &&
      singleSlot != null &&
      seenVoIds.add(singleLineId)) {
    out.add(
      SmsSendLineOption(
        id: 'vo:$singleLineId',
        label: 'VoWiFi · SIM $singleSlot',
        isVoWifi: true,
        slot: singleSlot,
        lineId: singleLineId,
        iccidMasked: _toStr(status['iccid_masked']),
        phone: _toStr(status['phone']),
        registered: _toBool(status['registered']),
      ),
    );
  }

  for (final cand in _asMapList(voStatusJson?['multi_candidates'])) {
    final lineId = _toStr(cand['line_id']).trim();
    final slot = _parseVoWifiSlot(cand);
    if (lineId.isEmpty || slot == null || !seenVoIds.add(lineId)) continue;
    final label = _toStr(cand['label']).isNotEmpty
        ? _toStr(cand['label'])
        : 'VoWiFi · #${lineId.length >= 6 ? lineId.substring(0, 6) : lineId}';
    out.add(
      SmsSendLineOption(
        id: 'vo:$lineId',
        label: label,
        isVoWifi: true,
        slot: slot,
        lineId: lineId,
        iccidMasked: _toStr(cand['iccid_masked']),
        phone: _toStr(cand['phone']),
        registered: false,
      ),
    );
  }

  final simSlots = _asMapList(simOverviewJson?['slots']);
  final slotPhoneMap = <int, String>{};
  final slotLabelMap = <int, String>{};
  final slotIccidMap = <int, String>{};
  for (final s in simSlots) {
    final n = _toIntExact(s['slot']) ?? 0;
    if (n != 1 && n != 2) continue;
    final ph = _toStr(s['phone']);
    final iccid = _toStr(s['iccid_masked']);
    final lbl = _toStr(s['nickname']).isNotEmpty
        ? _toStr(s['nickname'])
        : _toStr(s['operator']);
    if (ph.isNotEmpty) slotPhoneMap[n] = ph;
    if (iccid.isNotEmpty) slotIccidMap[n] = iccid;
    if (lbl.isNotEmpty) slotLabelMap[n] = lbl;
  }

  out.add(
    SmsSendLineOption(
      id: 'cell:1',
      label: slotLabelMap[1] != null ? 'SIM 1 (${slotLabelMap[1]})' : 'SIM 1',
      isVoWifi: false,
      slot: 1,
      iccidMasked: slotIccidMap[1] ?? '',
      phone: slotPhoneMap[1] ?? '',
      registered: true,
    ),
  );

  final sim2Blocked = sim2StandbyProtected != false;
  final sim2Reason = sim2StandbyProtected == true
      ? 'SIM 2 处于双待仅接收保护模式，禁止蜂窝发信'
      : '未能确认 SIM 2 双待保护状态，已暂禁蜂窝发信（请刷新状态）';
  out.add(
    SmsSendLineOption(
      id: 'cell:2',
      label: slotLabelMap[2] != null ? 'SIM 2 (${slotLabelMap[2]})' : 'SIM 2',
      isVoWifi: false,
      slot: 2,
      iccidMasked: slotIccidMap[2] ?? '',
      phone: slotPhoneMap[2] ?? '',
      registered: sim2StandbyProtected == false,
      receiveOnly: sim2Blocked,
      receiveOnlyReason: sim2Blocked ? sim2Reason : '',
    ),
  );
  return (lines: out, sim2StandbyProtected: sim2StandbyProtected);
}
