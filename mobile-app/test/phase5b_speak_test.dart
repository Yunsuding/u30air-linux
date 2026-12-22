import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/device_profile.dart';
import 'package:u30air_app/core/network/api_client.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/bilingual/bilingual.dart';
import 'package:u30air_app/features/comm/bilingual/gemini_live_client.dart';
import 'package:u30air_app/features/comm/bilingual/gemini_live_protocol.dart';
import 'package:u30air_app/features/comm/local_call_recorder.dart';
import 'package:u30air_app/features/comm/vowifi_audio_session.dart';

import 'parts/phase5a_fakes.dart';

double _toneEnergy(Uint8List pcm16Le, int sampleRate, double targetHz) {
  final n = pcm16Le.length ~/ 2;
  if (n == 0) return 0;
  final bd = ByteData.sublistView(pcm16Le);
  var re = 0.0;
  var im = 0.0;
  final w = 2 * pi * targetHz / sampleRate;
  for (var i = 0; i < n; i++) {
    final s = bd.getInt16(i * 2, Endian.little).toDouble();
    re += s * cos(w * i);
    im -= s * sin(w * i);
  }
  return sqrt(re * re + im * im) / n;
}

class _TestAdapter implements HttpClientAdapter {
  _TestAdapter(this.handler);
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

class _GatedVault extends InMemorySecureVault {
  _GatedVault(this.gate);
  final Completer<void> gate;
  bool armGate = false;
  @override
  Future<void> writeMetadata(String key, String value) async {
    if (armGate) await gate.future;
    await super.writeMetadata(key, value);
  }
}

class _ControllableAudioEngine extends FakeVoiceAudioEngine {
  bool flushResult = true;
  bool throwOnDrain = false;
  bool alwaysReturnNextMic = false;
  final List<Uint8List> micFifo = <Uint8List>[];
  final List<int> drainedMaxBytes = <int>[];
  Future<void> Function()? onDrainMic;
  @override
  Future<Uint8List> drainMicPcm({int maxBytes = 5120}) async {
    drainedMaxBytes.add(maxBytes);
    if (onDrainMic != null) await onDrainMic!();
    if (throwOnDrain && maxBytes > 0) {
      throw StateError('native drain failed');
    }
    if (maxBytes == 0) return Uint8List(0);
    if (micFifo.isNotEmpty) return micFifo.removeAt(0);
    if (alwaysReturnNextMic) return Uint8List.fromList(nextMic);
    if (nextMic.isNotEmpty) {
      final out = Uint8List.fromList(nextMic);
      nextMic = Uint8List(0);
      return out;
    }
    return Uint8List(0);
  }

  @override
  Future<bool> flushPlayback() async {
    flushCalls++;
    return flushResult;
  }
}

Future<({
  ProviderContainer container,
  List<String> exchangedPcms,
  List<String> wsTargets,
  List<FakeLiveTransport> transports,
  _ControllableAudioEngine engine,
  FakeMonotonicClock clock,
  void Function(int status, {Map<String, dynamic>? body}) setNextExchangeResponse,
})> _setupCall({
  int rate = 8000,
  String downlinkB64 = '',
  InMemorySecureVault? vaultOverride,
  FakeMonotonicClock? clockOverride,
}) async {
  final vault = vaultOverride ?? InMemorySecureVault();
  final engine = _ControllableAudioEngine();
  final clock = clockOverride ?? FakeMonotonicClock();
  final exchangedPcms = <String>[];
  final wsTargets = <String>[];
  final transports = <FakeLiveTransport>[];
  int? overrideStatus;
  Map<String, dynamic>? overrideBody;

  final client = U30ApiClient(
    dioFactory: (ep, _) {
      final dio = Dio(
        BaseOptions(
          followRedirects: false,
          validateStatus: (s) => s != null && s < 600,
        ),
      );
      dio.httpClientAdapter = _TestAdapter((opts) async {
        final path = opts.uri.path;
        if (path == '/api/ping') {
          return fakeJsonResp({
            'ok': 1,
            'service': 'u30air-webui',
            'device_id': 'dev-5b',
            'panel_version': '1.0.0',
          });
        }
        if (path == '/api/login') {
          return fakeJsonResp({
            'ok': 1,
            'token': 'tok-5b',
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
            exchangedPcms.add((params['pcm'] ?? '').toString());
            if (overrideStatus != null) {
              final st = overrideStatus!;
              final body = overrideBody ?? {'ok': 0, 'error': 'timeout'};
              overrideStatus = null;
              overrideBody = null;
              return ResponseBody.fromString(
                jsonEncode(body),
                st,
                headers: {
                  Headers.contentTypeHeader: ['application/json'],
                },
              );
            }
            return fakeJsonResp({
              'ok': 1,
              'rate': rate,
              'pcm': downlinkB64,
              'rx_packets': 1,
              'tx_packets': 1,
            });
          }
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
      localCallRecordingsDirProvider.overrideWith((ref) {
        final d = Directory.systemTemp.createTempSync('u30_5b_rec_');
        ref.onDispose(() {
          try {
            d.deleteSync(recursive: true);
          } on Object {
            // Best-effort temp cleanup.
          }
        });
        return d;
      }),
      liveTransportConnectorProvider.overrideWithValue(({
        required Uri wssUri,
        required String apiKey,
        required bool isOfficialEndpoint,
        Duration timeout = const Duration(seconds: 8),
        PendingCancelToken? cancelToken,
      }) async {
        final t = FakeLiveTransport();
        wsTargets.add(wssUri.toString());
        transports.add(t);
        return t;
      }),
    ],
  );
  final connCtrl = container.read(connectionProvider.notifier);
  await connCtrl.initialize();
  await connCtrl.addDevice(
    name: 'dev-5b',
    username: 'root',
    initialEndpoint: ServerEndpoint(
      id: 'ep-5b',
      label: 'Test',
      baseUrl: 'https://panel.example.com',
      trustLevel: EndpointTrustLevel.trustedHttps,
    ),
  );
  await connCtrl.login(username: 'root', password: 'testPassword1');
  final conn = container.read(connectionProvider);
  await container.read(vowifiAudioProvider.notifier).connect(
        callId: 'a' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
  final bCtrl = container.read(bilingualProvider.notifier);
  await bCtrl.saveConfig(
    baseUrl: defaultGeminiBaseUrl,
    modelSlug: defaultGeminiLiveModel,
    peerLanguage: 'English',
    nativeLanguage: 'zh-Hans',
    duckingRatio: 0.25,
    speakTargetLanguage: 'English',
    speakManualActivity: true,
    newApiKey: 'test-key-5b',
    newApiKeyOrigin: defaultGeminiBaseUrl,
  );
  return (
    container: container,
    exchangedPcms: exchangedPcms,
    wsTargets: wsTargets,
    transports: transports,
    engine: engine,
    clock: clock,
    setNextExchangeResponse: (int status, {Map<String, dynamic>? body}) {
      overrideStatus = status;
      overrideBody = body;
    },
  );
}

Future<void> _startSessionA(
  ProviderContainer c,
  List<FakeLiveTransport> transports,
) async {
  final f = c
      .read(bilingualProvider.notifier)
      .startSession(mode: BilingualReceiveMode.subtitlesOnly);
  await Future<void>.delayed(Duration.zero);
  transports.last.emitJson({'setupComplete': {}});
  expect((await f).ok, isTrue);
}

void main() {
  group('Phase 5B Protocol & Whitelist', () {
    test('buildGeminiSpeakSetupMessage enforces explicit non-auto target and manual activity', () {
      final raw = jsonDecode(
        buildGeminiSpeakSetupMessage(
          modelSlug: defaultGeminiLiveModel,
          nativeLanguage: 'zh-Hans',
          targetLanguage: 'English',
          manualActivity: true,
        ),
      ) as Map<String, dynamic>;
      final setup = raw['setup'] as Map<String, dynamic>;
      expect(
        ((setup['realtimeInputConfig'] as Map)['automaticActivityDetection']
            as Map)['disabled'],
        isTrue,
      );
      expect(
        (setup['generationConfig'] as Map)['responseModalities'],
        ['AUDIO'],
      );
      expect(
        () => buildGeminiSpeakSetupMessage(
          modelSlug: defaultGeminiLiveModel,
          nativeLanguage: 'zh-Hans',
          targetLanguage: 'auto',
        ),
        throwsArgumentError,
      );
      expect(isValidSpeakTargetLanguage('auto'), isFalse);
      expect(isValidSpeakTargetLanguage('English'), isTrue);
      expect(
        jsonDecode(buildGeminiActivityStartMessage()),
        {'realtimeInput': {'activityStart': {}}},
      );
      expect(
        jsonDecode(buildGeminiActivityEndMessage()),
        {'realtimeInput': {'activityEnd': {}}},
      );
      expect(
        jsonDecode(buildGeminiAudioStreamEndMessage()),
        {'realtimeInput': {'audioStreamEnd': true}},
      );
    });

    test('saveConfig rejects auto speakTargetLanguage and persists valid selection', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final bCtrl = env.container.read(bilingualProvider.notifier);
      final bad = await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        speakTargetLanguage: 'auto',
      );
      expect(bad.ok, isFalse);
      final ok = await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        speakTargetLanguage: '日本語',
        speakManualActivity: false,
      );
      expect(ok.ok, isTrue);
      final cfg = env.container.read(bilingualProvider).config;
      expect(cfg.speakTargetLanguage, '日本語');
      expect(cfg.speakManualActivity, isFalse);
      expect(cfg.speakPairLabel, '中 → JA');
    });
  });

  group('Phase 5B Pacer & Strict Capacity Queue', () {
    test('StrictCapacityPcmQueue refuses overflow without Drop-Oldest', () {
      final q = StrictCapacityPcmQueue(8);
      expect(q.tryWrite(Uint8List.fromList([1, 0, 2, 0, 3, 0])), isTrue);
      expect(q.tryWrite(Uint8List.fromList([4, 0, 5, 0])), isFalse);
      expect(q.bufferedBytes, 6);
      expect(q.read(6), Uint8List.fromList([1, 0, 2, 0, 3, 0]));
    });

    test('Codex Mandatory #3: UplinkTokenBucket enforces <= 1.0x across 0/5/19/80/400ms', () {
      final bucket = UplinkTokenBucket(sampleRateHz: 8000);
      // Wait for 100ms prebuffer (1600B @ 8kHz).
      expect(
        bucket.takeAllowedBytes(
          nowMs: 0,
          queuedBytes: 1200,
          maxFrameBytes: 2560,
          turnComplete: false,
        ),
        0,
      );
      // Prebuffer met -> grants single 80ms (1280B) initial budget.
      var total = bucket.takeAllowedBytes(
        nowMs: 0,
        queuedBytes: 64000,
        maxFrameBytes: 2560,
        turnComplete: false,
      );
      expect(total, 1280);
      // Intervals: +0ms, +5ms, +19ms, +80ms, +400ms.
      final steps = [0, 5, 19, 80, 400];
      var now = 0;
      for (final dt in steps) {
        now += dt;
        final got = bucket.takeAllowedBytes(
          nowMs: now,
          queuedBytes: 64000,
          maxFrameBytes: 2560,
          turnComplete: false,
        );
        // Never emits > 160ms (2560B) even after 400ms idle gap.
        expect(got, lessThanOrEqualTo(2560));
        if (dt == 0 || dt == 5) {
          expect(got, 0);
        }
        total += got;
      }
      // Total elapsed 504ms @ 16 B/ms = 8064B + initial 1280B = 9344B max.
      expect(total, lessThanOrEqualTo(9344));
    });
  });

  group('Phase 5B Controller Safety Invariants', () {
    test('Codex P0-1 & #2: arm suppresses raw mic during connect; 249ms tap sends zero Activity/audio', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      env.engine.nextMic = makeSinePcm16(sampleRate: 8000, freqHz: 300, samples: 640);
      await _startSessionA(c, env.transports);

      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      final armRes = await sCtrl.armSpeak();
      expect(armRes.ok, isTrue);
      // Still connecting -> MUST already suppress raw mic (Codex P0-1).
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.connecting);
      expect(sCtrl.isArmed, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      // Every exchange after arming sent empty pcm.
      final armedCount = env.exchangedPcms.length;
      expect(armedCount, greaterThan(0));
      expect(env.exchangedPcms.last, isEmpty);

      // Complete Session B handshake.
      final sessionB = env.transports[1];
      sessionB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.idle);

      // Codex Mandatory #2: 249ms press/release sends ZERO activityStart/End/audio (only initial setup).
      await sCtrl.pttPress(1);
      env.clock.advanceMs(249);
      sCtrl.pttRelease(1);
      expect(sessionB.sentTexts.length, 1);
      expect(sessionB.sentTexts.first, contains('"setup"'));
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.idle);
      sCtrl.disarmSpeak();
    });

    test('Valid >=250ms PTT sends activityStart + pre-roll + activityEnd; injects 1.0x; records only injected', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      env.engine.nextMic = makeSinePcm16(sampleRate: 8000, freqHz: 350, samples: 640);
      await _startSessionA(c, env.transports);

      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final sessionB = env.transports[1];
      sessionB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      final recCtrl = c.read(localCallRecorderProvider.notifier);
      await recCtrl.startRecording(
        callId: 'a' * 32,
        peer: '+44',
        lineLabel: 'L1',
        sampleRate: 8000,
        deviceId: c.read(connectionProvider).activeDeviceId!,
        epoch: c.read(connectionProvider).sessionEpoch,
      );

      await sCtrl.pttPress(7);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      expect(sessionB.sentTexts.length, greaterThanOrEqualTo(3));
      expect(sessionB.sentTexts[1], contains('activityStart'));
      sCtrl.pttRelease(7);
      await Future<void>.delayed(Duration.zero);
      expect(sessionB.sentTexts.last, contains('activityEnd'));
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.translating);

      // Emit 24kHz translated audio (400ms = 9600 samples).
      final tr24k = makeSinePcm16(sampleRate: 24000, freqHz: 800, samples: 9600);
      sessionB.emitJson({
        'serverContent': {
          'inputTranscription': {'text': '你好'},
          'outputTranscription': {'text': 'Hello'},
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}},
            ],
          },
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.injecting);
      expect(c.read(bilingualSpeakProvider).myBubbles.last.translatedText, 'Hello');

