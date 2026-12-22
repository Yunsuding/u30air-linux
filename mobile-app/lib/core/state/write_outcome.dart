import '../models/device_profile.dart';
import '../network/api_client.dart';

final RegExp _urlRe = RegExp(r'https?://[^\s,;"\x27<>)]+', caseSensitive: false);
final RegExp _quotedSecretKvRe = RegExp(
  r'(?<![A-Za-z0-9_])["\x27]?((?:[A-Za-z0-9_-]+[_-])?(?:password|passwd|pass|pwd|token|secret|api[_-]?key|key|cookie|authorization|bark[_-]?url|webhook[_-]?url))["\x27]?\s*([:=])\s*(?:"(?:\\.|[^"])*"|\x27(?:\\.|[^\x27])*\x27)',
  caseSensitive: false,
);
final RegExp _authHeaderRe = RegExp(
  r'(?<![A-Za-z0-9_])["\x27]?authorization["\x27]?\s*[:=]\s*(?:(?:Bearer|Basic|Token|Digest)\s+)?(?:\\.|[^\s,;"\x27}\\\]])+',
  caseSensitive: false,
);
final RegExp _bearerRe = RegExp(
  r'Bearer\s+(?:\\.|[^\s,;"\x27}\\\]])+',
  caseSensitive: false,
);
final RegExp _unquotedSecretKvRe = RegExp(
  r'(?<![A-Za-z0-9_])["\x27]?((?:[A-Za-z0-9_-]+[_-])?(?:password|passwd|pass|pwd|token|secret|api[_-]?key|key|cookie|authorization|bark[_-]?url|webhook[_-]?url))["\x27]?\s*([:=])\s*(?:\\.|[^\s,;"\x27}\\\]])+',
  caseSensitive: false,
);
final RegExp _tgBotTokenRe = RegExp(r'\b\d{6,}:[A-Za-z0-9_-]{20,}\b');
final RegExp _longDigitsRe = RegExp(r'\b[0-9]{15,24}\b');
final RegExp _digitsOrHexOnlyRe = RegExp(r'[^0-9A-Fa-f]');
final RegExp _validTrackingIdRe = RegExp(r'^[A-Za-z0-9._:-]{1,96}$');

/// Validates a machine-generated tracking / operation ID verbatim so hex IDs
/// are NEVER corrupted by text redaction. Returns `null` if empty or unsafe.
String? normalizeTrackingId(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  if (!_validTrackingIdRe.hasMatch(trimmed)) return null;
  return trimmed;
}

/// Redacts URLs, bearer tokens, JSON/plain key-value secrets, and long numeric
/// identifiers before persisting human-readable metadata to [PendingWriteStore].
String sanitizeLedgerText(String? raw, {int maxLen = 140}) {
  if (raw == null) return '';
  var text = raw.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();
  if (text.isEmpty) return '';
  text = text.replaceAllMapped(
    _quotedSecretKvRe,
    (m) => '${m.group(1)}${m.group(2)}[redacted]',
  );
  text = text.replaceAll(_authHeaderRe, 'Authorization: [redacted]');
  text = text.replaceAll(_bearerRe, 'Bearer [redacted]');
  text = text.replaceAllMapped(
    _unquotedSecretKvRe,
    (m) => '${m.group(1)}${m.group(2)}[redacted]',
  );
  text = text.replaceAll(_tgBotTokenRe, '[redacted-token]');
  text = text.replaceAll(_urlRe, '[redacted-url]');
  text = text.replaceAllMapped(_longDigitsRe, (m) {
    final s = m.group(0)!;
    return '${s.substring(0, 6)}••••••${s.substring(s.length - 4)}';
  });
  if (text.length > maxLen) {
    return '${text.substring(0, maxLen)}…';
  }
  return text;
}

/// Masks raw ICCID strings while preserving already-masked values.
String? sanitizeIccidMasked(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  if (trimmed.contains('•') || trimmed.contains('*')) {
    return sanitizeLedgerText(trimmed, maxLen: 32);
  }
  final clean = trimmed.replaceAll(_digitsOrHexOnlyRe, '').toUpperCase();
  if (clean.length >= 12) {
    return '${clean.substring(0, 6)}••••••${clean.substring(clean.length - 4)}';
  }
  return sanitizeLedgerText(trimmed, maxLen: 32);
}

bool? parseStrictBoolOk(dynamic raw) {
  if (raw == true || raw == 1 || raw == '1') return true;
  if (raw == false || raw == 0 || raw == '0') return false;
  return null;
}

List<String> extractLedgerStringList(dynamic raw) {
  if (raw is! List) return const [];
  return List<String>.unmodifiable(
    raw
        .map((e) => sanitizeLedgerText(e?.toString(), maxLen: 48))
        .where((e) => e.isNotEmpty),
  );
}

enum WriteOutcomeKind {
  succeeded,
  partial,
  acceptedPending,
  failedDefinitive,
  unknown,
}

