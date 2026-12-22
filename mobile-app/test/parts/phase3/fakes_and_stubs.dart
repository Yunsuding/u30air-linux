part of '../../phase3_vowifi_and_device_ops_test.dart';

class _FakeHttpAdapter implements HttpClientAdapter {
  _FakeHttpAdapter(this.handler);

  final _Handler handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

class _FakeVoiceEngine implements VoiceAudioEngine {
  _FakeVoiceEngine({this.grantPermission = true});

  bool grantPermission;
  bool opened = false;
  int? openedRate;
  bool muted = false;
  AudioRoute route = AudioRoute.earpiece;
  int openCalls = 0;
  int closeCalls = 0;
  int flushCalls = 0;
  Uint8List nextMicBytes = Uint8List(0);
  final List<Uint8List> playedDownlink = [];
  void Function(AudioRoute route, {required bool paused})? _routeListener;

  void emitRouteChange(AudioRoute next, {required bool paused}) {
    route = next;
    _routeListener?.call(next, paused: paused);
  }

  @override
  void setRouteChangeListener(
    void Function(AudioRoute route, {required bool paused})? listener,
  ) {
    _routeListener = listener;
  }

  @override
  bool get isSupported => true;

  @override
  Future<bool> ensureMicPermission() async => grantPermission;

  @override
  Future<void> openSession(int sampleRateHz) async {
    openCalls++;
    opened = true;
    openedRate = sampleRateHz;
  }

  @override
  Future<Uint8List> drainMicPcm({int maxBytes = 5120}) async {
    if (maxBytes <= 0 || muted) return Uint8List(0);
    return nextMicBytes;
  }

  @override
  Future<void> playDownlinkPcm(Uint8List pcm16Le) async {
    playedDownlink.add(pcm16Le);
  }

  @override
  Future<bool> flushPlayback() async {
    flushCalls++;
    return true;
  }

  @override
  Future<AudioRoute> setRoute(AudioRoute next) async {
    route = next;
    return next;
  }

  @override
  Future<AudioRoute> getCurrentRoute() async => route;

  @override
  Future<void> setMuted(bool next) async {
    muted = next;
  }

  @override
  Future<void> closeSession() async {
    closeCalls++;
    opened = false;
  }
}

ResponseBody _json(Map<String, dynamic> body, {int status = 200}) {
  return ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

Map<String, dynamic> _decodeBody(RequestOptions options) {
  if (options.data is Map<String, dynamic>) {
    return options.data as Map<String, dynamic>;
  }
  if (options.data is Map) {
    return Map<String, dynamic>.from(options.data as Map);
  }
  if (options.data is String && (options.data as String).isNotEmpty) {
    return Map<String, dynamic>.from(jsonDecode(options.data as String) as Map);
  }
  return const {};
}

Map<String, dynamic> _decodeReq(Map<String, dynamic> body) {
  final raw = body['req'];
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) return Map<String, dynamic>.from(raw);
  return const {};
}

class _ThrowingDeleteVault extends InMemorySecureVault {
  bool throwOnDelete = false;

  @override
  Future<void> deleteToken(String deviceId) async {
    if (throwOnDelete) {
      throw StateError('keystore delete error');
    }
    await super.deleteToken(deviceId);
  }
}

class _HookVoiceEngine extends _FakeVoiceEngine {
  Future<void> Function(int rate)? onOpen;
  Future<Uint8List> Function()? onDrain;
  Future<Uint8List> Function(int maxBytes)? onDrainWithMaxBytes;
  Future<AudioRoute> Function(AudioRoute route)? onSetRoute;
  Future<AudioRoute> Function()? onGetCurrentRoute;

  @override
  Future<void> openSession(int sampleRateHz) async {
    if (onOpen != null) {
      await onOpen!(sampleRateHz);
    }
    await super.openSession(sampleRateHz);
  }

  @override
  Future<Uint8List> drainMicPcm({int maxBytes = 5120}) async {
    if (onDrainWithMaxBytes != null) {
      return onDrainWithMaxBytes!(maxBytes);
    }
    if (onDrain != null) {
      return onDrain!();
    }
    return super.drainMicPcm(maxBytes: maxBytes);
  }

  @override
  Future<AudioRoute> setRoute(AudioRoute next) async {
    if (onSetRoute != null) {
      return onSetRoute!(next);
    }
    return super.setRoute(next);
  }

