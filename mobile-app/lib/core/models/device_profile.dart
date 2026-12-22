final RegExp _sha256HexPattern = RegExp(r'^[0-9a-fA-F]{64}$');

/// Defines how transport-layer identity is established before sending credentials.
enum EndpointTrustLevel {
  /// Publicly trusted HTTPS certificate (e.g. own domain or Tailscale *.ts.net).
  trustedHttps,

  /// Self-signed HTTPS (typically :8443) pinned to an out-of-band SHA-256 leaf cert fingerprint.
  pinnedHttps,

  /// Bound Tailscale node IP inside an encrypted tailnet tunnel.
  trustedTailscale,

  /// Plaintext HTTP on a local LAN. Never allowed for automatic credentialed failover.
  manualLanHttp,
}

class ServerEndpoint {
  const ServerEndpoint({
    required this.id,
    required this.label,
    required this.baseUrl,
    required this.trustLevel,
    this.pinnedCertSha256,
    this.customHeaders = const {},
    this.userConfirmedLan = false,
    this.lastLatencyMs,
  });

  final String id;
  final String label;
  final String baseUrl;
  final EndpointTrustLevel trustLevel;
  final String? pinnedCertSha256;

  /// Optional reverse-proxy auth headers (e.g. custom access key header on own domain).
  final Map<String, String> customHeaders;
  final bool userConfirmedLan;
  final int? lastLatencyMs;

  static const Set<String> _forbiddenHeaders = {
    'authorization',
    'proxy-authorization',
    'cookie',
    'host',
    'content-length',
    'transfer-encoding',
    'origin',
    'referer',
    'connection',
  };

  static final RegExp _headerNamePattern = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

  static bool isHeaderAllowed(String name, String value) {
    // Reject control characters BEFORE trimming so raw leading/trailing CRLF fails.
    if (name.contains('\r') ||
        name.contains('\n') ||
        name.contains('\x00') ||
        value.contains('\r') ||
        value.contains('\n') ||
        value.contains('\x00')) {
      return false;
    }
    final trimmedName = name.trim();
    if (trimmedName.isEmpty || !_headerNamePattern.hasMatch(trimmedName)) {
      return false;
    }
    if (_forbiddenHeaders.contains(trimmedName.toLowerCase())) {
      return false;
    }
    return true;
  }

  static Map<String, String> sanitizeCustomHeaders(Map<String, String> raw) {
    final out = <String, String>{};
    raw.forEach((key, value) {
      if (isHeaderAllowed(key, value)) {
        out[key.trim()] = value.trim();
      }
    });
    return Map<String, String>.unmodifiable(out);
  }

  Uri? get parsedUri => Uri.tryParse(baseUrl.trim());

  bool get hasValidPin =>
      pinnedCertSha256 != null &&
      _sha256HexPattern.hasMatch(pinnedCertSha256!.trim());

  /// Returns true ONLY when the endpoint authenticates the peer cryptographically
  /// or runs over an explicitly trusted encrypted tunnel.
  bool get allowsAutoCredentialFailover {
    final uri = parsedUri;
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return false;
    switch (trustLevel) {
      case EndpointTrustLevel.trustedHttps:
        return uri.scheme == 'https';
      case EndpointTrustLevel.pinnedHttps:
        return uri.scheme == 'https' && hasValidPin;
      case EndpointTrustLevel.trustedTailscale:
        // Require HTTPS until an active tailnet/node binding verifier is attached.
        return uri.scheme == 'https';
      case EndpointTrustLevel.manualLanHttp:
        return false;
    }
  }

  /// True when the client is allowed to send Bearer tokens after user confirmation.
  bool get canSendCredentials {
    if (allowsAutoCredentialFailover) return true;
    return trustLevel == EndpointTrustLevel.manualLanHttp && userConfirmedLan;
  }

  static String _normalizedOrigin(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return '';
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:${uri.port}';
  }

  static bool sameOrigin(String urlA, String urlB) {
    final a = _normalizedOrigin(urlA);
    final b = _normalizedOrigin(urlB);
    return a.isNotEmpty && a == b;
  }

