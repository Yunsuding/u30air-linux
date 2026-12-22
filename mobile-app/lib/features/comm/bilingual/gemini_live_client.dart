import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'bilingual_config_store.dart';
import 'bilingual_models.dart';
import 'gemini_live_protocol.dart';

const String _rfc6455Guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const Duration _defaultConnectTimeout = Duration(seconds: 8);
const Duration _defaultSetupTimeout = Duration(seconds: 8);
const Duration _defaultPingInterval = Duration(seconds: 25);

/// Sanitized exception thrown by [GeminiLiveClient] and transports.
/// Never embeds API keys, headers, URLs, transcripts, or raw server bodies.
class BilingualClientException implements Exception {
  const BilingualClientException(this.kind);
  final BilingualErrorKind kind;

  @override
  String toString() => 'BilingualClientException($kind)';
}

abstract class MonotonicClock {
  int get elapsedMs;
  bool get sharesPointerTimeline => false;
  Timer schedule(Duration delay, void Function() callback);
}

class SystemMonotonicClock implements MonotonicClock {
  SystemMonotonicClock() : _lastMs = dev.Timeline.now ~/ 1000;
  int _lastMs;
  @override bool get sharesPointerTimeline => true;
  @override int get elapsedMs {
    final now = dev.Timeline.now ~/ 1000;
    if (now > _lastMs) _lastMs = now;
    return _lastMs;
  }
  @override Timer schedule(Duration delay, void Function() callback) => Timer(delay, callback);
}

abstract class LiveTransport {
  Stream<Object?> get messages;
  void sendText(String payload);
  Future<void> close();
}

class PendingCancelToken {
  bool cancelled = false;
  HttpClient? activeClient;
  void Function()? _abortHook;
  void setAbortHook(void Function()? hook) =>
      cancelled ? hook?.call() : _abortHook = hook;

  void cancel() {
    cancelled = true;
    final hook = _abortHook;
    _abortHook = null;
    hook?.call();
    final c = activeClient;
    activeClient = null;
    c?.close(force: true);
  }
}

typedef LiveTransportConnector = Future<LiveTransport> Function({
  required Uri wssUri,
  required String apiKey,
  required bool isOfficialEndpoint,
  Duration timeout,
  PendingCancelToken? cancelToken,
});

class _DartIoLiveTransport implements LiveTransport {
  _DartIoLiveTransport(this._socket, this._httpClient);

  final WebSocket _socket;
  final HttpClient _httpClient;
  bool _closed = false;

  @override
  Stream<Object?> get messages => _socket;

  @override
  void sendText(String payload) {
    if (_closed) return;
    _socket.add(payload);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket.close(WebSocketStatus.normalClosure);
    } on Object {
      // Best-effort close.
    } finally {
      _httpClient.close(force: true);
    }
  }
}

/// Hardened `dart:io` WebSocket connector:
/// - Sends API key ONLY via `x-goog-api-key` header (never `?key=`).
/// - Manually performs RFC 6455 Upgrade via `HttpClient` with `followRedirects = false`
///   and rejects ALL 3xx redirects so custom auth headers can never leak cross-origin.
/// - Validates custom relay DNS lookups against private/loopback/link-local/ULA IPs.
/// - Never overrides `badCertificateCallback => true`.
class DartIoLiveTransportConnector {
  const DartIoLiveTransportConnector({
    @visibleForTesting this.httpClientFactory,
    @visibleForTesting this.dnsLookupOverride,
    @visibleForTesting this.allowInsecureLoopbackForTest = false,
  });

  final HttpClient Function()? httpClientFactory;
  final Future<List<InternetAddress>> Function(String host)? dnsLookupOverride;
  final bool allowInsecureLoopbackForTest;

