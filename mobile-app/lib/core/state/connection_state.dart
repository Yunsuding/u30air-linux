part of 'connection_controller.dart';

enum AuthStatus {
  noDevice,
  unauthenticated,
  authenticating,
  authenticated,
}

enum SessionVerificationStatus {
  unknown,
  verifying,
  verified,
  unverifiedOffline,
}

class U30ConnectionState {
  const U30ConnectionState({
    this.initialized = false,
    this.devices = const [],
    this.activeDeviceId,
    this.authStatus = AuthStatus.noDevice,
    this.bearerToken,
    this.probeResults = const {},
    this.probing = false,
    this.deviceIdMismatchWarning,
    this.mismatchedNewDeviceId,
    this.lastError,
    this.pendingWrites = const [],
    this.pendingLedgerCorrupted = false,
    this.endpointSelectionRequired = false,
    this.sessionEpoch = 0,
    this.sessionVerification = SessionVerificationStatus.unknown,
    this.sessionVerificationError,
  });

  final bool initialized;
  final List<DeviceProfile> devices;
  final String? activeDeviceId;
  final AuthStatus authStatus;
  final String? bearerToken;
  final Map<String, PingResult> probeResults;
  final bool probing;
  final String? deviceIdMismatchWarning;
  final String? mismatchedNewDeviceId;
  final String? lastError;
  final List<PendingWriteRecord> pendingWrites;
  final bool pendingLedgerCorrupted;
  final bool endpointSelectionRequired;
  final int sessionEpoch;
  final SessionVerificationStatus sessionVerification;
  final String? sessionVerificationError;

  DeviceProfile? get activeDevice {
    if (devices.isEmpty) {
      return null;
    }
    if (activeDeviceId == null) {
      return devices.first;
    }
    for (final d in devices) {
      if (d.id == activeDeviceId) {
        return d;
      }
    }
    return devices.first;
  }

  ServerEndpoint? get activeEndpoint => activeDevice?.activeEndpoint;

  bool get isAuthenticated =>
      authStatus == AuthStatus.authenticated &&
      bearerToken != null &&
      bearerToken!.isNotEmpty &&
      activeDevice != null &&
      !endpointSelectionRequired;

  List<PendingWriteRecord> get activePendingWrites {
    final devId = activeDevice?.id;
    if (devId == null) {
      return const [];
    }
    return pendingWrites.where((r) => r.deviceId == devId).toList();
  }

  U30ConnectionState copyWith({
    bool? initialized,
    List<DeviceProfile>? devices,
    String? activeDeviceId,
    bool clearActiveDeviceId = false,
    AuthStatus? authStatus,
    String? bearerToken,
    bool clearBearerToken = false,
    Map<String, PingResult>? probeResults,
    bool? probing,
    String? deviceIdMismatchWarning,
    bool clearMismatchWarning = false,
    String? mismatchedNewDeviceId,
    String? lastError,
    bool clearLastError = false,
    List<PendingWriteRecord>? pendingWrites,
    bool? pendingLedgerCorrupted,
    bool? endpointSelectionRequired,
    int? sessionEpoch,
    SessionVerificationStatus? sessionVerification,
    String? sessionVerificationError,
    bool clearSessionVerificationError = false,
  }) {
    return U30ConnectionState(
      initialized: initialized ?? this.initialized,
      devices: devices ?? this.devices,
      activeDeviceId:
          clearActiveDeviceId ? null : (activeDeviceId ?? this.activeDeviceId),
      authStatus: authStatus ?? this.authStatus,
      bearerToken: clearBearerToken ? null : (bearerToken ?? this.bearerToken),
      probeResults: probeResults ?? this.probeResults,
      probing: probing ?? this.probing,
      deviceIdMismatchWarning: clearMismatchWarning
          ? null
          : (deviceIdMismatchWarning ?? this.deviceIdMismatchWarning),
      mismatchedNewDeviceId: clearMismatchWarning
          ? null
          : (mismatchedNewDeviceId ?? this.mismatchedNewDeviceId),
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      pendingWrites: pendingWrites ?? this.pendingWrites,
      pendingLedgerCorrupted:
          pendingLedgerCorrupted ?? this.pendingLedgerCorrupted,
      endpointSelectionRequired:
          endpointSelectionRequired ?? this.endpointSelectionRequired,
      sessionEpoch: sessionEpoch ?? this.sessionEpoch,
      sessionVerification: sessionVerification ?? this.sessionVerification,
      sessionVerificationError: clearSessionVerificationError
          ? null
          : (sessionVerificationError ?? this.sessionVerificationError),
    );
  }
}

class _VerifiedEndpointIdentity {
  const _VerifiedEndpointIdentity({
    required this.deviceId,
    required this.origin,
    required this.endpointVersion,
    required this.reportedDeviceId,
  });

  final String deviceId;
  final String origin;
  final int endpointVersion;
  final String reportedDeviceId;
}

class _PendingPasswordChange {
  _PendingPasswordChange({
    required this.deviceId,
    required this.epoch,
    required this.credVer,
    required this.oldToken,
  });

  final String deviceId;
  final int epoch;
  final int credVer;
  final String oldToken;
  bool deferredUnauthorized = false;
}

String _originKey(ServerEndpoint ep) {
  final u = ep.parsedUri;
  if (u == null || !u.hasAuthority) {
    return ep.baseUrl.trim().toLowerCase();
  }
  return '${u.scheme.toLowerCase()}://${u.host.toLowerCase()}:${u.port}';
}

Map<String, dynamic> _freezeMap(Map<String, dynamic> src) =>
    Map<String, dynamic>.unmodifiable(Map<String, dynamic>.from(src));

String _shortId(String id) => id.length > 10 ? id.substring(0, 10) : id;

bool? _parseStrictOk(Map<String, dynamic> data) {
  if (!data.containsKey('ok')) return null;
  final raw = data['ok'];
  if (raw == true || raw == 1 || raw == '1') return true;
  if (raw == false || raw == 0 || raw == '0') return false;
  return null;
}
