import 'dart:math' as math;

Map<String, dynamic> jsonMap(dynamic raw) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) return Map<String, dynamic>.from(raw);
  return const {};
}

List<dynamic> jsonList(dynamic raw) {
  if (raw is List) return raw;
  return const [];
}

String jsonString(dynamic raw, {String fallback = ''}) {
  if (raw == null) return fallback;
  final s = raw.toString();
  return s.isEmpty ? fallback : s;
}

int? jsonInt(dynamic raw) {
  if (raw == null) return null;
  if (raw is int) return raw;
  if (raw is num) {
    if (!raw.isFinite) return null;
    return raw.toInt();
  }
  return int.tryParse(raw.toString().trim());
}

double? jsonDouble(dynamic raw) {
  if (raw == null) return null;
  if (raw is double) return raw.isFinite ? raw : null;
  if (raw is num) {
    final d = raw.toDouble();
    return d.isFinite ? d : null;
  }
  final parsed = double.tryParse(raw.toString().trim());
  return (parsed != null && parsed.isFinite) ? parsed : null;
}

bool jsonBool(dynamic raw, {bool fallback = false}) {
  if (raw == null) return fallback;
  if (raw is bool) return raw;
  if (raw is num) return raw != 0;
  final s = raw.toString().trim().toLowerCase();
  if (s == 'true' || s == '1' || s == 'yes' || s == 'on') return true;
  if (s == 'false' || s == '0' || s == 'no' || s == 'off') return false;
  return fallback;
}

bool? jsonBoolNullable(dynamic raw) {
  if (raw == null) return null;
  if (raw is bool) return raw;
  if (raw is num) return raw != 0;
  final s = raw.toString().trim().toLowerCase();
  if (s == 'true' || s == '1' || s == 'yes' || s == 'on') return true;
  if (s == 'false' || s == '0' || s == 'no' || s == 'off') return false;
  return null;
}

String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx++;
  }
  if (idx == 0) return '${value.toInt()} B';
  return value >= 100
      ? '${value.toStringAsFixed(0)} ${units[idx]}'
      : (value >= 10
          ? '${value.toStringAsFixed(1)} ${units[idx]}'
          : '${value.toStringAsFixed(2)} ${units[idx]}');
}

String formatRate(double bytesPerSec) {
  if (!bytesPerSec.isFinite || bytesPerSec <= 0) return '0 B/s';
  if (bytesPerSec < 1024) return '${bytesPerSec.toStringAsFixed(0)} B/s';
  final kb = bytesPerSec / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(kb >= 100 ? 0 : 1)} KB/s';
  final mb = kb / 1024;
  return '${mb.toStringAsFixed(mb >= 100 ? 0 : 2)} MB/s';
}

String formatUptime(int seconds) {
  if (seconds <= 0) return '--';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final mins = (seconds % 3600) ~/ 60;
  if (days > 0) return '$days天$hours时';
  if (hours > 0) return '$hours时$mins分';
  return '$mins分';
}

class ThermalSensorReading {
  const ThermalSensorReading({
    required this.id,
    required this.name,
    this.sub = '',
    this.tempC,
    this.source = '',
    this.lastValidAt,
  });

  final String id;
  final String name;
  final String sub;
  final double? tempC;
  final String source;
  final int? lastValidAt;

  String get shortLabel {
    switch (id) {
      case 'soc':
        return 'SoC';
      case 'cpu_big':
        return '大核';
      case 'cpu_lit':
        return '小核';
      case 'modem':
        return '5G 基带';
      case 'pa':
        return '射频功放';
      case 'battery':
        return '电池';
      case 'charger':
        return '充电芯片';
      case 'board':
        return '主板';
      default:
        return name;
    }
  }