  Future<LiveTransport> connect({
    required Uri wssUri,
    required String apiKey,
    required bool isOfficialEndpoint,
    Duration timeout = _defaultConnectTimeout,
    PendingCancelToken? cancelToken,
  }) async {
    final scheme = wssUri.scheme.toLowerCase();
    final isSecure = scheme == 'wss';
    if (!isSecure && !(allowInsecureLoopbackForTest && scheme == 'ws')) {
      throw const BilingualClientException(BilingualErrorKind.invalidUrl);
    }
    if (wssUri.userInfo.isNotEmpty || wssUri.hasQuery || wssUri.hasFragment) {
      throw const BilingualClientException(BilingualErrorKind.invalidUrl);
    }
    if (cancelToken?.cancelled == true) {
      throw const BilingualClientException(BilingualErrorKind.sessionExpired);
    }
    InternetAddress? pinnedRelayAddr;
    if (!isOfficialEndpoint && !allowInsecureLoopbackForTest) {
      final lookup = dnsLookupOverride ?? InternetAddress.lookup;
      final List<InternetAddress> addrs;
      try {
        addrs = await lookup(wssUri.host).timeout(timeout);
      } on Object {
        throw const BilingualClientException(BilingualErrorKind.networkError);
      }
      if (cancelToken?.cancelled == true) {
        throw const BilingualClientException(BilingualErrorKind.sessionExpired);
      }
      if (addrs.isEmpty || addrs.any(isDisallowedIpAddress)) {
        throw const BilingualClientException(BilingualErrorKind.invalidUrl);
      }
      pinnedRelayAddr = addrs.first;
    }

    final httpUri = wssUri.replace(scheme: isSecure ? 'https' : 'http');
    final client = httpClientFactory?.call() ?? HttpClient();
    client.connectionTimeout = timeout;
    client.autoUncompress = false;
    if (pinnedRelayAddr != null) {
      client.findProxy = (_) => 'DIRECT';
      final targetIp = pinnedRelayAddr;
      client.connectionFactory = (uri, proxyHost, proxyPort) =>
          _startPinnedTlsConnect(
            targetIp,
            uri.port,
            uri.host,
            timeout,
            cancelToken: cancelToken,
          );
    }
    if (cancelToken != null) {
      if (cancelToken.cancelled) {
        client.close(force: true);
        throw const BilingualClientException(BilingualErrorKind.sessionExpired);
      }
      cancelToken.activeClient = client;
    }

    final wsKeyBytes = List<int>.generate(16, (_) => _secureRandom.nextInt(256));
    final wsKey = base64Encode(wsKeyBytes);

    try {
      final req = await client.openUrl('GET', httpUri).timeout(timeout);
      if (cancelToken?.cancelled == true) {
        client.close(force: true);
        throw const BilingualClientException(BilingualErrorKind.sessionExpired);
      }
      req.followRedirects = false;
      req.maxRedirects = 0;
      req.persistentConnection = true;
      req.headers.set(HttpHeaders.connectionHeader, 'Upgrade');
      req.headers.set(HttpHeaders.upgradeHeader, 'websocket');
      req.headers.set('Sec-WebSocket-Version', '13');
      req.headers.set('Sec-WebSocket-Key', wsKey);
      req.headers.set('x-goog-api-key', apiKey);

      final resp = await req.close().timeout(timeout);
      if (cancelToken?.cancelled == true) {
        unawaited(resp.drain<void>().catchError((Object _) {}));
        client.close(force: true);
        throw const BilingualClientException(BilingualErrorKind.sessionExpired);
      }
      final status = resp.statusCode;

      if (status >= 300 && status < 400) {
        unawaited(resp.drain<void>().catchError((Object _) {}));
        client.close(force: true);
        throw const BilingualClientException(BilingualErrorKind.redirectBlocked);
      }
      if (status == HttpStatus.unauthorized || status == HttpStatus.forbidden) {
        unawaited(resp.drain<void>().catchError((Object _) {}));
        client.close(force: true);
        throw const BilingualClientException(BilingualErrorKind.authFailed);
      }
      if (status != HttpStatus.switchingProtocols) {
        unawaited(resp.drain<void>().catchError((Object _) {}));
        client.close(force: true);
        throw const BilingualClientException(BilingualErrorKind.networkError);
      }

      if (!_verifyUpgradeHeaders(resp.headers, wsKey)) {
        unawaited(resp.drain<void>().catchError((Object _) {}));
        client.close(force: true);
        throw const BilingualClientException(BilingualErrorKind.protocolError);
      }

      final socket = await resp.detachSocket().timeout(timeout);
      cancelToken?.activeClient = null;
      final ws = WebSocket.fromUpgradedSocket(socket, serverSide: false);
      ws.pingInterval = _defaultPingInterval;
      return _DartIoLiveTransport(ws, client);
    } on BilingualClientException {
      cancelToken?.activeClient = null;
      rethrow;
    } on HandshakeException {
      cancelToken?.activeClient = null;
      client.close(force: true);
      throw const BilingualClientException(BilingualErrorKind.tlsError);
    } on TlsException {
      cancelToken?.activeClient = null;
      client.close(force: true);
      throw const BilingualClientException(BilingualErrorKind.tlsError);
    } on Object {
      cancelToken?.activeClient = null;
      client.close(force: true);
      if (cancelToken?.cancelled == true) {
        throw const BilingualClientException(BilingualErrorKind.sessionExpired);
      }
      throw const BilingualClientException(BilingualErrorKind.networkError);
    }
  }

