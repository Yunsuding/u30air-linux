import 'dart:async';
import 'dart:convert';

import '../models/device_profile.dart';
import '../platform/platform_adapters.dart';
import 'write_reconciliation.dart';

/// Persisted ledger of non-idempotent write operations.
/// - All read-modify-write operations are strictly serialized to prevent lost updates.
/// - Interrupted `inFlight` records are promoted to `needsVerification` ONLY on cold-start
///   recovery (`promoteInFlight: true`), and are NEVER auto-replayed.
/// - Rejects new writes instead of evicting unresolved records once capacity is reached.
/// - Preserves corrupted raw metadata without overwriting it.
class PendingWriteStore {
  PendingWriteStore(this._vault);

  static const String _storageKey = 'pending_writes_v1';
  static const int maxRecords = 50;

  final SecureVault _vault;
  Future<void> _tail = Future<void>.value();
  int _seq = 0;
  bool _corrupted = false;

  bool get isCorrupted => _corrupted;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final prev = _tail;
    _tail = prev.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<List<PendingWriteRecord>> load({bool promoteInFlight = false}) {
    return _serialized(() async {
      final parsed = await _readRawStrict();
      if (parsed == null) {
        return const [];
      }
      var changed = false;
      final out = <PendingWriteRecord>[];
      for (var rec in parsed) {
        if (promoteInFlight && rec.status == PendingWriteStatus.inFlight) {
          rec = rec.copyWith(
            status: PendingWriteStatus.needsVerification,
            phase: WriteLifecyclePhase.unknown,
            detailSummary: rec.detailSummary ?? '上次操作中断，结果待核实（勿重复提交）',
          );
          changed = true;
        }
        out.add(rec);
      }
      if (changed) {
        await _save(out);
      }
      return List<PendingWriteRecord>.unmodifiable(out);
    });
  }

  Future<PendingWriteRecord> beginWrite({
    required String deviceId,
    required String action,
    required String targetScope,
    String? trackingId,
    int? sessionEpoch,
    int? endpointVersion,
    int? simSlot,
    String? iccidMasked,
  }) {
    final cleanDeviceId = deviceId.trim();
    final cleanAction = action.trim();
    if (cleanDeviceId.isEmpty || cleanAction.isEmpty) {
      throw ArgumentError('待确认写操作缺少 deviceId 或 action');
    }
    final safeScope = sanitizeLedgerText(targetScope, maxLen: 80);
    final safeTracking = normalizeTrackingId(trackingId);
    final safeMasked = sanitizeIccidMasked(iccidMasked);
    return _serialized(() async {
      final parsed = await _readRawStrict();
      if (parsed == null) {
        throw StateError('待确认操作账本已损坏，已拒绝覆盖原数据，请先在配置中心恢复或清除');
      }
      final existing = parsed.toList();
      if (existing.length >= maxRecords) {
        throw StateError('待确认操作记录已达上限（$maxRecords 条），请先核对并清除历史记录');
      }
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final rec = PendingWriteRecord(
        id: '${DateTime.now().microsecondsSinceEpoch}_${++_seq}',
        deviceId: cleanDeviceId,
        action: cleanAction,
        targetScope: safeScope,
        trackingId: safeTracking,
        createdAtEpochSec: nowSec,
        status: PendingWriteStatus.inFlight,
        phase: WriteLifecyclePhase.submitted,
        sessionEpoch: sessionEpoch,
        endpointVersion: endpointVersion,
        simSlot: simSlot,
        iccidMasked: safeMasked,
      );
      existing.add(rec);
      await _save(existing);
      return rec;
    });
  }

  Future<List<PendingWriteRecord>> markConfirmed(String id) {
    return _serialized(() async {
      final parsed = await _readRawStrict();
      if (parsed == null) {
        return const [];
      }
      final records = parsed.where((r) => r.id != id).toList();
      await _save(records);
      return List<PendingWriteRecord>.unmodifiable(records);
    });
  }

