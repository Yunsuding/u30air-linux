part of 'device_ops_controller.dart';

int? _dExactInt(dynamic v) {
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

int _dInt(dynamic v, [int fallback = 0]) => _dExactInt(v) ?? fallback;

bool? _dBoolOrNull(dynamic v) {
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

double _dDouble(dynamic v, [double fallback = 0]) {
  if (v is double) return v.isFinite ? v : fallback;
  if (v is num) return v.toDouble();
  if (v is String) {
    final parsed = double.tryParse(v.trim());
    return (parsed != null && parsed.isFinite) ? parsed : fallback;
  }
  return fallback;
}

String _dStr(dynamic v) => v == null ? '' : v.toString();

Map<String, dynamic> _dMap(dynamic v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return Map<String, dynamic>.from(v);
  return const {};
}

class Sim2StandbyInfo {
  const Sim2StandbyInfo({
    this.enabled,
    this.active,
    this.supported,
    this.radio = 'unknown',
    this.registration = '',
    this.registered,
    this.state = '',
  });

  final bool? enabled;
  final bool? active;
  final bool? supported;
  final String radio;
  final String registration;
  final bool? registered;
  final String state;

  bool get isProtected => active == true;

  bool get canToggle =>
      (supported == true || enabled == true) && enabled != null && active != null;

  static const Map<String, String> _stateLabels = {
    'starting': '正在启动副卡',
    'deferred': '等待主卡上线后启动副卡',
    'ready': '副卡通道就绪',
    'missing_sim': '未检测到副卡',
    'sms_unavailable': '副卡短信存储不可用，已保留主卡',
    'locked': '副卡已锁定',
    'radio_disabled': '副卡射频许可已关闭',
    'not_ready': '副卡尚未就绪',
    'not_cold': '本次不是正常开机，未启动双待',
    'broker_missing': '副卡通信通道不可用',
    'urc_missing': '短信事件通道未就绪，已保留主卡',
    'modes_unknown': '无法核实基带模式',
    'route_unknown': '无法核实数据路由',
    'radio_rejected': '基带未接受副卡射频设置',
    'timeout': '等待副卡超时',
    'primary_failed': '主卡启动失败',
    'primary_only': '当前仅启用主卡',
    'off': '双待已关闭',
    'pending': '设置等待下次正常开机生效',
  };

  String get stateLabel => _stateLabels[state] ?? '双待状态未知';

  String get radioLabel => radio == 'on'
      ? '已开启'
      : (radio == 'off' ? '已关闭' : '未知');

  String get registrationLabel => registration.isNotEmpty
      ? registration
      : (registered == true ? '已注册' : '未知');

  factory Sim2StandbyInfo.fromJson(Map<String, dynamic> json) {
    final rawRadio = _dStr(json['radio']).trim().toLowerCase();
    final radio = (rawRadio == 'on' || rawRadio == 'off') ? rawRadio : 'unknown';
    return Sim2StandbyInfo(
      enabled: _dBoolOrNull(json['enabled']),
      active: _dBoolOrNull(json['active']),
      supported: _dBoolOrNull(json['supported']),
      radio: radio,
      registration: _dStr(json['registration']).trim(),
      registered: _dBoolOrNull(json['registered']),
      state: _dStr(json['state']).trim(),
    );
  }
}

class SimSlotSummary {
  const SimSlotSummary({
    required this.slot,
    required this.label,
    required this.iface,
    required this.active,
    required this.cpin,
    required this.iccidMasked,
    required this.carrier,
    required this.nickname,
    required this.phone,
    required this.isEuicc,
    this.iccid = '',
    this.bootDefault = false,
    this.radioEnabled = true,
    this.volte = true,
    this.vonr = false,
    this.resetDay = 1,
    this.capGb = 0,
    this.dailyGb = 0,
    this.warnPct = 90,
    this.overLimitAction = 'none',
    this.trafficPending = const [],
    this.trafficArchivePending = false,
  });

  final int? slot;
  final String label;
  final String iface;
  final bool active;
  final String cpin;
  final String iccidMasked;
  final String carrier;
  final String nickname;
  final String phone;
  final bool isEuicc;

  /// Raw ICCID strictly for in-memory RPC binding; NEVER persist to PendingWriteStore.
  final String iccid;
  final bool bootDefault;
  final bool radioEnabled;
  final bool volte;
  final bool vonr;
  final int resetDay;
  final double capGb;
  final double dailyGb;
  final int warnPct;
  final String overLimitAction;
  final List<String> trafficPending;
  final bool trafficArchivePending;

  bool get isValidSlot => slot == 1 || slot == 2;

  String get title {
    final slotLabel = isValidSlot ? 'SIM $slot' : 'SIM ?';
    if (nickname.isNotEmpty) return '$slotLabel · $nickname';
    if (carrier.isNotEmpty) return '$slotLabel · $carrier';
    return slotLabel;
  }

  factory SimSlotSummary.fromJson(Map<String, dynamic> json) {
    final profile = _dMap(json['profile']);
    final parsedSlot = _dExactInt(json['slot']);
    final validSlot = (parsedSlot == 1 || parsedSlot == 2) ? parsedSlot : null;
    final rawLabel = _dStr(json['label']).trim();
    final rawPending = profile['traffic_pending'];
    final pending = rawPending is List
        ? List<String>.unmodifiable(
            rawPending
                .map((e) => _dStr(e).trim())
                .where((e) => e.isNotEmpty),
          )
        : const <String>[];
    final overAct = _dStr(profile['over_limit_action']).trim();
    return SimSlotSummary(
      slot: validSlot,
      label: rawLabel.isNotEmpty
          ? rawLabel
          : (validSlot != null ? 'SIM $validSlot' : '未知卡槽'),
      iface: _dStr(json['iface']),
      active: json['active'] == true,
      cpin: _dStr(json['cpin']),
      iccidMasked: _dStr(json['iccid_masked']),
      carrier: _dStr(json['carrier']),
      nickname: _dStr(profile['nickname']),
      phone: _dStr(profile['phone']),
      isEuicc: json['is_euicc'] == true,
      iccid: _dStr(json['iccid']).trim(),
      bootDefault: json['boot_default'] == true,
      radioEnabled: _dBoolOrNull(json['radio_enabled']) ?? true,
      volte: _dBoolOrNull(json['volte']) ?? true,
      vonr: json['vonr'] == true,
      resetDay: _dInt(profile['reset_day'], 1).clamp(1, 31),
      capGb: _dDouble(profile['cap_gb'], 0),
      dailyGb: _dDouble(profile['daily_gb'], 0),
      warnPct: _dInt(profile['warn_pct'], 90).clamp(1, 100),
      overLimitAction:
          (overAct == 'cut_data' || overAct == 'switch_sim') ? overAct : 'none',
      trafficPending: pending,
      trafficArchivePending: profile['traffic_archive_pending'] == true,
    );
  }
}

class WifiClientEntry {
  const WifiClientEntry({
    required this.mac,
    required this.ip,
    required this.name,
    required this.signal,
    required this.online,
    required this.blocked,
  });

  final String mac;
  final String ip;
  final String name;
  final int? signal;
  final bool online;
  final bool blocked;

  String get displayName =>
      name.isNotEmpty ? name : (ip.isNotEmpty ? ip : mac);

  factory WifiClientEntry.fromJson(Map<String, dynamic> json) {
    final rawSig = json['signal'];
    return WifiClientEntry(
      mac: _dStr(json['mac']).trim().toLowerCase(),
      ip: _dStr(json['live_ip']).isNotEmpty
          ? _dStr(json['live_ip'])
          : _dStr(json['ip']),
      name: _dStr(json['name']),
      signal: rawSig is num ? _dExactInt(rawSig) : null,
      online: json['online'] == true,
      blocked: json['blocked'] == true,
    );
  }
}

class StorageLogStatus {
  const StorageLogStatus({
    required this.totalBytes,
    required this.usedBytes,
    required this.availBytes,
    required this.usedPct,
    required this.journalBytes,
    required this.logcatBytes,
    required this.aptCacheBytes,
    required this.cleanableBytes,
    required this.lastCleanTime,
  });

  final int totalBytes;
  final int usedBytes;
  final int availBytes;
  final double usedPct;
  final int journalBytes;
  final int logcatBytes;
  final int aptCacheBytes;
  final int cleanableBytes;
  final String lastCleanTime;

  factory StorageLogStatus.fromJson(Map<String, dynamic> json) {
    final disk = _dMap(json['disk']);
    final logs = _dMap(json['logs']);
    final policy = _dMap(json['policy']);
    return StorageLogStatus(
      totalBytes: _dInt(disk['total_bytes']),
      usedBytes: _dInt(disk['used_bytes']),
      availBytes: _dInt(disk['avail_bytes']),
      usedPct: _dDouble(disk['used_pct']),
      journalBytes: _dInt(logs['journal_bytes']),
      logcatBytes: _dInt(logs['logcat_bytes']),
      aptCacheBytes: _dInt(logs['apt_cache_bytes']),
      cleanableBytes: _dInt(logs['total_cleanable_bytes']),
      lastCleanTime: _dStr(policy['last_clean_time']),
    );
  }
}

class DeviceOpsState {
  const DeviceOpsState({
    this.loading = false,
    this.busy = false,
    this.switchRunning = false,
    this.switchIsFlash = false,
    this.switchStatusUnknown = false,
    this.switchPhase = '',
    this.switchMsg = '',
    this.activeSlot,
    this.airplaneMode,
    this.wanUserDown,
    this.simSlots = const [],
    this.simKnown = false,
    this.sim2StandbyProtected,
    this.sim2Standby,
    this.clients = const [],
    this.wifiKnown = false,
    this.storage,
    this.storageKnown = false,
    this.btRunning = false,
    this.btEnabled = false,
    this.btKnown = false,
    this.vpnKnown = false,
    this.vpnRunning = false,
    this.vpnProfile = '',
    this.vowifiKnown = false,
    this.vowifiRunning = false,
    this.vowifiOnlineLines = 0,
    this.tailscaleKnown = false,
    this.tailscaleRunning = false,
    this.tailscaleIp = '',
    this.staleSections = const [],
    this.error,
    this.lastMessage,
  });

  final bool loading;
  final bool busy;
  final bool switchRunning;
  final bool switchIsFlash;
  final bool switchStatusUnknown;
  final String switchPhase;
  final String switchMsg;
  final int? activeSlot;
  final bool? airplaneMode;
  final bool? wanUserDown;
  final List<SimSlotSummary> simSlots;
  final bool simKnown;
  final bool? sim2StandbyProtected;
  final Sim2StandbyInfo? sim2Standby;
  final List<WifiClientEntry> clients;
  final bool wifiKnown;
  final StorageLogStatus? storage;
  final bool storageKnown;
  final bool btRunning;
  final bool btEnabled;
  final bool btKnown;
  final bool vpnKnown;
  final bool vpnRunning;
  final String vpnProfile;
  final bool vowifiKnown;
  final bool vowifiRunning;
  final int vowifiOnlineLines;
  final bool tailscaleKnown;
  final bool tailscaleRunning;
  final String tailscaleIp;
  final List<String> staleSections;
  final String? error;
  final String? lastMessage;

  DeviceOpsState copyWith({
    bool? loading,
    bool? busy,
    bool? switchRunning,
    bool? switchIsFlash,
    bool? switchStatusUnknown,
    String? switchPhase,
    String? switchMsg,
    int? activeSlot,
    bool clearActiveSlot = false,
    bool? airplaneMode,
    bool clearAirplaneMode = false,
    bool? wanUserDown,
    bool clearWanUserDown = false,
    List<SimSlotSummary>? simSlots,
    bool? simKnown,
    bool? sim2StandbyProtected,
    bool clearSim2Standby = false,
    Sim2StandbyInfo? sim2Standby,
    bool clearSim2StandbyInfo = false,
    List<WifiClientEntry>? clients,
    bool? wifiKnown,
    StorageLogStatus? storage,
    bool? storageKnown,
    bool? btRunning,
    bool? btEnabled,
    bool? btKnown,
    bool? vpnKnown,
    bool? vpnRunning,
    String? vpnProfile,
    bool? vowifiKnown,
    bool? vowifiRunning,
    int? vowifiOnlineLines,
    bool? tailscaleKnown,
    bool? tailscaleRunning,
    String? tailscaleIp,
    List<String>? staleSections,
    String? error,
    bool clearError = false,
    String? lastMessage,
    bool clearLastMessage = false,
  }) {
    return DeviceOpsState(
      loading: loading ?? this.loading,
      busy: busy ?? this.busy,
      switchRunning: switchRunning ?? this.switchRunning,
      switchIsFlash: switchIsFlash ?? this.switchIsFlash,
      switchStatusUnknown: switchStatusUnknown ?? this.switchStatusUnknown,
      switchPhase: switchPhase ?? this.switchPhase,
      switchMsg: switchMsg ?? this.switchMsg,
      activeSlot: clearActiveSlot ? null : (activeSlot ?? this.activeSlot),
      airplaneMode: clearAirplaneMode
          ? null
          : (airplaneMode ?? this.airplaneMode),
      wanUserDown: clearWanUserDown ? null : (wanUserDown ?? this.wanUserDown),
      simSlots: simSlots ?? this.simSlots,
      simKnown: simKnown ?? this.simKnown,
      sim2StandbyProtected: clearSim2Standby
          ? null
          : (sim2StandbyProtected ?? this.sim2StandbyProtected),
      sim2Standby: clearSim2StandbyInfo
          ? null
          : (sim2Standby ?? this.sim2Standby),
      clients: clients ?? this.clients,
      wifiKnown: wifiKnown ?? this.wifiKnown,
      storage: storage ?? this.storage,
      storageKnown: storageKnown ?? this.storageKnown,
      btRunning: btRunning ?? this.btRunning,
      btEnabled: btEnabled ?? this.btEnabled,
      btKnown: btKnown ?? this.btKnown,
      vpnKnown: vpnKnown ?? this.vpnKnown,
      vpnRunning: vpnRunning ?? this.vpnRunning,
      vpnProfile: vpnProfile ?? this.vpnProfile,
      vowifiKnown: vowifiKnown ?? this.vowifiKnown,
      vowifiRunning: vowifiRunning ?? this.vowifiRunning,
      vowifiOnlineLines: vowifiOnlineLines ?? this.vowifiOnlineLines,
      tailscaleKnown: tailscaleKnown ?? this.tailscaleKnown,
      tailscaleRunning: tailscaleRunning ?? this.tailscaleRunning,
      tailscaleIp: tailscaleIp ?? this.tailscaleIp,
      staleSections: staleSections ?? this.staleSections,
      error: clearError ? null : (error ?? this.error),
      lastMessage: clearLastMessage ? null : (lastMessage ?? this.lastMessage),
    );
  }
}