  factory ThermalSensorReading.fromJson(Map<String, dynamic> json) {
    return ThermalSensorReading(
      id: jsonString(json['id']),
      name: jsonString(json['name'], fallback: jsonString(json['id'])),
      sub: jsonString(json['sub']),
      tempC: jsonDouble(json['temp']),
      source: jsonString(json['source']),
      lastValidAt: jsonInt(json['last_valid_at']),
    );
  }
}

class ThermalSummary {
  const ThermalSummary({
    this.maxTemp,
    this.level = 'unknown',
    this.levelText = '未知',
    this.sensors = const [],
  });

  final double? maxTemp;
  final String level;
  final String levelText;
  final List<ThermalSensorReading> sensors;

  ThermalSensorReading? sensorById(String id) {
    for (final s in sensors) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Four key temperature sensors shown compactly on the Overview dashboard:
  /// SoC core, 5G modem, RF PA, and battery. Falls back to available readings.
  List<ThermalSensorReading> get overviewHighlights {
    const preferredOrder = ['soc', 'modem', 'pa', 'battery'];
    final out = <ThermalSensorReading>[];
    for (final id in preferredOrder) {
      final hit = sensorById(id);
      if (hit != null) out.add(hit);
    }
    if (out.isNotEmpty) return out;
    return sensors.take(4).toList();
  }

  factory ThermalSummary.fromJson(Map<String, dynamic> json) {
    final sensors = <ThermalSensorReading>[];
    for (final raw in jsonList(json['sensors'])) {
      if (raw is Map) {
        sensors.add(
          ThermalSensorReading.fromJson(Map<String, dynamic>.from(raw)),
        );
      }
    }
    return ThermalSummary(
      maxTemp: jsonDouble(json['max_temp']),
      level: jsonString(json['level'], fallback: 'unknown'),
      levelText: jsonString(json['level_text'], fallback: '未知'),
      sensors: List<ThermalSensorReading>.unmodifiable(sensors),
    );
  }
}

class BatteryDetails {
  const BatteryDetails({
    this.capacity,
    this.plugged,
    this.charging = false,
    this.state = 'unknown',
    this.statusText = '充电状态未知',
    this.detailText = '',
    this.chargeLimit = 100,
    this.resumeBelow = 0,
    this.saverBelow = 20,
    this.manualPause = false,
    this.fullOnce = false,
    this.autoDrainEnabled = true,
    this.hizActive,
    this.controlVerified = false,
    this.switchEnabled,
    this.voltageV,
    this.currentMa,
    this.powerMw,
    this.inputLimitMa,
    this.chargeCurrentLimitMa,
    this.usbType = '',
    this.temperatureC,
    this.sohPct,
    this.chargeFullMah,
    this.chargeDesignMah,
    this.thermal = const ThermalSummary(),
  });

  final int? capacity;
  final bool? plugged;
  final bool charging;
  final String state;
  final String statusText;
  final String detailText;
  final int chargeLimit;
  final int resumeBelow;
  final int saverBelow;
  final bool manualPause;
  final bool fullOnce;
  final bool autoDrainEnabled;
  final bool? hizActive;
  final bool controlVerified;
  final bool? switchEnabled;
  final double? voltageV;
  final int? currentMa;
  final double? powerMw;
  final int? inputLimitMa;
  final int? chargeCurrentLimitMa;
  final String usbType;
  final double? temperatureC;
  final double? sohPct;
  final int? chargeFullMah;
  final int? chargeDesignMah;
  final ThermalSummary thermal;

  bool get isZeroCycleBypass =>
      plugged == true && currentMa != null && currentMa!.abs() <= 2 && !charging;

