import 'dart:math' as math;

import 'overview_models.dart';

class VpnUiMeta {
  const VpnUiMeta({
    this.overlayActive = false,
    this.defaultGroup = 'PROXY',
    this.quickGroups = const [],
    this.groupIcons = const {},
    this.groupSubtitles = const {},
    this.lanTitle = '',
    this.lanDefaultBadge = '',
    this.vpnSubtitle = '',
    this.profileLabel = '',
  });

  final bool overlayActive;
  final String defaultGroup;
  final List<String> quickGroups;
  final Map<String, String> groupIcons;
  final Map<String, String> groupSubtitles;
  final String lanTitle;
  final String lanDefaultBadge;
  final String vpnSubtitle;
  final String profileLabel;

  String iconFor(String group) {
    final mapped = groupIcons[group];
    if (mapped != null && mapped.isNotEmpty) return mapped;
    if (group == 'DIRECT') return '⚡';
    return '🌐';
  }

  factory VpnUiMeta.fromJson(Map<String, dynamic> json) {
    final icons = <String, String>{};
    jsonMap(json['group_icons']).forEach((k, v) {
      if (v != null && v.toString().isNotEmpty) icons[k] = v.toString();
    });
    final subtitles = <String, String>{};
    jsonMap(json['group_subtitles']).forEach((k, v) {
      if (v != null && v.toString().isNotEmpty) subtitles[k] = v.toString();
    });
    final quick = <String>[];
    for (final item in jsonList(json['quick_groups'])) {
      final s = item?.toString().trim() ?? '';
      if (s.isNotEmpty && !quick.contains(s)) quick.add(s);
    }
    return VpnUiMeta(
      overlayActive: jsonBool(json['overlay_active']),
      defaultGroup: jsonString(json['default_group'], fallback: 'PROXY'),
      quickGroups: List<String>.unmodifiable(quick),
      groupIcons: Map<String, String>.unmodifiable(icons),
      groupSubtitles: Map<String, String>.unmodifiable(subtitles),
      lanTitle: jsonString(json['lan_title']),
      lanDefaultBadge: jsonString(json['lan_default_badge']),
      vpnSubtitle: jsonString(json['vpn_subtitle']),
      profileLabel: jsonString(json['profile_label']),
    );
  }
}

class VpnStatusInfo {
  const VpnStatusInfo({
    this.enabled = false,
    this.running = false,
    this.killSwitchEnabled = false,
    this.profileId = 'mihomo',
    this.profileName = '',
    this.profileType = 'mihomo',
    this.engineName = 'mihomo',
    this.tunnelIface = 'tun',
    this.tunnelUp = false,
    this.exitIp = '',
    this.uiMeta = const VpnUiMeta(),
  });

  final bool enabled;
  final bool running;
  final bool killSwitchEnabled;
  final String profileId;
  final String profileName;
  final String profileType;
  final String engineName;
  final String tunnelIface;
  final bool tunnelUp;
  final String exitIp;
  final VpnUiMeta uiMeta;

  String get displayProfileLabel {
    if (profileId == 'mihomo' && uiMeta.profileLabel.isNotEmpty) {
      return uiMeta.profileLabel;
    }
    final name = profileName.isNotEmpty ? profileName : profileId;
    return '$name ($profileType)';
  }

  factory VpnStatusInfo.fromJson(Map<String, dynamic> json) {
    final s = jsonMap(json['status']);
    final profile = jsonMap(s['profile']);
    final ks = jsonMap(s['kill_switch']);
    final tunnel = jsonMap(s['tunnel']);
    final rawEngine = s['engine'];
    final engineName = rawEngine is Map
        ? jsonString(rawEngine['name'], fallback: 'mihomo')
        : jsonString(rawEngine, fallback: 'mihomo');
    return VpnStatusInfo(
      enabled: jsonBool(s['enabled']),
      running: jsonBool(s['running']),
      killSwitchEnabled: jsonBool(ks['setting']),
      profileId: jsonString(profile['id'], fallback: 'mihomo'),
      profileName: jsonString(profile['name']),
      profileType: jsonString(profile['type'], fallback: 'mihomo'),
      engineName: engineName,
      tunnelIface: jsonString(tunnel['iface'], fallback: 'tun'),
      tunnelUp: jsonBool(tunnel['up']),
      exitIp: jsonString(s['exit_ip']),
      uiMeta: VpnUiMeta.fromJson(jsonMap(json['ui_meta'])),
    );
  }
}

