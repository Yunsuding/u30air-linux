import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../models/device_profile.dart';
export 'api_allowlist.dart';

part 'recording_stream.dart';

final RegExp _rpcMethodPattern = RegExp(r'^[A-Za-z][A-Za-z0-9._-]{0,95}$');

/// Verifies a leaf certificate's DER SHA-256 against an expected 64-hex fingerprint.
bool verifyCertSha256(List<int> derBytes, String expectedHex) {
  final want = expectedHex.trim().toLowerCase();
  if (want.length != 64 || !RegExp(r'^[0-9a-f]{64}$').hasMatch(want)) {
    return false;
  }
  final got = sha256.convert(derBytes).toString().toLowerCase();
  if (got.length != want.length) return false;
  var diff = 0;
  for (var i = 0; i < got.length; i++) {
    diff |= got.codeUnitAt(i) ^ want.codeUnitAt(i);
  }
  return diff == 0;
}

/// Returns true only for loopback, RFC1918 private IPv4, Tailscale CGNAT (100.64/10),
/// or private/link-local IPv6 addresses. Public hosts must use HTTPS.
bool isPrivateOrTunnelHost(String host) {
  final clean = host.trim().toLowerCase();
  if (clean == 'localhost') {
    return true;
  }
  final addr = InternetAddress.tryParse(clean);
  if (addr == null) return false;
  if (addr.isLoopback || addr.isLinkLocal) return true;
  if (addr.type == InternetAddressType.IPv4) {
    final b = addr.rawAddress;
    if (b[0] == 10) return true;
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
    if (b[0] == 192 && b[1] == 168) return true;
    if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return true;
    return false;
  }
  return (addr.rawAddress[0] & 0xfe) == 0xfc;
}

/// Guards async callbacks so late responses or 401s from a previous device or
/// session epoch can never overwrite the active state.
class SessionEpochGuard {
  SessionEpochGuard({required this.deviceId, required this.epoch});

  String deviceId;
  int epoch;

  ({String deviceId, int epoch}) snapshot() =>
      (deviceId: deviceId, epoch: epoch);

  bool isCurrent(({String deviceId, int epoch}) token) =>
      token.deviceId == deviceId && token.epoch == epoch;

  void switchTo({required String newDeviceId, required int newEpoch}) {
    deviceId = newDeviceId;
    epoch = newEpoch;
  }
}

class PingResult {
  const PingResult({
    required this.ok,
    required this.latencyMs,
    this.panelVersion,
    this.apiLevel,
    this.deviceId,
    this.tlsEnabled = false,
    this.tlsPort,
    this.tlsSha256,
    this.error,
  });

  final bool ok;
  final int latencyMs;
  final String? panelVersion;
  final int? apiLevel;
  final String? deviceId;
  final bool tlsEnabled;
  final int? tlsPort;
  final String? tlsSha256;
  final String? error;
}

enum ApiErrorKind {
  none,
  unauthorized,
  forbidden,
  rateLimited,
  busy,
  httpError,
  businessError,
  redirectBlocked,
  transportRejected,
}

class ApiResponseEnvelope {
  const ApiResponseEnvelope({
    required this.httpStatus,
    required this.ok,
    required this.data,
    this.errorKind = ApiErrorKind.none,
    this.errorMessage,
    this.partial = false,
    this.busy = false,
    this.preDispatchRejected = false,
  });

  final int httpStatus;
  final bool ok;
  final Map<String, dynamic> data;
  final ApiErrorKind errorKind;
  final String? errorMessage;
  final bool partial;
  final bool busy;
  final bool preDispatchRejected;
}