  Future<List<PendingWriteRecord>> markNeedsVerification(
    String id, {
    String? trackingId,
    WriteLifecyclePhase? phase,
    String? detailSummary,
    List<String>? pendingFields,
  }) {
    final safeTracking = normalizeTrackingId(trackingId);
    final safeSummary = detailSummary != null
        ? sanitizeLedgerText(detailSummary, maxLen: 140)
        : null;
    final safeFields = pendingFields
        ?.map((e) => sanitizeLedgerText(e, maxLen: 48))
        .where((e) => e.isNotEmpty)
        .toList();
    return _serialized(() async {
      final parsed = await _readRawStrict();
      if (parsed == null) {
        return const [];
      }
      final records = parsed.map((r) {
        if (r.id != id) {
          return r;
        }
        return r.copyWith(
          status: PendingWriteStatus.needsVerification,
          trackingId: safeTracking ?? r.trackingId,
          phase: phase ?? WriteLifecyclePhase.unknown,
          detailSummary: (safeSummary != null && safeSummary.isNotEmpty)
              ? safeSummary
              : r.detailSummary,
          pendingFields: safeFields != null
              ? List<String>.unmodifiable(safeFields)
              : r.pendingFields,
        );
      }).toList();
      await _save(records);
      return List<PendingWriteRecord>.unmodifiable(records);
    });
  }

  Future<List<PendingWriteRecord>> markPartial(
    String id, {
    String? trackingId,
    String? detailSummary,
    List<String>? pendingFields,
  }) =>
      markNeedsVerification(
        id,
        trackingId: trackingId,
        phase: WriteLifecyclePhase.partial,
        detailSummary: detailSummary,
        pendingFields: pendingFields,
      );

  Future<List<PendingWriteRecord>> markAccepted(
    String id, {
    String? trackingId,
    String? detailSummary,
  }) =>
      markNeedsVerification(
        id,
        trackingId: trackingId,
        phase: WriteLifecyclePhase.accepted,
        detailSummary: detailSummary,
      );

  Future<List<PendingWriteRecord>> markUnknown(
    String id, {
    String? trackingId,
    String? detailSummary,
  }) =>
      markNeedsVerification(
        id,
        trackingId: trackingId,
        phase: WriteLifecyclePhase.unknown,
        detailSummary: detailSummary,
      );

  Future<List<PendingWriteRecord>> archiveUserAcknowledged(String id) =>
      markConfirmed(id);

  Future<List<PendingWriteRecord>> dismiss(String id) => markConfirmed(id);

  Future<List<PendingWriteRecord>> clearForDevice(String deviceId) {
    return _serialized(() async {
      final parsed = await _readRawStrict();
      if (parsed == null) {
        return const [];
      }
      final records = parsed.where((r) => r.deviceId != deviceId).toList();
      await _save(records);
      return List<PendingWriteRecord>.unmodifiable(records);
    });
  }

  /// Returns `null` when raw metadata is unreadable/corrupted so callers never
  /// silently overwrite it with an empty list.
  Future<List<PendingWriteRecord>?> _readRawStrict() async {
    final raw = await _vault.readMetadata(_storageKey);
    if (raw == null) {
      _corrupted = false;
      return const [];
    }
    if (raw.trim().isEmpty) {
      _corrupted = true;
      return null;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        _corrupted = true;
        return null;
      }
      final records = <PendingWriteRecord>[];
      for (final item in decoded) {
        if (item is! Map) {
          _corrupted = true;
          return null;
        }
        records.add(
          PendingWriteRecord.fromJson(Map<String, dynamic>.from(item)),
        );
      }
      _corrupted = false;
      return records;
    } catch (_) {
      _corrupted = true;
      return null;
    }
  }

  Future<void> _save(List<PendingWriteRecord> records) async {
    final encoded = jsonEncode(records.map((r) => r.toJson()).toList());
    await _vault.writeMetadata(_storageKey, encoded);
  }
}