  factory BatteryDetails.fromJson(Map<String, dynamic> json) {
    final thermalJson = jsonMap(json['thermal']);
    return BatteryDetails(
      capacity: jsonInt(json['capacity']),
      plugged: jsonBoolNullable(json['plugged']),
      charging: jsonBool(json['charging']),
      state: jsonString(json['state'], fallback: 'unknown'),
      statusText: jsonString(json['status_text'], fallback: '充电状态未知'),
      detailText: jsonString(json['detail_text']),
      chargeLimit: jsonInt(json['charge_limit']) ?? 100,
      resumeBelow: jsonInt(json['resume_below']) ?? 0,
      saverBelow: jsonInt(json['saver_below']) ?? 20,
      manualPause: jsonBool(json['manual_pause']),
      fullOnce: jsonBool(json['full_once']),
      autoDrainEnabled: json['auto_drain_enabled'] != false,
      hizActive: jsonBoolNullable(json['hiz_active']),
      controlVerified: jsonBool(json['control_verified']),
      switchEnabled: jsonBoolNullable(json['switch_enabled']),
      voltageV: jsonDouble(json['voltage_v']),
      currentMa: jsonInt(json['current_ma']),
      powerMw: jsonDouble(json['power_mw']),
      inputLimitMa: jsonInt(json['input_limit_ma']),
      chargeCurrentLimitMa: jsonInt(json['charge_current_limit_ma']),
      usbType: jsonString(json['usb_type']),
      temperatureC: jsonDouble(json['temperature_c']) ?? jsonDouble(json['temp_c']),
      sohPct: jsonDouble(json['soh_pct']),
      chargeFullMah: jsonInt(json['charge_full_mah']),
      chargeDesignMah: jsonInt(json['charge_design_mah']),
      thermal: ThermalSummary.fromJson(thermalJson),
    );
  }
}

class RealtimeNetSample {
  const RealtimeNetSample({
    this.iface = '',
    this.simSlot = 1,
    this.rxRateBytesPerSec = 0,
    this.txRateBytesPerSec = 0,
    this.rxBytes = 0,
    this.txBytes = 0,
    required this.sampledAt,
  });

  final String iface;
  final int simSlot;
  final double rxRateBytesPerSec;
  final double txRateBytesPerSec;
  final int rxBytes;
  final int txBytes;
  final DateTime sampledAt;

  factory RealtimeNetSample.fromJson(Map<String, dynamic> json) {
    return RealtimeNetSample(
      iface: jsonString(json['iface']),
      simSlot: jsonInt(json['sim_slot']) ?? 1,
      rxRateBytesPerSec: math.max(0, jsonDouble(json['rx_rate']) ?? 0),
      txRateBytesPerSec: math.max(0, jsonDouble(json['tx_rate']) ?? 0),
      rxBytes: math.max(0, jsonInt(json['rx_bytes']) ?? 0),
      txBytes: math.max(0, jsonInt(json['tx_bytes']) ?? 0),
      sampledAt: DateTime.now(),
    );
  }
}

class CellularQosInfo {
  const CellularQosInfo({
    this.simSlot = 1,
    this.iface = '',
    this.connected = false,
    this.operatorCode = '',
    this.operatorName = '',
    this.rat = '',
    this.band = '',
    this.qci,
    this.rsrp,
    this.rsrq,
    this.sinr,
    this.dlRateStr = '',
    this.ulRateStr = '',
  });

  final int simSlot;
  final String iface;
  final bool connected;
  final String operatorCode;
  final String operatorName;
  final String rat;
  final String band;
  final int? qci;
  final double? rsrp;
  final double? rsrq;
  final double? sinr;
  final String dlRateStr;
  final String ulRateStr;

  factory CellularQosInfo.fromJson(Map<String, dynamic> json) {
    return CellularQosInfo(
      simSlot: jsonInt(json['sim_slot']) ?? 1,
      iface: jsonString(json['iface']),
      connected: jsonBool(json['connected']),
      operatorCode: jsonString(json['operator']),
      operatorName: jsonString(json['operator_name'], fallback: jsonString(json['operator'])),
      rat: jsonString(json['rat']),
      band: jsonString(json['band']),
      qci: jsonInt(json['qci']),
      rsrp: jsonDouble(json['rsrp']),
      rsrq: jsonDouble(json['rsrq']),
      sinr: jsonDouble(json['sinr']),
      dlRateStr: jsonString(json['dl_rate_str']),
      ulRateStr: jsonString(json['ul_rate_str']),
    );
  }
}

class CellularIpInfo {
  const CellularIpInfo({
    this.simSlot = 1,
    this.iface = '',
    this.ipv4 = '',
    this.ipv6 = '',
    this.publicIpv4 = '',
  });