/// Unified two-layer response parser matching u30air-webui/panel.go contracts.
/// Rejects non-JSON / non-object 2xx responses so HTML or proxy error pages never pass as ok.
ApiResponseEnvelope parseApiResult(int httpStatus, dynamic body) {
  Map<String, dynamic>? map;
  if (body is Map<String, dynamic>) {
    map = body;
  } else if (body is Map) {
    map = Map<String, dynamic>.from(body);
  }

  if (httpStatus >= 300 && httpStatus < 400) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: map ?? const {},
      errorKind: ApiErrorKind.redirectBlocked,
      errorMessage: '已阻止自动重定向 ($httpStatus)',
    );
  }
  if (httpStatus == 401) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: map ?? const {},
      errorKind: ApiErrorKind.unauthorized,
      errorMessage: map?['error']?.toString() ?? '会话已失效，请重新登录',
    );
  }
  if (httpStatus == 403) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: map ?? const {},
      errorKind: ApiErrorKind.forbidden,
      errorMessage: map?['error']?.toString() ?? '无权限或只读模式已拦截',
    );
  }
  if (httpStatus == 429) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: map ?? const {},
      errorKind: ApiErrorKind.rateLimited,
      errorMessage: map?['error']?.toString() ?? '请求过于频繁，请稍后重试',
    );
  }
  if (httpStatus == 503) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: map ?? const {},
      errorKind: ApiErrorKind.busy,
      errorMessage: map?['error']?.toString() ?? '设备繁忙，请稍后重试',
      busy: true,
    );
  }
  if (httpStatus < 200 || httpStatus >= 300) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: map ?? const {},
      errorKind: ApiErrorKind.httpError,
      errorMessage: map?['error']?.toString() ?? 'HTTP $httpStatus',
    );
  }

  if (map == null) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: const {},
      errorKind: ApiErrorKind.businessError,
      errorMessage: '响应格式无效（非 JSON 对象）',
    );
  }

  final rawOk = map['ok'];
  final bizOk = rawOk == null || rawOk == 1 || rawOk == true || rawOk == '1';
  final isBusy = map['busy'] == true;
  final isPartial = map['partial'] == true;
  if (!bizOk) {
    return ApiResponseEnvelope(
      httpStatus: httpStatus,
      ok: false,
      data: map,
      errorKind: isBusy ? ApiErrorKind.busy : ApiErrorKind.businessError,
      errorMessage: map['error']?.toString() ?? '操作失败',
      partial: isPartial,
      busy: isBusy,
    );
  }

  return ApiResponseEnvelope(
    httpStatus: httpStatus,
    ok: true,
    data: map,
    partial: isPartial,
    busy: isBusy,
  );
}

/// Resolves and validates an `/api/...` request URI against the endpoint's exact origin.
Uri resolveApiUri(ServerEndpoint endpoint, String path) {
  final base = endpoint.parsedUri;
  if (base == null || !base.hasAuthority || base.host.isEmpty) {
    throw const TransportPolicyException('服务器地址无效');
  }
  if (!path.startsWith('/api/') || path.contains('..') || path.contains('\\')) {
    throw ArgumentError('仅允许同源 /api/ 路径: $path');
  }
  final resolved = base.resolve(path);
  final sameOrigin = resolved.scheme == base.scheme &&
      resolved.host.toLowerCase() == base.host.toLowerCase() &&
      resolved.port == base.port &&
      resolved.userInfo.isEmpty;
  if (!sameOrigin || !resolved.path.startsWith('/api/')) {
    throw const TransportPolicyException('请求路径试图越界到其他 origin');
  }
  return resolved;
}

/// Safe transport-policy exception whose message is curated locally and safe to
/// show verbatim to users (unlike arbitrary [FormatException] payloads).
class TransportPolicyException extends FormatException {
  const TransportPolicyException(super.message);
}

/// Converts raw network/format exceptions into concise user-facing text while
/// preserving curated [TransportPolicyException] messages verbatim.
String formatNetworkError(Object error) {
  if (error is TransportPolicyException) {
    return error.message;
  }
  if (error is DioException) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return '连接或响应超时，请检查网络或服务器链路';
      case DioExceptionType.badCertificate:
        return 'HTTPS 证书校验未通过，请核对域名证书或 SHA-256 指纹';
      case DioExceptionType.connectionError:
        return '无法建立网络连接，请检查服务器地址与网络状态';
      case DioExceptionType.cancel:
        return '请求已取消';
      default:
        return '网络请求异常（${error.type.name}）';
    }
  }
  if (error is FormatException) {
    return '响应数据格式异常，请稍后重试';
  }
  return '网络请求异常，请检查连接后重试';
}

const int _largeJsonIsolateThreshold = 131072; // 128 KB

/// Offloads decoding of large JSON string payloads to a background Isolate so
/// the UI thread stays smooth at 90Hz/120Hz. Malformed strings pass through so
/// [parseApiResult] rejects them uniformly.
Future<dynamic> decodeLargeJsonPayloadIfNeeded(dynamic body) async {
  if (body is String && body.length >= _largeJsonIsolateThreshold) {
    try {
      return await Isolate.run<dynamic>(() => jsonDecode(body));
    } on FormatException {
      return body;
    }
  }
  return body;
}

/// Lightweight per-origin FIFO concurrency gate preventing simultaneous tab
/// switches from flooding a resource-constrained router or AT modem channel.
class HostConcurrencyGate {
  HostConcurrencyGate({this.maxConcurrent = 4})
      : assert(maxConcurrent >= 1, 'maxConcurrent must be >= 1');

