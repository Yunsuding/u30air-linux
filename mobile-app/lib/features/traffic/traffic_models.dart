const double kGibBytes = 1073741824.0;

int tInt(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num && v.isFinite) return v.round();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

double tDouble(dynamic v, [double fallback = 0]) {
  if (v is double) return v.isFinite ? v : fallback;
  if (v is num) return v.toDouble();
  if (v is String) {
    final p = double.tryParse(v.trim());
    return (p != null && p.isFinite) ? p : fallback;
  }
  return fallback;
}

String tStr(dynamic v) => v == null ? '' : v.toString().trim();

int? tStrictInt(dynamic v) {
  if (v is int) return v;
  if (v is double && v.isFinite && v == v.truncateToDouble()) return v.toInt();
  if (v is String) {
    final s = v.trim();
    if (RegExp(r'^-?[0-9]+$').hasMatch(s)) return int.tryParse(s);
  }
  return null;
}

double? tStrictDouble(dynamic v) {
  if (v is double) return v.isFinite ? v : null;
  if (v is int) return v.toDouble();
  if (v is String) {
    final p = double.tryParse(v.trim());
    return (p != null && p.isFinite) ? p : null;
  }
  return null;
}

double tRound2(double v) => (v * 100).round() / 100.0;

class TrafficDayEntry {
  const TrafficDayEntry({
    required this.date,
    required this.rxBytes,
    required this.txBytes,
  });

  final String date;
  final int rxBytes;
  final int txBytes;
  int get totalBytes => rxBytes + txBytes;

  factory TrafficDayEntry.fromJson(Map<String, dynamic> json) => TrafficDayEntry(
        date: tStr(json['date']),
        rxBytes: tInt(json['rx']),
        txBytes: tInt(json['tx']),
      );
}

class TrafficCardBinding {
  const TrafficCardBinding({
    required this.slot,
    required this.iccid,
    required this.iccidMasked,
    required this.iface,
    required this.nickname,
    required this.phone,
    required this.carrier,
    required this.resetDay,
    required this.capGb,
    required this.dailyGb,
    required this.warnPct,
    required this.overLimitAction,
    required this.trafficPending,
    required this.trafficArchivePending,
    required this.todayBytes,
    required this.cycleBytes,
    required this.capBytes,
    required this.dailyCapBytes,
    required this.daysLeft,
  });

  final int slot;
  /// Raw ICCID strictly for in-memory `sim.card_save` RPC; never written to ledger.
  final String iccid;
  final String iccidMasked;
  final String iface;
  final String nickname;
  final String phone;
  final String carrier;
  final int resetDay;
  final double capGb;
  final double dailyGb;
  final int warnPct;
  final String overLimitAction;
  final List<String> trafficPending;
  final bool trafficArchivePending;
  final int todayBytes;
  final int cycleBytes;
  final int capBytes;
  final int dailyCapBytes;
  final int daysLeft;

  static const Set<String> retryablePendingKeys = {
    'RESET_DAY',
    'CAP',
    'DAILY',
    'WARN',
    'CUT',
    'DAILY_CUT',
  };

  List<String> get retryablePending =>
      trafficPending.where(retryablePendingKeys.contains).toList();

  List<String> get unsupportedPending =>
      trafficPending.where((k) => !retryablePendingKeys.contains(k)).toList();

  double get usageRatio =>
      capBytes > 0 ? (cycleBytes / capBytes).clamp(0.0, 1.0) : 0.0;

  String get displayTitle {
    final name = nickname.isNotEmpty ? nickname : 'SIM $slot';
    final id = phone.isNotEmpty
        ? phone
        : (iccidMasked.isNotEmpty ? iccidMasked : 'ICCID 未读');
    return '$name · $id ($iface)';
  }

  TrafficCardBinding copyWith({
    List<String>? trafficPending,
    bool? trafficArchivePending,
    int? resetDay,
    double? capGb,
    double? dailyGb,
    int? warnPct,
    String? overLimitAction,
  }) {
    return TrafficCardBinding(
      slot: slot,
      iccid: iccid,
      iccidMasked: iccidMasked,
      iface: iface,
      nickname: nickname,
      phone: phone,
      carrier: carrier,
      resetDay: resetDay ?? this.resetDay,
      capGb: capGb ?? this.capGb,
      dailyGb: dailyGb ?? this.dailyGb,
      warnPct: warnPct ?? this.warnPct,
      overLimitAction: overLimitAction ?? this.overLimitAction,
      trafficPending: trafficPending ?? this.trafficPending,
      trafficArchivePending: trafficArchivePending ?? this.trafficArchivePending,
      todayBytes: todayBytes,
      cycleBytes: cycleBytes,
      capBytes: capBytes,
      dailyCapBytes: dailyCapBytes,
      daysLeft: daysLeft,
    );
  }
}

class TrafficLedgerState {
  const TrafficLedgerState({
    this.loading = false,
    this.busy = false,
    this.bindingVerified = false,
    this.card,
    this.days = const [],
    this.sim2StandbyProtected,
    this.dataVersion = 0,
    this.partialNotice,
    this.error,
    this.notice,
  });

  final bool loading;
  final bool busy;
  final bool bindingVerified;
  final TrafficCardBinding? card;
  final List<TrafficDayEntry> days;
  final bool? sim2StandbyProtected;
  final int dataVersion;
  final String? partialNotice;
  final String? error;
  final String? notice;