enum VpnNodeDelayStatus {
  untested,
  testing,
  ok,
  timeout,
  failed,
}

VpnNodeDelayStatus _inferDelayStatus({
  required bool testing,
  required bool tested,
  required int? delayMs,
}) {
  if (testing) return VpnNodeDelayStatus.testing;
  if (delayMs != null && delayMs > 0) return VpnNodeDelayStatus.ok;
  return tested ? VpnNodeDelayStatus.timeout : VpnNodeDelayStatus.untested;
}

class VpnNodeItem {
  const VpnNodeItem({
    required this.name,
    this.type = '',
    this.udp = false,
    this.xudp = false,
    this.udpCap = '',
    this.typeLabel = '',
    this.delayMs,
    this.tested = false,
    this.testing = false,
    VpnNodeDelayStatus? delayStatus,
    this.delayError,
  }) : _delayStatus = delayStatus;

  final String name;
  final String type;
  final bool udp;
  final bool xudp;
  final String udpCap;
  final String typeLabel;

  /// Strictly `null` on timeout, failure, or untested; `1` for `DIRECT`.
  final int? delayMs;
  final bool tested;
  final bool testing;
  final VpnNodeDelayStatus? _delayStatus;
  final String? delayError;

  VpnNodeDelayStatus get delayStatus =>
      _delayStatus ??
      _inferDelayStatus(testing: testing, tested: tested, delayMs: delayMs);

  VpnNodeItem copyWith({
    int? delayMs,
    bool clearDelay = false,
    bool? tested,
    bool? testing,
    VpnNodeDelayStatus? delayStatus,
    String? delayError,
    bool clearDelayError = false,
  }) {
    final nextDelay = clearDelay ? null : (delayMs ?? this.delayMs);
    final nextTested = tested ?? this.tested;
    final nextTesting = testing ?? this.testing;
    final changedDelayFields = clearDelay ||
        delayMs != null ||
        tested != null ||
        testing != null;
    final resolvedStatus = delayStatus ??
        (changedDelayFields
            ? _inferDelayStatus(
                testing: nextTesting,
                tested: nextTested,
                delayMs: nextDelay,
              )
            : _delayStatus);
    return VpnNodeItem(
      name: name,
      type: type,
      udp: udp,
      xudp: xudp,
      udpCap: udpCap,
      typeLabel: typeLabel,
      delayMs: nextDelay,
      tested: nextTested,
      testing: nextTesting,
      delayStatus: resolvedStatus,
      delayError: clearDelayError ? null : (delayError ?? this.delayError),
    );
  }

  factory VpnNodeItem.fromJson(Map<String, dynamic> json) {
    final rawDelay = jsonInt(json['delay']);
    final normalizedDelay = (rawDelay != null && rawDelay > 0) ? rawDelay : null;
    final xudp = jsonBool(json['xudp']);
    final udp = jsonBool(json['udp']);
    final udpCap = jsonString(
      json['udp_cap'],
      fallback: xudp ? 'xudp' : (udp ? 'udp' : ''),
    );
    final type = jsonString(json['type']);
    final tested = jsonBool(json['tested']);
    final rawErr = jsonString(json['delay_error']).trim();
    final isTimeout =
        rawErr.isEmpty ||
        rawErr.toLowerCase().contains('timeout') ||
        rawErr.toLowerCase().contains('timed out') ||
        rawErr.contains('超时');
    final status = normalizedDelay != null
        ? VpnNodeDelayStatus.ok
        : (tested
            ? (isTimeout ? VpnNodeDelayStatus.timeout : VpnNodeDelayStatus.failed)
            : VpnNodeDelayStatus.untested);
    return VpnNodeItem(
      name: jsonString(json['name']),
      type: type,
      udp: udp,
      xudp: xudp,
      udpCap: udpCap,
      typeLabel: jsonString(json['type_label'], fallback: type),
      delayMs: normalizedDelay,
      tested: tested,
      delayStatus: status,
      delayError: rawErr.isEmpty ? null : rawErr,
    );
  }
}

class VpnGroupInfo {
  const VpnGroupInfo({
    required this.name,
    this.nodes = const [],
    this.actual = '',
    this.selected = '',
  });

  final String name;
  final List<VpnNodeItem> nodes;
  final String actual;
  final String selected;

  VpnGroupInfo copyWith({
    List<VpnNodeItem>? nodes,
    String? actual,
    String? selected,
  }) {
    return VpnGroupInfo(
      name: name,
      nodes: nodes ?? this.nodes,
      actual: actual ?? this.actual,
      selected: selected ?? this.selected,
    );
  }

