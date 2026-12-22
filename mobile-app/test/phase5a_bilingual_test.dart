import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/platform/platform_adapters.dart';
import 'package:u30air_app/core/state/connection_controller.dart';
import 'package:u30air_app/features/comm/bilingual/bilingual_call_view.dart';
import 'package:u30air_app/features/comm/bilingual/bilingual_config_store.dart';
import 'package:u30air_app/features/comm/bilingual/bilingual_controller.dart';
import 'package:u30air_app/features/comm/bilingual/bilingual_models.dart';
import 'package:u30air_app/features/comm/bilingual/gemini_live_client.dart';
import 'package:u30air_app/features/comm/bilingual/gemini_live_protocol.dart';
import 'package:u30air_app/features/comm/bilingual/pcm_resampler.dart';
import 'package:u30air_app/features/comm/comm_call_card_parts.dart';
import 'package:u30air_app/features/comm/local_call_recorder.dart';
import 'package:u30air_app/features/comm/vowifi_audio_session.dart';

import 'parts/phase5a_fakes.dart';

class _RealHttpOverrides extends HttpOverrides {}

class _GatedVault extends InMemorySecureVault {
  Completer<void>? writeGate;
  Completer<void>? readGate;
  @override
  Future<void> writeSecret(String key, String value) async {
    if (writeGate != null) await writeGate!.future;
    return super.writeSecret(key, value);
  }

  @override
  Future<String?> readSecret(String key) async {
    final g = readGate;
    final val = await super.readSecret(key);
    if (g != null && key.contains('google')) {
      readGate = null;
      await g.future;
    }
    return val;
  }
}

class _DelayedFailAudioEngine extends FakeVoiceAudioEngine {
  Completer<void>? nextPlayGate;
  @override
  Future<void> playDownlinkPcm(Uint8List pcm16Le) async {
    final gate = nextPlayGate;
    if (gate != null) {
      nextPlayGate = null;
      return gate.future;
    }
    return super.playDownlinkPcm(pcm16Le);
  }
}