      // Advance clock so Token Bucket injects frames.
      env.exchangedPcms.clear();
      env.clock.advanceMs(100);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(env.exchangedPcms.any((p) => p.isNotEmpty), isTrue);
      final saved = await recCtrl.stopAndFinalize();
      expect(saved.ok, isTrue);
      final recItems = c.read(localCallRecorderProvider).items;
      expect(recItems, isNotEmpty);
      final wavBytes = await File(recItems.first.filePath).readAsBytes();
      expect(wavBytes.length, greaterThan(44));
      final recPcm = Uint8List.sublistView(wavBytes, 44);
      expect(pcmRms(recPcm), greaterThan(100.0));
      expect(
        _toneEnergy(recPcm, 8000, 800),
        greaterThan(_toneEnergy(recPcm, 8000, 400) * 4),
      );
      expect(
        _toneEnergy(recPcm, 8000, 800),
        greaterThan(_toneEnergy(recPcm, 8000, 350) * 4),
      );
      sCtrl.disarmSpeak();
    });

    test('Codex Mandatory #4: interrupt discards Session B and ignores late old-WS audio', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final oldWs = env.transports[1];
      oldWs.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(2);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(300);
      sCtrl.pttRelease(2);

      // Interrupt discards oldWs and spawns fresh transport.
      sCtrl.interrupt();
      await Future<void>.delayed(Duration.zero);
      expect(oldWs.closed, isTrue);
      expect(env.transports.length, 3);
      final newWs = env.transports[2];
      newWs.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      // Late audio emitted on oldWs MUST be ignored.
      final tr24k = makeSinePcm16(sampleRate: 24000, freqHz: 800, samples: 4800);
      oldWs.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}},
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.idle);
      sCtrl.disarmSpeak();
    });

    test('Codex P1-2, Mute-always-wins, FIFO drain #5, Speaker flush & Lifecycle teardown', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      // Codex Mandatory #8: idle armed state drains native mic FIFO with maxBytes > 0.
      env.engine.drainedMaxBytes.clear();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.engine.drainedMaxBytes.any((m) => m > 0), isTrue);

      // P1-2: >15s overflow aborts without Drop-Oldest.
      await sCtrl.pttPress(3);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(300);
      sCtrl.pttRelease(3);
      await Future<void>.delayed(Duration.zero);
      final big16s = Uint8List(24000 * 2 * 16);
      wsB.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(big16s.sublist(0, 240000))}},
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(big16s.sublist(240000, 480000))}},
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(big16s.sublist(480000))}},
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(
        c.read(bilingualSpeakProvider).errorKind,
        BilingualErrorKind.queueOverflowDegraded,
      );
      expect(c.read(bilingualSpeakProvider).statusText, contains('15 秒'));

      // Speaker flush failure blocks PTT capture (Codex P1-3).
      // Safe-to-safe route switch closes Session A; Session B stays armed/locked (R1 P0-1)!
      final audioCtrl = c.read(vowifiAudioProvider.notifier);
      await audioCtrl.setRoute(AudioRoute.speaker);
      expect(sCtrl.isArmed, isTrue);
      sCtrl.disarmSpeak();
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.off);
      await _startSessionA(c, env.transports);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports.last.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      env.engine.flushResult = false;
      await sCtrl.pttPress(4);
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).speakerPttBlocked, isTrue);

      // Mute always wins mid-call.
      await audioCtrl.toggleMute();
      expect(c.read(bilingualSpeakProvider).statusText, contains('静音'));

      // Codex R1 P0-1: closing Session A keeps Session B ARMED (raw mic stays suppressed)!
      c.read(bilingualProvider.notifier).stopSession(reason: 'bye', flushNative: false);
      expect(sCtrl.isArmed, isTrue);
      sCtrl.disarmSpeak();
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.off);
    });

    test('Codex Mandatory #1: arming mid-exchange blocks stale raw mic in buildParamsBeforeSend', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      final audioCtrl = c.read(vowifiAudioProvider.notifier);
      final raw = makeSinePcm16(sampleRate: 8000, freqHz: 500, samples: 640);
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      final drainStarted = Completer<void>();
      final releaseDrain = Completer<void>();
      env.engine.onDrainMic = () async {
        if (!drainStarted.isCompleted) drainStarted.complete();
        await releaseDrain.future;
      };
      env.engine.micFifo.add(raw);
      env.exchangedPcms.clear();
      await drainStarted.future;
      // Arm while an exchange already finished reading raw mic intent / is mid-drain.
      final e0 = sCtrl.uplinkPolicyEpoch;
      await sCtrl.armSpeak();
      expect(sCtrl.uplinkPolicyEpoch, greaterThan(e0));
      env.engine.onDrainMic = null;
      releaseDrain.complete();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.exchangedPcms, isNotEmpty);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      final e1 = sCtrl.uplinkPolicyEpoch;
      sCtrl.disarmSpeak();
      expect(sCtrl.uplinkPolicyEpoch, greaterThan(e1));
      await audioCtrl.disconnect(sendRemoteClose: false);
    });

    test('20s maxHoldMs auto-commits once and ignores duplicate release', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      final t0 = env.clock.elapsedMs;
      await sCtrl.pttPress(9, eventTimeStampMs: t0);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(pttMaxHoldMs + 50);
      await Future<void>.delayed(Duration.zero);
      final endCountBefore =
          wsB.sentTexts.where((s) => s.contains('activityEnd')).length;
      expect(endCountBefore, 1);
      // Duplicate release after auto-commit with valid timing must NOT emit another activityEnd or close wsB.
      sCtrl.pttRelease(9, eventHeldMs: pttMaxHoldMs + 50, eventTimeStampMs: t0 + pttMaxHoldMs + 50);
      expect(wsB.closed, isFalse);
      expect(
        wsB.sentTexts.where((s) => s.contains('activityEnd')).length,
        1,
      );
      sCtrl.disarmSpeak();
    });

    test('R2 #1: Session A GoAway keeps Session B armed and uplink empty', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      env.engine.nextMic = makeSinePcm16(sampleRate: 8000, freqHz: 420, samples: 640);
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      env.transports[0].emitJson({'goAway': {'timeLeft': '0s'}});
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualProvider).isActive, isFalse);
      expect(sCtrl.isArmed, isTrue);
      env.exchangedPcms.clear();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.exchangedPcms, isNotEmpty);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
    });

    test('R2 #2: off->armed->off ABA bumps global uplinkPolicyEpoch', () async {
      final e0 = currentGlobalUplinkPolicyEpoch();
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      await _startSessionA(env.container, env.transports);
      final sCtrl = env.container.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      final e1 = currentGlobalUplinkPolicyEpoch();
      sCtrl.disarmSpeak();
      final e2 = currentGlobalUplinkPolicyEpoch();
      expect(e1, greaterThan(e0));
      expect(e2, greaterThan(e1));
      final ag = env.container.read(vowifiAudioProvider.notifier).audioGen;
      expect(hasPendingMicFifoScrubFor(ag), isTrue);
      clearPendingMicFifoScrub(ag);
      expect(hasPendingMicFifoScrubFor(ag), isFalse);
    });

    test('R2 #3: stale turn1 ingestMicPcm rejected during turn2 capture', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(1);
      final oldTurnGen = sCtrl.speakTurnGen;
      final oldPolicy = sCtrl.uplinkPolicyEpoch;
      final oldRoute = c.read(vowifiAudioProvider.notifier).routeEpoch;
      sCtrl.pttCancel();
      await Future<void>.delayed(Duration.zero);
      final wsB2 = env.transports[2];
      wsB2.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(2);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: oldTurnGen,
        policyEpoch: oldPolicy,
        routeEpoch: oldRoute,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(300);
      expect(wsB2.sentTexts.length, 1); // Only setup, stale PCM dropped!
      sCtrl.pttRelease(2);
      sCtrl.disarmSpeak();
    });

    test('R2 #4: speaker PTT pauses Session A whisper pacer & blocks late whisper', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await c.read(vowifiAudioProvider.notifier).setRoute(AudioRoute.speaker);
      final bCtrl = c.read(bilingualProvider.notifier);
      final sf = bCtrl.startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      env.transports[0].emitJson({'setupComplete': {}});
      expect((await sf).ok, isTrue);

      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      final wh24k = makeSinePcm16(sampleRate: 24000, freqHz: 700, samples: 2880);
      env.transports[0].emitJson({
        'serverContent': {'modelTurn': {'parts': [{'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(wh24k)}}]}},
      });
      await Future<void>.delayed(Duration.zero);
      await sCtrl.pttPress(5);
      await Future<void>.delayed(Duration.zero);
      expect(isSpeakerPttPlaybackPaused, isTrue);
      final playedAtPress = env.engine.played.length;
      env.transports[0].emitJson({
        'serverContent': {'modelTurn': {'parts': [{'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(wh24k)}}]}},
      });
      env.clock.advanceMs(120);
      expect(env.engine.played.length, playedAtPress);
      sCtrl.pttRelease(5);
      await Future<void>.delayed(Duration.zero);
      expect(isSpeakerPttPlaybackPaused, isFalse);
      sCtrl.disarmSpeak();
    });

    test('R2 #5: synchronous throw in activityEnd exits capturing cleanly', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(6);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      wsB.onSend = (p) {
        if (p.contains('activityEnd')) throw StateError('ws write fail');
      };
      sCtrl.pttRelease(6);
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, isNot(BilingualSpeakPhase.capturing));
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.error);
      sCtrl.disarmSpeak();
    });

    test('R2 #6: UplinkTokenBucket clears credit and re-anchors after idle stall', () {
      final bucket = UplinkTokenBucket(sampleRateHz: 8000);
      // 0ms: 100ms queued (1600B) -> sends 80ms (1280B), leaves 20ms (320B).
      expect(bucket.takeAllowedBytes(nowMs: 0, queuedBytes: 1600, maxFrameBytes: 2560, turnComplete: false), 1280);
      // 80ms: refill credit = 80ms, only 20ms queued (320B) -> empties queue, MUST wipe remaining 60ms credit!
      expect(bucket.takeAllowedBytes(nowMs: 80, queuedBytes: 320, maxFrameBytes: 2560, turnComplete: false), 320);
      // 160ms: queue transitioned empty -> non-empty -> re-anchor clock with 0 burst credit!
      expect(bucket.takeAllowedBytes(nowMs: 160, queuedBytes: 16000, maxFrameBytes: 2560, turnComplete: false), 0);
      // 240ms: 80ms elapsed after re-anchor -> sends at most 80ms (1280B).
      expect(bucket.takeAllowedBytes(nowMs: 240, queuedBytes: 16000, maxFrameBytes: 2560, turnComplete: false), 1280);
      // Empty stall of 1000ms followed by refill via onQueueBecameNonEmpty re-anchors cleanly.
      expect(bucket.takeAllowedBytes(nowMs: 300, queuedBytes: 0, maxFrameBytes: 2560, turnComplete: false), 0);
      bucket.onQueueBecameNonEmpty(1300);
      expect(bucket.takeAllowedBytes(nowMs: 1300, queuedBytes: 16000, maxFrameBytes: 2560, turnComplete: false), 0);
      expect(bucket.takeAllowedBytes(nowMs: 1340, queuedBytes: 16000, maxFrameBytes: 2560, turnComplete: false), 640);
    });

    test('R2 #7: changing speakTargetLanguage uses new language on reconnect setup', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await c.read(bilingualProvider.notifier).saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'English',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        speakTargetLanguage: '日本語',
      );
      sCtrl.interrupt();
      await Future<void>.delayed(Duration.zero);
      final setupMsg = env.transports.last.sentTexts.first;
      expect(setupMsg, contains('日本語'));
      expect(setupMsg, isNot(contains('natural English')));
      sCtrl.disarmSpeak();
    });

    test('R3 #1: >320ms native FIFO backlog (3x200ms) scrubbed before raw mic resumes', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      final ag = c.read(vowifiAudioProvider.notifier).audioGen;
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      final old1 = makeSinePcm16(sampleRate: 8000, freqHz: 250, samples: 1600);
      final old2 = makeSinePcm16(sampleRate: 8000, freqHz: 260, samples: 1600);
      final old3 = makeSinePcm16(sampleRate: 8000, freqHz: 270, samples: 1600);
      env.engine.micFifo.addAll([old1, old2, old3]);
      env.exchangedPcms.clear();
      sCtrl.disarmSpeak();
      expect(hasPendingMicFifoScrubFor(ag), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.engine.micFifo, isEmpty);
      expect(hasPendingMicFifoScrubFor(ag), isFalse);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);

      final fresh = makeSinePcm16(sampleRate: 8000, freqHz: 500, samples: 320);
      env.engine.micFifo.add(fresh);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.exchangedPcms.any((p) => p == base64Encode(fresh)), isTrue);
    });

    test('R3 #2: FIFO scrub throw keeps raw mic locked after disarm and blocks PTT capture', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      final ag = c.read(vowifiAudioProvider.notifier).audioGen;
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      env.engine.throwOnDrain = true;
      await sCtrl.pttPress(1);
      await Future<void>.delayed(Duration.zero);
      expect(sCtrl.isArmed, isTrue);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.error);
      expect(c.read(bilingualSpeakProvider).statusText, contains('清理失败'));

      env.exchangedPcms.clear();
      sCtrl.disarmSpeak();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(hasPendingMicFifoScrubFor(ag), isTrue);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      clearPendingMicFifoScrub(ag);
    });

    test('R3 #3: background & onParentSessionStopped wipe myBubbles while interrupt preserves', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(1);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      sCtrl.pttRelease(1);
      await Future<void>.delayed(Duration.zero);
      wsB.emitJson({
        'serverContent': {
          'inputTranscription': {'text': '秘密句子'},
          'outputTranscription': {'text': 'Secret'},
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).myBubbles, isNotEmpty);

      // Ordinary interrupt preserves history bubbles.
      sCtrl.interrupt();
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).myBubbles, isNotEmpty);
      env.transports.last.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      // Backgrounding wipes bubbles and disconnects carrier voice stream (no raw mic leak).
      c.read(appLifecycleProvider.notifier).state = false;
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).myBubbles, isEmpty);
      expect(c.read(vowifiAudioProvider).isActive, isFalse);

      // Reconnect call audio, re-seed bubble, then verify onParentSessionStopped wipes bubbles & keeps lock.
      c.read(appLifecycleProvider.notifier).state = true;
      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
            callId: 'a' * 32,
            expectedDeviceId: conn.activeDeviceId!,
            expectedEpoch: conn.sessionEpoch,
            voiceCallActive: false,
            callEstablished: true,
            isCallStillAudioReady: () => true,
          );
      await _startSessionA(c, env.transports);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB2 = env.transports.last;
      wsB2.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      await sCtrl.pttPress(2);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      sCtrl.pttRelease(2);
      await Future<void>.delayed(Duration.zero);
      wsB2.emitJson({
        'serverContent': {'inputTranscription': {'text': '另一句'}, 'turnComplete': true},
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).myBubbles, isNotEmpty);
      sCtrl.onParentSessionStopped();
      expect(sCtrl.isArmed, isTrue);
      expect(c.read(bilingualSpeakProvider).myBubbles, isEmpty);
      sCtrl.disarmSpeak();
    });

    test('R3 #4: ducking mutation during connecting exits to retryable armed error', () async {
      final vaultGate = Completer<void>();
      final gatedVault = _GatedVault(vaultGate);
      final env = await _setupCall(vaultOverride: gatedVault);
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.connecting);
      // Hold saveConfig open via gatedVault so isConfigMutating is true when setupComplete arrives.
      gatedVault.armGate = true;
      final saveFuture = c.read(bilingualProvider.notifier).saveConfig(
            baseUrl: defaultGeminiBaseUrl,
            modelSlug: defaultGeminiLiveModel,
            peerLanguage: 'English',
            nativeLanguage: 'zh-Hans',
            duckingRatio: 0.4,
            speakTargetLanguage: 'English',
          );
      expect(c.read(bilingualProvider.notifier).isConfigMutating, isTrue);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.error);
      expect(sCtrl.isArmed, isTrue);
      vaultGate.complete();
      await saveFuture;
      sCtrl.disarmSpeak();
    });

    test('R3 #5: HTTP 500 on TRUE LAST injected RPC packet aborts turn without claiming success', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(1);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      sCtrl.pttRelease(1);
      await Future<void>.delayed(Duration.zero);

      // 240ms @ 24kHz -> 3840B @ 8kHz -> 3x 1280B packets (packets 1&2 OK, packet 3 TRUE LAST fails 500).
      final tr24k = makeSinePcm16(sampleRate: 24000, freqHz: 800, samples: 5760);
      wsB.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}},
            ],
          },
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.injecting);
      env.exchangedPcms.clear();
      // Packet 1 (initial 80ms = 1280B) -> HTTP 200.
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(env.exchangedPcms.where((p) => p.isNotEmpty).length, 1);
      // Packet 2 (+80ms = 1280B) -> HTTP 200.
      env.clock.advanceMs(80);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(env.exchangedPcms.where((p) => p.isNotEmpty).length, 2);
      // Packet 3 (TRUE LAST 1280B) -> HTTP 500.
      env.setNextExchangeResponse(500, body: {'ok': 0, 'error': 'timeout'});
      env.clock.advanceMs(80);
      await Future<void>.delayed(const Duration(milliseconds: 140));
      final st = c.read(bilingualSpeakProvider);
      expect(st.phase, BilingualSpeakPhase.error);
      expect(st.statusText, contains('未确认'));
      expect(st.statusText, isNot(contains('本轮译音已发出')));
      // Failed true-last packet must NOT be resent on subsequent empty exchange.
      expect(env.exchangedPcms.where((p) => p.isNotEmpty).length, 3);
      sCtrl.disarmSpeak();
    });

    test('R3 #6: Speaker PTT ending actively resumes Whisper with zero raw downlink', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await c.read(vowifiAudioProvider.notifier).setRoute(AudioRoute.speaker);
      final bCtrl = c.read(bilingualProvider.notifier);
      final sf = bCtrl.startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      env.transports[0].emitJson({'setupComplete': {}});
      expect((await sf).ok, isTrue);

      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(5);
      await Future<void>.delayed(Duration.zero);
      expect(isSpeakerPttPlaybackPaused, isTrue);
      sCtrl.pttRelease(5);
      await Future<void>.delayed(Duration.zero);
      expect(isSpeakerPttPlaybackPaused, isFalse);

      final playedBefore = env.engine.played.length;
      final wh24k = makeSinePcm16(sampleRate: 24000, freqHz: 600, samples: 4800);
      env.transports[0].emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(wh24k)}},
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      env.clock.advanceMs(120);
      await Future<void>.delayed(Duration.zero);
      expect(env.engine.played.length, greaterThan(playedBefore));
      sCtrl.disarmSpeak();
    });

    test('R3 #7: orderly capture cutoff flushes final tail chunk before activityEnd', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(8);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      final pcmCountBeforeTail = wsB.sentTexts.where((s) => s.contains('realtimeInput') && s.contains('"audio"')).length;
      // Put one final tail frame in native FIFO right before release.
      env.engine.micFifo.add(makeSinePcm16(sampleRate: 8000, freqHz: 900, samples: 480));
      sCtrl.pttRelease(8);
      await Future<void>.delayed(Duration.zero);
      final pcmCountAfterTail = wsB.sentTexts.where((s) => s.contains('realtimeInput') && s.contains('"audio"')).length;
      expect(pcmCountAfterTail, greaterThan(pcmCountBeforeTail));
      expect(wsB.sentTexts.last, contains('activityEnd'));
      // Any post-release chunk arriving now must be strictly rejected.
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 300, samples: 640),
      );
      expect(
        wsB.sentTexts.where((s) => s.contains('realtimeInput') && s.contains('"audio"')).length,
        pcmCountAfterTail,
      );
      sCtrl.disarmSpeak();
    });

    test('R4 #1: same-audioGen scrub ABA cannot clear newer pendingMicFifoScrub', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      final ag = c.read(vowifiAudioProvider.notifier).audioGen;
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      final scrubEntered = Completer<void>();
      final scrubRelease = Completer<void>();
      env.engine.onDrainMic = () async {
        if (!scrubEntered.isCompleted) scrubEntered.complete();
        await scrubRelease.future;
      };
      sCtrl.disarmSpeak();
      final oldScrubGen = pendingMicFifoScrubGenFor(ag);
      expect(oldScrubGen, isNotNull);
      await scrubEntered.future;

      // Perform arm -> disarm while old scrub is still awaiting drain.
      await sCtrl.armSpeak();
      sCtrl.disarmSpeak();
      final newScrubGen = pendingMicFifoScrubGenFor(ag);
      expect(newScrubGen, greaterThan(oldScrubGen!));
      // Verify direct compare-and-clear with oldScrubGen fails closed.
      expect(clearPendingMicFifoScrub(ag, expectedScrubGen: oldScrubGen), isFalse);
      expect(hasPendingMicFifoScrubFor(ag), isTrue);

      env.engine.onDrainMic = null;
      final stale = makeSinePcm16(sampleRate: 8000, freqHz: 280, samples: 640);
      env.engine.micFifo.add(stale);
      env.exchangedPcms.clear();
      scrubRelease.complete();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      clearPendingMicFifoScrub(ag);
    });

    test('R4 #2: serialized cutoff rejects pre-scrub drainSeq, orders tail drain, trims post-release', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      // (a) Pre-scrub drainSeq (0) MUST be rejected even after captureReady == true.
      await sCtrl.pttPress(10);
      await Future<void>.delayed(Duration.zero);
      final countAfterSetup = wsB.sentTexts.length;
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainSeq: 0,
      );
      env.clock.advanceMs(260);
      expect(wsB.sentTexts.length, countAfterSetup);

      // (b) Feed valid pre-release frame, then test serialized tail drain trimming after +200ms.
      final validFrame = makeSinePcm16(sampleRate: 8000, freqHz: 450, samples: 640);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: validFrame,
      );
      expect(wsB.sentTexts.any((s) => s.contains('activityStart')), isTrue);
      final preTailAudioFrames = wsB.sentTexts.where((s) => s.contains('"audio"')).length;

      final tailGate = Completer<void>();
      env.engine.onDrainMic = () => tailGate.future;
      env.engine.micFifo.add(makeSinePcm16(sampleRate: 8000, freqHz: 900, samples: 480));
      sCtrl.pttRelease(10);
      // Clock advances 200ms while tail drain is delayed -> post-release speech MUST be trimmed to 0 bytes!
      env.clock.advanceMs(200);
      env.engine.onDrainMic = null;
      tailGate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(wsB.sentTexts.where((s) => s.contains('"audio"')).length, preTailAudioFrames);
      expect(wsB.sentTexts.last, contains('activityEnd'));
      sCtrl.disarmSpeak();
    });

    test('R4 #3: delayed tail drain throw from old turn cannot disarm or disturb new state', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(11);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      final failGate = Completer<void>();
      env.engine.onDrainMic = () async {
        await failGate.future;
        throw StateError('delayed native error');
      };
      sCtrl.pttRelease(11);
      await Future<void>.delayed(Duration.zero);
      sCtrl.disarmSpeak();
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.off);
      env.engine.onDrainMic = null;
      failGate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.off);
      expect(sCtrl.isArmed, isFalse);
    });

    test('R4 #4: hung native drainMicPcm times out cleanly in scrub & speaker cutoff', () async {
      final never = Completer<Uint8List>();
      final scrubOk = await scrubNativeMicFifoBounded(
        drain: (_) => never.future,
        sampleRateHz: 8000,
        perCallTimeout: const Duration(milliseconds: 40),
        maxTotalDuration: const Duration(milliseconds: 100),
      );
      expect(scrubOk, isFalse);

      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await c.read(vowifiAudioProvider.notifier).setRoute(AudioRoute.speaker);
      final sf = c.read(bilingualProvider.notifier).startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      env.transports[0].emitJson({'setupComplete': {}});
      expect((await sf).ok, isTrue);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      env.transports[1].emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(12);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      final hang = Completer<void>();
      env.engine.onDrainMic = () => hang.future;
      sCtrl.pttRelease(12);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.error);
      expect(isSpeakerPttPlaybackPaused, isFalse);
      hang.complete();
      sCtrl.disarmSpeak();
    });

    test('R4 #5: late audio and duplicate turnComplete after turnComplete are ignored', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(13);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      sCtrl.pttRelease(13);
      await Future<void>.delayed(Duration.zero);

      final tr24k = makeSinePcm16(sampleRate: 24000, freqHz: 800, samples: 4800);
      wsB.emitJson({
        'serverContent': {
          'outputTranscription': {'text': 'Done'},
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}},
            ],
          },
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      final bubblesAfterFirst = c.read(bilingualSpeakProvider).myBubbles.length;
      // Late audio & duplicate turnComplete must be dropped.
      wsB.emitJson({
        'serverContent': {
          'outputTranscription': {'text': 'Late'},
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}},
            ],
          },
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).myBubbles.length, bubblesAfterFirst);
      expect(c.read(bilingualSpeakProvider).myBubbles.last.translatedText, 'Done');
      // Verify only first turn's 200ms audio (not 400ms) is ever injected and finishes idle.
      env.clock.advanceMs(100);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      env.clock.advanceMs(120);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      env.clock.advanceMs(120);
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(c.read(bilingualSpeakProvider).injectedMs, greaterThan(0));
      expect(c.read(bilingualSpeakProvider).injectedMs, lessThanOrEqualTo(200));
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.idle);
      sCtrl.disarmSpeak();
    });

    test('R6 #1: delayed PointerUp (<250ms) after pre-roll commit aborts & discards Session B without activityEnd', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(20);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      expect(wsB.sentTexts.any((s) => s.contains('activityStart')), isTrue);
      sCtrl.pttRelease(20, eventHeldMs: 249);
      await Future<void>.delayed(Duration.zero);
      expect(wsB.closed, isTrue);
      expect(wsB.sentTexts.any((s) => s.contains('activityEnd')), isFalse);
      expect(sCtrl.isArmed, isTrue);
      expect(env.transports.length, 3);
      sCtrl.disarmSpeak();
    });

    test('R6 #2: MicDrainSerializer fails fast when active op timed out, zeroes late Uint8List, and reset recovers', () async {
      final ser = MicDrainSerializer();
      final hung = Completer<Uint8List>();
      var op2Ran = false;
      await expectLater(
        ser.runSerialized(() => hung.future, timeout: const Duration(milliseconds: 40)),
        throwsA(isA<TimeoutException>()),
      );
      final sw = Stopwatch()..start();
      await expectLater(
        ser.runSerialized(() async {
          op2Ran = true;
          return Uint8List(0);
        }, timeout: const Duration(milliseconds: 200)),
        throwsA(isA<TimeoutException>()),
      );
      expect(sw.elapsedMilliseconds, lessThan(80));
      expect(op2Ran, isFalse);
      final lateBuf = Uint8List.fromList([11, 22, 33, 44]);
      hung.complete(lateBuf);
      await Future<void>.delayed(Duration.zero);
      expect(lateBuf.every((b) => b == 0), isTrue);
      expect(await ser.runSerialized(() async => 7), 7);

      // Explicit reset recovers immediately even while an abandoned op stays unsettled.
      final abandoned = Completer<int>();
      await expectLater(
        ser.runSerialized(() => abandoned.future, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<TimeoutException>()),
      );
      ser.reset();
      expect(await ser.runSerialized(() async => 9), 9);
      abandoned.complete(0);
    });

    test('R6 #3: scrubNativeMicFifoBounded stops immediately when shouldContinue turns false', () async {
      final fifo = <Uint8List>[
        Uint8List.fromList([1, 2, 3, 4]),
        Uint8List.fromList([5, 6, 7, 8]),
      ];
      var keepGoing = true;
      final ok = await scrubNativeMicFifoBounded(
        drain: (_) async {
          final out = fifo.removeAt(0);
          keepGoing = false;
          return out;
        },
        sampleRateHz: 8000,
        shouldContinue: () => keepGoing,
      );
      expect(ok, isFalse);
      expect(fifo.length, 1);
      expect(fifo.first, Uint8List.fromList([5, 6, 7, 8]));
    });

    test('R7 #1: delayed PointerUp(eventHeldMs: 300) after 400ms sent PCM aborts Session B without activityEnd', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(21);
      await Future<void>.delayed(Duration.zero);
      final t0 = env.clock.elapsedMs;
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainStartedMs: t0,
        drainEndedMs: t0 + 80,
      );
      env.clock.advanceMs(260);
      expect(wsB.sentTexts.any((s) => s.contains('activityStart')), isTrue);
      env.clock.advanceMs(140);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 480),
        drainStartedMs: t0 + 340,
        drainEndedMs: t0 + 400,
      );
      env.clock.advanceMs(100);
      sCtrl.pttRelease(21, eventHeldMs: 300);
      await Future<void>.delayed(Duration.zero);
      expect(wsB.closed, isTrue);
      expect(wsB.sentTexts.any((s) => s.contains('activityEnd')), isFalse);
      expect(sCtrl.isArmed, isTrue);
      expect(env.transports.length, 3);
      sCtrl.disarmSpeak();
    });

    test('R7 #2: MicDrainSerializer.reset fails queued ops immediately, zeroes stale result, wired in disconnect', () async {
      final ser = MicDrainSerializer();
      final hung = Completer<Uint8List>();
      var op2Ran = false;
      final f1 = ser.runSerialized(() => hung.future);
      final f2 = ser.runSerialized(() async {
        op2Ran = true;
        return Uint8List(0);
      }, timeout: const Duration(seconds: 5));
      ser.reset();
      await expectLater(f1, throwsA(isA<StateError>()));
      await expectLater(f2, throwsA(isA<StateError>()));
      expect(op2Ran, isFalse);
      final stale = Uint8List.fromList([7, 8, 9, 10]);
      hung.complete(stale);
      await Future<void>.delayed(Duration.zero);
      expect(stale.every((b) => b == 0), isTrue);
      expect(await ser.runSerialized(() async => 11), 11);

      // Verify production disconnect() calls MicDrainSerializer.reset().
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final engSer = micDrainSerializerFor(env.engine);
      final stuck = Completer<void>();
      await expectLater(
        engSer.runSerialized(() => stuck.future, timeout: const Duration(milliseconds: 30)),
        throwsA(isA<TimeoutException>()),
      );
      await env.container.read(vowifiAudioProvider.notifier).disconnect(sendRemoteClose: false);
      expect(await engSer.runSerialized(() async => 42), 42);
      stuck.complete();
    });

    test('R7 #3: scrubNativeMicFifoBounded with serializer cancelled while queued never drains FIFO', () async {
      final ser = MicDrainSerializer();
      final hold = Completer<void>();
      final first = ser.runSerialized(() => hold.future);
      final fifo = <Uint8List>[Uint8List.fromList([1, 2, 3, 4])];
      var drainCalls = 0;
      var keepGoing = true;
      final scrubFut = scrubNativeMicFifoBounded(
        drain: (_) async {
          drainCalls++;
          return fifo.removeAt(0);
        },
        sampleRateHz: 8000,
        serializer: ser,
        shouldContinue: () => keepGoing,
      );
      keepGoing = false;
      hold.complete();
      await first;
      expect(await scrubFut, isFalse);
      expect(drainCalls, 0);
      expect(fifo.length, 1);
    });

    test('R5 #1: delayed auto-release, 20s prefix trim & PointerEvent eventHeldMs cutoff', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      // (a) 200ms isolate stall past 20s cap -> 160ms FIFO frame trimmed to 0 bytes.
      await sCtrl.pttPress(14);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      final audioBeforeStall = wsB.sentTexts.where((s) => s.contains('"audio"')).length;
      env.engine.micFifo.add(makeSinePcm16(sampleRate: 8000, freqHz: 900, samples: 1280));
      env.clock.advanceMs(pttMaxHoldMs + 200);
      await Future<void>.delayed(Duration.zero);
      expect(wsB.sentTexts.where((s) => s.contains('"audio"')).length, audioBeforeStall);
      expect(wsB.sentTexts.last, contains('activityEnd'));

      // (b) PointerEvent eventHeldMs=300ms when callback fires at 500ms -> 0 post-release frames.
      sCtrl.interrupt();
      await Future<void>.delayed(Duration.zero);
      final wsB2 = env.transports.last;
      wsB2.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      await sCtrl.pttPress(15);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(500);
      final audioBeforeUp = wsB2.sentTexts.where((s) => s.contains('"audio"')).length;
      env.engine.micFifo.add(makeSinePcm16(sampleRate: 8000, freqHz: 900, samples: 1280));
      sCtrl.pttRelease(15, eventHeldMs: 300);
      await Future<void>.delayed(Duration.zero);
      expect(wsB2.sentTexts.where((s) => s.contains('"audio"')).length, audioBeforeUp);
      expect(wsB2.sentTexts.last, contains('activityEnd'));

      // (c) 80ms overrun on a 140ms capturing frame sends ONLY <=60ms pre-20s prefix.
      sCtrl.interrupt();
      await Future<void>.delayed(Duration.zero);
      final wsB3 = env.transports.last;
      wsB3.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      await sCtrl.pttPress(16);
      await Future<void>.delayed(Duration.zero);
      final t0 = env.clock.elapsedMs;
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      env.clock.jumpWithoutTimersMs(pttMaxHoldMs + 80 - 260);
      final sentBeforePrefix = wsB3.sentTexts.where((s) => s.contains('"audio"')).length;
      final big140 = makeSinePcm16(sampleRate: 8000, freqHz: 500, samples: 1120);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: big140,
        drainStartedMs: t0 + pttMaxHoldMs - 60,
        drainEndedMs: t0 + pttMaxHoldMs + 80,
      );
      await Future<void>.delayed(Duration.zero);
      final newAudioMsgs = wsB3.sentTexts.where((s) => s.contains('"audio"')).skip(sentBeforePrefix).toList();
      expect(newAudioMsgs.length, 1);
      final decoded = base64Decode(((jsonDecode(newAudioMsgs.first) as Map)['realtimeInput'] as Map)['audio']['data'] as String);
      // 60ms @ 16kHz PCM16LE = 1920B (strictly less than 140ms = 4480B).
      expect(decoded.length, lessThanOrEqualTo(2000));
      expect(decoded.length, greaterThan(0));
      expect(wsB3.closed, isFalse);
      expect(wsB3.sentTexts.where((s) => s.contains('activityEnd')).length, 1);
      sCtrl.disarmSpeak();
    });

    test('R5 #2 & #3: MicDrainSerializer isolates timed-out op, bounds queue wait, survives onStarted throw', () async {
      final ser = MicDrainSerializer();
      final hung = Completer<int>();
      var op2Ran = false;
      await expectLater(
        ser.runSerialized(() => hung.future, timeout: const Duration(milliseconds: 40)),
        throwsA(isA<TimeoutException>()),
      );
      await expectLater(
        ser.runSerialized(() async {
          op2Ran = true;
          return 2;
        }, timeout: const Duration(milliseconds: 40)),
        throwsA(isA<TimeoutException>()),
      );
      expect(op2Ran, isFalse);
      hung.complete(1);
      await Future<void>.delayed(Duration.zero);
      expect(await ser.runSerialized(() async => 3, timeout: const Duration(milliseconds: 80)), 3);

      // R5 #3: onStarted throw must NOT deadlock subsequent ops.
      await expectLater(
        ser.runSerialized(() async => 4, onStarted: (_) => throw StateError('disposed')),
        throwsA(isA<StateError>()),
      );
      expect(await ser.runSerialized(() async => 5), 5);
    });

    test('R5 #4: inputTranscription is preserved during _tailCutoffPending', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      await sCtrl.pttPress(17);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      final gate = Completer<void>();
      env.engine.onDrainMic = () => gate.future;
      sCtrl.pttRelease(17);
      wsB.emitJson({'serverContent': {'inputTranscription': {'text': '句尾转写'}}});
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).myBubbles.any((b) => b.originalText.contains('句尾转写')), isTrue);
      env.engine.onDrainMic = null;
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      sCtrl.disarmSpeak();
    });

    test('R8 #1: sameTimeline zero-bias PointerClockCalibrator & dual-delayed PointerDown+Up abort', () async {
      final cal = PointerClockCalibrator();
      // Same-timeline mode: zero positive bias even when EVERY sample is delayed by 80ms.
      cal.observe(1000, 1080, sameTimeline: true);
      expect(cal.alignOrNull(1300, 1380, sameTimeline: true), 1300);
      // Single 31s outlier MUST be rejected without permanently degrading subsequent events (R9 P0-1).
      expect(cal.alignOrNull(1000, 32000, sameTimeline: true), isNull);
      expect(cal.alignOrNull(33300, 33380, sameTimeline: true), 33300);
      // Synthetic zero timestamp on real uptime (>30s) and future timestamps rejected cleanly.
      expect(cal.alignOrNull(0, 45000, sameTimeline: true), isNull);
      expect(cal.alignOrNull(5000, 1000, sameTimeline: true), isNull);
      // Cross-domain mode keeps min-offset convergence, single-stall immunity & dual-sample sleep re-anchor.
      cal.observe(5000, 1000, sameTimeline: false);
      expect(cal.minOffsetMs, -4000);
      cal.observe(5050, 1090, sameTimeline: false);
      expect(cal.minOffsetMs, -4000);
      cal.observe(5100, 20100, sameTimeline: false); // single 15s stall ignored
      expect(cal.minOffsetMs, -4000);
      cal.observe(6100, 21100, sameTimeline: false); // second skew >=1s later re-anchors
      expect(cal.minOffsetMs, 15000);

      // Controller test: ZERO zero-delay samples! Every event delayed +80ms, plus a 31s outlier.
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      final tBase = env.clock.elapsedMs;
      env.clock.advanceMs(80); // earlier arm-tap delayed 80ms BEFORE observing (R9 P2-1)
      sCtrl.observePointerTimeStamp(tBase);
      sCtrl.observePointerTimeStamp(env.clock.elapsedMs - 31000); // 31s outlier ignored
      final pressHw = env.clock.elapsedMs;
      env.clock.advanceMs(80); // PointerDown delayed 80ms
      await sCtrl.pttPress(30, eventTimeStampMs: pressHw);
      await Future<void>.delayed(Duration.zero);

      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainStartedMs: pressHw + 80,
        drainEndedMs: pressHw + 160,
      );
      env.clock.advanceMs(220); // commits pre-roll
      expect(wsB.sentTexts.any((s) => s.contains('activityStart')), isTrue);
      // Capture PCM up to pressHw+360 (60ms past real release at pressHw+300).
      env.clock.advanceMs(60);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainStartedMs: pressHw + 280,
        drainEndedMs: pressHw + 360,
      );
      env.clock.advanceMs(20); // clock now pressHw+380 (release delayed 80ms)
      sCtrl.pttRelease(30, eventHeldMs: 300, eventTimeStampMs: pressHw + 300);
      await Future<void>.delayed(Duration.zero);
      expect(wsB.closed, isTrue);
      expect(wsB.sentTexts.any((s) => s.contains('activityEnd')), isFalse);
      expect(sCtrl.isArmed, isTrue);
      expect(env.transports.length, 3);
      sCtrl.disarmSpeak();
    });

    test('R8 #2: 20s auto-release gates carrier uplink until confirm, aborts early/timeout, sends valid', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB1 = env.transports[1];
      wsB1.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      // (a) Early 19.9s release arriving while _tailCutoffPending == true -> discard, zero activityEnd.
      final gate = Completer<void>();
      final t1 = env.clock.elapsedMs;
      sCtrl.observePointerTimeStamp(t1);
      await sCtrl.pttPress(41, eventTimeStampMs: t1);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.engine.onDrainMic = () => gate.future;
      env.clock.advanceMs(pttMaxHoldMs);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.translating);
      sCtrl.pttRelease(41, eventHeldMs: pttMaxHoldMs - 100, eventTimeStampMs: t1 + pttMaxHoldMs - 100);
      env.engine.onDrainMic = null;
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(wsB1.closed, isTrue);
      expect(wsB1.sentTexts.any((s) => s.contains('activityEnd')), isFalse);

      // (b) Carrier uplink MUST stay empty during injecting until PointerUp confirms!
      final wsB2 = env.transports.last;
      wsB2.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      final t2 = env.clock.elapsedMs;
      await sCtrl.pttPress(42, eventTimeStampMs: t2);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(300);
      env.clock.jumpWithoutTimersMs(pttMaxHoldMs - 300);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainStartedMs: t2 + pttMaxHoldMs - 80,
        drainEndedMs: t2 + pttMaxHoldMs,
      );
      await Future<void>.delayed(Duration.zero);
      final tr24k = makeSinePcm16(sampleRate: 24000, freqHz: 800, samples: 4800);
      wsB2.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}},
            ],
          },
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualSpeakProvider).phase, BilingualSpeakPhase.injecting);
      env.exchangedPcms.clear();
      await Future<void>.delayed(const Duration(milliseconds: 220));
      // Gate MUST block first 80ms packet on real exchange timer while awaiting confirm.
      expect(env.exchangedPcms, isNotEmpty);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      sCtrl.pttRelease(42, eventHeldMs: pttMaxHoldMs - 100, eventTimeStampMs: t2 + pttMaxHoldMs - 100);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(wsB2.closed, isTrue);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);

      // (c) Control: clock advances +500ms before valid 20.5s PointerUp -> injects to carrier uplink!
      final wsB3 = env.transports.last;
      wsB3.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      final t3 = env.clock.elapsedMs;
      await sCtrl.pttPress(43, eventTimeStampMs: t3);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(300);
      env.clock.jumpWithoutTimersMs(pttMaxHoldMs - 300);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainStartedMs: t3 + pttMaxHoldMs - 80,
        drainEndedMs: t3 + pttMaxHoldMs,
      );
      await Future<void>.delayed(Duration.zero);
      wsB3.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}},
            ],
          },
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      env.exchangedPcms.clear();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.exchangedPcms, isNotEmpty);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      // Advance clock 500ms first so release timestamp matches monotonic uptime (R8 P2-1).
      env.clock.advanceMs(500);
      sCtrl.pttRelease(43, eventHeldMs: pttMaxHoldMs + 500, eventTimeStampMs: t3 + pttMaxHoldMs + 500);
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(wsB3.closed, isFalse);
      expect(env.exchangedPcms.any((p) => p.isNotEmpty), isTrue);

      // (d) Confirm timeout: missing PointerUp after 20s auto-release aborts fail-closed.
      sCtrl.interrupt();
      await Future<void>.delayed(Duration.zero);
      final wsB4 = env.transports.last;
      wsB4.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      await sCtrl.pttPress(44, eventTimeStampMs: env.clock.elapsedMs);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(pttMaxHoldMs);
      await Future<void>.delayed(Duration.zero);
      env.exchangedPcms.clear();
      env.clock.advanceMs(speakAutoReleaseConfirmTimeoutMs);
      await Future<void>.delayed(Duration.zero);
      expect(wsB4.closed, isTrue);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      sCtrl.disarmSpeak();
    });

    test('R9 #1: late PointerCancel bound to pointerId aborts even when overran==false', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      final t0 = env.clock.elapsedMs;
      await sCtrl.pttPress(50, eventTimeStampMs: t0);
      await Future<void>.delayed(Duration.zero);
      // Last sent PCM ended at t0+300 (well before 20s auto-release so overran==false).
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainStartedMs: t0 + 220,
        drainEndedMs: t0 + 300,
      );
      env.clock.advanceMs(pttMaxHoldMs);
      await Future<void>.delayed(Duration.zero);
      // Stale/foreign pointerId cancel must NOT disturb this turn.
      sCtrl.pttCancel(pointerId: 999);
      expect(wsB.closed, isFalse);
      env.exchangedPcms.clear();
      // Matching pointerId cancel MUST abort unconditionally.
      sCtrl.pttCancel(pointerId: 50);
      await Future<void>.delayed(Duration.zero);
      expect(wsB.closed, isTrue);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      sCtrl.disarmSpeak();
    });

    test('R9 #2: cross-domain pre-roll preserves calibrated bounds.pressStartMs on release', () async {
      final env = await _setupCall(clockOverride: FakeMonotonicClock(sharesPointerTimeline: false));
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final wsB = env.transports[1];
      wsB.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);

      // Uncalibrated PointerDown pressed at hw t0 (eventTs=10000), delivered 100ms late at clock t0+100.
      final t0 = env.clock.elapsedMs;
      env.clock.advanceMs(100);
      await sCtrl.pttPress(60, eventTimeStampMs: 10000);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
        drainStartedMs: t0 + 100,
        drainEndedMs: t0 + 180,
      );
      // Undelayed PointerUp arrives at clock t0+255 (eventTs=10255) -> re-anchors pressStartMs to t0.
      env.clock.advanceMs(155);
      sCtrl.pttRelease(60, eventHeldMs: 255, eventTimeStampMs: 10255);
      await Future<void>.delayed(Duration.zero);
      expect(wsB.closed, isFalse);
      expect(wsB.sentTexts.any((s) => s.contains('activityStart')), isTrue);
      expect(wsB.sentTexts.where((s) => s.contains('activityEnd')).length, 1);
      sCtrl.disarmSpeak();
    });

    test('R10 #1: invalid release ts, overdue deadline, and empty turnComplete all fail closed', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);
      final tr24k = makeSinePcm16(sampleRate: 24000, freqHz: 800, samples: 4800);

      // (a) R9 P0-2: timeStamp == 0 on uptime > 30s with eventHeldMs == null MUST fail closed.
      final wsB1 = env.transports[1];
      wsB1.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      env.clock.jumpWithoutTimersMs(40000);
      final t1 = env.clock.elapsedMs;
      await sCtrl.pttPress(70, eventTimeStampMs: t1);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(pttMaxHoldMs);
      await Future<void>.delayed(Duration.zero);
      wsB1.emitJson({
        'serverContent': {
          'modelTurn': {'parts': [{'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}}]},
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      env.exchangedPcms.clear();
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(env.exchangedPcms, isNotEmpty);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      sCtrl.pttRelease(70, eventHeldMs: null, eventTimeStampMs: 0);
      await Future<void>.delayed(Duration.zero);
      expect(wsB1.closed, isTrue);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);

      // (b) R9 P1-1: absolute confirm deadline bypass via overdue Timer MUST fail closed.
      final wsB2 = env.transports.last;
      wsB2.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      final t2 = env.clock.elapsedMs;
      await sCtrl.pttPress(71, eventTimeStampMs: t2);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(pttMaxHoldMs);
      await Future<void>.delayed(Duration.zero);
      wsB2.emitJson({
        'serverContent': {
          'modelTurn': {'parts': [{'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(tr24k)}}]},
          'turnComplete': true,
        },
      });
      await Future<void>.delayed(Duration.zero);
      env.exchangedPcms.clear();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(env.exchangedPcms, isNotEmpty);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);
      env.clock.jumpWithoutTimersMs(speakAutoReleaseConfirmTimeoutMs + 1);
      sCtrl.pttRelease(71, eventHeldMs: pttMaxHoldMs + 5001, eventTimeStampMs: t2 + pttMaxHoldMs + 5001);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(wsB2.closed, isTrue);
      expect(env.exchangedPcms.every((p) => p.isEmpty), isTrue);

      // (c) R9 P1-2: empty-queue turnComplete while awaiting confirm discards Session B immediately.
      final wsB3 = env.transports.last;
      wsB3.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      final transportsBefore = env.transports.length;
      await sCtrl.pttPress(72, eventTimeStampMs: env.clock.elapsedMs);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(pttMaxHoldMs);
      await Future<void>.delayed(Duration.zero);
      wsB3.emitJson({'serverContent': {'turnComplete': true}});
      await Future<void>.delayed(Duration.zero);
      expect(wsB3.closed, isTrue);
      expect(env.transports.length, transportsBefore + 1);
      sCtrl.disarmSpeak();
    });

    test('R11 #1: normal release enforces overdue deadline and missingTiming after timestamped press', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      await sCtrl.armSpeak();
      await Future<void>.delayed(Duration.zero);

      // (a) R10 P1-1: PointerUp arriving at pressStart+25001ms BEFORE overdue _maxHoldTimer fails closed.
      final wsB1 = env.transports[1];
      wsB1.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      final t1 = env.clock.elapsedMs;
      await sCtrl.pttPress(80, eventTimeStampMs: t1);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      expect(wsB1.sentTexts.any((s) => s.contains('activityStart')), isTrue);
      env.clock.jumpWithoutTimersMs(pttMaxHoldMs + speakAutoReleaseConfirmTimeoutMs + 1 - 260);
      sCtrl.pttRelease(
        80,
        eventHeldMs: pttMaxHoldMs + speakAutoReleaseConfirmTimeoutMs + 1,
        eventTimeStampMs: env.clock.elapsedMs,
      );
      await Future<void>.delayed(Duration.zero);
      expect(wsB1.closed, isTrue);
      expect(wsB1.sentTexts.any((s) => s.contains('activityEnd')), isFalse);

      // (b) R10 P1-2: timestamped pttPress followed by untimestamped pttRelease(id) fails closed.
      final wsB2 = env.transports.last;
      wsB2.emitJson({'setupComplete': {}});
      await Future<void>.delayed(Duration.zero);
      final t2 = env.clock.elapsedMs;
      await sCtrl.pttPress(81, eventTimeStampMs: t2);
      await Future<void>.delayed(Duration.zero);
      sCtrl.ingestMicPcm(
        callId: 'a' * 32,
        streamId: c.read(vowifiAudioProvider).streamId,
        audioGen: c.read(vowifiAudioProvider.notifier).audioGen,
        turnGen: sCtrl.speakTurnGen,
        policyEpoch: sCtrl.uplinkPolicyEpoch,
        routeEpoch: c.read(vowifiAudioProvider.notifier).routeEpoch,
        sampleRate: 8000,
        rawMicPcm: makeSinePcm16(sampleRate: 8000, freqHz: 400, samples: 640),
      );
      env.clock.advanceMs(260);
      expect(wsB2.sentTexts.any((s) => s.contains('activityStart')), isTrue);
      sCtrl.pttRelease(81);
      await Future<void>.delayed(Duration.zero);
      expect(wsB2.closed, isTrue);
      expect(wsB2.sentTexts.any((s) => s.contains('activityEnd')), isFalse);
      sCtrl.disarmSpeak();
    });

    test('non-capturing armed ignores non-fatal drain error but disconnects on AUDIO_IO_FAILED', () async {
      final env = await _setupCall();
      addTearDown(env.container.dispose);
      final c = env.container;
      await _startSessionA(c, env.transports);
      final sCtrl = c.read(bilingualSpeakProvider.notifier);
      final armRes = await sCtrl.armSpeak();
      expect(armRes.ok, isTrue);
      expect(sCtrl.phase, isNot(BilingualSpeakPhase.capturing));
      env.engine.emitRoute(AudioRoute.unknown, paused: true);

      var fatalDrain = false;
      var nonFatalThrown = false;
      env.engine.onDrainMic = () async {
        if (fatalDrain) {
          throw PlatformException(
            code: 'AUDIO_IO_FAILED',
            message: '系统来电或其他应用占用了音频，手机语音已中断',
          );
        }
        nonFatalThrown = true;
        throw StateError('transient non-fatal drain error');
      };

      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(nonFatalThrown, isTrue);
      expect(c.read(vowifiAudioProvider).isActive, isTrue);

      fatalDrain = true;
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(c.read(vowifiAudioProvider).isActive, isFalse);
      expect(c.read(vowifiAudioProvider).error, contains('AUDIO_IO_FAILED'));
      expect(env.engine.closeCalls, greaterThanOrEqualTo(1));
    });
  });

  group('Phase 5B Widgets & Anti-Sticky Pointer', () {
    testWidgets('BilingualPttBar binds single pointerId and cancels on dispose', (tester) async {
      var presses = 0;
      var releases = 0;
      var cancels = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BilingualPttBar(
              speakState: const BilingualSpeakState(phase: BilingualSpeakPhase.idle),
              nativeShortLabel: '中',
              targetShortLabel: 'EN',
              muted: false,
              route: AudioRoute.earpiece,
              onPress: (_, {eventTimeStampMs}) => presses++,
              onRelease: (_, {eventHeldMs, eventTimeStampMs}) => releases++,
              onCancel: () => cancels++,
              onInterrupt: () {},
              onRetryConnect: () {},
              onDisarm: () {},
            ),
          ),
        ),
      );
      final btn = tester.getCenter(find.byKey(const ValueKey('u30_bilingual_ptt_btn')));
      final g1 = await tester.startGesture(btn, pointer: 11);
      final g2 = await tester.startGesture(btn, pointer: 22);
      await tester.pump();
      expect(presses, 1);
      await g2.up();
      expect(releases, 0);
      await g1.cancel();
      expect(cancels, 1);

      final g3 = await tester.startGesture(btn, pointer: 33);
      await tester.pump();
      expect(presses, 2);
      // Disposing widget while holding MUST cancel.
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      expect(cancels, 2);
      await g3.up();
    });

    testWidgets('R8 #3: BilingualPttBar keeps Listener mounted after auto-release and routes up/cancel', (tester) async {
      int? releasedId;
      int? releasedHeld;
      int? releasedTs;
      int? cancelledId;
      var releaseCalls = 0;
      Widget buildBar(BilingualSpeakPhase phase) => MaterialApp(
            home: Scaffold(
              body: BilingualPttBar(
                speakState: BilingualSpeakState(phase: phase),
                nativeShortLabel: '中',
                targetShortLabel: 'EN',
                muted: false,
                route: AudioRoute.earpiece,
                onPress: (_, {eventTimeStampMs}) {},
                onRelease: (id, {eventHeldMs, eventTimeStampMs}) {
                  releaseCalls++;
                  releasedId = id;
                  releasedHeld = eventHeldMs;
                  releasedTs = eventTimeStampMs;
                },
                onCancel: () {},
                onCancelPointer: (id) => cancelledId = id,
                onInterrupt: () {},
                onRetryConnect: () {},
                onDisarm: () {},
              ),
            ),
          );

      await tester.pumpWidget(buildBar(BilingualSpeakPhase.idle));
      final btn = tester.getCenter(find.byKey(const ValueKey('u30_bilingual_ptt_btn')));
      final ptr = TestPointer(77);
      await tester.sendEventToBinding(ptr.down(btn, timeStamp: const Duration(milliseconds: 1000)));
      await tester.pumpWidget(buildBar(BilingualSpeakPhase.capturing));
      await tester.pumpWidget(buildBar(BilingualSpeakPhase.translating));
      expect(find.byKey(const ValueKey('u30_bilingual_ptt_btn')), findsOneWidget);
      await tester.sendEventToBinding(ptr.up(timeStamp: const Duration(milliseconds: 20900)));
      await tester.pump();
      expect(releasedId, 77);
      expect(releasedHeld, 19900);
      expect(releasedTs, 20900);

      // Late PointerCancel after auto-release must route to onCancelPointer, NOT onRelease (R8 P1-1).
      releaseCalls = 0;
      await tester.pumpWidget(buildBar(BilingualSpeakPhase.idle));
      final ptr2 = TestPointer(88);
      await tester.sendEventToBinding(ptr2.down(btn, timeStamp: const Duration(milliseconds: 1000)));
      await tester.pumpWidget(buildBar(BilingualSpeakPhase.capturing));
      await tester.pumpWidget(buildBar(BilingualSpeakPhase.translating));
      await tester.sendEventToBinding(ptr2.cancel());
      await tester.pump();
      expect(cancelledId, 88);
      expect(releaseCalls, 0);
    });

    for (final width in [320.0, 360.0]) {
      testWidgets('BilingualCallView with 3 chips + speaker PTT fits at ${width.toInt()}dp (1.3x)', (tester) async {
        tester.view.physicalSize = Size(width, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() => tester.view.resetPhysicalSize());
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: BilingualCallView(
                    peerLabel: '+44 7700 900099',
                    bilingualState: const BilingualState(
                      receiveMode: BilingualReceiveMode.whisper,
                      phase: BilingualConnectionPhase.ready,
                      panelExpanded: true,
                      boundCallId: 'c1',
                      latencyMs: 320,
                      statusText: 'Gemini Live 已连接 · 320ms',
                      bubbles: [
                        BilingualBubble(
                          id: 'p1',
                          turnId: 0,
                          isPeer: true,
                          langPair: 'EN → 中',
                          originalText: 'Could you confirm?',
                          translatedText: '请确认一下？',
                          timestampMs: 100,
                        ),
                      ],
                    ),
                    speakState: const BilingualSpeakState(
                      phase: BilingualSpeakPhase.idle,
                      myBubbles: [
                        BilingualBubble(
                          id: 'm1',
                          turnId: 0,
                          isPeer: false,
                          langPair: '中 → EN',
                          originalText: '好的，没问题。',
                          translatedText: 'Sure, no problem.',
                          timestampMs: 200,
                        ),
                      ],
                    ),
                    muted: false,
                    recordingHere: false,
                    recordBusy: false,
                    recordElapsedSec: 0,
                    route: AudioRoute.speaker,
                    routeError: null,
                    onSelectMode: (_) {},
                    onToggleSpeakArmed: () {},
                    onOpenSettings: () {},
                    onCollapse: () {},
                    onStop: () {},
                    onToggleMute: () {},
                    onToggleRecord: () {},
                    onHangup: () {},
                    onOpenDtmf: () {},
                    onToggleSpeaker: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('u30_bilingual_mode_speak')), findsOneWidget);
        expect(find.byKey(const ValueKey('u30_bilingual_ptt_btn')), findsOneWidget);
        expect(find.textContaining('免提提醒'), findsOneWidget);
        expect(find.text('Sure, no problem.'), findsOneWidget);
      });
    }

    testWidgets('R4 #6: SpeakLockedBannerSlot binds to callId and hides reactively on restore', (tester) async {
      final env = (await tester.runAsync(() async {
        final e = await _setupCall();
        await _startSessionA(e.container, e.transports);
        await e.container.read(bilingualSpeakProvider.notifier).armSpeak();
        return e;
      }))!;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: env.container,
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  SpeakLockedBannerSlot(callId: 'a' * 32),
                  const SpeakLockedBannerSlot(callId: 'other-call'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('恢复原声'), findsOneWidget);
      await tester.tap(find.text('恢复原声'));
      await tester.pump();
      expect(find.text('恢复原声'), findsNothing);
      expect(env.container.read(bilingualSpeakProvider).isArmed, isFalse);
      await tester.runAsync(() async {
        await env.container.read(vowifiAudioProvider.notifier).disconnect(sendRemoteClose: false);
        env.container.dispose();
      });
    });
  });
}