  final int maxConcurrent;
  final Map<String, int> _inFlight = {};
  final Map<String, Queue<Completer<void>>> _queues = {};

  Future<T> run<T>(String hostKey, Future<T> Function() action) async {
    final current = _inFlight[hostKey] ?? 0;
    if (current >= maxConcurrent) {
      final waiter = Completer<void>();
      _queues.putIfAbsent(hostKey, Queue<Completer<void>>.new).addLast(waiter);
      await waiter.future;
    } else {
      _inFlight[hostKey] = current + 1;
    }
    try {
      return await action();
    } finally {
      final q = _queues[hostKey];
      if (q != null && q.isNotEmpty) {
        final next = q.removeFirst();
        if (q.isEmpty) _queues.remove(hostKey);
        next.complete();
      } else {
        final rem = (_inFlight[hostKey] ?? 1) - 1;
        if (rem <= 0) {
          _inFlight.remove(hostKey);
        } else {
          _inFlight[hostKey] = rem;
        }
      }
    }
  }
}

class U30ApiClient {
  U30ApiClient({
    Dio Function(ServerEndpoint endpoint, Duration timeout)? dioFactory,
    int maxConcurrentPerHost = 4,
  })  : _dioFactory = dioFactory ?? _createEndpointDio,
        _concurrencyGate = HostConcurrencyGate(maxConcurrent: maxConcurrentPerHost);

