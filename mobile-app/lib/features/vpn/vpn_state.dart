import '../../core/state/write_outcome.dart';
import '../../core/models/overview_models.dart';
import '../../core/models/vpn_models.dart';

/// Strips URLs, tokens, secret key-value pairs (including quoted values with
/// spaces), and control chars from server-returned error/msg/warning strings.
String sanitizeVpnDisplayText(String raw, {int maxLen = 140}) =>
    sanitizeLedgerText(raw, maxLen: maxLen);

class VpnSubRefreshItem {
  const VpnSubRefreshItem({
    required this.id,
    required this.ok,
    required this.changed,
    this.skipped = false,
    this.count = 0,
    this.error = '',
  });

  final String id;
  final bool ok;
  final bool changed;
  final bool skipped;
  final int count;
  final String error;

  factory VpnSubRefreshItem.fromJson(Map<String, dynamic> json) {
    final rawOk = json['ok'];
    return VpnSubRefreshItem(
      id: sanitizeLedgerText(jsonString(json['id']), maxLen: 48),
      ok: rawOk == 1 || rawOk == true || rawOk == '1',
      changed: jsonBool(json['changed']),
      skipped: jsonBool(json['skipped']),
      count: jsonInt(json['count']) ?? 0,
      error: sanitizeVpnDisplayText(jsonString(json['error'])),
    );
  }
}

class VpnSubRefreshReport {
  const VpnSubRefreshReport({
    required this.ok,
    required this.changed,
    this.changedIds = const [],
    this.unchangedIds = const [],
    this.failedIds = const [],
    this.items = const [],
    this.mergedOk,
    this.mergedSkipped = false,
    this.mergedMsg = '',
    this.mergedError = '',
    this.warning = '',
    this.error = '',
  });

  final bool ok;
  final bool changed;
  final List<String> changedIds;
  final List<String> unchangedIds;
  final List<String> failedIds;
  final List<VpnSubRefreshItem> items;
  final bool? mergedOk;
  final bool mergedSkipped;
  final String mergedMsg;
  final String mergedError;
  final String warning;
  final String error;

  /// Union of explicit `failed_ids` and any failed entry inside `results`.
  List<String> get effectiveFailedIds {
    final set = <String>{...failedIds};
    for (final item in items) {
      if (!item.ok && item.id.isNotEmpty) set.add(item.id);
    }
    return set.toList()..sort();
  }

  bool get hasMergeFailure => mergedOk == false;

  bool get hasAnyFailure =>
      effectiveFailedIds.isNotEmpty ||
      items.any((item) => !item.ok) ||
      hasMergeFailure ||
      !ok;

  bool get hasPartialFailure =>
      (changedIds.isNotEmpty ||
          unchangedIds.isNotEmpty ||
          items.any((item) => item.ok)) &&
      (effectiveFailedIds.isNotEmpty ||
          items.any((item) => !item.ok) ||
          hasMergeFailure);

  static bool hasStructuredPayload(Map<String, dynamic> data) =>
      data['results'] is List ||
      data['failed_ids'] is List ||
      data['changed_ids'] is List ||
      data['unchanged_ids'] is List ||
      data['merged'] is Map;

  factory VpnSubRefreshReport.fromJson(Map<String, dynamic> data) {
    List<String> strList(dynamic raw) {
      if (raw is! List) return const [];
      return List<String>.unmodifiable(
        raw
            .map((e) => sanitizeLedgerText(e?.toString().trim() ?? '', maxLen: 48))
            .where((s) => s.isNotEmpty),
      );
    }

    final items = <VpnSubRefreshItem>[];
    if (data['results'] is List) {
      for (final raw in data['results'] as List) {
        if (raw is Map) {
          items.add(VpnSubRefreshItem.fromJson(Map<String, dynamic>.from(raw)));
        }
      }
    }
    final merged = jsonMap(data['merged']);
    bool? mergedOk;
    if (merged.containsKey('ok')) {
      final mo = merged['ok'];
      if (mo == 1 || mo == true || mo == '1') {
        mergedOk = true;
      } else if (mo == 0 || mo == false || mo == '0') {
        mergedOk = false;
      }
    }
    final rawOk = data['ok'];
    return VpnSubRefreshReport(
      ok: rawOk == 1 || rawOk == true || rawOk == '1',
      changed: jsonBool(data['changed']),
      changedIds: strList(data['changed_ids']),
      unchangedIds: strList(data['unchanged_ids']),
      failedIds: strList(data['failed_ids']),
      items: List<VpnSubRefreshItem>.unmodifiable(items),
      mergedOk: mergedOk,
      mergedSkipped: jsonBool(merged['skipped']),
      mergedMsg: sanitizeVpnDisplayText(jsonString(merged['msg'])),
      mergedError: sanitizeVpnDisplayText(jsonString(merged['error'])),
      warning: sanitizeVpnDisplayText(jsonString(data['warning'])),
      error: sanitizeVpnDisplayText(jsonString(data['error'])),
    );
  }
}