  ServerEndpoint copyWith({
    String? label,
    String? baseUrl,
    EndpointTrustLevel? trustLevel,
    String? pinnedCertSha256,
    bool clearPinnedCert = false,
    Map<String, String>? customHeaders,
    bool? userConfirmedLan,
    int? lastLatencyMs,
    bool clearLatency = false,
  }) {
    final nextBaseUrl = baseUrl ?? this.baseUrl;
    final originChanged =
        baseUrl != null && _normalizedOrigin(nextBaseUrl) != _normalizedOrigin(this.baseUrl);
    return ServerEndpoint(
      id: id,
      label: label ?? this.label,
      baseUrl: nextBaseUrl,
      trustLevel: trustLevel ?? this.trustLevel,
      pinnedCertSha256: (originChanged || clearPinnedCert)
          ? null
          : (pinnedCertSha256 ?? this.pinnedCertSha256),
      customHeaders: originChanged
          ? const {}
          : sanitizeCustomHeaders(customHeaders ?? this.customHeaders),
      userConfirmedLan: originChanged
          ? false
          : (userConfirmedLan ?? this.userConfirmedLan),
      lastLatencyMs: clearLatency ? null : (lastLatencyMs ?? this.lastLatencyMs),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'base_url': baseUrl,
        'trust_level': trustLevel.name,
        'pinned_cert_sha256': pinnedCertSha256,
        'custom_headers': sanitizeCustomHeaders(customHeaders),
        'user_confirmed_lan': userConfirmedLan,
        'last_latency_ms': lastLatencyMs,
      };

  factory ServerEndpoint.fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString().trim() ?? '';
    final baseUrl = json['base_url']?.toString().trim() ?? '';
    if (id.isEmpty || baseUrl.isEmpty) {
      throw const FormatException('端点配置缺少 id 或 base_url');
    }
    final rawTrust = json['trust_level']?.toString() ?? '';
    EndpointTrustLevel trustLevel = EndpointTrustLevel.manualLanHttp;
    var knownTrust = false;
    for (final v in EndpointTrustLevel.values) {
      if (v.name == rawTrust) {
        trustLevel = v;
        knownTrust = true;
        break;
      }
    }
    final rawHeaders = json['custom_headers'];
    final headerMap = <String, String>{};
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) {
        if (k != null && v != null) {
          headerMap[k.toString()] = v.toString();
        }
      });
    }
    final rawPin = json['pinned_cert_sha256']?.toString().trim();
    final rawLatency = json['last_latency_ms'];
    return ServerEndpoint(
      id: id,
      label: json['label']?.toString().trim().isNotEmpty == true
          ? json['label'].toString().trim()
          : baseUrl,
      baseUrl: baseUrl,
      trustLevel: trustLevel,
      pinnedCertSha256: (rawPin == null || rawPin.isEmpty) ? null : rawPin,
      customHeaders: sanitizeCustomHeaders(headerMap),
      userConfirmedLan: knownTrust && json['user_confirmed_lan'] == true,
      lastLatencyMs: rawLatency is num ? rawLatency.toInt() : null,
    );
  }
}

class DeviceProfile {
  const DeviceProfile({
    required this.id,
    required this.name,
    required this.username,
    required this.endpoints,
    required this.activeEndpointId,
    this.expectedDeviceId,
    this.sessionEpoch = 1,
    this.endpointSelectionRequired = false,
  });

  final String id;
  final String name;
  final String username;
  final String? expectedDeviceId;
  final int sessionEpoch;
  final bool endpointSelectionRequired;
  final List<ServerEndpoint> endpoints;
  final String activeEndpointId;

  ServerEndpoint get activeEndpoint => endpoints.firstWhere(
        (e) => e.id == activeEndpointId,
        orElse: () => endpoints.first,
      );

  DeviceProfile copyWith({
    String? name,
    String? username,
    String? expectedDeviceId,
    bool clearExpectedDeviceId = false,
    int? sessionEpoch,
    bool? endpointSelectionRequired,
    List<ServerEndpoint>? endpoints,
    String? activeEndpointId,
  }) {
    return DeviceProfile(
      id: id,
      name: name ?? this.name,
      username: username ?? this.username,
      expectedDeviceId: clearExpectedDeviceId
          ? null
          : (expectedDeviceId ?? this.expectedDeviceId),
      sessionEpoch: sessionEpoch ?? this.sessionEpoch,
      endpointSelectionRequired:
          endpointSelectionRequired ?? this.endpointSelectionRequired,
      endpoints: endpoints ?? this.endpoints,
      activeEndpointId: activeEndpointId ?? this.activeEndpointId,
    );
  }