  /// Chooses an appropriate `/api/ping` timeout: public HTTPS domains and
  /// Tailscale tunnel addresses get 8s for cold TLS/relay handshakes; LAN/loopback
  /// endpoints stay snappy at 2.5s.
  static Duration probeTimeoutFor(ServerEndpoint endpoint) {
    final host = (endpoint.parsedUri?.host ?? '').trim().toLowerCase();
    if (host.isEmpty || !isPrivateOrTunnelHost(host)) {
      return const Duration(seconds: 8);
    }
    final addr = InternetAddress.tryParse(host);
    if (addr != null) {
      if (addr.type == InternetAddressType.IPv4) {
        final b = addr.rawAddress;
        if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) {
          return const Duration(seconds: 8);
        }
      } else if ((addr.rawAddress[0] & 0xfe) == 0xfc) {
        return const Duration(seconds: 8);
      }
    }
    return const Duration(milliseconds: 2500);
  }

  final Dio Function(ServerEndpoint endpoint, Duration timeout) _dioFactory;
  final HostConcurrencyGate _concurrencyGate;
  final Map<String, Dio> _probePool = {};
  final Map<String, Dio> _apiPool = {};

  static String _endpointKey(ServerEndpoint endpoint) {
    final uri = endpoint.parsedUri;
    final origin = uri == null ? endpoint.baseUrl : '${uri.scheme}://${uri.host}:${uri.port}';
    final pin = endpoint.pinnedCertSha256?.trim().toLowerCase() ?? '';
    return '$origin|${endpoint.trustLevel.name}|$pin';
  }

  static Dio _createEndpointDio(ServerEndpoint endpoint, Duration timeout) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: timeout,
        sendTimeout: timeout,
        receiveTimeout: timeout,
        followRedirects: false,
        maxRedirects: 0,
        validateStatus: (s) => s != null && s < 600,
        headers: const {'Accept': 'application/json'},
      ),
    );
    if (endpoint.trustLevel == EndpointTrustLevel.pinnedHttps) {
      final expectedPin = endpoint.pinnedCertSha256 ?? '';
      final expectedHost = (endpoint.parsedUri?.host ?? '').toLowerCase();
      final expectedPort = endpoint.parsedUri?.port ?? 443;
      dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          // Disable OS trusted roots so EVERY cert (even CA-signed) MUST pass pin check
          // inside the TLS handshake before any HTTP bytes or credentials leave the device.
          final ctx = SecurityContext(withTrustedRoots: false);
          final client = HttpClient(context: ctx);
          client.badCertificateCallback =
              (X509Certificate cert, String host, int port) {
            if (host.toLowerCase() != expectedHost || port != expectedPort) {
              return false;
            }
            return verifyCertSha256(cert.der, expectedPin);
          };
          return client;
        },
      );
    } else {
      dio.httpClientAdapter = IOHttpClientAdapter();
    }
    return dio;
  }

  Dio _clientFor(ServerEndpoint endpoint, {required bool probe}) {
    final pool = probe ? _probePool : _apiPool;
    final key = _endpointKey(endpoint);
    return pool.putIfAbsent(
      key,
      () => _dioFactory(
        endpoint,
        probe ? probeTimeoutFor(endpoint) : const Duration(seconds: 15),
      ),
    );
  }

  /// Closes and releases all cached Dio/HttpClient adapters.
  void dispose() {
    for (final d in _probePool.values) {
      d.close(force: true);
    }
    for (final d in _apiPool.values) {
      d.close(force: true);
    }
    _probePool.clear();
    _apiPool.clear();
  }

  /// Validates transport policy before sending any credential or RPC payload.
  void _assertTransportAllowed(ServerEndpoint endpoint, {required bool sendAuth}) {
    final uri = endpoint.parsedUri;
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      throw const TransportPolicyException('服务器地址无效');
    }
    if (uri.scheme != 'https' && uri.scheme != 'http') {
      throw const TransportPolicyException('仅支持 HTTP 或 HTTPS 地址');
    }
    if (uri.scheme == 'http' && !isPrivateOrTunnelHost(uri.host)) {
      throw const TransportPolicyException('公网地址禁止使用明文 HTTP，请使用自有域名 HTTPS');
    }
    if (endpoint.trustLevel == EndpointTrustLevel.pinnedHttps &&
        (uri.scheme != 'https' || !endpoint.hasValidPin)) {
      throw const TransportPolicyException('自签 HTTPS 端点必须使用 https:// 且配置有效的 64 位 SHA-256 指纹');
    }
    if (sendAuth && !endpoint.canSendCredentials) {
      throw const TransportPolicyException('当前端点未经传输信任确认，已阻止发送凭据');
    }
  }

  Map<String, String> _buildHeaders(ServerEndpoint endpoint, String? bearerToken) {
    final headers = <String, String>{};
    if (endpoint.canSendCredentials) {
      headers.addAll(ServerEndpoint.sanitizeCustomHeaders(endpoint.customHeaders));
    }
    if (bearerToken != null && bearerToken.isNotEmpty) {
      headers['Authorization'] = 'Bearer $bearerToken';
    }
    return headers;
  }

  /// Anonymous `/api/ping` probe (isolated cookie-less client, no auth, no redirects).
  Future<PingResult> pingEndpoint(ServerEndpoint endpoint) async {
    final sw = Stopwatch()..start();
    try {
      _assertTransportAllowed(endpoint, sendAuth: false);
      final target = resolveApiUri(endpoint, '/api/ping');
      final dio = _clientFor(endpoint, probe: true);
      final resp = await dio.getUri<dynamic>(
        target,
        options: Options(headers: const {'Accept': 'application/json'}),
      );
      sw.stop();
      final env = parseApiResult(resp.statusCode ?? 0, resp.data);
      if (!env.ok || env.data['service'] != 'u30air-webui') {
        return PingResult(
          ok: false,
          latencyMs: sw.elapsedMilliseconds,
          error: env.errorMessage ?? '目标不是 U30Air Linux 控制台',
        );
      }
      return PingResult(
        ok: true,
        latencyMs: sw.elapsedMilliseconds,
        panelVersion: env.data['panel_version']?.toString(),
        apiLevel: env.data['api_level'] is num
            ? (env.data['api_level'] as num).toInt()
            : null,
        deviceId: env.data['device_id']?.toString(),
        tlsEnabled: env.data['tls_enabled'] == true,
        tlsPort: env.data['tls_port'] is num
            ? (env.data['tls_port'] as num).toInt()
            : null,
        tlsSha256: env.data['tls_sha256']?.toString(),
      );
    } catch (e) {
      sw.stop();
      return PingResult(
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        error: formatNetworkError(e),
      );
    }
  }

  Future<ApiResponseEnvelope> login(
    ServerEndpoint endpoint,
    String username,
    String password, {
    bool remember = true,
  }) async {
    _assertTransportAllowed(endpoint, sendAuth: true);
    final target = resolveApiUri(endpoint, '/api/login');
    final dio = _clientFor(endpoint, probe: false);
    final resp = await _concurrencyGate.run(
      _endpointKey(endpoint),
      () => dio.postUri<dynamic>(
        target,
        data: {
          'username': username.trim(),
          'password': password,
          'remember': remember,
          'return_token': true,
        },
        options: Options(headers: _buildHeaders(endpoint, null)),
      ),
    );
    final decoded = await decodeLargeJsonPayloadIfNeeded(resp.data);
    final env = parseApiResult(resp.statusCode ?? 0, decoded);
    if (env.ok) {
      final token = env.data['token'];
      if (token is! String || token.isEmpty) {
        return ApiResponseEnvelope(
          httpStatus: env.httpStatus,
          ok: false,
          data: env.data,
          errorKind: ApiErrorKind.businessError,
          errorMessage: '设备固件未返回 Bearer Token，请先升级 u30air-panel',
        );
      }
    }
    return env;
  }

  Future<ApiResponseEnvelope> logout(
    ServerEndpoint endpoint,
    String bearerToken,
  ) async {
    return postDirect(
      endpoint,
      '/api/logout',
      const {},
      bearerToken: bearerToken,
      receiveTimeout: const Duration(seconds: 5),
    );
  }

  Future<ApiResponseEnvelope> changePassword(
    ServerEndpoint endpoint,
    String bearerToken, {
    required String oldPassword,
    required String newPassword,
    required String confirmPassword,
  }) async {
    return postDirect(
      endpoint,
      '/api/auth/password',
      {
        'old_password': oldPassword,
        'new_password': newPassword,
        'confirm_password': confirmPassword,
        'return_token': true,
      },
      bearerToken: bearerToken,
      receiveTimeout: const Duration(seconds: 15),
    );
  }

  Future<ApiResponseEnvelope> authStatus(
    ServerEndpoint endpoint, {
    String? bearerToken,
  }) async {
    return getDirect(
      endpoint,
      '/api/auth/status',
      bearerToken: bearerToken,
    );
  }

  Future<ApiResponseEnvelope> getDirect(
    ServerEndpoint endpoint,
    String path, {
    String? bearerToken,
    Map<String, dynamic>? query,
    Duration? receiveTimeout,
    CancelToken? cancelToken,
  }) async {
    _assertTransportAllowed(endpoint, sendAuth: bearerToken != null);
    final target = resolveApiUri(endpoint, path).replace(
      queryParameters: query?.map((k, v) => MapEntry(k, v.toString())),
    );
    final dio = _clientFor(endpoint, probe: false);
    final resp = await _concurrencyGate.run(
      _endpointKey(endpoint),
      () => dio.getUri<dynamic>(
        target,
        cancelToken: cancelToken,
        options: Options(
          headers: _buildHeaders(endpoint, bearerToken),
          receiveTimeout: receiveTimeout,
        ),
      ),
    );
    final decoded = await decodeLargeJsonPayloadIfNeeded(resp.data);
    return parseApiResult(resp.statusCode ?? 0, decoded);
  }

  Future<ApiResponseEnvelope> postDirect(
    ServerEndpoint endpoint,
    String path,
    Map<String, dynamic> body, {
    String? bearerToken,
    Duration? receiveTimeout,
    bool bypassConcurrencyGate = false,
    CancelToken? cancelToken,
  }) async {
    final target = resolveApiUri(endpoint, path);
    // All POST endpoints (even without Bearer) carry state-changing payloads or secrets;
    // require transport trust/confirmation before sending any request body.
    _assertTransportAllowed(endpoint, sendAuth: true);
    final dio = _clientFor(endpoint, probe: false);
    Future<Response<dynamic>> send() => dio.postUri<dynamic>(
          target,
          data: body,
          cancelToken: cancelToken,
          options: Options(
            headers: _buildHeaders(endpoint, bearerToken),
            receiveTimeout: receiveTimeout,
          ),
        );
    final resp = bypassConcurrencyGate
        ? await send()
        : await _concurrencyGate.run(_endpointKey(endpoint), send);
    final decoded = await decodeLargeJsonPayloadIfNeeded(resp.data);
    return parseApiResult(resp.statusCode ?? 0, decoded);
  }

  /// Calls `POST /api/call`. Rejects method names containing `/` or invalid characters.
  Future<ApiResponseEnvelope> callRpc(
    ServerEndpoint endpoint,
    String method,
    Map<String, dynamic> req, {
    String? bearerToken,
    Duration? receiveTimeout,
    CancelToken? cancelToken,
  }) async {
    if (!_rpcMethodPattern.hasMatch(method)) {
      throw ArgumentError('无效的 RPC 方法名: $method');
    }
    return postDirect(
      endpoint,
      '/api/call',
      {'method': method, 'req': req},
      bearerToken: bearerToken,
      receiveTimeout: receiveTimeout,
      bypassConcurrencyGate: method == 'vowifi.audio',
      cancelToken: cancelToken,
    );
  }
}