  @override
  Future<AudioRoute> getCurrentRoute() async {
    if (onGetCurrentRoute != null) {
      return onGetCurrentRoute!();
    }
    return super.getCurrentRoute();
  }
}

Future<ProviderContainer> _createAuthed({
  required _Handler handler,
  VoiceAudioEngine? voiceEngine,
  SecureVault? customVault,
}) async {
  final vault = customVault ?? InMemorySecureVault();
  final client = U30ApiClient(
    dioFactory: (ep, _) {
      final dio = Dio(
        BaseOptions(
          followRedirects: false,
          validateStatus: (s) => s != null && s < 600,
        ),
      );
      dio.httpClientAdapter = _FakeHttpAdapter((opts) async {
        if (opts.uri.path == '/api/ping') {
          return _json({
            'ok': 1,
            'service': 'u30air-webui',
            'device_id': 'dev-p3-1',
            'panel_version': '1.0.0',
          });
        }
        if (opts.uri.path == '/api/login') {
          return _json({
            'ok': 1,
            'token': 'tok-p3-initial',
            'expires_at': 1999999999,
          });
        }
        return handler(opts);
      });
      return dio;
    },
  );

  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
      if (voiceEngine != null)
        voiceAudioEngineProvider.overrideWithValue(voiceEngine),
    ],
  );
  final conn = container.read(connectionProvider.notifier);
  await conn.initialize();
  await conn.addDevice(
    name: 'Phase3Router',
    username: 'root',
    initialEndpoint: const ServerEndpoint(
      id: 'ep-p3',
      label: 'HTTPS',
      baseUrl: 'https://router.example.test',
      trustLevel: EndpointTrustLevel.trustedHttps,
    ),
  );
  expect(await conn.login(username: 'root', password: 'oldPassword1'), isTrue);
  return container;
}


class _ThrowingGatedWriteStore extends PendingWriteStore {
  _ThrowingGatedWriteStore(super.vault, {this.onBeforeRecord});

  Future<void>? Function()? onBeforeRecord;

  @override
  Future<PendingWriteRecord> beginWrite({
    required String deviceId,
    required String action,
    required String targetScope,
    String? trackingId,
    int? sessionEpoch,
    int? endpointVersion,
    int? simSlot,
    String? iccidMasked,
  }) async {
    final gate = onBeforeRecord?.call();
    if (gate != null) {
      await gate;
    }
    return super.beginWrite(
      deviceId: deviceId,
      action: action,
      targetScope: targetScope,
      trackingId: trackingId,
      sessionEpoch: sessionEpoch,
      endpointVersion: endpointVersion,
      simSlot: simSlot,
      iccidMasked: iccidMasked,
    );
  }
}

class _StubVoWifiController extends VoWifiController {
  _StubVoWifiController(this._bundle, {this.serviceStatusStale = false});

  final VoWifiStatusBundle _bundle;
  final bool serviceStatusStale;

  @override
  VoWifiState build() => VoWifiState(
        bundle: _bundle,
        serviceStatusStale: serviceStatusStale,
      );
}

class _MutableVoWifiController extends VoWifiController {
  _MutableVoWifiController(this._initial);

  final VoWifiStatusBundle _initial;

  @override
  VoWifiState build() => VoWifiState(bundle: _initial);

  void emitBundle(VoWifiStatusBundle next) {
    state = state.copyWith(bundle: next);
  }
}

class _HookSecureVault extends InMemorySecureVault {
  Future<void> Function(String key, String value)? onWriteMetadata;

  @override
  Future<void> writeMetadata(String key, String value) async {
    if (onWriteMetadata != null) {
      await onWriteMetadata!(key, value);
    }
    await super.writeMetadata(key, value);
  }
}

class _CleanupFaultWriteStore extends PendingWriteStore {
  _CleanupFaultWriteStore(
    super.vault, {
    this.onBeforeRecord,
    this.onMarkConfirmed,
    this.onMarkNeedsVerification,
    this.onLoad,
  });

  Future<void>? Function()? onBeforeRecord;
  Future<List<PendingWriteRecord>> Function(String id)? onMarkConfirmed;
  Future<List<PendingWriteRecord>> Function(String id)? onMarkNeedsVerification;
  Future<List<PendingWriteRecord>> Function()? onLoad;

  @override
  Future<PendingWriteRecord> beginWrite({
    required String deviceId,
    required String action,
    required String targetScope,
    String? trackingId,
    int? sessionEpoch,
    int? endpointVersion,
    int? simSlot,
    String? iccidMasked,
  }) async {
    final gate = onBeforeRecord?.call();
    if (gate != null) await gate;
    return super.beginWrite(
      deviceId: deviceId,
      action: action,
      targetScope: targetScope,
      trackingId: trackingId,
      sessionEpoch: sessionEpoch,
      endpointVersion: endpointVersion,
      simSlot: simSlot,
      iccidMasked: iccidMasked,
    );
  }

  @override
  Future<List<PendingWriteRecord>> markConfirmed(String id) {
    if (onMarkConfirmed != null) return onMarkConfirmed!(id);
    return super.markConfirmed(id);
  }