  DeviceProfile bumpSessionEpoch() => copyWith(sessionEpoch: sessionEpoch + 1);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'username': username,
        'expected_device_id': expectedDeviceId,
        'session_epoch': sessionEpoch,
        'endpoint_selection_required': endpointSelectionRequired,
        'endpoints': endpoints.map((e) => e.toJson()).toList(),
        'active_endpoint_id': activeEndpointId,
      };

  factory DeviceProfile.fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString().trim() ?? '';
    final rawEndpoints = json['endpoints'];
    if (id.isEmpty || rawEndpoints is! List || rawEndpoints.isEmpty) {
      throw const FormatException('设备配置无效：缺少 id 或端点列表');
    }
    final endpoints = <ServerEndpoint>[];
    for (final item in rawEndpoints) {
      if (item is Map) {
        try {
          endpoints.add(ServerEndpoint.fromJson(Map<String, dynamic>.from(item)));
        } catch (_) {
          // Skip malformed endpoint entries instead of crashing startup.
        }
      }
    }
    if (endpoints.isEmpty) {
      throw const FormatException('设备配置无效：没有可用端点');
    }
    final rawActive = json['active_endpoint_id']?.toString() ?? '';
    String activeId;
    bool selectionRequired = json['endpoint_selection_required'] == true;
    final rawExpected = json['expected_device_id']?.toString().trim();
    if (endpoints.any((e) => e.id == rawActive)) {
      activeId = rawActive;
    } else {
      final safeEp = endpoints.where((e) => e.allowsAutoCredentialFailover);
      if (safeEp.isNotEmpty && rawExpected != null && rawExpected.isNotEmpty) {
        activeId = safeEp.first.id;
      } else {
        activeId = safeEp.isNotEmpty ? safeEp.first.id : endpoints.first.id;
        selectionRequired = true;
      }
    }
    final rawEpoch = json['session_epoch'];
    return DeviceProfile(
      id: id,
      name: json['name']?.toString().trim().isNotEmpty == true
          ? json['name'].toString().trim()
          : id,
      username: json['username']?.toString().trim().isNotEmpty == true
          ? json['username'].toString().trim()
          : 'ubuntu',
      expectedDeviceId:
          (rawExpected == null || rawExpected.isEmpty) ? null : rawExpected,
      sessionEpoch: rawEpoch is num && rawEpoch.toInt() > 0 ? rawEpoch.toInt() : 1,
      endpointSelectionRequired: selectionRequired,
      endpoints: List<ServerEndpoint>.unmodifiable(endpoints),
      activeEndpointId: activeId,
    );
  }
}

enum PendingWriteStatus {
  inFlight,
  needsVerification,
  confirmed,
  unknown,
}

/// Fine-grained write lifecycle phase (Codex P0-1 / P0-2).
/// Persisted alongside legacy [PendingWriteStatus] so existing flows and tests remain compatible.
enum WriteLifecyclePhase {
  prepared,
  submitted,
  accepted,
  verifying,
  succeeded,
  partial,
  failed,
  unknown,
}

WriteLifecyclePhase _inferPhaseFromStatus(PendingWriteStatus status) {
  switch (status) {
    case PendingWriteStatus.inFlight:
      return WriteLifecyclePhase.submitted;
    case PendingWriteStatus.confirmed:
      return WriteLifecyclePhase.succeeded;
    case PendingWriteStatus.needsVerification:
    case PendingWriteStatus.unknown:
      return WriteLifecyclePhase.unknown;
  }
}

class PendingWriteRecord {
  const PendingWriteRecord({
    required this.id,
    required this.deviceId,
    required this.action,
    required this.targetScope,
    required this.createdAtEpochSec,
    required this.status,
    this.trackingId,
    WriteLifecyclePhase? phase,
    this.sessionEpoch,
    this.endpointVersion,
    this.simSlot,
    this.iccidMasked,
    this.detailSummary,
    this.pendingFields = const [],
  }) : _phase = phase;

  final String id;
  final String deviceId;
  final String action;
  final String targetScope;
  final String? trackingId;
  final int createdAtEpochSec;
  final PendingWriteStatus status;
  final WriteLifecyclePhase? _phase;
  final int? sessionEpoch;
  final int? endpointVersion;
  final int? simSlot;
  final String? iccidMasked;
  final String? detailSummary;
  final List<String> pendingFields;

