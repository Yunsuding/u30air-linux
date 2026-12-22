import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/bilingual/bilingual_controller.dart';
import 'package:u30air_app/features/comm/bilingual/gemini_live_client.dart';
import 'package:u30air_app/features/comm/local_call_recorder.dart';

class FakeMonotonicClock implements MonotonicClock {
  FakeMonotonicClock({this.sharesPointerTimeline = true});
  @override
  final bool sharesPointerTimeline;
  int _nowMs = 0;
  int _idSeq = 0;
  final List<_ScheduledTask> _tasks = <_ScheduledTask>[];

  @override
  int get elapsedMs => _nowMs;

  @override
  Timer schedule(Duration delay, void Function() callback) {
    final task = _ScheduledTask(
      id: ++_idSeq,
      dueMs: _nowMs + max(0, delay.inMilliseconds),
      callback: callback,
    );
    _tasks.add(task);
    return task;
  }

  void advanceMs(int ms) {
    final target = _nowMs + ms;
    var guard = 0;
    while (guard++ < 500) {
      _ScheduledTask? next;
      for (final t in _tasks) {
        if (!t.isActive || t.dueMs > target) continue;
        if (next == null || t.dueMs < next.dueMs || (t.dueMs == next.dueMs && t.id < next.id)) {
          next = t;
        }
      }
      if (next == null) break;
      _nowMs = next.dueMs;
      next.cancel();
      next.callback();
    }
    _nowMs = target;
  }

  void jumpWithoutTimersMs(int ms) {
    _nowMs += ms;
  }

  void flushMicrotasksSafe() {
    _tasks.removeWhere((t) => !t.isActive);
  }

  int get activeTaskCount => _tasks.where((t) => t.isActive).length;
}

class _ScheduledTask implements Timer {
  _ScheduledTask({
    required this.id,
    required this.dueMs,
    required this.callback,
  });

  final int id;
  final int dueMs;
  final void Function() callback;
  bool _active = true;