  @override
  Future<List<PendingWriteRecord>> markNeedsVerification(
    String id, {
    String? trackingId,
    WriteLifecyclePhase? phase,
    String? detailSummary,
    List<String>? pendingFields,
  }) {
    if (onMarkNeedsVerification != null) return onMarkNeedsVerification!(id);
    return super.markNeedsVerification(
      id,
      trackingId: trackingId,
      phase: phase,
      detailSummary: detailSummary,
      pendingFields: pendingFields,
    );
  }

  @override
  Future<List<PendingWriteRecord>> load({bool promoteInFlight = true}) {
    if (onLoad != null) return onLoad!();
    return super.load(promoteInFlight: promoteInFlight);
  }
}

class _ThrowingPingApiClient extends U30ApiClient {
  _ThrowingPingApiClient({
    required this.shouldThrow,
    super.dioFactory,
  });

  final bool Function(ServerEndpoint ep) shouldThrow;

  @override
  Future<PingResult> pingEndpoint(ServerEndpoint endpoint) async {
    if (shouldThrow(endpoint)) {
      throw StateError('ping boom');
    }
    return super.pingEndpoint(endpoint);
  }
}

class _StubAuthedConnectionController extends ConnectionController {
  @override
  U30ConnectionState build() => const U30ConnectionState(
        initialized: true,
        devices: [
          DeviceProfile(
            id: 'dev-p3-stub',
            name: 'StubRouter',
            username: 'root',
            endpoints: [
              ServerEndpoint(
                id: 'ep-stub',
                label: 'HTTPS',
                baseUrl: 'https://router.example.test',
                trustLevel: EndpointTrustLevel.trustedHttps,
              ),
            ],
            activeEndpointId: 'ep-stub',
          ),
        ],
        activeDeviceId: 'dev-p3-stub',
        authStatus: AuthStatus.authenticated,
        bearerToken: 'tok-stub',
        sessionEpoch: 1,
      );
}

class _StubDeviceOpsController extends DeviceOpsController {
  _StubDeviceOpsController(this._initial);

  final DeviceOpsState _initial;

  @override
  DeviceOpsState build() => _initial;

  @override
  Future<void> refreshAll() async {}

  void emit(DeviceOpsState next) {
    state = next;
  }
}

class _GatedPendingWriteStore extends PendingWriteStore {
  _GatedPendingWriteStore(super.vault, {this.onBeforeRecord});

  Future<void>? Function()? onBeforeRecord;

  @override
  Future<PendingWriteRecord> beginWrite({
    required String deviceId,
    required String action,
    required String targetScope,
    String? trackingId,
    int? sessionEpoch,
    int? endpointVersion,
    int? simSlot,
    String? iccidMasked,
  }) async {
    final gate = onBeforeRecord?.call();
    if (gate != null) {
      await gate;
    }
    return super.beginWrite(
      deviceId: deviceId,
      action: action,
      targetScope: targetScope,
      trackingId: trackingId,
      sessionEpoch: sessionEpoch,
      endpointVersion: endpointVersion,
      simSlot: simSlot,
      iccidMasked: iccidMasked,
    );
  }
}

Future<ProviderContainer> _createAuthedWithStore({
  required _Handler handler,
  required SecureVault customVault,
  required PendingWriteStore customStore,
}) async {
  final client = U30ApiClient(
    dioFactory: (ep, _) {
      final dio = Dio(
        BaseOptions(
          followRedirects: false,
          validateStatus: (s) => s != null && s < 600,
        ),
      );
      dio.httpClientAdapter = _FakeHttpAdapter((opts) async {
        if (opts.uri.path == '/api/ping') {
          return _json({
            'ok': 1,
            'service': 'u30air-webui',
            'device_id': 'dev-p3-1',
            'panel_version': '1.0.0',
          });
        }
        if (opts.uri.path == '/api/login') {
          return _json({
            'ok': 1,
            'token': 'tok-p3-initial',
            'expires_at': 1999999999,
          });
        }
        return handler(opts);
      });
      return dio;
    },
  );
  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(customVault),
      pendingWriteStoreProvider.overrideWithValue(customStore),
      apiClientProvider.overrideWithValue(client),
    ],
  );
  final conn = container.read(connectionProvider.notifier);
  await conn.initialize();
  await conn.addDevice(
    name: 'Phase3Router',
    username: 'root',
    initialEndpoint: const ServerEndpoint(
      id: 'ep-p3',
      label: 'HTTPS',
      baseUrl: 'https://router.example.test',
      trustLevel: EndpointTrustLevel.trustedHttps,
    ),
  );
  expect(await conn.login(username: 'root', password: 'oldPassword1'), isTrue);
  return container;
}