  final int simSlot;
  final String iface;
  final String ipv4;
  final String ipv6;
  final String publicIpv4;

  factory CellularIpInfo.fromJson(Map<String, dynamic> json) {
    return CellularIpInfo(
      simSlot: jsonInt(json['sim_slot']) ?? 1,
      iface: jsonString(json['iface']),
      ipv4: jsonString(json['ipv4']),
      ipv6: jsonString(json['ipv6']),
      publicIpv4: jsonString(json['public_ipv4']),
    );
  }
}

class TrafficSummary {
  const TrafficSummary({
    this.todayRxBytes = 0,
    this.todayTxBytes = 0,
    this.cycleUsedBytes = 0,
    this.daysLeft = 0,
    this.capBytes = 0,
    this.warnPct = 80,
  });

  final int todayRxBytes;
  final int todayTxBytes;
  final int cycleUsedBytes;
  final int daysLeft;
  final int capBytes;
  final int warnPct;

  int get todayTotalBytes => todayRxBytes + todayTxBytes;

  double get usageRatio {
    if (capBytes <= 0) return 0;
    return (cycleUsedBytes / capBytes).clamp(0.0, 1.0);
  }

  double get usagePercent {
    if (capBytes <= 0) return 0;
    return (cycleUsedBytes / capBytes) * 100.0;
  }

  bool get isOverWarn => capBytes > 0 && usagePercent >= warnPct;
  bool get isOverCap => capBytes > 0 && cycleUsedBytes >= capBytes;

  factory TrafficSummary.fromJson(Map<String, dynamic> json) {
    final today = jsonMap(json['today']);
    final cycle = jsonMap(json['cycle']);
    final cap = jsonMap(json['cap']);
    return TrafficSummary(
      todayRxBytes: math.max(0, jsonInt(today['rx']) ?? 0),
      todayTxBytes: math.max(0, jsonInt(today['tx']) ?? 0),
      cycleUsedBytes: math.max(0, jsonInt(cycle['used']) ?? 0),
      daysLeft: math.max(0, jsonInt(cycle['days_left']) ?? 0),
      capBytes: math.max(0, jsonInt(cap['bytes']) ?? 0),
      warnPct: (jsonInt(cap['warn']) ?? 80).clamp(1, 100),
    );
  }
}

class TailscaleSummary {
  const TailscaleSummary({
    this.installed = false,
    this.running = false,
    this.ip = '',
  });

  final bool installed;
  final bool running;
  final String ip;

  factory TailscaleSummary.fromJson(Map<String, dynamic> json) {
    return TailscaleSummary(
      installed: jsonBool(json['installed']),
      running: jsonBool(json['running']),
      ip: jsonString(json['ip']),
    );
  }
}

class OverviewSnapshot {
  const OverviewSnapshot({
    this.panelVersion = '',
    this.systemVersion = '',
    this.hostname = '',
    this.uptimeSec = 0,
    this.memTotalKb = 0,
    this.memAvailKb = 0,
    this.activeSimSlot = 1,
    this.wifiClientsCount = 0,
    this.realtime,
    this.cellularQos = const CellularQosInfo(),
    this.cellularIp = const CellularIpInfo(),
    this.battery = const BatteryDetails(),
    this.thermal = const ThermalSummary(),
    this.traffic = const TrafficSummary(),
    this.tailscale = const TailscaleSummary(),
    this.cpuEcoActive,
  });

