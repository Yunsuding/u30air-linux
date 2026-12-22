import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/models/vowifi_models.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/native_bridges.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/phase4d_backend/recording_player_controller.dart';
import 'package:u30air_app/features/comm/phase4d_backend/vowifi_diagnostics_controller.dart';
import 'package:u30air_app/features/comm/phase4d_backend/vowifi_keepalive_controller.dart';
import 'package:u30air_app/features/comm/phase4d_models.dart';
import 'package:u30air_app/features/comm/vowifi_audio_session.dart';
import 'package:u30air_app/features/comm/vowifi_controller.dart';

const _endpoint = ServerEndpoint(id: 'primary', label: 'test',
    baseUrl: 'https://router.invalid', trustLevel: EndpointTrustLevel.trustedHttps);
const _device = DeviceProfile(id: 'device', name: 'test', username: 'test',
    expectedDeviceId: 'board', endpoints: [_endpoint], activeEndpointId: 'primary');

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handle);
  final FutureOr<ResponseBody> Function(RequestOptions) handle;
  @override Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream,
      Future<void>? cancelFuture) async => handle(options);
  @override void close({bool force = false}) {}
}

U30ApiClient _api(FutureOr<ResponseBody> Function(RequestOptions) handle) =>
    U30ApiClient(dioFactory: (_, __) => Dio()..httpClientAdapter = _Adapter(handle));

ResponseBody _json(Map<String, dynamic> data) => ResponseBody.fromString(
    jsonEncode({'ok': 1, ...data}), 200, headers: {Headers.contentTypeHeader: ['application/json']});

ResponseBody _audio({int code = 200, String type = 'audio/wav', Stream<Uint8List>? stream, int? length}) =>
    ResponseBody(stream ?? Stream.value(Uint8List(8)), code, headers: {
      Headers.contentTypeHeader: [type],
      if (length != null) Headers.contentLengthHeader: ['$length'],
    });

class _Voice extends VoWifiController {
  @override VoWifiState build() => const VoWifiState();
  void publish(VoWifiState next) => state = next;
}

class _Audio extends VoWifiAudioController {
  @override VoWifiAudioState build() => const VoWifiAudioState();
  void publish(VoWifiAudioPhase phase) => state = VoWifiAudioState(phase: phase);
}

class _Player implements RecordingPlayerBridge {
  final played = <String>[];
  int stops = 0, pauses = 0, resumes = 0;
  int? seekPosition;
  bool fail = false;
  void Function(RecordingPlaybackEvent)? emit;
  @override bool get isSupported => true;
  @override Future<RecordingCapabilities> getCapabilities() async => const RecordingCapabilities(wav: true);
  @override Future<int> play(String filePath) async {
    played.add(filePath);
    if (fail) throw PlatformException(code: 'UNSUPPORTED_FORMAT');
    return 1000;
  }
  @override Future<void> pause() async { pauses++; }
  @override Future<void> resume() async { resumes++; }
  @override Future<void> seek(int positionMs) async { seekPosition = positionMs; }
  @override Future<void> stop() async { stops++; }
  @override void setEventListener(void Function(RecordingPlaybackEvent)? listener) => emit = listener;
}

class _Harness {
  final voice = _Voice();
  final audio = _Audio();
  final player = _Player();
  final calls = <String>[];
  final params = <Map<String, dynamic>>[];
  List<String> get scopes => pendingAtDispatch.map((e) => e.targetScope).toList();
  final pendingAtDispatch = <PendingWriteRecord>[];
  late final ProviderContainer container;
  late final U30ApiClient client;
  FutureOr<ResponseBody> Function(String) rpc = (_) => _json({});
  FutureOr<ResponseBody> Function() recording = () => _audio();

  U30ConnectionState get session => container.read(connectionProvider);
  ConnectionController get connection => container.read(connectionProvider.notifier);
  VoWifiDiagnosticsController get diagnostics => container.read(vowifiDiagnosticsProvider.notifier);
  VoWifiDiagnosticsState get status => container.read(vowifiDiagnosticsProvider);
  RecordingPlayerController get controller => container.read(recordingPlayerProvider.notifier);
  RecordingPlayerState get playback => container.read(recordingPlayerProvider);