  factory VpnGroupInfo.fromJson(Map<String, dynamic> json) {
    final nodes = <VpnNodeItem>[];
    for (final raw in jsonList(json['nodes'])) {
      if (raw is Map) {
        nodes.add(VpnNodeItem.fromJson(Map<String, dynamic>.from(raw)));
      }
    }
    return VpnGroupInfo(
      name: jsonString(json['name']),
      nodes: List<VpnNodeItem>.unmodifiable(nodes),
      actual: jsonString(json['actual']),
      selected: jsonString(json['selected']),
    );
  }
}

class VpnNodesPayload {
  const VpnNodesPayload({
    this.profileId = 'mihomo',
    this.mergePending = false,
    this.groups = const [],
    this.uiMeta = const VpnUiMeta(),
    this.defaultGroup = 'PROXY',
  });

  final String profileId;
  final bool mergePending;
  final List<VpnGroupInfo> groups;
  final VpnUiMeta uiMeta;
  final String defaultGroup;

  VpnNodesPayload copyWith({
    List<VpnGroupInfo>? groups,
    bool? mergePending,
    VpnUiMeta? uiMeta,
    String? defaultGroup,
  }) {
    return VpnNodesPayload(
      profileId: profileId,
      mergePending: mergePending ?? this.mergePending,
      groups: groups ?? this.groups,
      uiMeta: uiMeta ?? this.uiMeta,
      defaultGroup: defaultGroup ?? this.defaultGroup,
    );
  }

  factory VpnNodesPayload.fromJson(Map<String, dynamic> json) {
    final groups = <VpnGroupInfo>[];
    for (final raw in jsonList(json['groups'])) {
      if (raw is Map) {
        groups.add(VpnGroupInfo.fromJson(Map<String, dynamic>.from(raw)));
      }
    }
    final policies = jsonMap(json['policies']);
    final metaJson = jsonMap(json['ui_meta']).isNotEmpty
        ? jsonMap(json['ui_meta'])
        : jsonMap(policies['ui_meta']);
    final uiMeta = VpnUiMeta.fromJson(metaJson);
    final rawMetaDefault = jsonString(metaJson['default_group']);
    final defGroup = rawMetaDefault.isNotEmpty
        ? rawMetaDefault
        : jsonString(
            policies['default_group'],
            fallback: groups.isNotEmpty ? groups.first.name : uiMeta.defaultGroup,
          );
    return VpnNodesPayload(
      profileId: jsonString(json['id'], fallback: 'mihomo'),
      mergePending: jsonBool(json['merge_pending']),
      groups: List<VpnGroupInfo>.unmodifiable(groups),
      uiMeta: uiMeta,
      defaultGroup: defGroup,
    );
  }
}

class VpnGroupExitInfo {
  const VpnGroupExitInfo({
    required this.group,
    this.node = '',
    this.ip = '',
    this.country = '',
    this.city = '',
    this.isp = '',
    this.org = '',
    this.asn = '',
    this.hosting,
    this.isResidential,
    this.ok = false,
  });

  final String group;
  final String node;
  final String ip;
  final String country;
  final String city;
  final String isp;
  final String org;
  final String asn;
  final bool? hosting;
  final bool? isResidential;
  final bool ok;

  factory VpnGroupExitInfo.fromJson(Map<String, dynamic> json) {
    return VpnGroupExitInfo(
      group: jsonString(json['group']),
      node: jsonString(json['node']),
      ip: jsonString(json['ip']),
      country: jsonString(json['country']),
      city: jsonString(json['city']),
      isp: jsonString(json['isp']),
      org: jsonString(json['org']),
      asn: jsonString(json['asn']),
      hosting: jsonBoolNullable(json['hosting']),
      isResidential: jsonBoolNullable(json['is_residential']),
      ok: jsonBool(json['ok']),
    );
  }
}

class VpnSubscriptionItem {
  const VpnSubscriptionItem({
    required this.id,
    required this.name,
    required this.group,
    this.host = '',
    this.intervalHours = 0,
    this.updated = '',
    this.count = 0,
  });

  final String id;
  final String name;
  final String group;
  final String host;
  final int intervalHours;
  final String updated;
  final int count;