  final String panelVersion;
  final String systemVersion;
  final String hostname;
  final int uptimeSec;
  final int memTotalKb;
  final int memAvailKb;
  final int activeSimSlot;
  final int wifiClientsCount;
  final RealtimeNetSample? realtime;
  final CellularQosInfo cellularQos;
  final CellularIpInfo cellularIp;
  final BatteryDetails battery;
  final ThermalSummary thermal;
  final TrafficSummary traffic;
  final TailscaleSummary tailscale;
  final bool? cpuEcoActive;

  int get memUsedKb => math.max(0, memTotalKb - memAvailKb);
  double get memUsedRatio => memTotalKb > 0 ? (memUsedKb / memTotalKb).clamp(0.0, 1.0) : 0;

  OverviewSnapshot copyWith({
    BatteryDetails? battery,
    ThermalSummary? thermal,
    RealtimeNetSample? realtime,
    bool? cpuEcoActive,
  }) {
    return OverviewSnapshot(
      panelVersion: panelVersion,
      systemVersion: systemVersion,
      hostname: hostname,
      uptimeSec: uptimeSec,
      memTotalKb: memTotalKb,
      memAvailKb: memAvailKb,
      activeSimSlot: activeSimSlot,
      wifiClientsCount: wifiClientsCount,
      realtime: realtime ?? this.realtime,
      cellularQos: cellularQos,
      cellularIp: cellularIp,
      battery: battery ?? this.battery,
      thermal: thermal ?? this.thermal,
      traffic: traffic,
      tailscale: tailscale,
      cpuEcoActive: cpuEcoActive ?? this.cpuEcoActive,
    );
  }

  factory OverviewSnapshot.fromJson(Map<String, dynamic> json) {
    final data = jsonMap(json['data']);
    final mem = jsonMap(json['memory']).isNotEmpty ? jsonMap(json['memory']) : jsonMap(data['memory']);
    final topTraffic = jsonMap(json['traffic']);
    final trafficJson = topTraffic.isNotEmpty ? topTraffic : jsonMap(data['traffic']);
    final battery = BatteryDetails.fromJson(jsonMap(json['battery_details']));
    final thermalDetails = jsonMap(json['thermal_details']);
    final thermal = thermalDetails.isNotEmpty
        ? ThermalSummary.fromJson(thermalDetails)
        : battery.thermal;
    final rawRealtime = jsonMap(json['realtime']);
    final rawPerf = jsonMap(json['perf']);

    return OverviewSnapshot(
      panelVersion: jsonString(json['panel_version']),
      systemVersion: jsonString(json['system_version']),
      hostname: jsonString(json['hostname'], fallback: jsonString(data['hostname'])),
      uptimeSec: jsonInt(json['uptime']) ?? jsonInt(data['uptime']) ?? 0,
      memTotalKb: jsonInt(mem['total_kb']) ?? 0,
      memAvailKb: jsonInt(mem['avail_kb']) ?? 0,
      activeSimSlot: jsonInt(json['active_sim_slot']) ?? 1,
      wifiClientsCount: jsonInt(json['wifi_clients_count']) ?? 0,
      realtime: rawRealtime.isNotEmpty ? RealtimeNetSample.fromJson(rawRealtime) : null,
      cellularQos: CellularQosInfo.fromJson(jsonMap(json['cellular_qos'])),
      cellularIp: CellularIpInfo.fromJson(jsonMap(json['cellular_ip'])),
      battery: battery,
      thermal: thermal,
      traffic: TrafficSummary.fromJson(trafficJson),
      tailscale: TailscaleSummary.fromJson(jsonMap(json['tailscale'])),
      cpuEcoActive: jsonBoolNullable(rawPerf['cpu_eco_active']),
    );
  }
}

class SimSwitchStatus {
  const SimSwitchStatus({
    this.activeSlot = 1,
    this.running = false,
    this.phase = 'idle',
    this.ok,
    this.actualSlot,
    this.elapsedSec = 0,
    this.msg = '',
    this.error = '',
  });