  Future<void> init() async {
    final vault = InMemorySecureVault();
    await vault.writeMetadata('devices_v1', jsonEncode([_device.toJson()]));
    await vault.writeMetadata('active_device_id_v1', _device.id);
    await vault.writeToken(_device.id, Object().hashCode.toRadixString(16));
    client = _api((options) {
      if (options.uri.path == '/api/ping') return _json({'service': 'u30air-webui', 'device_id': 'board'});
      if (options.uri.path == '/api/vowifi/recording') return recording();
      if (options.uri.path != '/api/call') return _json({'authenticated': true});
      final body = options.data as Map;
      final method = body['method'] as String;
      calls.add(method);
      params.add(Map<String, dynamic>.from(body['req'] as Map));
      pendingAtDispatch.addAll(session.pendingWrites.where((e) => e.action == method));
      return rpc(method);
    });
    container = ProviderContainer(overrides: [
      apiClientProvider.overrideWithValue(client),
      secureVaultProvider.overrideWithValue(vault),
      vowifiProvider.overrideWith(() => voice), vowifiAudioProvider.overrideWith(() => audio),
      recordingPlayerBridgeProvider.overrideWithValue(player),
    ]);
    await connection.initialize();
    expect(session.isAuthenticated, isTrue);
  }

  void dispose() { container.dispose(); client.dispose(); }

  Future<({bool ok, String message})> play([String id = 'first']) =>
      controller.togglePlay(messageId: id, audioId: 'voice-$id.wav',
          expectedDeviceId: _device.id, expectedEpoch: session.sessionEpoch);
}

class _MobileEngine extends MethodChannelVoiceAudioEngine {
  @override bool get isSupported => true;
}