/// Structured outcome preserving partial business payloads even when `ok == 0`
/// (Codex P1-2 & P1-4: `sim.card_save` and `vpn.sub_refresh`).
class WriteOutcomeAssessment {
  const WriteOutcomeAssessment({
    required this.kind,
    required this.phase,
    required this.detailSummary,
    this.pendingFields = const [],
    this.profileSaved = false,
    this.trafficArchivePending = false,
    this.changedIds = const [],
    this.unchangedIds = const [],
    this.failedIds = const [],
    this.merged,
    this.trackingId,
  });

  final WriteOutcomeKind kind;
  final WriteLifecyclePhase phase;
  final String detailSummary;
  final List<String> pendingFields;
  final bool profileSaved;
  final bool trafficArchivePending;
  final List<String> changedIds;
  final List<String> unchangedIds;
  final List<String> failedIds;
  final Map<String, dynamic>? merged;
  final String? trackingId;
}

/// Classifies a write RPC response BEFORE generic `!env.ok` refusal handling so
/// partial results (`sim.card_save`, `vpn.sub_refresh`) are never discarded.
WriteOutcomeAssessment classifyWriteOutcome(
  ApiResponseEnvelope env, {
  required String action,
  required bool Function(ApiResponseEnvelope env) isDefinitiveCheck,
  String? expectedTrackingId,
  bool treatAsyncAcceptAsPending = false,
}) {
  final cleanExpected = normalizeTrackingId(expectedTrackingId);
  final resolvedTracking = cleanExpected ??
      normalizeTrackingId(env.data['operation_id']?.toString()) ??
      normalizeTrackingId(env.data['tracking_id']?.toString());

  // Case 1: vpn.sub_refresh batch result evaluated BEFORE generic partial so
  // `partial:true` and `failed_ids:[]` + `merged.ok:false` preserve structured fields.
  // Real Go backend returns `results` as a List of Maps (`[]vpnMap`).
  final rawResults = env.data['results'];
  final hasBatchFields = rawResults is Map ||
      rawResults is List ||
      env.data['merged'] is Map ||
      env.data['changed_ids'] is List ||
      env.data['unchanged_ids'] is List ||
      env.data['failed_ids'] is List;
  if (action == 'vpn.sub_refresh' && hasBatchFields) {
    final changedIds = extractLedgerStringList(env.data['changed_ids']);
    final unchangedIds = extractLedgerStringList(env.data['unchanged_ids']);
    final failedIds = extractLedgerStringList(env.data['failed_ids']);
    final resultEntries = rawResults is Map
        ? rawResults.values.whereType<Map>()
        : (rawResults is List
            ? rawResults.whereType<Map>()
            : const Iterable<Map>.empty());
    final merged = env.data['merged'] is Map
        ? Map<String, dynamic>.unmodifiable(
            Map<String, dynamic>.from(env.data['merged'] as Map),
          )
        : null;
    final hasAnySubOk = resultEntries.any(
      (v) => parseStrictBoolOk(v['ok']) == true,
    );
    final hasAnySubFailed = resultEntries.any(
      (v) => parseStrictBoolOk(v['ok']) != true,
    );
    final failedIdSet = <String>{...failedIds};
    for (final v in resultEntries) {
      if (parseStrictBoolOk(v['ok']) != true) {
        final id = sanitizeLedgerText(v['id']?.toString(), maxLen: 48);
        if (id.isNotEmpty) failedIdSet.add(id);
      }
    }
    final effectiveFailedIds = List<String>.unmodifiable(
      failedIdSet.toList()..sort(),
    );
    final mergedOk = merged != null && parseStrictBoolOk(merged['ok']) == true;
    final mergeFailed = merged != null && !mergedOk;
    final hasPartialOrFailure = effectiveFailedIds.isNotEmpty ||
        hasAnySubFailed ||
        mergeFailed ||
        env.partial ||
        env.data['partial'] == true;
    final mergeLabel = merged == null
        ? '未合并'
        : (mergedOk
            ? (merged['skipped'] == true ? '无变更跳过合并' : '合并成功')
            : (merged['skipped'] == true ? '跳过合并' : '合并失败'));
    if (!hasPartialOrFailure && env.ok && !env.partial) {
      return WriteOutcomeAssessment(
        kind: WriteOutcomeKind.succeeded,
        phase: WriteLifecyclePhase.succeeded,
        detailSummary: sanitizeLedgerText(
          '订阅更新完成（更新 ${changedIds.length}，未变 ${unchangedIds.length}，$mergeLabel）',
        ),
        changedIds: changedIds,
        unchangedIds: unchangedIds,
        failedIds: effectiveFailedIds,
        merged: merged,
        trackingId: resolvedTracking,
      );
    }
    final isPartial = changedIds.isNotEmpty ||
        unchangedIds.isNotEmpty ||
        hasAnySubOk ||
        mergedOk;
    final pendingFields = <String>[
      ...effectiveFailedIds,
      if (mergeFailed) 'MERGE',
    ];
    final summary = sanitizeLedgerText(
      isPartial
          ? (effectiveFailedIds.isNotEmpty || hasAnySubFailed
              ? '部分订阅更新失败（更新 ${changedIds.length}，未变 ${unchangedIds.length}，失败 ${effectiveFailedIds.isNotEmpty ? effectiveFailedIds.length : 1}，$mergeLabel）'
              : (mergeFailed
                  ? '订阅已刷新但$mergeLabel（更新 ${changedIds.length}，未变 ${unchangedIds.length}）'
                  : '订阅更新部分完成（更新 ${changedIds.length}，未变 ${unchangedIds.length}，失败 ${effectiveFailedIds.length}，$mergeLabel）'))
          : '订阅更新失败（失败: ${effectiveFailedIds.isEmpty ? '无有效更新' : effectiveFailedIds.join(', ')}，$mergeLabel）',
    );
    return WriteOutcomeAssessment(
      kind: isPartial
          ? WriteOutcomeKind.partial
          : WriteOutcomeKind.failedDefinitive,
      phase:
          isPartial ? WriteLifecyclePhase.partial : WriteLifecyclePhase.failed,
      detailSummary: summary,
      pendingFields:
          isPartial ? List<String>.unmodifiable(pendingFields) : const [],
      changedIds: changedIds,
      unchangedIds: unchangedIds,
      failedIds: effectiveFailedIds,
      merged: merged,
      trackingId: resolvedTracking,
    );
  }

  // Case 2: sim.card_save / generic partial response (even when ok == 0).
  if (env.partial || env.data['partial'] == true) {
    final profileSaved = env.data['profile_saved'] == true;
    final profile = env.data['profile'] is Map
        ? Map<String, dynamic>.from(env.data['profile'] as Map)
        : const <String, dynamic>{};
    final trafficFailed = env.data['traffic_failed'] is Map
        ? (env.data['traffic_failed'] as Map).keys.map((k) => k.toString()).toList()
        : const <String>[];
    final pendingFromProfile = extractLedgerStringList(profile['traffic_pending']);
    final pendingSet = <String>{
      ...pendingFromProfile,
      ...trafficFailed
          .map((e) => sanitizeLedgerText(e, maxLen: 32))
          .where((e) => e.isNotEmpty),
    };
    final archivePending = profile['traffic_archive_pending'] == true;
    final parts = <String>[];
    if (profileSaved) {
      parts.add('档案已保存');
    }
    if (pendingSet.isNotEmpty) {
      parts.add('待同步字段: ${pendingSet.join('/')}');
    }
    if (archivePending) {
      parts.add('历史流量归档未完成');
    }
    if (parts.isEmpty) {
      parts.add('操作部分生效，请核对后重试');
    }
    final fields = <String>[
      ...pendingSet,
      if (archivePending) 'ARCHIVE_PENDING',
    ];
    return WriteOutcomeAssessment(
      kind: WriteOutcomeKind.partial,
      phase: WriteLifecyclePhase.partial,
      detailSummary: sanitizeLedgerText(parts.join('，')),
      pendingFields: List<String>.unmodifiable(fields),
      profileSaved: profileSaved,
      trafficArchivePending: archivePending,
      trackingId: resolvedTracking,
    );
  }

  // Case 3: Async accepted / pending.
  final delivery =
      env.data['delivery_status']?.toString().trim().toLowerCase() ?? '';
  final download = env.data['download'];
  final asyncAccepted = env.httpStatus == 202 ||
      env.data['pending'] == true ||
      env.data['needs_confirmation'] == true ||
      delivery == 'pending' ||
      (env.data['accepted'] == true && env.data['started'] == true) ||
      (treatAsyncAcceptAsPending &&
          env.httpStatus >= 200 &&
          env.httpStatus < 300 &&
          env.ok) ||
      (download is Map && download['running'] == true);
  if (asyncAccepted) {
    return WriteOutcomeAssessment(
      kind: WriteOutcomeKind.acceptedPending,
      phase: WriteLifecyclePhase.accepted,
      detailSummary: '已受理，正在后台执行',
      trackingId: resolvedTracking,
    );
  }

  // Case 4 & 5: Definitive success / refusal (use fixed safe ledger summaries).
  if (isDefinitiveCheck(env)) {
    if (env.ok) {
      return WriteOutcomeAssessment(
        kind: WriteOutcomeKind.succeeded,
        phase: WriteLifecyclePhase.succeeded,
        detailSummary: '已完成',
        trackingId: resolvedTracking,
      );
    }
    return WriteOutcomeAssessment(
      kind: WriteOutcomeKind.failedDefinitive,
      phase: WriteLifecyclePhase.failed,
      detailSummary: '设备已拒绝该操作（HTTP ${env.httpStatus}）',
      trackingId: resolvedTracking,
    );
  }

  // Case 6: Fallback unknown (never auto-replay; do not copy raw secret-bearing errors).
  return WriteOutcomeAssessment(
    kind: WriteOutcomeKind.unknown,
    phase: WriteLifecyclePhase.unknown,
    detailSummary: '响应不完整或连接中断，结果待核实',
    trackingId: resolvedTracking,
  );
}