  final int activeSlot;
  final bool running;
  final String phase;
  final bool? ok;
  final int? actualSlot;
  final int elapsedSec;
  final String msg;
  final String error;

  factory SimSwitchStatus.fromJson(Map<String, dynamic> json) {
    final sw = jsonMap(json['switch']);
    return SimSwitchStatus(
      activeSlot: jsonInt(json['active_slot']) ?? 1,
      running: jsonBool(sw['running']),
      phase: jsonString(sw['phase'], fallback: 'idle'),
      ok: jsonBoolNullable(sw['ok']),
      actualSlot: jsonInt(sw['actual_slot']),
      elapsedSec: jsonInt(sw['elapsed_s']) ?? 0,
      msg: jsonString(sw['msg']),
      error: jsonString(sw['error']),
    );
  }
}

class PerfStatusInfo {
  const PerfStatusInfo({
    this.rpsEnabled = true,
    this.rpsMask = 'e',
    this.swappiness = 20,
    this.cpuEcoActive,
    this.cpuEcoRequested = false,
    this.cpu7Online,
    this.bigClusterMaxMhz,
    this.mihomoCpus = '4-7',
    this.mihomoRssMb,
  });

  final bool rpsEnabled;
  final String rpsMask;
  final int swappiness;
  final bool? cpuEcoActive;
  final bool cpuEcoRequested;
  final bool? cpu7Online;
  final int? bigClusterMaxMhz;
  final String mihomoCpus;
  final double? mihomoRssMb;

  factory PerfStatusInfo.fromJson(Map<String, dynamic> json) {
    return PerfStatusInfo(
      rpsEnabled: json['rps_enabled'] != false,
      rpsMask: jsonString(json['rps_mask'], fallback: 'e'),
      swappiness: jsonInt(json['swappiness']) ?? 20,
      cpuEcoActive: jsonBoolNullable(json['cpu_eco_active']),
      cpuEcoRequested: jsonBool(json['cpu_eco_requested']),
      cpu7Online: jsonBoolNullable(json['cpu7_online']),
      bigClusterMaxMhz: jsonInt(json['big_cluster_max_mhz']),
      mihomoCpus: jsonString(json['mihomo_cpus'], fallback: '4-7'),
      mihomoRssMb: jsonDouble(json['mihomo_rss_mb']),
    );
  }
}

class PowerPolicyConfig {
  const PowerPolicyConfig({
    this.chargeTo = 100,
    this.resumeAt = 0,
    this.saverBelow = 20,
    this.fullOnce = false,
    this.chargePause = false,
    this.powerOnCharger = false,
    this.batteryWifiIdle = 10,
    this.pluggedWifiIdle = 0,
    this.saverWifiIdle = 5,
    this.autoDrainEnabled = true,
    this.hizActive,
    this.hizStopPending = false,
    this.perf = const PerfStatusInfo(),
  });

  final int chargeTo;
  final int resumeAt;
  final int saverBelow;
  final bool fullOnce;
  final bool chargePause;
  final bool powerOnCharger;
  final int batteryWifiIdle;
  final int pluggedWifiIdle;
  final int saverWifiIdle;
  final bool autoDrainEnabled;
  final bool? hizActive;
  final bool hizStopPending;
  final PerfStatusInfo perf;

  bool get hizNow => hizStopPending || hizActive == true;