  factory VpnSubscriptionItem.fromJson(Map<String, dynamic> json) {
    return VpnSubscriptionItem(
      id: jsonString(json['id']),
      name: jsonString(json['name'], fallback: jsonString(json['id'])),
      group: jsonString(json['group'], fallback: jsonString(json['name'])),
      host: jsonString(json['host']),
      intervalHours: jsonInt(json['interval']) ?? 0,
      updated: jsonString(json['updated']),
      count: jsonInt(json['count']) ?? 0,
    );
  }
}

class VpnSubAutoState {
  const VpnSubAutoState({
    this.lastCheckAt = '',
    this.lastChangeAt = '',
    this.nextCheckAt = '',
    this.enabled = true,
  });

  final String lastCheckAt;
  final String lastChangeAt;
  final String nextCheckAt;
  final bool enabled;

  factory VpnSubAutoState.fromJson(Map<String, dynamic> json) {
    final raw = jsonMap(json['state']).isNotEmpty ? jsonMap(json['state']) : json;
    return VpnSubAutoState(
      lastCheckAt: jsonString(raw['last_check_at']),
      lastChangeAt: jsonString(raw['last_change_at']),
      nextCheckAt: jsonString(raw['next_check_at']),
      enabled: raw['enabled'] != false,
    );
  }
}

class LanStationClient {
  const LanStationClient({
    required this.name,
    this.mac = '',
    this.ip = '',
    this.liveIp = '',
    this.staticIp = '',
    this.isStatic = false,
    this.pendingRebind = false,
    this.online = false,
    this.signalDbm,
    this.vendor = '',
    this.policyGroup = '',
    this.activeConns = 0,
    this.activeGroup = '',
    this.activeNode = '',
    this.activeDlBytes = 0,
    this.activeUlBytes = 0,
  });

  final String name;
  final String mac;
  final String ip;
  final String liveIp;
  final String staticIp;
  final bool isStatic;
  final bool pendingRebind;
  final bool online;
  final int? signalDbm;
  final String vendor;
  final String policyGroup;
  final int activeConns;
  final String activeGroup;
  final String activeNode;
  final int activeDlBytes;
  final int activeUlBytes;

  factory LanStationClient.fromJson(Map<String, dynamic> json) {
    return LanStationClient(
      name: jsonString(json['name'], fallback: '无线终端'),
      mac: jsonString(json['mac']).toLowerCase(),
      ip: jsonString(json['ip']),
      liveIp: jsonString(json['live_ip']),
      staticIp: jsonString(json['static_ip']),
      isStatic: jsonBool(json['is_static']),
      pendingRebind: jsonBool(json['pending_rebind']),
      online: jsonBool(json['online']),
      signalDbm: jsonInt(json['signal']),
      vendor: jsonString(json['vendor']),
      policyGroup: jsonString(json['policy_group']),
      activeConns: jsonInt(json['active_conns']) ?? 0,
      activeGroup: jsonString(json['active_group']),
      activeNode: jsonString(json['active_node']),
      activeDlBytes: jsonInt(json['active_dl_bytes']) ?? 0,
      activeUlBytes: jsonInt(json['active_ul_bytes']) ?? 0,
    );
  }
}

class LanPolicyRule {
  const LanPolicyRule({
    required this.policyId,
    required this.name,
    this.mac = '',
    this.ip = '',
    required this.group,
    this.staticDhcp = true,
    this.updated = '',
  });

  final String policyId;
  final String name;
  final String mac;
  final String ip;
  final String group;
  final bool staticDhcp;
  final String updated;

  factory LanPolicyRule.fromJson(Map<String, dynamic> json) {
    return LanPolicyRule(
      policyId: jsonString(json['policy_id']),
      name: jsonString(json['name'], fallback: '绑定终端'),
      mac: jsonString(json['mac']).toLowerCase(),
      ip: jsonString(json['ip']),
      group: jsonString(json['group']),
      staticDhcp: json['static_dhcp'] == null ? true : jsonBool(json['static_dhcp']),
      updated: jsonString(json['updated']),
    );
  }
}

class LanPoliciesPayload {
  const LanPoliciesPayload({
    this.stations = const [],
    this.boundRules = const [],
    this.defaultGroup = 'PROXY',
    this.uiMeta = const VpnUiMeta(),
    this.lanSubnet = '192.168.78.',
    this.gateway = '192.168.78.1',
    this.count = 0,
  });

  final List<LanStationClient> stations;
  final List<LanPolicyRule> boundRules;
  final String defaultGroup;
  final VpnUiMeta uiMeta;
  final String lanSubnet;
  final String gateway;
  final int count;