  @override
  void cancel() {
    _active = false;
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

class FakeLiveTransport implements LiveTransport {
  final StreamController<Object?> incoming = StreamController<Object?>.broadcast();
  final List<String> sentTexts = <String>[];
  bool closed = false;
  void Function(String payload)? onSend;

  @override
  Stream<Object?> get messages => incoming.stream;

  @override
  void sendText(String payload) {
    if (closed) return;
    sentTexts.add(payload);
    onSend?.call(payload);
  }

  void emitJson(Map<String, dynamic> obj) {
    if (!closed && !incoming.isClosed) {
      incoming.add(jsonEncode(obj));
    }
  }

  void emitRaw(Object frame) {
    if (!closed && !incoming.isClosed) {
      incoming.add(frame);
    }
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await incoming.close();
  }
}

class FakeVoiceAudioEngine implements VoiceAudioEngine {
  bool routeChangedFlag = false;
  int openCalls = 0;
  int closeCalls = 0;
  int flushCalls = 0;
  AudioRoute route = AudioRoute.earpiece;
  bool muted = false;
  Uint8List nextMic = Uint8List(0);
  final List<Uint8List> played = <Uint8List>[];
  void Function(AudioRoute route, {required bool paused})? listener;

  void emitRoute(AudioRoute next, {required bool paused}) {
    route = next;
    listener?.call(next, paused: paused);
  }

  @override
  bool get isSupported => true;

  @override
  Future<bool> ensureMicPermission() async => true;

  @override
  Future<void> openSession(int sampleRateHz) async {
    openCalls++;
  }

  @override
  Future<Uint8List> drainMicPcm({int maxBytes = 5120}) async => nextMic;

  @override
  Future<void> playDownlinkPcm(Uint8List pcm16Le) async {
    played.add(Uint8List.fromList(pcm16Le));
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
  void setRouteChangeListener(
    void Function(AudioRoute route, {required bool paused})? l,
  ) {
    listener = l;
  }

  @override
  Future<void> closeSession() async {
    closeCalls++;
  }
}

class _FakeHttpAdapter implements HttpClientAdapter {
  _FakeHttpAdapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions options) handler;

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

ResponseBody fakeJsonResp(Map<String, dynamic> body, {int status = 200}) =>
    ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

Uint8List makeSinePcm16({
  required int sampleRate,
  required double freqHz,
  required int samples,
  double amplitude = 16000,
}) {
  final out = Uint8List(samples * 2);
  final bd = ByteData.sublistView(out);
  for (var i = 0; i < samples; i++) {
    final v = (sin(2 * pi * freqHz * i / sampleRate) * amplitude).round();
    bd.setInt16(i * 2, v.clamp(-32768, 32767), Endian.little);
  }
  return out;
}

double pcmRms(Uint8List pcm16Le) {
  final samples = pcm16Le.length ~/ 2;
  if (samples == 0) return 0;
  final bd = ByteData.sublistView(pcm16Le);
  var sumSq = 0.0;
  for (var i = 0; i < samples; i++) {
    final s = bd.getInt16(i * 2, Endian.little).toDouble();
    sumSq += s * s;
  }
  return sqrt(sumSq / samples);
}

Future<ProviderContainer> createAuthedContainer({
  required InMemorySecureVault vault,
  required FakeVoiceAudioEngine engine,
  required LiveTransportConnector connector,
  required MonotonicClock clock,
  String downlinkB64 = '',
  int rate = 8000,
  String deviceId = 'dev-a',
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
        final path = opts.uri.path;
        if (path == '/api/ping') {
          return fakeJsonResp({
            'ok': 1,
            'service': 'u30air-webui',
            'device_id': deviceId,
            'panel_version': '1.0.0',
          });
        }
        if (path == '/api/login') {
          return fakeJsonResp({
            'ok': 1,
            'token': 'tok-$deviceId',
            'expires_at': 1999999999,
          });
        }
        final raw = opts.data is String
            ? jsonDecode(opts.data as String) as Map
            : (opts.data as Map? ?? const {});
        if (raw['method'] == 'vowifi.audio') {
          final params = raw['req'] as Map? ?? const {};
          final action = params['action'];
          if (action == 'open') {
            return fakeJsonResp({'ok': 1, 'rate': rate});
          }
          if (action == 'exchange') {
            return fakeJsonResp({
              'ok': 1,
              'rate': rate,
              'pcm': downlinkB64,
              'rx_packets': 1,
              'tx_packets': 1,
            });
          }
          return fakeJsonResp({'ok': 1});
        }
        return fakeJsonResp({'ok': 1});
      });
      return dio;
    },
  );

  final container = ProviderContainer(
    overrides: [
      secureVaultProvider.overrideWithValue(vault),
      apiClientProvider.overrideWithValue(client),
      voiceAudioEngineProvider.overrideWithValue(engine),
      monotonicClockProvider.overrideWithValue(clock),
      liveTransportConnectorProvider.overrideWithValue(connector),
      localCallRecordingsDirProvider.overrideWith((ref) {
        final d = Directory.systemTemp.createTempSync('u30_5a_rec_');
        ref.onDispose(() {
          try {
            d.deleteSync(recursive: true);
          } on Object {
            // Best-effort temp cleanup.
          }
        });
        return d;
      }),
    ],
  );
  final connCtrl = container.read(connectionProvider.notifier);
  await connCtrl.initialize();
  await connCtrl.addDevice(
    name: deviceId,
    username: 'root',
    initialEndpoint: ServerEndpoint(
      id: 'ep-$deviceId',
      label: 'Test',
      baseUrl: 'https://panel.example.com',
      trustLevel: EndpointTrustLevel.trustedHttps,
    ),
  );
  await connCtrl.login(username: 'root', password: 'testPassword1');
  return container;
}

String computeExpectedWsAccept(String key) =>
    base64Encode(sha1.convert(utf8.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11')).bytes);