Future<void> _deleted(File file) async {
  for (var i = 0; i < 100 && await file.exists(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(await file.exists(), isFalse);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('stream', () {
    late Directory root;
    late File target;
    late U30ApiClient client;
    late List<RequestOptions> sent;
    late ResponseBody Function() respond;
    final credential = Object().hashCode.toRadixString(16);
    setUp(() async {
      root = await Directory.systemTemp.createTemp('download_test_');
      target = File('${root.path}/out.wav');
      sent = [];
      respond = () => _audio();
      client = _api((r) { sent.add(r); return respond(); });
    });
    tearDown(() async { client.dispose(); await root.delete(recursive: true); });
    Future<RecordingStreamDownloadResult> get({String id = 'voice-test.wav', int limit = 8388608, CancelToken? cancel}) =>
        client.downloadRecordingToFile(_endpoint, audioId: id, targetFile: target,
            bearerToken: credential, maxBytes: limit, cancelToken: cancel);

    test('rejects invalid IDs and limits before dispatch', () async {
      for (final id in ['../file.wav', 'bad.amr', 'voice.wav?x', 'voice.WAV', '${'a' * 81}.awb']) {
        expect((await get(id: id)).ok, isFalse);
      }
      expect((await get(limit: 0)).ok, isFalse);
      expect(sent, isEmpty);
    });
    test('unwritable destination fails cleanly', () async {
      target = File('${root.path}/missing/out.wav');
      expect((await get()).ok, isFalse);
    });
    test('same origin, no redirects, bearer only in header', () async {
      respond = () => _audio(type: 'application/octet-stream');
      expect((await get()).bytes, 8);
      expect(await target.length(), 8);
      final req = sent.single;
      expect(req.uri.toString(), '${_endpoint.baseUrl}/api/vowifi/recording?id=voice-test.wav');
      expect(req.headers['Authorization'] == 'Bearer $credential', isTrue);
      expect(req.headers['Accept'], 'audio/*, */*;q=0.1');
      expect(req.followRedirects, isFalse);
      expect(req.maxRedirects, 0);
      expect(req.responseType, ResponseType.stream);
    });
    for (final upfront in [true, false]) {
      test('8 MiB cap cancels ${upfront ? "oversized headers" : "chunk overflow"}', () async {
        var cancelled = false;
        final source = StreamController<Uint8List>(onCancel: () { cancelled = true; });
        if (!upfront) source..add(Uint8List(8388608))..add(Uint8List(1));
        respond = () => _audio(stream: source.stream, length: upfront ? 8388609 : null);
        await target.writeAsBytes([1]);
        final result = await get(limit: 16777216);
        expect(result.exceededMaxBytes, isTrue);
        expect(result.errorMessage, '录音文件超过 8 MiB 安全上限，已中止下载');
        expect(sent.single.cancelToken?.isCancelled, isTrue);
        expect(cancelled, isTrue);
        expect(await target.exists(), isFalse);
        await source.close();
      });
    }
    test('rejects redirects, HTTP errors, non-audio and empty responses', () async {
      for (final entry in {
        204: ApiErrorKind.httpError, 302: ApiErrorKind.redirectBlocked, 401: ApiErrorKind.unauthorized,
        403: ApiErrorKind.forbidden, 429: ApiErrorKind.rateLimited, 503: ApiErrorKind.busy, 500: ApiErrorKind.httpError,
      }.entries) {
        respond = () => _audio(code: entry.key);
        expect((await get()).errorKind, entry.value);
        expect(await target.exists(), isFalse);
      }
      for (final type in ['text/html; charset=utf-8', 'application/json', 'text/plain', '']) {
        respond = () => type.isEmpty ? _audio(stream: const Stream.empty()) : _audio(type: type);
        expect((await get()).ok, isFalse);
        expect(await target.exists(), isFalse);
      }
    });
    test('cancel stalled stream and delete partial file', () async {
      final ready = Completer<void>();
      final source = StreamController<Uint8List>(onListen: ready.complete);
      respond = () => _audio(stream: source.stream);
      final cancel = CancelToken();
      final future = get(cancel: cancel);
      await ready.future;
      source.add(Uint8List(10));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      cancel.cancel();
      expect((await future).ok, isFalse);
      expect(await target.exists(), isFalse);
      await source.close();
    });
  });

  group('session', () {
    late _Harness h;
    setUp(() async { h = _Harness(); await h.init(); });
    tearDown(() => h.dispose());
    test('SIM checks never retry and ignore late responses on logout', () async {
      final reply = Completer<ResponseBody>();
      h.rpc = (_) => reply.future;
      final first = h.diagnostics.runSimCheck(slot: 2);
      expect((await h.diagnostics.runSimCheck()).ok, isFalse);
      reply.complete(_json({'slot': 2, 'ready_for_vowifi': true}));
      expect((await first).ok, isTrue);
      expect(h.calls, ['vowifi.sim_check']);
      expect(h.params.single, {'slot': 2});
      expect(h.status.simCheck?.readyForVoWifi, isTrue);
      expect(h.pendingAtDispatch, isEmpty);
      h.rpc = (_) => throw const SocketException('test');
      expect((await h.diagnostics.runSimCheck()).ok, isFalse);
      expect(h.calls.length, 2);
      final lateReply = Completer<ResponseBody>();
      final sent = Completer<void>();
      h.rpc = (_) { sent.complete(); return lateReply.future; };
      final last = h.diagnostics.runSimCheck();
      await sent.future;
      await h.connection.logout();
      lateReply.complete(_json({'slot': 1}));
      expect((await last).ok, isFalse);
      expect(h.status.simCheck, isNull);
    });
    test('invalid probe input and server-side running guard', () async {
      final probe = h.diagnostics.startProbe;
      for (final request in [() => probe(ports: [1, 1]), () => probe(ports: [65536]), () => probe(ipFamily: 'dual'),
          () => probe(modes: ['other']), () => probe(dhGroup: 9), () => probe(timeoutSec: double.nan)]) {
        expect((await request()).ok, isFalse);
      }
      expect(h.calls, isEmpty);
      h.rpc = (_) => _json({'probe': {'running': true, 'started_at': 'old'}});
      expect((await probe()).ok, isFalse);
      expect(h.status.probeSnapshot?.running, isTrue);
      expect(h.calls, ['vowifi.probe_status']);
    });
    for (final scenario in ['matched', 'foreign', 'host', 'exhausted', 'missing', 'unchanged', 'transport']) {
      test('tracked probe $scenario', () async {
        var reads = 0;
        final delays = <int>[];
        final fresh = !['missing', 'unchanged', 'transport'].contains(scenario);
        final exhausted = scenario == 'exhausted';
        h.rpc = (method) {
          if (method == 'vowifi.probe') {
            if (scenario == 'transport') throw const SocketException('test');
            return _json({'started': true, 'host': 'gateway.invalid',
              if (scenario != 'missing') 'probe': {'running': true, 'started_at': fresh ? 'new' : 'old'}});
          }
          reads++;
          final running = fresh && (reads == 2 || exhausted && reads > 1);
          final stamp = reads == 1 ? 'old' : reads > 2 && scenario == 'foreign' ? 'foreign' : 'new';
          return _json({'probe': {'running': running, 'started_at': stamp,
            if (!running && reads > 1) 'result': {'host': scenario == 'host' ? 'other.invalid' : 'GATEWAY.INVALID'}}});
        };
        // Accelerate only the controller's backoff, leaving Dio and the ledger on real async I/O.
        final first = runZoned(() => h.diagnostics.startProbe(ports: [500, 4500], timeoutSec: 2.5),
            zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, delay, fn) {
          if (![1500, 2000].contains(delay.inMilliseconds)) return parent.createTimer(zone, delay, fn);
          delays.add(delay.inMilliseconds);
          return parent.createTimer(zone, Duration.zero, fn);
        }));
        expect((await h.diagnostics.startProbe()).ok, isFalse);
        expect((await first).ok, fresh);
        expect(h.params[1], {'ports': [500, 4500], 'timeout': 2.5});
        expect(h.pendingAtDispatch.single.trackingId, matches(r'^u30probe_[a-f0-9]{24}$'));
        if (fresh) expect((await h.diagnostics.startProbe()).ok, isFalse);
        for (var i = 0; i < 300 && !h.status.probeCorrelationAmbiguous && h.session.pendingWrites.isNotEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(delays, fresh ? [1500, ...List.filled(exhausted ? 23 : 1, 2000)] : isEmpty);
        expect(h.calls.where((m) => m == 'vowifi.probe'), hasLength(1));
        expect(h.status.probeCorrelationAmbiguous, scenario != 'matched');
        if (scenario == 'matched') {
          expect(h.session.pendingWrites, isEmpty);
        } else {
          expect(h.session.pendingWrites.single.status, PendingWriteStatus.needsVerification);
          expect(h.session.pendingWrites.single.phase, WriteLifecyclePhase.unknown);
        }
        if (scenario == 'foreign') expect(h.status.probeSnapshot?.startedAt, 'foreign');
      });
    }
    test('pending carrier check is tracked once, HTTPS only', () async {
      h.rpc = (_) => _json({'pending': true, 'websheet_url': 'https://carrier.invalid/check'});
      expect((await h.diagnostics.runEntitlement(lineId: 'bad')).ok, isFalse);
      expect((await h.diagnostics.runEntitlement(lineId: '')).ok, isTrue);
      expect(h.calls, ['vowifi.entitlement']);
      expect(h.scopes, ['VoWiFi 资格检查']);
      expect(h.status.entitlement?.pending, isTrue);
      expect(h.status.entitlement?.websheetUrl, 'https://carrier.invalid/check');
      for (final url in ['http://carrier.invalid', 'javascript:void(0)']) {
        expect(VoWifiEntitlementResult.fromJson({'websheet_url': url}).websheetUrl, isNull);
      }
    });
    test('rule validation, scopes, immediate update and fallback refresh', () async {
      final ctrl = h.container.read(vowifiKeepaliveProvider.notifier);
      final epoch = h.session.sessionEpoch;
      const key = 'masked-rule';
      h.rpc = (method) => _json({'items': [{'key': key, 'label': method}]});
      Future<bool> save({int days = 60, String date = '2024-02-29', String rule = key, String note = ''}) async =>
          (await ctrl.saveRule(key: rule, label: ' label ', cycleDays: days, lastActivity: date,
              enabled: true, note: note, expectedDeviceId: _device.id, expectedEpoch: epoch)).ok;
      Future<bool> touch([String? date]) async => (await ctrl.touchRule(key: key, lastActivity: date,
          note: ' ', expectedDeviceId: _device.id, expectedEpoch: epoch)).ok;
      for (final invalid in [save(days: 6), save(days: 731), save(rule: ' '), save(rule: 'a' * 101),
          save(note: 'a' * 161), save(date: '2026-02-29'), touch('2026-02-31')]) {
        expect(await invalid, isFalse);
      }
      expect(h.calls, isEmpty);
      String label() => h.container.read(vowifiKeepaliveProvider).items.single.label;
      await ctrl.refresh();
      expect(label(), 'vowifi.keepalive_list');
      final first = save();
      expect(await save(), isFalse);
      expect(await first, isTrue);
      expect(label(), 'vowifi.keepalive_set');
      expect(await touch(), isTrue);
      expect(h.params.last, {'key': key, 'last_activity': DateTime.now().toIso8601String().substring(0, 10)});
      expect(label(), 'vowifi.keepalive_touch');
      expect(h.scopes, ['保号规则保存', '保号规则打卡']);
      expect(jsonEncode(h.pendingAtDispatch), isNot(contains(key)));
      h.rpc = (method) => _json({if (method == 'vowifi.keepalive_list') 'items': []});
      expect(await save(), isTrue);
      expect(h.calls.last, 'vowifi.keepalive_list');
    });

    group('recordings', () {
      late Directory root;
      late File leftover;
      File current() => File(h.player.played.last);
      setUp(() async {
        root = await Directory.systemTemp.createTemp('player_test_');
        leftover = File('${root.path}/u30air_rec_priv/old.wav');
        await leftover.create(recursive: true);
        IOOverrides.runZoned(() => h.controller, getSystemTempDirectory: () => root);
        await _deleted(leftover);
      });
      tearDown(() async {
        await h.controller.stopAndCleanup();
        await root.delete(recursive: true);
      });
      test('random name, pause/resume, seek, disconnect, switch and complete', () async {
        expect((await h.play()).ok, isTrue);
        final first = current();
        expect(first.uri.pathSegments.last, matches(r'^rec_[0-9a-f]{24}\.wav$'));
        expect(first.path, isNot(contains('voice-first')));
        await h.play();
        expect(h.playback.phase, RecordingPlaybackPhase.paused);
        expect(await first.exists(), isTrue);
        await h.play();
        expect([h.player.played.length, h.player.pauses, h.player.resumes], [1, 1, 1]);
        await h.controller.seekTo(2000);
        expect(h.player.seekPosition, 1000);
        await h.controller.seekTo(-10);
        expect(h.player.seekPosition, 0);
        h.player.emit!(const RecordingPlaybackEvent(positionMs: 500, playing: true));
        expect(h.playback.positionMs, 500);
        h.player.emit!(const RecordingPlaybackEvent(becameNoisy: true));
        expect(h.playback.phase, RecordingPlaybackPhase.paused);
        expect((await h.play('next')).ok, isTrue);
        await _deleted(first);
        h.player.emit!(const RecordingPlaybackEvent(completed: true));
        expect(h.playback.phase, RecordingPlaybackPhase.idle);
        await _deleted(current());
      });
      test('background, native error, unsupported codec and logout cleanup', () async {
        final lifecycle = h.container.read(appLifecycleProvider.notifier);
        await h.play();
        lifecycle.state = false;
        await _deleted(current());
        expect((await h.play()).ok, isFalse);
        lifecycle.state = true;
        await h.play();
        h.player.emit!(const RecordingPlaybackEvent(errorCode: 'PLAYBACK_ERROR'));
        await _deleted(current());
        h.player.fail = true;
        expect((await h.play()).message, contains('Web'));
        await _deleted(current());
        h.player.fail = false;
        await h.play();
        await h.connection.logout();
        await _deleted(current());
      });
      test('401 invalidates session without playback', () async {
        h.recording = () => _audio(code: 401);
        expect((await h.play()).ok, isFalse);
        expect(h.session.isAuthenticated, isFalse);
        expect(h.player.played, isEmpty);
      });
      test('VoWiFi calls, voice recording and cellular calls preempt playback', () async {
        VoWifiState vo(Map<String, dynamic> status) =>
            VoWifiState(bundle: VoWifiStatusBundle.fromJson({'status': status}));
        final cellular = CellularCallsSnapshot.fromJson({'slot': 2, 'calls': [{'id': 1, 'state': 'active'}]});
        for (final blocker in [vo({'active_call': {'state': 'ringing'}}), vo({'voice_call_active': true}),
            VoWifiState(cellularCallsBySlot: {2: cellular})]) {
          expect((await h.play()).ok, isTrue);
          final stops = h.player.stops;
          h.voice.publish(blocker);
          expect(h.player.stops, greaterThan(stops));
          expect(h.playback.blockedByCall, isTrue);
          expect((await h.play('next')).ok, isFalse);
          await _deleted(current());
          h.voice.publish(const VoWifiState());
          expect(h.playback.blockedByCall, isFalse);
        }
      });
      test('audio session cancels in-flight download', () async {
        final entered = Completer<void>();
        final reply = Completer<ResponseBody>();
        h.recording = () { entered.complete(); return reply.future; };
        final play = h.play();
        await entered.future;
        h.audio.publish(VoWifiAudioPhase.connected);
        reply.complete(_audio());
        expect((await play).ok, isFalse);
        expect(h.player.played, isEmpty);
      });
      test('busy recordings stay local and pending ASR never replays', () async {
        Future<({bool ok, String message})> transcribe(String id) =>
            h.controller.retranscribe(messageId: 'message', audioId: id,
                expectedDeviceId: _device.id, expectedEpoch: h.session.sessionEpoch);
        expect((await transcribe('busy-voice-local.wav')).ok, isFalse);
        h.rpc = (_) => _json({'ok': 0, 'pending': true});
        final first = transcribe('test.wav');
        expect((await transcribe('test.wav')).ok, isFalse);
        expect((await first).message, contains('正在识别'));
        expect(h.calls, ['vowifi.voice_retranscribe']);
        expect(h.params.single, {'id': 'message'});
        expect(h.scopes.single, '语音重新识别');
      });
    });
  });
  test('only read-only reconciliation, no inference of probe or rule success', () async {
    for (final action in ['probe', 'keepalive_set', 'keepalive_touch', 'entitlement', 'voice_retranscribe']) {
      final pending = PendingWriteRecord(id: 'entry', deviceId: _device.id, action: 'vowifi.$action',
          targetScope: 'test', createdAtEpochSec: 1, status: PendingWriteStatus.unknown);
      final reads = <String>[];
      final res = await reconcilePendingWriteRecord(pending, (method, params) async {
        reads.add(method);
        return parseApiResult(200, {'ok': 1, 'items': [{}],
          'probe': {'running': false, 'result': {'summary': 'done', 'any_replied': true}}});
      });
      expect(res.decision, ReconciliationDecision.stillUnknown);
      final method = action == 'probe' ? 'probe_status' : 'keepalive_list';
      expect(reads, action == 'probe' || action.startsWith('keepalive') ? ['vowifi.$method'] : isEmpty);
    }
  });

  test('default requests resolve only to a verified route', () async {
    const channel = MethodChannel('io.u30air/voice_audio');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final engine = _MobileEngine();
    var response = 'bluetooth';
    final requests = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async { requests.add(call); return response; });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    expect(await engine.setRoute(AudioRoute.systemDefault), AudioRoute.bluetooth);
    expect(requests.single.method, 'setRoute');
    expect(requests.single.arguments, {'route': 'default'});
    for (final raw in ['default', 'unknown', 'other']) {
      response = raw;
      await expectLater(engine.setRoute(AudioRoute.systemDefault),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'BAD_ROUTE')));
    }
  });
}