  List<String> get availableGroups {
    final out = <String>[];
    void addUnique(String g) {
      final clean = g.trim();
      if (clean.isNotEmpty && !out.contains(clean)) out.add(clean);
    }

    for (final g in uiMeta.quickGroups) {
      addUnique(g);
    }
    addUnique(defaultGroup);
    addUnique('DIRECT');
    return out;
  }

  factory LanPoliciesPayload.fromJson(Map<String, dynamic> json) {
    final policies = jsonMap(json['policies']);
    final metaJson = jsonMap(json['ui_meta']).isNotEmpty
        ? jsonMap(json['ui_meta'])
        : jsonMap(policies['ui_meta']);
    final uiMeta = VpnUiMeta.fromJson(metaJson);
    final rawMetaDefault = jsonString(metaJson['default_group']);
    final defGroup = rawMetaDefault.isNotEmpty
        ? rawMetaDefault
        : jsonString(policies['default_group'], fallback: uiMeta.defaultGroup);

    final stations = <LanStationClient>[];
    for (final raw in jsonList(json['clients'])) {
      if (raw is Map) {
        stations.add(LanStationClient.fromJson(Map<String, dynamic>.from(raw)));
      }
    }

    final rules = <LanPolicyRule>[];
    for (final raw in jsonList(policies['clients'])) {
      if (raw is Map) {
        rules.add(LanPolicyRule.fromJson(Map<String, dynamic>.from(raw)));
      }
    }

    return LanPoliciesPayload(
      stations: List<LanStationClient>.unmodifiable(stations),
      boundRules: List<LanPolicyRule>.unmodifiable(rules),
      defaultGroup: defGroup,
      uiMeta: uiMeta,
      lanSubnet: jsonString(json['lan_subnet'], fallback: '192.168.78.'),
      gateway: jsonString(json['gateway'], fallback: '192.168.78.1'),
      count: jsonInt(json['count']) ?? stations.length,
    );
  }
}

/// Builds a validated `lan.bind` payload.
/// Always includes explicit `group` so editing a rule never resets its group.
Map<String, dynamic> buildLanBindPayload({
  String? policyId,
  required String mac,
  required String ip,
  required String name,
  required String group,
  bool? staticDhcp,
  bool reconnect = false,
}) {
  final cleanMac = mac.trim().toLowerCase();
  final cleanIp = ip.trim();
  final cleanGroup = group.trim();
  if (cleanMac.isEmpty && cleanIp.isEmpty) {
    throw ArgumentError('MAC 地址与 IP 地址不能同时为空');
  }
  if (cleanGroup.isEmpty) {
    throw ArgumentError('策略组名称不能为空');
  }
  final payload = <String, dynamic>{
    'name': name.trim(),
    'mac': cleanMac,
    'ip': cleanIp,
    'group': cleanGroup,
    'static_dhcp': staticDhcp ?? (cleanMac.isNotEmpty && cleanIp.isNotEmpty),
    'reconnect': reconnect,
  };
  final cleanPolicyId = policyId?.trim() ?? '';
  if (cleanPolicyId.isNotEmpty) {
    payload['policy_id'] = cleanPolicyId;
  }
  return payload;
}

/// Builds a `lan.unbind` payload using `policy_id` without a `group` field.
Map<String, dynamic> buildLanUnbindPayload({
  required String policyId,
  String mac = '',
  String ip = '',
}) {
  final cleanId = policyId.trim();
  final cleanMac = mac.trim().toLowerCase();
  final cleanIp = ip.trim();
  if (cleanId.isEmpty && cleanMac.isEmpty && cleanIp.isEmpty) {
    throw ArgumentError('缺少待解绑策略标识');
  }
  return <String, dynamic>{
    'policy_id': cleanId,
    'mac': cleanMac,
    'ip': cleanIp,
  };
}

/// Runs [task] over [items] with at most [maxConcurrent] in-flight executions.
Future<void> runWithConcurrencyLimit<T>(
  List<T> items, {
  required int maxConcurrent,
  required Future<void> Function(T item) task,
  bool Function()? shouldCancel,
}) async {
  if (items.isEmpty) return;
  final workerCount = math.min(maxConcurrent.clamp(1, 16), items.length);
  var nextIndex = 0;

  Future<void> worker() async {
    while (true) {
      if (shouldCancel != null && shouldCancel()) return;
      if (nextIndex >= items.length) return;
      final current = items[nextIndex++];
      await task(current);
    }
  }

  await Future.wait(List<Future<void>>.generate(workerCount, (_) => worker()));
}