  WriteLifecyclePhase get phase => _phase ?? _inferPhaseFromStatus(status);

  PendingWriteRecord copyWith({
    PendingWriteStatus? status,
    String? trackingId,
    WriteLifecyclePhase? phase,
    int? sessionEpoch,
    int? endpointVersion,
    int? simSlot,
    String? iccidMasked,
    String? detailSummary,
    bool clearDetailSummary = false,
    List<String>? pendingFields,
  }) {
    final nextStatus = status ?? this.status;
    return PendingWriteRecord(
      id: id,
      deviceId: deviceId,
      action: action,
      targetScope: targetScope,
      createdAtEpochSec: createdAtEpochSec,
      status: nextStatus,
      trackingId: trackingId ?? this.trackingId,
      phase: phase ??
          (status != null && status != this.status
              ? _inferPhaseFromStatus(nextStatus)
              : _phase),
      sessionEpoch: sessionEpoch ?? this.sessionEpoch,
      endpointVersion: endpointVersion ?? this.endpointVersion,
      simSlot: simSlot ?? this.simSlot,
      iccidMasked: iccidMasked ?? this.iccidMasked,
      detailSummary: clearDetailSummary ? null : (detailSummary ?? this.detailSummary),
      pendingFields: pendingFields ?? this.pendingFields,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'device_id': deviceId,
        'action': action,
        'target_scope': targetScope,
        'tracking_id': trackingId,
        'created_at': createdAtEpochSec,
        'status': status.name,
        'phase': phase.name,
        if (sessionEpoch != null) 'session_epoch': sessionEpoch,
        if (endpointVersion != null) 'endpoint_version': endpointVersion,
        if (simSlot != null) 'sim_slot': simSlot,
        if (iccidMasked != null) 'iccid_masked': iccidMasked,
        if (detailSummary != null) 'detail_summary': detailSummary,
        if (pendingFields.isNotEmpty) 'pending_fields': pendingFields,
      };

  factory PendingWriteRecord.fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString().trim() ?? '';
    final deviceId = json['device_id']?.toString().trim() ?? '';
    final action = json['action']?.toString().trim() ?? '';
    if (id.isEmpty || deviceId.isEmpty || action.isEmpty) {
      throw const FormatException('待确认操作记录格式无效');
    }
    final rawStatus = json['status']?.toString() ?? '';
    var status = PendingWriteStatus.unknown;
    for (final s in PendingWriteStatus.values) {
      if (s.name == rawStatus) {
        status = s;
        break;
      }
    }
    WriteLifecyclePhase? phase;
    final rawPhase = json['phase']?.toString().trim() ?? '';
    if (rawPhase.isNotEmpty) {
      for (final p in WriteLifecyclePhase.values) {
        if (p.name == rawPhase) {
          phase = p;
          break;
        }
      }
    }
    final rawTracking = json['tracking_id']?.toString().trim();
    final rawCreated = json['created_at'];
    final rawEpoch = json['session_epoch'];
    final rawEpVer = json['endpoint_version'];
    final rawSlot = json['sim_slot'];
    final rawMasked = json['iccid_masked']?.toString().trim();
    final rawSummary = json['detail_summary']?.toString().trim();
    final rawFields = json['pending_fields'];
    final pendingFields = rawFields is List
        ? List<String>.unmodifiable(
            rawFields
                .map((e) => e?.toString().trim() ?? '')
                .where((e) => e.isNotEmpty),
          )
        : const <String>[];
    return PendingWriteRecord(
      id: id,
      deviceId: deviceId,
      action: action,
      targetScope: json['target_scope']?.toString() ?? '',
      trackingId:
          (rawTracking == null || rawTracking.isEmpty) ? null : rawTracking,
      createdAtEpochSec: rawCreated is num ? rawCreated.toInt() : 0,
      status: status,
      phase: phase ?? _inferPhaseFromStatus(status),
      sessionEpoch: rawEpoch is num ? rawEpoch.toInt() : null,
      endpointVersion: rawEpVer is num ? rawEpVer.toInt() : null,
      simSlot: rawSlot is num ? rawSlot.toInt() : null,
      iccidMasked: (rawMasked == null || rawMasked.isEmpty) ? null : rawMasked,
      detailSummary:
          (rawSummary == null || rawSummary.isEmpty) ? null : rawSummary,
      pendingFields: pendingFields,
    );
  }
}