  TrafficLedgerState copyWith({
    bool? loading,
    bool? busy,
    bool? bindingVerified,
    TrafficCardBinding? card,
    bool clearCard = false,
    List<TrafficDayEntry>? days,
    bool? sim2StandbyProtected,
    bool clearStandby = false,
    int? dataVersion,
    String? partialNotice,
    bool clearPartialNotice = false,
    String? error,
    bool clearError = false,
    String? notice,
    bool clearNotice = false,
  }) {
    return TrafficLedgerState(
      loading: loading ?? this.loading,
      busy: busy ?? this.busy,
      bindingVerified: bindingVerified ?? this.bindingVerified,
      card: clearCard ? null : (card ?? this.card),
      days: days ?? this.days,
      sim2StandbyProtected:
          clearStandby ? null : (sim2StandbyProtected ?? this.sim2StandbyProtected),
      dataVersion: dataVersion ?? this.dataVersion,
      partialNotice:
          clearPartialNotice ? null : (partialNotice ?? this.partialNotice),
      error: clearError ? null : (error ?? this.error),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}

/// Merges a `partial` `sim.card_save` response into [card], validating that every
/// retryable pending field has an explicit, valid target value in [profile].
/// Sets `targetsValid: false` instead of falling back to stale values when missing.
({TrafficCardBinding card, bool targetsValid}) applyPartialTrafficProfile({
  required TrafficCardBinding card,
  required bool hasProfile,
  required Map<String, dynamic> profile,
  required Map<String, dynamic> data,
  required bool archiveFlagFromOutcome,
  required List<String> pendingFieldsFromOutcome,
}) {
  final mergedKeys = <String>{};
  if (profile['traffic_pending'] is List) {
    for (final item in profile['traffic_pending'] as List) {
      final key = tStr(item).toUpperCase();
      if (key.isNotEmpty) mergedKeys.add(key);
    }
  }
  var nextArchive =
      profile['traffic_archive_pending'] == true || archiveFlagFromOutcome;
  if (data['traffic_failed'] is Map) {
    for (final rawKey in (data['traffic_failed'] as Map).keys) {
      final key = tStr(rawKey).toUpperCase();
      if (key == 'ARCHIVE') {
        nextArchive = true;
      } else if (key.isNotEmpty) {
        mergedKeys.add(key);
      }
    }
  }
  if (mergedKeys.isEmpty) {
    for (final f in pendingFieldsFromOutcome) {
      final key = tStr(f).toUpperCase();
      if (key == 'ARCHIVE_PENDING' || key == 'ARCHIVE') {
        nextArchive = true;
      } else if (key.isNotEmpty) {
        mergedKeys.add(key);
      }
    }
  }
  final nextPending = List<String>.unmodifiable(mergedKeys.toList()..sort());
  if (!hasProfile) {
    return (
      card: card.copyWith(
        trafficPending: nextPending,
        trafficArchivePending: nextArchive,
      ),
      targetsValid: false,
    );
  }
  var targetsValid = true;
  var nextReset = card.resetDay;
  var nextCap = card.capGb;
  var nextDaily = card.dailyGb;
  var nextWarn = card.warnPct;
  var nextOver = card.overLimitAction;

  if (profile.containsKey('reset_day')) {
    final v = tStrictInt(profile['reset_day']);
    if (v != null && v >= 1 && v <= 31) {
      nextReset = v;
    } else if (mergedKeys.contains('RESET_DAY')) {
      targetsValid = false;
    }
  } else if (mergedKeys.contains('RESET_DAY')) {
    targetsValid = false;
  }

  if (profile.containsKey('cap_gb')) {
    final v = tStrictDouble(profile['cap_gb']);
    if (v != null && v >= 0 && v <= 9000000) {
      nextCap = v;
    } else if (mergedKeys.contains('CAP')) {
      targetsValid = false;
    }
  } else if (mergedKeys.contains('CAP')) {
    targetsValid = false;
  }

  if (profile.containsKey('daily_gb')) {
    final v = tStrictDouble(profile['daily_gb']);
    if (v != null && v >= 0 && v <= 9000000) {
      nextDaily = v;
    } else if (mergedKeys.contains('DAILY')) {
      targetsValid = false;
    }
  } else if (mergedKeys.contains('DAILY')) {
    targetsValid = false;
  }

  if (profile.containsKey('warn_pct')) {
    final v = tStrictInt(profile['warn_pct']);
    if (v != null && v >= 1 && v <= 100) {
      nextWarn = v;
    } else if (mergedKeys.contains('WARN')) {
      targetsValid = false;
    }
  } else if (mergedKeys.contains('WARN')) {
    targetsValid = false;
  }

  final needOver =
      mergedKeys.contains('CUT') || mergedKeys.contains('DAILY_CUT');
  if (profile.containsKey('over_limit_action')) {
    final a = tStr(profile['over_limit_action']);
    if (a == 'none' || a == 'cut_data' || a == 'switch_sim') {
      nextOver = a;
    } else if (needOver) {
      targetsValid = false;
    }
  } else if (needOver) {
    targetsValid = false;
  }

  return (
    card: card.copyWith(
      resetDay: nextReset,
      capGb: nextCap,
      dailyGb: nextDaily,
      warnPct: nextWarn,
      overLimitAction: nextOver,
      trafficPending: nextPending,
      trafficArchivePending: nextArchive,
    ),
    targetsValid: targetsValid,
  );
}