void main() {
  group('Protocol', () {
    test('setup and realtimeInput.audio avoid legacy mediaChunks', () {
      final setup = jsonDecode(
        buildGeminiSetupMessage(
          modelSlug: defaultGeminiLiveModel,
          peerLanguage: 'English',
          nativeLanguage: 'zh-Hans',
        ),
      ) as Map<String, dynamic>;
      final inner = setup['setup'] as Map<String, dynamic>;
      expect(inner['model'], 'models/$defaultGeminiLiveModel');
      expect((inner['generationConfig'] as Map)['responseModalities'], ['AUDIO']);
      expect(inner.containsKey('inputAudioTranscription'), isTrue);
      expect(inner.containsKey('outputAudioTranscription'), isTrue);

      final rt = jsonDecode(
        buildGeminiRealtimeAudioMessage(Uint8List.fromList([1, 0, 2, 0])),
      ) as Map<String, dynamic>;
      final ri = rt['realtimeInput'] as Map<String, dynamic>;
      expect(ri.containsKey('mediaChunks'), isFalse);
      expect((ri['audio'] as Map)['mimeType'], 'audio/pcm;rate=16000');
    });

    test('parses setupComplete, out-of-order transcripts, corrupt base64, interrupted, goAway', () {
      expect(
        parseGeminiServerFrame('{"setupComplete":{}}').single,
        isA<GeminiSetupCompleteEvent>(),
      );
      expect(
        parseGeminiServerFrame('{"setupComplete":true}').single,
        isA<GeminiUnknownEvent>(),
      );
      // 16kHz server audio is rejected in Phase 5A to prevent 16k->8k resampler ArgumentError.
      expect(
        parseGeminiServerFrame(
          jsonEncode({
            'serverContent': {
              'modelTurn': {
                'parts': [
                  {
                    'inlineData': {
                      'mimeType': 'audio/pcm;rate=16000',
                      'data': base64Encode([1, 0, 2, 0]),
                    },
                  },
                ],
              },
            },
          }),
        ).single,
        isA<GeminiUnknownEvent>(),
      );
      final events = parseGeminiServerFrame(
        jsonEncode({
          'serverContent': {
            'interrupted': true,
            'outputTranscription': {'text': '你好'},
            'inputTranscription': {'text': 'Hello'},
            'modelTurn': {
              'parts': [
                {
                  'inlineData': {
                    'mimeType': 'audio/pcm;rate=24000',
                    'data': '!!!bad_base64!!!',
                  },
                },
                {
                  'inlineData': {
                    'mimeType': 'audio/mpeg',
                    'data': base64Encode([1, 2, 3, 4]),
                  },
                },
                {
                  'inlineData': {
                    'mimeType': 'audio/pcm;rate=24000',
                    'data': base64Encode([1, 0, 2, 0]),
                  },
                },
              ],
            },
            'turnComplete': true,
          },
          'goAway': {'timeLeft': '5s'},
        }),
      );
      expect(events.whereType<GeminiGoAwayEvent>().single.timeLeft, '5s');
      expect(events.whereType<GeminiInterruptedEvent>(), hasLength(1));
      expect(events.whereType<GeminiInputTranscriptEvent>().single.text, 'Hello');
      expect(events.whereType<GeminiOutputTranscriptEvent>().single.text, '你好');
      expect(events.whereType<GeminiAudioChunkEvent>().single.pcm16Le.length, 4);
      expect(events.whereType<GeminiTurnCompleteEvent>(), hasLength(1));
      expect(parseGeminiServerFrame('not-json').single, isA<GeminiUnknownEvent>());
    });

    test('does not transmit audio before setupComplete', () async {
      final clock = FakeMonotonicClock();
      final transport = FakeLiveTransport();
      final client = GeminiLiveClient(
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async =>
            transport,
        clock: clock,
      );
      final fut = client.connectAndSetup(
        config: const BilingualConfig(hasGoogleKey: true),
        apiKey: 'secret-key',
        onEvent: (_) {},
        onFatalError: (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(client.isReady, isFalse);
      client.sendPcm16k(Uint8List.fromList([1, 0, 2, 0]));
      expect(transport.sentTexts.length, 1); // setup only
      transport.emitJson({'setupComplete': {}});
      final latency = await fut;
      expect(latency, 0);
      expect(client.isReady, isTrue);
      client.sendPcm16k(Uint8List.fromList([1, 0, 2, 0]));
      expect(transport.sentTexts.length, 2);
      await client.close();
    });
  });

  group('Credential & Redirect Security', () {
    test('blocks invalid URLs, IP literals, private DNS, and bad model slugs', () {
      for (final bad in [
        'ws://generativelanguage.googleapis.com',
        'http://generativelanguage.googleapis.com',
        'https://user:pass@generativelanguage.googleapis.com',
        'wss://generativelanguage.googleapis.com?key=abc',
        'wss://generativelanguage.googleapis.com#frag',
        'wss://generativelanguage.googleapis.com/custom',
        'wss://localhost',
        'wss://router.local',
        'wss://192.168.1.1',
        'wss://127.0.0.1',
        'wss://[::1]',
      ]) {
        expect(validateAndNormalizeBaseUrl(bad).ok, isFalse, reason: bad);
      }
      final okHttps = validateAndNormalizeBaseUrl('https://generativelanguage.googleapis.com/');
      expect(okHttps.ok, isTrue);
      expect(okHttps.normalized, defaultGeminiBaseUrl);
      expect(okHttps.isOfficial, isTrue);

      for (final ip in ['127.0.0.1', '10.0.0.1', '172.16.5.1', '192.168.1.10', '100.64.0.1', '169.254.1.1', 'fc00::1', '::ffff:192.168.1.1']) {
        expect(isDisallowedIpAddress(InternetAddress(ip)), isTrue, reason: ip);
      }
      expect(isDisallowedIpAddress(InternetAddress('8.8.8.8')), isFalse);
      expect(validateModelSlug('gemini-2.5-flash-native-audio-preview'), isTrue);
      expect(validateModelSlug('models/../../bad'), isFalse);
      expect(presetGeminiLiveModels, isNot(contains('gemini-2.0-flash-live-001')));
    });

    test('isolates Google and custom relay API keys and never leaks key in state', () async {
      final vault = InMemorySecureVault();
      final store = BilingualConfigStore(vault);
      final savedGoogle = await store.save(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'AIza-google-secret',
      );
      expect(savedGoogle.ok, isTrue);
      expect(savedGoogle.config!.hasActiveKey, isTrue);
      expect(savedGoogle.config.toString(), isNot(contains('AIza-google-secret')));

      // Switching to custom relay MUST NOT reuse Google key.
      final switchedRelay = await store.save(
        baseUrl: 'wss://relay-one.example.com',
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.30,
      );
      expect(switchedRelay.ok, isTrue);
      expect(switchedRelay.config!.hasActiveKey, isFalse);
      expect(await store.resolveApiKeyForTarget(switchedRelay.config!), isNull);

      // Authorize relay-one with its own key; relay-two still gets null.
      final authedRelay = await store.save(
        baseUrl: 'wss://relay-one.example.com',
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.30,
        newApiKey: 'relay-one-key',
      );
      expect(await store.resolveApiKeyForTarget(authedRelay.config!), 'relay-one-key');
      final relayTwo = authedRelay.config!.copyWith(baseUrl: 'wss://relay-two.example.com');
      expect(await store.resolveApiKeyForTarget(relayTwo), isNull);

      // Router token deletions do not affect global bilingual key.
      await vault.writeToken('dev-1', 'router-tok');
      await vault.deleteToken('dev-1');
      expect(await vault.readSecret('global/bilingual/v1/google/apiKey'), 'AIza-google-secret');
    });

    test('blocks 301/302/307/308 redirects without forwarding x-goog-api-key', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        for (final code in [301, 302, 307, 308]) {
          var targetHit = false;
          final targetSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          targetSrv.listen((req) {
            targetHit = true;
            req.response.statusCode = 200;
            req.response.close();
          });
          final redirSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          String? capturedHeader;
          String? capturedQuery;
          redirSrv.listen((req) {
            capturedHeader = req.headers.value('x-goog-api-key');
            capturedQuery = req.uri.query;
            req.response.statusCode = code;
            req.response.headers.set('location', 'http://127.0.0.1:${targetSrv.port}/steal');
            req.response.close();
          });

          const connector = DartIoLiveTransportConnector(
            allowInsecureLoopbackForTest: true,
          );
          try {
            await expectLater(
              connector.connect(
                wssUri: Uri.parse('ws://127.0.0.1:${redirSrv.port}/ws'),
                apiKey: 'super-secret-key',
                isOfficialEndpoint: false,
              ),
              throwsA(
                isA<BilingualClientException>().having(
                  (e) => e.kind,
                  'kind',
                  BilingualErrorKind.redirectBlocked,
                ),
              ),
            );
            expect(capturedHeader, 'super-secret-key');
            expect(capturedQuery, isEmpty);
            expect(targetHit, isFalse, reason: 'HTTP $code must never follow redirect');
          } finally {
            await redirSrv.close(force: true);
            await targetSrv.close(force: true);
          }
        }
      }, _RealHttpOverrides());
    });

    test('performs verified RFC6455 upgrade with x-goog-api-key header', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        String? seenApiKey;
        String? seenQuery;
        srv.listen((req) async {
          seenApiKey = req.headers.value('x-goog-api-key');
          seenQuery = req.uri.query;
          final wsKey = req.headers.value('sec-websocket-key')!;
          req.response.statusCode = HttpStatus.switchingProtocols;
          req.response.headers.set('Upgrade', 'websocket');
          req.response.headers.set('Connection', 'Upgrade');
          req.response.headers.set('Sec-WebSocket-Accept', computeExpectedWsAccept(wsKey));
          final sock = await req.response.detachSocket();
          final ws = WebSocket.fromUpgradedSocket(sock, serverSide: true);
          ws.add('{"setupComplete":{}}');
          await ws.done;
        });
        try {
          const connector = DartIoLiveTransportConnector(
            allowInsecureLoopbackForTest: true,
          );
          final t = await connector.connect(
            wssUri: Uri.parse('ws://127.0.0.1:${srv.port}/ws'),
            apiKey: 'header-only-secret',
            isOfficialEndpoint: false,
          );
          final first = await t.messages.first;
          expect(first, '{"setupComplete":{}}');
          expect(seenApiKey, 'header-only-secret');
          expect(seenQuery, isEmpty);
          await t.close();
        } finally {
          await srv.close(force: true);
        }
      }, _RealHttpOverrides());
    });
  });

  group('DSP & Buffers', () {
    test('sample counts and chunk-boundary invariance across 8/16/24kHz', () {
      final src24k = makeSinePcm16(sampleRate: 24000, freqHz: 600, samples: 720);
      final src8k = makeSinePcm16(sampleRate: 8000, freqHz: 500, samples: 240);

      for (final pair in [
        (8000, 16000, src8k, 480),
        (16000, 16000, src8k, 240),
        (24000, 8000, src24k, 240),
        (24000, 16000, src24k, 480),
      ]) {
        final whole = PcmResampler(inputRate: pair.$1, outputRate: pair.$2).process(pair.$3);
        expect(whole.length ~/ 2, pair.$4);

        final chunked = PcmResampler(inputRate: pair.$1, outputRate: pair.$2);
        final rng = Random(42);
        final bb = BytesBuilder(copy: false);
        var pos = 0;
        while (pos < pair.$3.length) {
          final step = (rng.nextInt(25) + 1) * 2;
          final end = min(pair.$3.length, pos + step);
          bb.add(chunked.process(Uint8List.sublistView(pair.$3, pos, end)));
          pos = end;
        }
        expect(bb.toBytes(), whole, reason: '${pair.$1}->${pair.$2} chunk invariance');
      }
    });

    test('FIR low-pass strongly attenuates 10kHz alias during 24k->8k decimation', () {
      final pass = makeSinePcm16(sampleRate: 24000, freqHz: 1000, samples: 2400);
      final stop = makeSinePcm16(sampleRate: 24000, freqHz: 10000, samples: 2400);
      final passOut = PcmResampler(inputRate: 24000, outputRate: 8000).process(pass);
      final stopOut = PcmResampler(inputRate: 24000, outputRate: 8000).process(stop);
      final passRms = pcmRms(Uint8List.sublistView(passOut, 200));
      final stopRms = pcmRms(Uint8List.sublistView(stopOut, 200));
      expect(stopRms, lessThan(passRms * 0.12));
    });

    test('DuckingPcmMixer does not mutate raw input, clamps, and ring drops/zeroes', () {
      final raw = Uint8List.fromList([0xff, 0x7f, 0xff, 0x7f, 0x00, 0x80, 0x00, 0x80]);
      final rawSnapshot = Uint8List.fromList(raw);
      final whisper = Uint8List.fromList([0xff, 0x7f, 0xff, 0x7f, 0x00, 0x80, 0x00, 0x80]);
      final mixer = DuckingPcmMixer(sampleRateHz: 8000);
      final out = mixer.mix(rawPeerPcm: raw, whisperPcm: whisper, duckingRatio: 0.25);
      expect(raw, rawSnapshot);
      expect(out.length, raw.length);

      final ring = BoundedPcmRingBuffer(8);
      final dropped = ring.write(Uint8List.fromList([1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0]));
      expect(dropped, 4);
      expect(ring.bufferedBytes, 8);
      ring.clearAndZero();
      expect(ring.bufferedBytes, 0);
    });
  });

  group('Controller Playback, Route Fail-Closed & Lifecycle', () {
    test('OFF mode keeps bilingualProvider uninitialized and passes raw PCM directly', () async {
      final vault = InMemorySecureVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      var wsConnected = 0;
      final pcm = makeSinePcm16(sampleRate: 8000, freqHz: 440, samples: 160);
      final container = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async {
          wsConnected++;
          return FakeLiveTransport();
        },
        clock: clock,
        downlinkB64: base64Encode(pcm),
      );
      addTearDown(container.dispose);

      final conn = container.read(connectionProvider);
      final res = await container.read(vowifiAudioProvider.notifier).connect(
            callId: 'a' * 32,
            expectedDeviceId: conn.activeDeviceId!,
            expectedEpoch: conn.sessionEpoch,
            voiceCallActive: false,
            callEstablished: true,
            isCallStillAudioReady: () => true,
          );
      expect(res.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(container.exists(bilingualProvider), isFalse);
      expect(wsConnected, 0);
      expect(engine.played, isNotEmpty);
      expect(engine.played.first, pcm);
    });

    test('whisper plays during silence, degrades on >1s overflow, flushes on unsafe route', () async {
      final vault = InMemorySecureVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      var transport = FakeLiveTransport();
      final rawDown = makeSinePcm16(sampleRate: 8000, freqHz: 440, samples: 160);
      final c2 = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async =>
            transport,
        clock: clock,
        downlinkB64: base64Encode(rawDown),
      );
      addTearDown(c2.dispose);

      final bCtrl = c2.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'English',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'test-gemini-key',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      final conn = c2.read(connectionProvider);
      final audioCtrl = c2.read(vowifiAudioProvider.notifier);

      final openRes = await audioCtrl.connect(
        callId: 'b' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(openRes.ok, isTrue);

      final startFut = bCtrl.startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      final started = await startFut;
      expect(started.ok, isTrue);

      // Push 120ms of 24kHz whisper audio (plays cleanly even during peer silence).
      final wh24k = makeSinePcm16(sampleRate: 24000, freqHz: 700, samples: 2880);
      transport.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {
                'inlineData': {
                  'mimeType': 'audio/pcm;rate=24000',
                  'data': base64Encode(wh24k),
                },
              },
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      final beforePlayed = engine.played.length;
      clock.advanceMs(60);
      expect(engine.played.length, greaterThan(beforePlayed));

      // Route becomes unsafe -> immediate flushPlayback + WS close so zero stale audio arrives on recovery (P0-4).
      final flushesBefore = engine.flushCalls;
      engine.emitRoute(AudioRoute.unknown, paused: true);
      expect(engine.flushCalls, greaterThan(flushesBefore));
      await Future<void>.delayed(Duration.zero);
      expect(transport.closed, isTrue);
      final playedWhileUnsafe = engine.played.length;
      clock.advanceMs(100);
      expect(engine.played.length, playedWhileUnsafe);

      // Restore route -> no buffered catch-up burst.
      await audioCtrl.setRoute(AudioRoute.earpiece);
      clock.advanceMs(60);
      expect(engine.played.length, playedWhileUnsafe);

      // Restart whisper session on verified route to test >1s overflow degradation.
      transport = FakeLiveTransport();
      final restartFut = bCtrl.startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await restartFut).ok, isTrue);

      // Flood >1s repeatedly -> degrades to subtitlesOnly.
      final huge24k = makeSinePcm16(sampleRate: 24000, freqHz: 600, samples: 28000);
      for (var i = 0; i < 5; i++) {
        transport.emitJson({
          'serverContent': {
            'modelTurn': {
              'parts': [
                {
                  'inlineData': {
                    'mimeType': 'audio/pcm;rate=24000',
                    'data': base64Encode(huge24k),
                  },
                },
              ],
            },
          },
        });
      }
      await Future<void>.delayed(Duration.zero);
      expect(c2.read(bilingualProvider).receiveMode, BilingualReceiveMode.subtitlesOnly);
      expect(
        c2.read(bilingualProvider).errorKind,
        BilingualErrorKind.queueOverflowDegraded,
      );

      // App background -> immediate 5-step teardown (sync OFF + async transport close).
      c2.read(appLifecycleProvider.notifier).state = false;
      expect(c2.read(bilingualProvider).receiveMode, BilingualReceiveMode.off);
      await Future<void>.delayed(Duration.zero);
      expect(transport.closed, isTrue);

      // Resume foreground and reconnect voice stream for mid-connect cancel & logout tests.
      c2.read(appLifecycleProvider.notifier).state = true;
      final reconn = await audioCtrl.connect(
        callId: 'c' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(reconn.ok, isTrue);

      transport = FakeLiveTransport();
      final pendingStart = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      bCtrl.stopSession(reason: '取消测试');
      transport.emitJson({'setupComplete': {}});
      final cancelRes = await pendingStart;
      expect(cancelRes.ok, isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(transport.closed, isTrue);

      transport = FakeLiveTransport();
      final startAgain = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await startAgain).ok, isTrue);
      await c2.read(connectionProvider.notifier).logout();
      expect(c2.read(bilingualProvider).receiveMode, BilingualReceiveMode.off);
      await Future<void>.delayed(Duration.zero);
      expect(transport.closed, isTrue);
      expect(c2.read(localCallRecorderProvider).isRecording, isFalse);

      // Raw pre-ducking PCM is passed straight to localCallRecorder when whisper owns playback.
      final recCtrl = c2.read(localCallRecorderProvider.notifier);
      final rawPeerOnly = makeSinePcm16(sampleRate: 8000, freqHz: 440, samples: 160);
      final recTestConn = await c2.read(connectionProvider.notifier).login(
            username: 'root',
            password: 'testPassword1',
          );
      expect(recTestConn, isTrue);
      final conn2 = c2.read(connectionProvider);
      final open3 = await audioCtrl.connect(
        callId: 'd' * 32,
        expectedDeviceId: conn2.activeDeviceId!,
        expectedEpoch: conn2.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      expect(open3.ok, isTrue);
      final recStart = await recCtrl.startRecording(
        callId: 'd' * 32,
        peer: '+44 7700 900099',
        lineLabel: 'Test',
        sampleRate: 8000,
        deviceId: conn2.activeDeviceId!,
        epoch: conn2.sessionEpoch,
      );
      expect(recStart.ok, isTrue);
      transport = FakeLiveTransport();
      final whStart = bCtrl.startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await whStart).ok, isTrue);
      final handled = bCtrl.handleDownlinkPcm(
        callId: 'd' * 32,
        streamId: c2.read(vowifiAudioProvider).streamId,
        audioGen: audioCtrl.audioGen,
        routeEpoch: audioCtrl.routeEpoch,
        sampleRate: 8000,
        rawPeerPcm: rawPeerOnly,
        routeSafe: true,
      );
      expect(handled, isTrue);
      recCtrl.appendFrame(
        callId: 'd' * 32,
        sampleRate: 8000,
        downlinkPcm: rawPeerOnly,
      );
      final savedRec = await recCtrl.stopAndFinalize();
      expect(savedRec.ok, isTrue);

      // P0-1: unsaved key bound to official origin MUST be rejected for custom relay.
      final badSave = await bCtrl.saveConfig(
        baseUrl: 'wss://relay-other.example.com',
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'AIza-google-only',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      expect(badSave.ok, isFalse);

      // Round 5 P2: non-empty key with null Origin MUST be rejected in saveConfig & testConnectivity.
      final nullOriginSave = await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'x',
        newApiKeyOrigin: null,
      );
      expect(nullOriginSave.ok, isFalse);
      await bCtrl.testConnectivity(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        unsavedApiKey: 'x',
        unsavedApiKeyOrigin: null,
      );
      expect(c2.read(bilingualProvider).lastProbeOk, isFalse);

      // P1-1: switching subtitlesOnly -> whisper starts pacer and plays during silence.
      transport = FakeLiveTransport();
      final subStart = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await subStart).ok, isTrue);
      bCtrl.setReceiveMode(BilingualReceiveMode.whisper);
      transport.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {
                'inlineData': {
                  'mimeType': 'audio/pcm;rate=24000',
                  'data': base64Encode(wh24k),
                },
              },
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      final beforeSwitchPlay = engine.played.length;
      clock.advanceMs(60);
      expect(engine.played.length, greaterThan(beforeSwitchPlay));

      // P1-5: direct safe-to-safe route switch (earpiece -> speaker) closes active WS session.
      await audioCtrl.setRoute(AudioRoute.speaker);
      expect(c2.read(bilingualProvider).receiveMode, BilingualReceiveMode.off);
      await Future<void>.delayed(Duration.zero);
      expect(transport.closed, isTrue);

      // P0-4: saving config with changed origin stops active bilingual session.
      transport = FakeLiveTransport();
      final startForCfg = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await startForCfg).ok, isTrue);
      final cfgSwitch = await bCtrl.saveConfig(
        baseUrl: 'wss://relay-cfg.example.com',
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'relay-cfg-key',
        newApiKeyOrigin: 'wss://relay-cfg.example.com',
      );
      expect(cfgSwitch.ok, isTrue);
      expect(c2.read(bilingualProvider).receiveMode, BilingualReceiveMode.off);
      await Future<void>.delayed(Duration.zero);
      expect(transport.closed, isTrue);

      // Round 5 P2: repeated digit incremental transcript chunks must not deduplicate.
      transport = FakeLiveTransport();
      final repStart = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await repStart).ok, isTrue);
      transport.emitJson({
        'serverContent': {
          'inputTranscription': {'text': '5'},
        },
      });
      transport.emitJson({
        'serverContent': {
          'inputTranscription': {'text': '5'},
        },
      });
      await Future<void>.delayed(Duration.zero);
      final repBubbles = c2.read(bilingualProvider).bubbles;
      expect(repBubbles, isNotEmpty);
      expect(repBubbles.last.originalText, '55');
      bCtrl.stopSession(reason: 'done', flushNative: false);
    });

    test('Round 5 P0: saveConfig blocks startSession during Vault write', () async {
      final vault = _GatedVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      var connects = 0;
      final c = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async {
          connects++;
          return FakeLiveTransport();
        },
        clock: clock,
      );
      addTearDown(c.dispose);
      final bCtrl = c.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'key-a',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
        callId: 'c' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );

      vault.writeGate = Completer<void>();
      final saveFut = bCtrl.saveConfig(
        baseUrl: 'wss://relay-b.example.com',
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'key-b',
        newApiKeyOrigin: 'wss://relay-b.example.com',
      );
      await Future<void>.delayed(Duration.zero);
      final duringSave = await bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      expect(duringSave.ok, isFalse);
      expect(connects, 0);

      vault.writeGate!.complete();
      vault.writeGate = null;
      expect((await saveFut).ok, isTrue);
      expect(c.read(bilingualProvider).config.baseUrl, 'wss://relay-b.example.com');
    });

    test('Round 5 P1-1: stale play error does not degrade restarted whisper', () async {
      final vault = InMemorySecureVault();
      final engine = _DelayedFailAudioEngine();
      final clock = FakeMonotonicClock();
      final transport = FakeLiveTransport();
      final c = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async =>
            transport,
        clock: clock,
      );
      addTearDown(c.dispose);
      final bCtrl = c.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'key-a',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
        callId: 'd' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      final startFut = bCtrl.startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await startFut).ok, isTrue);

      final wh24k = makeSinePcm16(sampleRate: 24000, freqHz: 700, samples: 2880);
      final failGate = Completer<void>();
      engine.nextPlayGate = failGate;
      transport.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(wh24k)}},
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      clock.advanceMs(20);
      // Rapid toggle: whisper -> subtitlesOnly -> whisper before stale future rejects.
      bCtrl.setReceiveMode(BilingualReceiveMode.subtitlesOnly);
      bCtrl.setReceiveMode(BilingualReceiveMode.whisper);
      failGate.completeError(StateError('stale audio error'));
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualProvider).receiveMode, BilingualReceiveMode.whisper);
      final before = engine.played.length;
      transport.emitJson({
        'serverContent': {
          'modelTurn': {
            'parts': [
              {'inlineData': {'mimeType': 'audio/pcm;rate=24000', 'data': base64Encode(wh24k)}},
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      clock.advanceMs(40);
      expect(engine.played.length, greaterThan(before));
      bCtrl.stopSession(reason: 'done', flushNative: false);
    });

    test('Round 5 P1-2 & P2-a: splits 4096-char chunk losslessly and rejects duplicate rate', () async {
      // Duplicate or conflicting rate parameters must be rejected.
      for (final badMime in [
        'audio/pcm;rate=24000;rate=16000',
        'audio/pcm;rate=24000;rate=24000',
        'audio/pcm;rate=abc',
        'audio/pcm;badparam',
        'audio/pcm;rate=24000;',
        'audio/pcm;channels=',
      ]) {
        expect(
          parseGeminiServerFrame(jsonEncode({
            'serverContent': {
              'modelTurn': {
                'parts': [
                  {'inlineData': {'mimeType': badMime, 'data': base64Encode([1, 0, 2, 0])}},
                ],
              },
            },
          })).single,
          isA<GeminiUnknownEvent>(),
          reason: 'Should reject MIME: $badMime',
        );
      }

      final vault = InMemorySecureVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      final transport = FakeLiveTransport();
      final c = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async =>
            transport,
        clock: clock,
      );
      addTearDown(c.dispose);
      final bCtrl = c.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'key-a',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
        callId: 'e' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      final startFut = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await startFut).ok, isTrue);

      final payload4096 = List.generate(4096, (i) => '${i % 10}').join();
      transport.emitJson({
        'serverContent': {'inputTranscription': {'text': payload4096}},
      });
      await Future<void>.delayed(Duration.zero);
      final bubbles = c.read(bilingualProvider).bubbles;
      expect(bubbles.length, 3);
      for (final b in bubbles) {
        expect(b.originalText.length, lessThanOrEqualTo(2000));
      }
      expect(bubbles.map((b) => b.originalText).join(), payload4096);
      bCtrl.stopSession(reason: 'done', flushNative: false);
    });

    test('Round 5 P1-3: clearKeyForOrigin cancels relay probe without stopping Google session', () async {
      final vault = InMemorySecureVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      final googleT = FakeLiveTransport();
      final relayT = FakeLiveTransport();
      final c = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async =>
            isOfficialEndpoint ? googleT : relayT,
        clock: clock,
      );
      addTearDown(c.dispose);
      final bCtrl = c.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'google-key',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
        callId: 'f' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      final startFut = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      googleT.emitJson({'setupComplete': {}});
      expect((await startFut).ok, isTrue);

      final probeFut = bCtrl.testConnectivity(
        baseUrl: 'wss://relay-probe.example.com',
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        unsavedApiKey: 'relay-key',
        unsavedApiKeyOrigin: 'wss://relay-probe.example.com',
      );
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualProvider).probeBusy, isTrue);

      await bCtrl.clearKeyForOrigin('wss://relay-probe.example.com');
      await probeFut;
      expect(relayT.closed, isTrue);
      expect(googleT.closed, isFalse);
      expect(c.read(bilingualProvider).isActive, isTrue);
      bCtrl.stopSession(reason: 'done', flushNative: false);
    });

    test('Round 6 P0: stale reloadConfig cannot overwrite newly saved Relay B', () async {
      final vault = _GatedVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      Uri? lastUri;
      final c = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async {
          lastUri = wssUri;
          return FakeLiveTransport();
        },
        clock: clock,
      );
      addTearDown(c.dispose);
      final bCtrl = c.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: 'wss://relay-a.example.com',
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'key-a',
        newApiKeyOrigin: 'wss://relay-a.example.com',
      );
      // Gate an in-flight reloadConfig() reading Relay A snapshot.
      vault.readGate = Completer<void>();
      final gate = vault.readGate!;
      final staleReload = bCtrl.reloadConfig();
      await Future<void>.delayed(Duration.zero);

      // User saves Relay B before stale reload completes.
      expect(
        (await bCtrl.saveConfig(
          baseUrl: 'wss://relay-b.example.com',
          modelSlug: defaultGeminiLiveModel,
          peerLanguage: 'auto',
          nativeLanguage: 'zh-Hans',
          duckingRatio: 0.25,
          newApiKey: 'key-b',
          newApiKeyOrigin: 'wss://relay-b.example.com',
        ))
            .ok,
        isTrue,
      );
      gate.complete();
      await staleReload;
      expect(c.read(bilingualProvider).config.baseUrl, 'wss://relay-b.example.com');

      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
        callId: '1' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      final startFut = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      expect(lastUri?.host, 'relay-b.example.com');
      bCtrl.stopSession(reason: 'done', flushNative: false);
      await startFut;
    });

    test('Round 6 P1: clearKeyForOrigin during connecting fully stops session', () async {
      final vault = InMemorySecureVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      final transport = FakeLiveTransport();
      final c = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async =>
            transport,
        clock: clock,
      );
      addTearDown(c.dispose);
      final bCtrl = c.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'google-key',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
        callId: '2' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );

      final startFut = bCtrl.startSession(mode: BilingualReceiveMode.whisper);
      await Future<void>.delayed(Duration.zero);
      expect(c.read(bilingualProvider).phase, BilingualConnectionPhase.connecting);

      await bCtrl.clearKeyForOrigin('wss://other-relay.example.com');
      transport.emitJson({'setupComplete': {}});
      final res = await startFut;
      expect(res.ok, isFalse);
      final st = c.read(bilingualProvider);
      expect(st.receiveMode, BilingualReceiveMode.off);
      expect(st.phase, BilingualConnectionPhase.idle);
      expect(st.boundCallId, isEmpty);
      await Future<void>.delayed(Duration.zero);
      expect(transport.closed, isTrue);
      final playedBefore = engine.played.length;
      clock.advanceMs(100);
      expect(engine.played.length, playedBefore);
      expect(clock.activeTaskCount, 0);
    });

    test('Round 7 P2-1: 1999 ASCII + emoji keeps UTF-16 surrogate pair intact', () async {
      final vault = InMemorySecureVault();
      final engine = FakeVoiceAudioEngine();
      final clock = FakeMonotonicClock();
      final transport = FakeLiveTransport();
      final c = await createAuthedContainer(
        vault: vault,
        engine: engine,
        connector: ({
          required Uri wssUri,
          required String apiKey,
          required bool isOfficialEndpoint,
          Duration timeout = const Duration(seconds: 8),
          PendingCancelToken? cancelToken,
        }) async =>
            transport,
        clock: clock,
      );
      addTearDown(c.dispose);
      final bCtrl = c.read(bilingualProvider.notifier);
      await bCtrl.saveConfig(
        baseUrl: defaultGeminiBaseUrl,
        modelSlug: defaultGeminiLiveModel,
        peerLanguage: 'auto',
        nativeLanguage: 'zh-Hans',
        duckingRatio: 0.25,
        newApiKey: 'key-a',
        newApiKeyOrigin: defaultGeminiBaseUrl,
      );
      final conn = c.read(connectionProvider);
      await c.read(vowifiAudioProvider.notifier).connect(
        callId: '3' * 32,
        expectedDeviceId: conn.activeDeviceId!,
        expectedEpoch: conn.sessionEpoch,
        voiceCallActive: false,
        callEstablished: true,
        isCallStillAudioReady: () => true,
      );
      final startFut = bCtrl.startSession(mode: BilingualReceiveMode.subtitlesOnly);
      await Future<void>.delayed(Duration.zero);
      transport.emitJson({'setupComplete': {}});
      expect((await startFut).ok, isTrue);

      final ascii1999 = 'a' * 1999;
      transport.emitJson({'serverContent': {'inputTranscription': {'text': ascii1999}}});
      transport.emitJson({'serverContent': {'inputTranscription': {'text': '😀ok'}}});
      await Future<void>.delayed(Duration.zero);
      final bubbles = c.read(bilingualProvider).bubbles;
      expect(bubbles.length, 2);
      expect(bubbles[0].originalText, ascii1999);
      expect(bubbles[1].originalText, '😀ok');
      bCtrl.stopSession(reason: 'done', flushNative: false);
    });
  });

  group('Widget Layout (320dp & 360dp)', () {
    for (final width in [320.0, 360.0]) {
      testWidgets('CallRecordMuteHeader and BilingualCallView fit without overflow at ${width.toInt()}dp', (tester) async {
        tester.view.physicalSize = Size(width, 740);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() => tester.view.resetPhysicalSize());

        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      CallRecordMuteHeader(
                        recordingHere: true,
                        recordBusy: false,
                        elapsedSec: 42,
                        audioBoundHere: true,
                        muted: true,
                        bilingualActive: true,
                        onToggleBilingual: () {},
                        onToggleRecord: () {},
                        onToggleMute: () {},
                      ),
                      const SizedBox(height: 12),
                      BilingualCallView(
                        peerLabel: '+44 7700 900099',
                        bilingualState: const BilingualState(
                          receiveMode: BilingualReceiveMode.whisper,
                          phase: BilingualConnectionPhase.ready,
                          panelExpanded: true,
                          boundCallId: 'c1',
                          latencyMs: 420,
                          statusText: 'Gemini Live 已连接 · 420ms',
                          bubbles: [
                            BilingualBubble(
                              id: 'b1',
                              turnId: 0,
                              isPeer: true,
                              langPair: 'EN → 中',
                              originalText: 'Please confirm your postcode.',
                              translatedText: '请确认您的邮编。',
                              timestampMs: 100,
                            ),
                          ],
                        ),
                        muted: true,
                        recordingHere: true,
                        recordBusy: false,
                        recordElapsedSec: 42,
                        route: AudioRoute.earpiece,
                        routeError: null,
                        onSelectMode: (_) {},
                        onOpenSettings: () {},
                        onCollapse: () {},
                        onStop: () {},
                        onToggleMute: () {},
                        onToggleRecord: () {},
                        onHangup: () {},
                        onOpenDtmf: () {},
                        onToggleSpeaker: () {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('u30_call_bilingual_btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('u30_call_record_btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('u30_bilingual_stop_btn')), findsOneWidget);
        expect(find.text('双语字幕'), findsOneWidget);
        expect(find.textContaining('耳语'), findsOneWidget);
        // Phase 5B controls MUST NOT appear in Phase 5A.
        expect(find.textContaining('按住说中文'), findsNothing);
        expect(find.textContaining('传译发声'), findsNothing);
      });
    }
  });
}