class TailscaleStatusInfo {
  const TailscaleStatusInfo({
    this.known = false,
    this.installed = false,
    this.running = false,
    this.ip = '',
    this.error = '',
  });

  final bool known;
  final bool installed;
  final bool running;
  final String ip;
  final String error;

  factory TailscaleStatusInfo.fromJson(Map<String, dynamic> data) {
    final inst = data['installed'];
    final run = data['running'];
    if (inst is! bool || run is! bool) {
      return const TailscaleStatusInfo(
        known: false,
        error: '返回字段异常（缺少 installed/running 布尔值）',
      );
    }
    return TailscaleStatusInfo(
      known: true,
      installed: inst,
      running: run,
      ip: sanitizeVpnDisplayText(jsonString(data['ip']), maxLen: 64),
    );
  }
}

class VpnState {
  const VpnState({
    this.status,
    this.nodesData,
    this.selectedGroupName = '',
    this.exitIps = const {},
    this.lanData,
    this.subscriptions = const [],
    this.subAutoState,
    this.lastSubRefreshReport,
    this.tailscaleStatus,
    this.loadingDiagnostics = false,
    this.loading = false,
    this.showingCachedSnapshot = false,
    this.actionBusy = false,
    this.testingGroupDelay = false,
    this.probingExitIps = false,
    this.error,
    this.refreshError,
    this.notice,
  });

  final VpnStatusInfo? status;
  final VpnNodesPayload? nodesData;
  final String selectedGroupName;
  final Map<String, VpnGroupExitInfo> exitIps;
  final LanPoliciesPayload? lanData;
  final List<VpnSubscriptionItem> subscriptions;
  final VpnSubAutoState? subAutoState;
  final VpnSubRefreshReport? lastSubRefreshReport;
  final TailscaleStatusInfo? tailscaleStatus;
  final bool loadingDiagnostics;
  final bool loading;
  final bool showingCachedSnapshot;
  final bool actionBusy;
  final bool testingGroupDelay;
  final bool probingExitIps;
  final String? error;
  final String? refreshError;
  final String? notice;

  VpnGroupInfo? get selectedGroup {
    final groups = nodesData?.groups ?? const [];
    if (groups.isEmpty) {
      return null;
    }
    for (final g in groups) {
      if (g.name == selectedGroupName) {
        return g;
      }
    }
    return groups.first;
  }

  VpnState copyWith({
    VpnStatusInfo? status,
    VpnNodesPayload? nodesData,
    bool clearNodesData = false,
    String? selectedGroupName,
    Map<String, VpnGroupExitInfo>? exitIps,
    LanPoliciesPayload? lanData,
    List<VpnSubscriptionItem>? subscriptions,
    VpnSubAutoState? subAutoState,
    VpnSubRefreshReport? lastSubRefreshReport,
    bool clearLastSubRefreshReport = false,
    TailscaleStatusInfo? tailscaleStatus,
    bool? loadingDiagnostics,
    bool? loading,
    bool? showingCachedSnapshot,
    bool? actionBusy,
    bool? testingGroupDelay,
    bool? probingExitIps,
    String? error,
    bool clearError = false,
    String? refreshError,
    bool clearRefreshError = false,
    String? notice,
    bool clearNotice = false,
  }) {
    return VpnState(
      status: status ?? this.status,
      nodesData: clearNodesData ? null : (nodesData ?? this.nodesData),
      selectedGroupName: selectedGroupName ?? this.selectedGroupName,
      exitIps: exitIps ?? this.exitIps,
      lanData: lanData ?? this.lanData,
      subscriptions: subscriptions ?? this.subscriptions,
      subAutoState: subAutoState ?? this.subAutoState,
      lastSubRefreshReport: clearLastSubRefreshReport
          ? null
          : (lastSubRefreshReport ?? this.lastSubRefreshReport),
      tailscaleStatus: tailscaleStatus ?? this.tailscaleStatus,
      loadingDiagnostics: loadingDiagnostics ?? this.loadingDiagnostics,
      loading: loading ?? this.loading,
      showingCachedSnapshot:
          showingCachedSnapshot ?? this.showingCachedSnapshot,
      actionBusy: actionBusy ?? this.actionBusy,
      testingGroupDelay: testingGroupDelay ?? this.testingGroupDelay,
      probingExitIps: probingExitIps ?? this.probingExitIps,
      error: clearError ? null : (error ?? this.error),
      refreshError:
          clearRefreshError ? null : (refreshError ?? this.refreshError),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}
