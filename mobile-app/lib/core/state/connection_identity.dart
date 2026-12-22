part of 'connection_controller.dart';

mixin _ConnectionIdentityMixin on _ConnectionControllerBase {
  @override
  void _recordVerifiedIdentity(
    DeviceProfile dev,
    ServerEndpoint ep,
    int epVersion,
    PingResult ping,
  ) {
    final reported = ping.deviceId?.trim() ?? '';
    if (!ping.ok || reported.isEmpty) {
      // Never retain a stale identity cache when the latest probe fails or lacks device_id.
      _verifiedIdentities.remove(ep.id);
      return;
    }
    _verifiedIdentities[ep.id] = _VerifiedEndpointIdentity(
      deviceId: dev.id,
      origin: _originKey(ep),
      endpointVersion: epVersion,
      reportedDeviceId: reported,
    );
  }

  @override
  bool _isEndpointDeviceMismatched(ServerEndpoint ep) {
    final dev = state.activeDevice;
    if (dev == null) {
      return false;
    }
    final verified = _verifiedIdentities[ep.id];
    final currentOrigin = _originKey(ep);
    final currentVersion = _endpointVersion(ep.id);
    if (verified == null ||
        verified.deviceId != dev.id ||
        verified.origin != currentOrigin ||
        verified.endpointVersion != currentVersion) {
      return false;
    }
    final expected = dev.expectedDeviceId?.trim() ?? '';
    if (expected.isNotEmpty && verified.reportedDeviceId != expected) {
      return true;
    }
    for (final other in dev.endpoints) {
      if (other.id == ep.id) {
        continue;
      }
      final ov = _verifiedIdentities[other.id];
      if (ov != null &&
          ov.deviceId == dev.id &&
          ov.origin == _originKey(other) &&
          ov.endpointVersion == _endpointVersion(other.id) &&
          ov.reportedDeviceId != verified.reportedDeviceId) {
        return true;
      }
    }
    return false;
  }

  /// Strictly verifies endpoint identity before ANY credential egress.
  /// Returns `unreachable: true` only when the primary endpoint cannot be reached
  /// (so read-only failover may still try a verified trusted backup).
  @override
  Future<({bool ok, bool unreachable, String? error})>
      _verifyIdentityForCredentialEgress(
    DeviceProfile dev,
    ServerEndpoint ep,
    ({String deviceId, int epoch}) snap,
  ) async {
    if (!ep.canSendCredentials) {
      return (
        ok: false,
        unreachable: false,
        error: '当前接入地址尚未通过 HTTPS 验证或局域网明文确认，已阻止发送凭据',
      );
    }
    if (_isEndpointDeviceMismatched(ep)) {
      return (
        ok: false,
        unreachable: false,
        error: '检测到设备身份冲突，已阻止向该地址发送凭据',
      );
    }
    final expected = dev.expectedDeviceId?.trim() ?? '';
    final currentOrigin = _originKey(ep);
    final currentVersion = _endpointVersion(ep.id);
    final cached = _verifiedIdentities[ep.id];
    final hasFreshMatch = cached != null &&
        cached.deviceId == dev.id &&
        cached.origin == currentOrigin &&
        cached.endpointVersion == currentVersion &&
        (expected.isEmpty || cached.reportedDeviceId == expected);

    if (expected.isNotEmpty && hasFreshMatch) {
      if (state.deviceIdMismatchWarning != null) {
        return (
          ok: false,
          unreachable: false,
          error: '存在未解决的设备 ID 冲突，已阻止发送凭据',
        );
      }
      return (ok: true, unreachable: false, error: null);
    }

    if (expected.isNotEmpty) {
      final ping = await _api.pingEndpoint(ep);
      if (!_epochGuard.isCurrent(snap)) {
        return (ok: false, unreachable: false, error: null);
      }
      if (!ping.ok) {
        _verifiedIdentities.remove(ep.id);
        return (
          ok: false,
          unreachable: true,
          error: '无法验证目标设备身份：${ping.error ?? '探测失败'}',
        );
      }
      final gotId = ping.deviceId?.trim() ?? '';
      if (gotId.isEmpty) {
        _verifiedIdentities.remove(ep.id);
        return (
          ok: false,
          unreachable: false,
          error: '目标未返回 device_id，无法确认是否为已绑定设备，已阻止发送凭据',
        );
      }
      _recordVerifiedIdentity(dev, ep, currentVersion, ping);
      if (gotId != expected) {
        state = state.copyWith(
          deviceIdMismatchWarning:
              '目标地址返回的设备 ID (${_shortId(gotId)}) 与已绑定设备 (${_shortId(expected)}) 不一致，已阻止发送凭据。',
          mismatchedNewDeviceId: gotId,
        );
        return (
          ok: false,
          unreachable: false,
          error: '设备身份校验未通过，已阻止发送凭据',
        );
      }
      if (state.deviceIdMismatchWarning != null) {
        return (
          ok: false,
          unreachable: false,
          error: '存在未解决的设备 ID 冲突，已阻止发送凭据',
        );
      }
      return (ok: true, unreachable: false, error: null);
    }

    if (state.deviceIdMismatchWarning != null) {
      return (
        ok: false,
        unreachable: false,
        error: '存在未解决的设备 ID 冲突，已阻止发送凭据',
      );
    }
    return (ok: true, unreachable: false, error: null);
  }

  Future<String?> upsertEndpoint(
    String deviceId,
    ServerEndpoint endpoint,
  ) async {
    final err = ConnectionController.validateEndpointInput(
      baseUrl: endpoint.baseUrl,
      trustLevel: endpoint.trustLevel,
      pinnedCertSha256: endpoint.pinnedCertSha256,
    );
    if (err != null) {
      return err;
    }

    await _serializedStorage(() async {
      final isActiveDevice = deviceId == state.activeDeviceId;
      var endpointChangedActive = false;
      final updated = state.devices.map((d) {
        if (d.id != deviceId) {
          return d;
        }
        final idx = d.endpoints.indexWhere((e) => e.id == endpoint.id);
        final list = d.endpoints.toList();
        if (idx >= 0) {
          final prev = list[idx];
          if (d.activeEndpointId == prev.id) {
            endpointChangedActive = true;
          }
          final isSameOrigin =
              ServerEndpoint.sameOrigin(prev.baseUrl, endpoint.baseUrl);
          list[idx] = ServerEndpoint(
            id: prev.id,
            label: endpoint.label.trim().isNotEmpty
                ? endpoint.label.trim()
                : endpoint.baseUrl.trim(),
            baseUrl: endpoint.baseUrl.trim(),
            trustLevel: endpoint.trustLevel,
            pinnedCertSha256: endpoint.trustLevel == EndpointTrustLevel.pinnedHttps
                ? endpoint.pinnedCertSha256
                : null,
            customHeaders: isSameOrigin
                ? ServerEndpoint.sanitizeCustomHeaders(endpoint.customHeaders)
                : const {},
            userConfirmedLan: isSameOrigin &&
                endpoint.trustLevel == EndpointTrustLevel.manualLanHttp &&
                endpoint.userConfirmedLan,
          );
          _bumpEndpointVersion(prev.id);
        } else {
          _endpointVersions[endpoint.id] = 1;
          list.add(
            endpoint.copyWith(
              customHeaders:
                  ServerEndpoint.sanitizeCustomHeaders(endpoint.customHeaders),
              clearLatency: true,
            ),
          );
        }
        return d.copyWith(endpoints: List<ServerEndpoint>.unmodifiable(list));
      }).toList();

      final nextGen = (isActiveDevice && endpointChangedActive)
          ? _bumpSessionGen(deviceId)
          : state.sessionEpoch;
      final nextAuth = (isActiveDevice &&
              endpointChangedActive &&
              state.authStatus == AuthStatus.authenticating)
          ? AuthStatus.unauthenticated
          : state.authStatus;
      await _writeDevicesUnlocked(updated, activeDeviceId: state.activeDeviceId);
      final nextProbes = Map<String, PingResult>.from(state.probeResults)
        ..remove(endpoint.id);
      final markUnverified =
          isActiveDevice && endpointChangedActive && state.isAuthenticated;
      state = state.copyWith(
        devices: List<DeviceProfile>.unmodifiable(updated),
        authStatus: nextAuth,
        probeResults: nextProbes,
        clearLastError: true,
        sessionEpoch: nextGen,
        sessionVerification: markUnverified
            ? SessionVerificationStatus.unverifiedOffline
            : state.sessionVerification,
        sessionVerificationError:
            markUnverified ? '接入地址已更新，待在线验证' : state.sessionVerificationError,
      );
      if (isActiveDevice) {
        _recomputeMismatchBanner(nextProbes);
      }
    });
    if (deviceId == state.activeDeviceId) {
      await probeActiveDevice();
    }
    return null;
  }

  Future<String?> removeEndpoint(String deviceId, String endpointId) async {
    String? errorMsg;
    await _serializedStorage(() async {
      final dev = state.devices.where((d) => d.id == deviceId).firstOrNull;
      if (dev == null) {
        errorMsg = '设备不存在';
        return;
      }
      if (dev.endpoints.length <= 1) {
        errorMsg = '每台设备至少保留一个接入地址';
        return;
      }

      var needManualSelect = state.endpointSelectionRequired;
      final removedActive = dev.activeEndpointId == endpointId;
      final updated = state.devices.map((d) {
        if (d.id != deviceId) {
          return d;
        }
        final remaining = d.endpoints.where((e) => e.id != endpointId).toList();
        var nextActive = d.activeEndpointId;
        var nextSelectReq = d.endpointSelectionRequired;
        if (removedActive) {
          final safeCandidates =
              remaining.where((e) => e.allowsAutoCredentialFailover).toList();
          final hasBoundId = (d.expectedDeviceId?.trim() ?? '').isNotEmpty;
          if (safeCandidates.isNotEmpty && hasBoundId) {
            nextActive = safeCandidates.first.id;
            nextSelectReq = false;
          } else {
            // Require explicit selection when no verified bound HTTPS candidate exists.
            nextActive = safeCandidates.isNotEmpty
                ? safeCandidates.first.id
                : remaining.first.id;
            nextSelectReq = true;
          }
          if (deviceId == state.activeDeviceId) {
            needManualSelect = nextSelectReq;
          }
        }
        return d.copyWith(
          endpoints: List<ServerEndpoint>.unmodifiable(remaining),
          activeEndpointId: nextActive,
          endpointSelectionRequired: nextSelectReq,
        );
      }).toList();

      _verifiedIdentities.remove(endpointId);
      _endpointVersions.remove(endpointId);
      final nextGen = (deviceId == state.activeDeviceId && removedActive)
          ? _bumpSessionGen(deviceId)
          : state.sessionEpoch;
      final nextAuth = (deviceId == state.activeDeviceId &&
              removedActive &&
              state.authStatus == AuthStatus.authenticating)
          ? AuthStatus.unauthenticated
          : state.authStatus;
      final nextProbes = Map<String, PingResult>.from(state.probeResults)
        ..remove(endpointId);
      // Commit merged state synchronously BEFORE awaiting disk write so a concurrent
      // selectEndpoint cannot be reverted by a stale snapshot after await.
      state = state.copyWith(
        devices: List<DeviceProfile>.unmodifiable(updated),
        authStatus: nextAuth,
        probeResults: nextProbes,
        endpointSelectionRequired: needManualSelect,
        sessionEpoch: nextGen,
      );
      if (deviceId == state.activeDeviceId) {
        _recomputeMismatchBanner(nextProbes);
      }
      await _writeDevicesUnlocked(updated, activeDeviceId: state.activeDeviceId);
    });
    return errorMsg;
  }

  Future<void> selectEndpoint(String endpointId) async {
    final dev = state.activeDevice;
    if (dev == null || !dev.endpoints.any((e) => e.id == endpointId)) {
      return;
    }
    if (dev.activeEndpointId == endpointId &&
        !state.endpointSelectionRequired &&
        !dev.endpointSelectionRequired) {
      return;
    }
    // Atomically update activeEndpointId, clear selection gate, reset authenticating,
    // and bump session generation together so concurrent requests cannot hit the old endpoint.
    final gen = _bumpSessionGen(dev.id);
    final updatedSync = state.devices
        .map((d) => d.id == dev.id
            ? d.copyWith(
                activeEndpointId: endpointId,
                endpointSelectionRequired: false,
              )
            : d)
        .toList();
    final markUnverified = state.isAuthenticated;
    state = state.copyWith(
      devices: List<DeviceProfile>.unmodifiable(updatedSync),
      authStatus: state.authStatus == AuthStatus.authenticating
          ? AuthStatus.unauthenticated
          : state.authStatus,
      clearLastError: true,
      endpointSelectionRequired: false,
      sessionEpoch: gen,
      sessionVerification: markUnverified
          ? SessionVerificationStatus.unverifiedOffline
          : state.sessionVerification,
      sessionVerificationError:
          markUnverified ? '接入地址已切换，待在线验证' : state.sessionVerificationError,
    );
    await _serializedStorage(() async {
      final latest = state.devices.where((d) => d.id == dev.id).firstOrNull;
      if (latest == null || !_epochGuard.isCurrent((deviceId: dev.id, epoch: gen))) {
        return;
      }
      await _writeDevicesUnlocked(state.devices, activeDeviceId: dev.id);
    });
  }

  @override
  Future<void> probeActiveDevice() async {
    final dev = state.activeDevice;
    if (dev == null) {
      return;
    }
    final snap = _epochGuard.snapshot();
    final capturedVersions = <String, ({String origin, int version})>{
      for (final ep in dev.endpoints)
        ep.id: (origin: _originKey(ep), version: _endpointVersion(ep.id)),
    };
    state = state.copyWith(probing: true);

    try {
      final results = await Future.wait(
        dev.endpoints.map((ep) async {
          final res = await _api.pingEndpoint(ep);
          return (ep: ep, res: res);
        }),
      );

      if (!_epochGuard.isCurrent(snap)) {
        return;
      }

      await _serializedStorage(() async {
        if (!_epochGuard.isCurrent(snap)) {
          return;
        }
        final currentDev = state.activeDevice;
        if (currentDev == null || currentDev.id != dev.id) {
          return;
        }

        final mergedProbes = Map<String, PingResult>.from(state.probeResults);
        final latencyById = <String, int>{};
        for (final entry in results) {
          final cap = capturedVersions[entry.ep.id];
          final liveEp =
              currentDev.endpoints.where((e) => e.id == entry.ep.id).firstOrNull;
          if (cap == null || liveEp == null) {
            continue;
          }
          if (_originKey(liveEp) != cap.origin ||
              _endpointVersion(liveEp.id) != cap.version) {
            continue;
          }
          mergedProbes[liveEp.id] = entry.res;
          _recordVerifiedIdentity(currentDev, liveEp, cap.version, entry.res);
          if (entry.res.ok) {
            latencyById[liveEp.id] = entry.res.latencyMs;
          }
        }

        final updatedDevices = state.devices.map((d) {
          if (d.id != currentDev.id) {
            return d;
          }
          final nextEps = d.endpoints.map((ep) {
            final lat = latencyById[ep.id];
            return lat != null ? ep.copyWith(lastLatencyMs: lat) : ep;
          }).toList();
          return d.copyWith(endpoints: List<ServerEndpoint>.unmodifiable(nextEps));
        }).toList();

        try {
          await _vault.writeMetadata(
            _devicesKey,
            jsonEncode(updatedDevices.map((d) => d.toJson()).toList()),
          );
        } catch (_) {
          // Keep live probeResults visible even if latency cache persistence fails.
        }
        if (!_epochGuard.isCurrent(snap)) {
          return;
        }
        final mismatch = _detectMismatch(currentDev);
        state = state.copyWith(
          devices: List<DeviceProfile>.unmodifiable(updatedDevices),
          probeResults: Map<String, PingResult>.unmodifiable(mergedProbes),
          probing: false,
          deviceIdMismatchWarning: mismatch?.warning,
          mismatchedNewDeviceId: mismatch?.newDeviceId,
          clearMismatchWarning: mismatch == null,
        );
      });
    } finally {
      if (_epochGuard.isCurrent(snap) && state.probing) {
        state = state.copyWith(probing: false);
      }
    }
  }

  @override
  ({String warning, String? newDeviceId})? _detectMismatch(DeviceProfile dev) {
    final expected = dev.expectedDeviceId?.trim() ?? '';
    final seenIds = <String>{};
    String? firstDifferent;
    for (final ep in dev.endpoints) {
      final verified = _verifiedIdentities[ep.id];
      if (verified == null ||
          verified.deviceId != dev.id ||
          verified.origin != _originKey(ep) ||
          verified.endpointVersion != _endpointVersion(ep.id)) {
        continue;
      }
      final id = verified.reportedDeviceId;
      seenIds.add(id);
      if (expected.isNotEmpty && id != expected) {
        firstDifferent ??= id;
      }
    }
    if (firstDifferent != null) {
      return (
        warning:
            '检测到接入地址返回的设备 ID 与已绑定设备不一致（当前绑定 ${_shortId(expected)}，新响应 ${_shortId(firstDifferent)}），已阻止自动切换和发送凭据。',
        newDeviceId: firstDifferent,
      );
    }
    if (seenIds.length > 1) {
      final ids = seenIds.map(_shortId).join(' / ');
      return (
        warning: '同一设备下的不同接入地址返回了不同的设备 ID（$ids），请核对地址是否指向同一台 U30Air。',
        newDeviceId: null,
      );
    }
    return null;
  }

  void _recomputeMismatchBanner(Map<String, PingResult> results) {
    final dev = state.activeDevice;
    if (dev == null) {
      return;
    }
    final mismatch = _detectMismatch(dev);
    state = state.copyWith(
      deviceIdMismatchWarning: mismatch?.warning,
      mismatchedNewDeviceId: mismatch?.newDeviceId,
      clearMismatchWarning: mismatch == null,
    );
  }

  Future<void> acceptNewDeviceIdentity(String newDeviceId) async {
    final dev = state.activeDevice;
    final cleanId = newDeviceId.trim();
    if (dev == null || cleanId.isEmpty) {
      return;
    }
    final gen = _bumpSessionGen(dev.id);
    state = state.copyWith(
      authStatus: AuthStatus.unauthenticated,
      clearBearerToken: true,
      clearMismatchWarning: true,
      clearLastError: true,
      sessionEpoch: gen,
    );
    await _serializedStorage(() async {
      await _vault.deleteToken(dev.id);
      if (!_epochGuard.isCurrent((deviceId: dev.id, epoch: gen))) {
        return;
      }
      final updated = state.devices
          .map((d) => d.id == dev.id
              ? d.copyWith(
                  expectedDeviceId: cleanId,
                  sessionEpoch: d.sessionEpoch + 1,
                )
              : d)
          .toList();
      await _writeDevicesUnlocked(updated, activeDeviceId: dev.id);
      state = state.copyWith(devices: List<DeviceProfile>.unmodifiable(updated));
    });
  }
}
