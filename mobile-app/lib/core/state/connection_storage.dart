part of 'connection_controller.dart';

mixin _ConnectionStorageMixin on _ConnectionControllerBase {
  @override
  Future<T> _serializedStorage<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final prev = _storageTail;
    _storageTail = prev.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<void> initialize() async {
    final devices = await _loadDevices();
    final pending = await _writeStore.load(promoteInFlight: true);
    final savedActive = await _vault.readMetadata(_activeDeviceKey);

    if (devices.isEmpty) {
      _bumpSessionGen('');
      state = U30ConnectionState(
        initialized: true,
        devices: const [],
        authStatus: AuthStatus.noDevice,
        pendingWrites: pending,
        pendingLedgerCorrupted: _writeStore.isCorrupted,
        sessionEpoch: _sessionGen,
      );
      return;
    }

    final active = devices.firstWhere(
      (d) => d.id == savedActive,
      orElse: () => devices.first,
    );
    final activeEp = active.activeEndpoint;
    final needsManualSelect = active.endpointSelectionRequired ||
        (!activeEp.allowsAutoCredentialFailover && !activeEp.userConfirmedLan);
    final token = await _vault.readToken(active.id);
    final gen = _bumpSessionGen(active.id);

    final hasToken = token != null && token.isNotEmpty;
    state = U30ConnectionState(
      initialized: true,
      devices: List<DeviceProfile>.unmodifiable(devices),
      activeDeviceId: active.id,
      authStatus: hasToken ? AuthStatus.authenticated : AuthStatus.unauthenticated,
      bearerToken: hasToken ? token : null,
      pendingWrites: pending,
      pendingLedgerCorrupted: _writeStore.isCorrupted,
      endpointSelectionRequired: needsManualSelect,
      sessionEpoch: gen,
      sessionVerification: hasToken
          ? (needsManualSelect
              ? SessionVerificationStatus.unverifiedOffline
              : SessionVerificationStatus.verifying)
          : SessionVerificationStatus.unknown,
      sessionVerificationError: hasToken && needsManualSelect
          ? '请先显式选择接入地址后再在线验证会话'
          : null,
    );

    final snap = _epochGuard.snapshot();
    await probeActiveDevice();
    if (!_epochGuard.isCurrent(snap)) {
      return;
    }
    if (token != null && token.isNotEmpty && !state.endpointSelectionRequired) {
      await _validateStoredSession(snap, token);
    }
  }

  Future<DeviceProfile?> addDevice({
    required String name,
    required String username,
    required ServerEndpoint initialEndpoint,
  }) async {
    final err = ConnectionController.validateEndpointInput(
      baseUrl: initialEndpoint.baseUrl,
      trustLevel: initialEndpoint.trustLevel,
      pinnedCertSha256: initialEndpoint.pinnedCertSha256,
    );
    if (err != null) {
      state = state.copyWith(lastError: err);
      return null;
    }
    final sanitizedEp = initialEndpoint.copyWith(
      customHeaders: ServerEndpoint.sanitizeCustomHeaders(
        initialEndpoint.customHeaders,
      ),
    );
    final dev = DeviceProfile(
      id: _nextId('dev'),
      name: name.trim().isNotEmpty ? name.trim() : 'U30Air',
      username: username.trim().isNotEmpty ? username.trim() : 'ubuntu',
      endpoints: [sanitizedEp],
      activeEndpointId: sanitizedEp.id,
      sessionEpoch: 1,
    );
    final gen = _bumpSessionGen(dev.id);
    _endpointVersions[sanitizedEp.id] = 1;
    // Synchronously transition UI state before awaiting storage.
    final nextList = List<DeviceProfile>.unmodifiable([...state.devices, dev]);
    state = state.copyWith(
      devices: nextList,
      activeDeviceId: dev.id,
      authStatus: AuthStatus.unauthenticated,
      clearBearerToken: true,
      probeResults: const {},
      clearMismatchWarning: true,
      clearLastError: true,
      endpointSelectionRequired: false,
      sessionEpoch: gen,
    );
    await _serializedStorage(() async {
      await _writeDevicesUnlocked(state.devices, activeDeviceId: state.activeDeviceId);
    });
    if (!_epochGuard.isCurrent((deviceId: dev.id, epoch: gen))) {
      return dev;
    }
    await probeActiveDevice();
    return dev;
  }

  Future<void> updateDeviceMeta({
    required String deviceId,
    required String name,
    required String username,
  }) async {
    await _serializedStorage(() async {
      final updated = state.devices.map((d) {
        if (d.id != deviceId) {
          return d;
        }
        return d.copyWith(
          name: name.trim().isNotEmpty ? name.trim() : d.name,
          username: username.trim().isNotEmpty ? username.trim() : d.username,
        );
      }).toList();
      await _writeDevicesUnlocked(updated, activeDeviceId: state.activeDeviceId);
      state = state.copyWith(devices: List<DeviceProfile>.unmodifiable(updated));
    });
  }

  Future<void> deleteDevice(String deviceId) async {
    final remainingPending = await _writeStore.clearForDevice(deviceId);
    var becameEmpty = false;
    int? deletedActiveGen;
    await _serializedStorage(() async {
      await _vault.deleteToken(deviceId);
      final removedDev = state.devices.where((d) => d.id == deviceId).firstOrNull;
      if (removedDev != null) {
        for (final ep in removedDev.endpoints) {
          _verifiedIdentities.remove(ep.id);
          _endpointVersions.remove(ep.id);
        }
      }
      // Re-evaluate whether the deleted device is currently active inside the lock.
      final deletingActive = state.activeDeviceId == deviceId;
      final updated = state.devices.where((d) => d.id != deviceId).toList();
      if (updated.isEmpty) {
        final gen = _bumpSessionGen('');
        becameEmpty = true;
        state = U30ConnectionState(
          initialized: true,
          devices: const [],
          authStatus: AuthStatus.noDevice,
          pendingWrites: remainingPending,
          pendingLedgerCorrupted: _writeStore.isCorrupted,
          sessionEpoch: gen,
        );
        await _writeDevicesUnlocked(const [], activeDeviceId: null);
        return;
      }
      if (deletingActive) {
        final gen = _bumpSessionGen('');
        deletedActiveGen = gen;
        state = state.copyWith(
          devices: List<DeviceProfile>.unmodifiable(updated),
          clearActiveDeviceId: true,
          authStatus: AuthStatus.unauthenticated,
          clearBearerToken: true,
          probeResults: const {},
          clearMismatchWarning: true,
          pendingWrites: remainingPending,
          pendingLedgerCorrupted: _writeStore.isCorrupted,
          sessionEpoch: gen,
        );
        // Persist deletion immediately inside the lock so crashes cannot resurrect it.
        await _writeDevicesUnlocked(updated, activeDeviceId: null);
      } else {
        state = state.copyWith(
          devices: List<DeviceProfile>.unmodifiable(updated),
          pendingWrites: remainingPending,
          pendingLedgerCorrupted: _writeStore.isCorrupted,
        );
        await _writeDevicesUnlocked(updated, activeDeviceId: state.activeDeviceId);
      }
    });
    if (!becameEmpty &&
        deletedActiveGen != null &&
        _epochGuard.isCurrent((deviceId: '', epoch: deletedActiveGen!)) &&
        state.activeDeviceId == null &&
        state.devices.isNotEmpty) {
      await _activateDevice(state.devices.first);
    }
  }

  Future<void> selectDevice(String deviceId) async {
    final target = state.devices.where((d) => d.id == deviceId).firstOrNull;
    if (target == null || target.id == state.activeDeviceId) {
      return;
    }
    await _activateDevice(target);
  }

  /// Merges imported devices without touching existing credentials/tokens.
  Future<({int added, int updated})> importDevicesFromBackup(
    List<DeviceProfile> incoming,
  ) async {
    if (incoming.isEmpty) return (added: 0, updated: 0);
    var added = 0;
    var updated = 0;
    await _serializedStorage(() async {
      final list = List<DeviceProfile>.from(state.devices);
      for (final rawDev in incoming) {
        final validEps = rawDev.endpoints
            .where(
              (ep) =>
                  ConnectionController.validateEndpointInput(
                    baseUrl: ep.baseUrl,
                    trustLevel: ep.trustLevel,
                    pinnedCertSha256: ep.pinnedCertSha256,
                  ) ==
                  null,
            )
            .map(
              (ep) => ep.copyWith(
                customHeaders:
                    ServerEndpoint.sanitizeCustomHeaders(ep.customHeaders),
              ),
            )
            .toList();
        if (validEps.isEmpty) continue;

        final epUrls =
            validEps.map((e) => e.baseUrl.trim().toLowerCase()).toSet();
        final matchIdx = list.indexWhere(
          (d) =>
              d.name == rawDev.name ||
              d.endpoints.any(
                (e) => epUrls.contains(e.baseUrl.trim().toLowerCase()),
              ),
        );
        if (matchIdx < 0) {
          final newId = _nextId('dev');
          final newEps = validEps
              .map(
                (e) => ServerEndpoint(
                  id: _nextId('ep'),
                  label: e.label,
                  baseUrl: e.baseUrl,
                  trustLevel: e.trustLevel,
                  pinnedCertSha256: e.pinnedCertSha256,
                  customHeaders: e.customHeaders,
                  userConfirmedLan: e.userConfirmedLan,
                  lastLatencyMs: e.lastLatencyMs,
                ),
              )
              .toList();
          list.add(
            DeviceProfile(
              id: newId,
              name: rawDev.name.trim().isNotEmpty ? rawDev.name.trim() : 'U30Air',
              username: rawDev.username.trim().isNotEmpty
                  ? rawDev.username.trim()
                  : 'ubuntu',
              endpoints: newEps,
              activeEndpointId: newEps.first.id,
              sessionEpoch: 1,
            ),
          );
          added++;
        } else {
          final existing = list[matchIdx];
          final existingUrls = existing.endpoints
              .map((e) => e.baseUrl.trim().toLowerCase())
              .toSet();
          final extraEps = validEps
              .where(
                (e) => !existingUrls.contains(e.baseUrl.trim().toLowerCase()),
              )
              .map(
                (e) => ServerEndpoint(
                  id: _nextId('ep'),
                  label: e.label,
                  baseUrl: e.baseUrl,
                  trustLevel: e.trustLevel,
                  pinnedCertSha256: e.pinnedCertSha256,
                  customHeaders: e.customHeaders,
                  userConfirmedLan: e.userConfirmedLan,
                  lastLatencyMs: e.lastLatencyMs,
                ),
              )
              .toList();
          if (extraEps.isNotEmpty) {
            list[matchIdx] = existing.copyWith(
              endpoints: [...existing.endpoints, ...extraEps],
            );
            updated++;
          }
        }
      }
      final nextActive =
          state.activeDeviceId ?? (list.isNotEmpty ? list.first.id : null);
      await _writeDevicesUnlocked(list, activeDeviceId: nextActive);
      state = state.copyWith(
        devices: List<DeviceProfile>.unmodifiable(list),
        activeDeviceId: nextActive,
        authStatus: state.isAuthenticated
            ? state.authStatus
            : (list.isEmpty ? AuthStatus.noDevice : AuthStatus.unauthenticated),
      );
    });
    return (added: added, updated: updated);
  }

  Future<void> _activateDevice(DeviceProfile target) async {
    // Synchronously disable the previous device/session BEFORE any await.
    final gen = _bumpSessionGen(target.id);
    final snap = (deviceId: target.id, epoch: gen);
    final activeEp = target.activeEndpoint;
    final needsManual = target.endpointSelectionRequired ||
        (!activeEp.allowsAutoCredentialFailover && !activeEp.userConfirmedLan);
    state = state.copyWith(
      activeDeviceId: target.id,
      authStatus: AuthStatus.unauthenticated,
      clearBearerToken: true,
      probeResults: const {},
      clearMismatchWarning: true,
      clearLastError: true,
      endpointSelectionRequired: needsManual,
      sessionEpoch: gen,
    );

    final token = await _serializedStorage<String?>(() async {
      final latest = state.devices.where((d) => d.id == target.id).firstOrNull;
      if (latest == null || !_epochGuard.isCurrent(snap)) {
        return null;
      }
      final bumped = latest.bumpSessionEpoch();
      final updated =
          state.devices.map((d) => d.id == bumped.id ? bumped : d).toList();
      await _writeDevicesUnlocked(updated, activeDeviceId: bumped.id);
      state = state.copyWith(
        devices: List<DeviceProfile>.unmodifiable(updated),
      );
      return _vault.readToken(bumped.id);
    });
    if (!_epochGuard.isCurrent(snap)) {
      return;
    }
    _credentialVersion++;
    final hasToken = token != null && token.isNotEmpty;
    state = state.copyWith(
      authStatus: hasToken ? AuthStatus.authenticated : AuthStatus.unauthenticated,
      bearerToken: hasToken ? token : null,
      clearBearerToken: !hasToken,
      sessionVerification: hasToken
          ? (needsManual
              ? SessionVerificationStatus.unverifiedOffline
              : SessionVerificationStatus.verifying)
          : SessionVerificationStatus.unknown,
      sessionVerificationError:
          hasToken && needsManual ? '请先显式选择接入地址后再在线验证会话' : null,
      clearSessionVerificationError: !(hasToken && needsManual),
    );
    await probeActiveDevice();
    if (!_epochGuard.isCurrent(snap)) {
      return;
    }
    if (hasToken && !state.endpointSelectionRequired) {
      await _validateStoredSession(snap, token);
    }
  }

  Future<List<DeviceProfile>> _loadDevices() async {
    final raw = await _vault.readMetadata(_devicesKey);
    if (raw == null || raw.trim().isEmpty) {
      return const [];
    }
    final out = <DeviceProfile>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return const [];
      }
      for (final item in decoded) {
        if (item is! Map) {
          continue;
        }
        try {
          out.add(DeviceProfile.fromJson(Map<String, dynamic>.from(item)));
        } catch (_) {
          // Skip malformed entries safely.
        }
      }
    } catch (_) {
      return const [];
    }
    return out;
  }

  @override
  Future<void> _writeDevicesUnlocked(
    List<DeviceProfile> devices, {
    required String? activeDeviceId,
  }) async {
    await _vault.writeMetadata(
      _devicesKey,
      jsonEncode(devices.map((d) => d.toJson()).toList()),
    );
    await _vault.writeMetadata(_activeDeviceKey, activeDeviceId ?? '');
  }
}