  static Future<ConnectionTask<Socket>> _startPinnedTlsConnect(
    InternetAddress pinnedAddr,
    int port,
    String tlsHost,
    Duration timeout, {
    PendingCancelToken? cancelToken,
  }) async {
    ConnectionTask<Socket>? tcpTask;
    Socket? activeRaw;
    SecureSocket? activeTls;
    var cancelled = false;
    void abortAll() {
      cancelled = true;
      tcpTask?.cancel();
      activeRaw?.destroy();
      activeTls?.destroy();
      activeRaw = null;
      activeTls = null;
    }

    cancelToken?.setAbortHook(abortAll);
    final completer = Completer<Socket>();
    () async {
      try {
        void failCancelled() {
          abortAll();
          if (!completer.isCompleted) {
            completer.completeError(
              const BilingualClientException(BilingualErrorKind.sessionExpired),
            );
          }
        }
        tcpTask = await Socket.startConnect(pinnedAddr, port);
        if (cancelled || cancelToken?.cancelled == true) return failCancelled();
        final raw = await tcpTask!.socket.timeout(timeout);
        activeRaw = raw;
        if (cancelled || cancelToken?.cancelled == true) return failCancelled();
        final tls = await SecureSocket.secure(raw, host: tlsHost).timeout(timeout);
        activeTls = tls;
        if (cancelled || cancelToken?.cancelled == true) return failCancelled();
        cancelToken?.setAbortHook(null);
        if (!completer.isCompleted) completer.complete(tls);
      } on Object catch (e, st) {
        cancelToken?.setAbortHook(null);
        abortAll();
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    }();
    return ConnectionTask.fromSocket(completer.future, abortAll);
  }

  static bool _verifyUpgradeHeaders(HttpHeaders headers, String wsKey) {
    final upgrade = headers.value(HttpHeaders.upgradeHeader)?.trim().toLowerCase() ?? '';
    final connTokens = (headers.value(HttpHeaders.connectionHeader) ?? '')
        .toLowerCase()
        .split(',')
        .map((s) => s.trim());
    if (upgrade != 'websocket' || !connTokens.contains('upgrade')) {
      return false;
    }
    final expectedAccept = base64Encode(
      sha1.convert(utf8.encode('$wsKey$_rfc6455Guid')).bytes,
    );
    final actualAccept = headers.value('sec-websocket-accept')?.trim() ?? '';
    return actualAccept == expectedAccept;
  }
}

final Random _secureRandom = Random.secure();

/// Single-use Gemini Live session client.
/// Waits for `setupComplete` before permitting any `realtimeInput.audio` frames.
class GeminiLiveClient {
  GeminiLiveClient({
    required LiveTransportConnector connector,
    required MonotonicClock clock,
  })  : _connector = connector,
        _clock = clock;

  final LiveTransportConnector _connector;
  final MonotonicClock _clock;

  LiveTransport? _transport;
  StreamSubscription<Object?>? _sub;
  Completer<void>? _setupCompleter;
  PendingCancelToken? _pendingCancel;
  bool _ready = false;
  bool _closed = false;

  bool get isReady => _ready && !_closed;

