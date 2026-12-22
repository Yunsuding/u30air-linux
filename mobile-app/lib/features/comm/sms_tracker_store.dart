part of 'sms_controller.dart';

mixin _SmsTrackerStoreMixin on _SmsInboxControllerBase {
  Future<T> _serializedTrackerStorage<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final prev = _trackerTail;
    _trackerTail = prev.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<List<PendingSmsTracker>> _readAllTrackersUnlocked() async {
    final vault = ref.read(secureVaultProvider);
    final raw = await vault.readMetadata(_trackerVaultKey);
    if (raw == null || raw.trim().isEmpty) {
      _trackerStoreCorrupted = false;
      return const [];
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        _trackerStoreCorrupted = true;
        throw const FormatException('待核实短信记录存储格式损坏');
      }
      final out = <PendingSmsTracker>[];
      final seenKeys = <String>{};
      for (final item in decoded) {
        if (item is! Map) {
          _trackerStoreCorrupted = true;
          throw const FormatException('待核实短信记录项损坏');
        }
        final parsed =
            PendingSmsTracker.fromJson(Map<String, dynamic>.from(item));
        if (parsed == null) {
          _trackerStoreCorrupted = true;
          throw const FormatException('待核实短信记录字段缺失');
        }
        if (!seenKeys.add('${parsed.deviceId}:${parsed.operationId}')) {
          _trackerStoreCorrupted = true;
          throw const FormatException('待核实短信记录存在重复编号');
        }
        out.add(parsed);
      }
      _trackerStoreCorrupted = false;
      return out;
    } on FormatException {
      _trackerStoreCorrupted = true;
      rethrow;
    }
  }

  @override
  Future<void> _restoreTrackersForDevice(String deviceId, int sGen) async {
    if (deviceId.isEmpty) return;
    try {
      final all = await _serializedTrackerStorage(_readAllTrackersUnlocked);
      if (!_isSessionValid(sGen)) return;
      final mine = all.where((t) => t.deviceId == deviceId).toList();
      final existingIds = state.pendingTrackers.map((t) => t.operationId).toSet();
      final merged = [
        ...state.pendingTrackers,
        ...mine.where((t) => !existingIds.contains(t.operationId)),
      ];
      state = state.copyWith(
        pendingTrackers: merged,
        trackerStoreCorrupted: _trackerStoreCorrupted,
      );
    } on FormatException {
      if (!_isSessionValid(sGen)) return;
      state = state.copyWith(
        trackerStoreCorrupted: true,
        refreshError: '本地短信待核实记录已损坏，已禁止覆盖写入，请勿重复发送',
      );
    } catch (_) {
      // Keep corrupted state flag untouched on transient read failures.
    }
  }

  @override
  Future<({bool ok, String error})> _upsertTrackerPersisted(
    PendingSmsTracker tracker, {
    bool requireExisting = false,
  }) async {
    if (PendingSmsTracker.fromJson(tracker.toJson()) == null) {
      return (ok: false, error: '待核实记录字段校验失败，已禁止写入');
    }
    try {
      return await _serializedTrackerStorage(() async {
        final vault = ref.read(secureVaultProvider);
        final all = List<PendingSmsTracker>.from(
          await _readAllTrackersUnlocked(),
        );
        final idx = all.indexWhere(
          (t) =>
              t.deviceId == tracker.deviceId &&
              t.operationId == tracker.operationId,
        );
        if (requireExisting && idx < 0) {
          return (ok: false, error: '待核实记录已移除');
        }
        if (idx >= 0) {
          all[idx] = tracker;
        } else {
          if (all.length >= _maxPendingTrackers) {
            return (
              ok: false,
              error: '待核实短信记录已达 $_maxPendingTrackers 条上限，请先核实处理',
            );
          }
          all.insert(0, tracker);
        }
        await vault.writeMetadata(
          _trackerVaultKey,
          jsonEncode(all.map((t) => t.toJson()).toList()),
        );
        return (ok: true, error: '');
      });
    } on FormatException {
      _trackerStoreCorrupted = true;
      return (ok: false, error: '本地短信待核实记录存储损坏，已禁止覆盖写入');
    } catch (_) {
      return (ok: false, error: '无法持久化防重发记录，请稍后重试');
    }
  }

  @override
  Future<bool> _removeTrackerPersisted(String deviceId, String opId) async {
    try {
      return await _serializedTrackerStorage(() async {
        final vault = ref.read(secureVaultProvider);
        final all = await _readAllTrackersUnlocked();
        final kept = all
            .where((t) => !(t.deviceId == deviceId && t.operationId == opId))
            .toList();
        await vault.writeMetadata(
          _trackerVaultKey,
          jsonEncode(kept.map((t) => t.toJson()).toList()),
        );
        return true;
      });
    } on FormatException {
      _trackerStoreCorrupted = true;
      return false;
    } catch (_) {
      return false;
    }
  }
}