  factory PowerPolicyConfig.fromJson(Map<String, dynamic> json) {
    final conf = jsonMap(json['conf']).isNotEmpty ? jsonMap(json['conf']) : json;
    final chargeTo = jsonInt(conf['CHARGE_TO']) ?? jsonInt(json['charge_to']) ?? 100;
    final rawResume = jsonInt(conf['RESUME_AT']) ?? jsonInt(json['resume_at']) ?? 0;
    final resumeAt = (rawResume > 0 && rawResume < chargeTo)
        ? rawResume
        : math.max(0, chargeTo - 5);
    return PowerPolicyConfig(
      chargeTo: chargeTo.clamp(50, 100),
      resumeAt: resumeAt.clamp(0, 99),
      saverBelow: (jsonInt(conf['SAVER_BELOW']) ?? jsonInt(json['saver_below']) ?? 20).clamp(5, 50),
      fullOnce: jsonBool(conf['FULL_ONCE'] ?? json['full_once']),
      chargePause: jsonBool(conf['CHARGE_PAUSE'] ?? json['charge_pause']),
      powerOnCharger: jsonBool(conf['POWER_ON_CHARGER'] ?? json['power_on_charger']),
      batteryWifiIdle: math.max(0, jsonInt(conf['battery_WIFI_IDLE'] ?? json['battery_wifi_idle']) ?? 10),
      pluggedWifiIdle: math.max(0, jsonInt(conf['plugged_WIFI_IDLE'] ?? json['plugged_wifi_idle']) ?? 0),
      saverWifiIdle: math.max(0, jsonInt(conf['saver_WIFI_IDLE'] ?? json['saver_wifi_idle']) ?? 5),
      autoDrainEnabled: json['auto_drain_enabled'] != false,
      hizActive: jsonBoolNullable(json['hiz_active']),
      hizStopPending: jsonBool(json['hiz_stop_pending']),
      perf: PerfStatusInfo.fromJson(jsonMap(json['perf'])),
    );
  }
}

class PowerCpuSnapshot {
  const PowerCpuSnapshot({
    this.battery,
    this.policy,
    this.cpuProfile,
    this.zramEnabled,
    this.ledMode = 'on',
  });

  final BatteryDetails? battery;
  final PowerPolicyConfig? policy;
  final String? cpuProfile;
  final bool? zramEnabled;
  final String ledMode;

  PowerCpuSnapshot copyWith({
    BatteryDetails? battery,
    PowerPolicyConfig? policy,
    String? cpuProfile,
    bool? zramEnabled,
    String? ledMode,
  }) {
    return PowerCpuSnapshot(
      battery: battery ?? this.battery,
      policy: policy ?? this.policy,
      cpuProfile: cpuProfile ?? this.cpuProfile,
      zramEnabled: zramEnabled ?? this.zramEnabled,
      ledMode: ledMode ?? this.ledMode,
    );
  }
}

String? parseCpuProfile(Map<String, dynamic> json) {
  final cpu = jsonMap(json['cpu']).isNotEmpty ? jsonMap(json['cpu']) : json;
  final profile = jsonString(cpu['profile']);
  if (profile == 'performance' || profile == 'saving' || profile == 'balanced') {
    return profile;
  }
  final gov = jsonString(cpu['governor']);
  if (gov == 'performance') {
    return 'performance';
  }
  if (gov == 'powersave') {
    return 'saving';
  }
  if (gov == 'schedutil' || gov == 'ondemand' || gov == 'balanced') {
    return 'balanced';
  }
  return null;
}

String parseLedMode(Map<String, dynamic> json) {
  final settings = jsonMap(json['settings']);
  final nestedLed = jsonMap(json['led']);
  final led = settings.isNotEmpty
      ? settings
      : (nestedLed.isNotEmpty ? nestedLed : json);
  final rawMode = jsonString(led['mode']);
  if (rawMode == 'off' || rawMode == 'breath' || rawMode == 'on') {
    return rawMode;
  }
  final flags = [led['network'], led['wifi'], led['battery']];
  if (flags.every((v) => v is bool)) {
    final boolFlags = flags.cast<bool>();
    final timeout = jsonInt(led['timeout']) ?? jsonInt(json['timeout']) ?? 0;
    final allOn = boolFlags.every((v) => v);
    final allOff = boolFlags.every((v) => !v);
    if (allOff && timeout == 0) return 'off';
    if (allOn && timeout == 0) return 'on';
    if (allOn && timeout == 60) return 'breath';
    return 'custom';
  }
  return 'on';
}