  Future<int> connectAndSetup({
    required BilingualConfig config,
    required String apiKey,
    required void Function(GeminiServerEvent event) onEvent,
    required void Function(BilingualErrorKind kind) onFatalError,
    String? setupPayloadJson,
    Duration connectTimeout = _defaultConnectTimeout,
    Duration setupTimeout = _defaultSetupTimeout,
  }) async {
    if (_closed) {
      throw const BilingualClientException(BilingualErrorKind.sessionExpired);
    }
    final check = validateAndNormalizeBaseUrl(config.baseUrl);
    if (!check.ok) {
      throw BilingualClientException(
        check.errorKind ?? BilingualErrorKind.invalidUrl,
      );
    }
    if (!validateModelSlug(config.modelSlug)) {
      throw const BilingualClientException(BilingualErrorKind.invalidModel);
    }
    if (apiKey.trim().isEmpty) {
      throw const BilingualClientException(BilingualErrorKind.missingKey);
    }

    final baseUri = Uri.parse(check.normalized);
    final wssUri = baseUri.replace(path: geminiLiveBidiPath);
    final startMs = _clock.elapsedMs;
    final cancelToken = PendingCancelToken();
    _pendingCancel = cancelToken;

    final transport = await _connector(
      wssUri: wssUri,
      apiKey: apiKey.trim(),
      isOfficialEndpoint: check.isOfficial,
      timeout: connectTimeout,
      cancelToken: cancelToken,
    );
    _pendingCancel = null;
    if (_closed) {
      await transport.close();
      throw const BilingualClientException(BilingualErrorKind.sessionExpired);
    }

    _transport = transport;
    final setupDone = Completer<void>();
    _setupCompleter = setupDone;

    _sub = transport.messages.listen(
      (raw) {
        if (_closed) return;
        final events = parseGeminiServerFrame(raw);
        for (final ev in events) {
          if (ev is GeminiSetupCompleteEvent) {
            if (!setupDone.isCompleted) {
              _ready = true;
              setupDone.complete();
            }
          }
          if (!_ready && ev is GeminiAudioChunkEvent) continue;
          onEvent(ev);
        }
      },
      onError: (Object _) {
        if (_closed) return;
        if (!setupDone.isCompleted) {
          setupDone.completeError(
            const BilingualClientException(BilingualErrorKind.networkError),
          );
          return;
        }
        onFatalError(BilingualErrorKind.networkError);
      },
      onDone: () {
        if (_closed) return;
        if (!setupDone.isCompleted) {
          setupDone.completeError(
            const BilingualClientException(BilingualErrorKind.authFailed),
          );
          return;
        }
        onFatalError(BilingualErrorKind.networkError);
      },
      cancelOnError: true,
    );

    transport.sendText(
      setupPayloadJson ??
          buildGeminiSetupMessage(
            modelSlug: config.modelSlug,
            peerLanguage: config.peerLanguage,
            nativeLanguage: config.nativeLanguage,
          ),
    );

    try {
      await setupDone.future.timeout(
        setupTimeout,
        onTimeout: () => throw const BilingualClientException(
          BilingualErrorKind.networkError,
        ),
      );
    } on Object {
      await close();
      rethrow;
    }

    return max(0, _clock.elapsedMs - startMs);
  }

  void sendRawJson(String jsonText) {
    if (!isReady || jsonText.isEmpty) return;
    _transport?.sendText(jsonText);
  }

  /// Sends 16kHz PCM16LE audio only after `setupComplete`. Non-blocking.
  void sendPcm16k(Uint8List pcm16k) {
    if (!isReady || pcm16k.isEmpty || pcm16k.length.isOdd) return;
    final t = _transport;
    if (t == null) return;
    t.sendText(buildGeminiRealtimeAudioMessage(pcm16k));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _ready = false;
    final pending = _pendingCancel;
    _pendingCancel = null;
    pending?.cancel();
    final setup = _setupCompleter;
    _setupCompleter = null;
    if (setup != null && !setup.isCompleted) {
      setup.completeError(
        const BilingualClientException(BilingualErrorKind.sessionExpired),
      );
    }
    final sub = _sub;
    _sub = null;
    final t = _transport;
    _transport = null;
    await sub?.cancel();
    await t?.close();
  }
}
