import 'package:flutter/foundation.dart';

import 'bilingual_models.dart';

const String defaultSpeakTargetLanguage = 'English';
const int pttMinHoldMs = 250;
const int pttMaxHoldMs = 20000;
const int speakFirstAudioTimeoutMs = 10000;
const int speakStallTimeoutMs = 6000;
const int speakAutoReleaseConfirmTimeoutMs = 5000;
const int speakPrebufferMs = 100;
const int speakMaxRingSec = 15;
const int speakMaxFrameMs = 160;
const int speakNominalFrameMs = 80;
const int speakMinFrameMs = 20;

/// Strict whitelist of explicit spoken-translation target languages.
/// `'auto'` is deliberately excluded so outgoing speech always has one target.
const List<({String code, String label})> bilingualSpeakTargetLanguages =
    <({String code, String label})>[
  (code: 'English', label: 'English'),
  (code: '日本語', label: '日本語'),
  (code: '한국어', label: '한국어'),
  (code: 'Français', label: 'Français'),
  (code: 'Deutsch', label: 'Deutsch'),
  (code: 'Español', label: 'Español'),
];

bool isValidSpeakTargetLanguage(String code) =>
    bilingualSpeakTargetLanguages.any((e) => e.code == code.trim());

String normalizeSpeakTargetLanguage(String? raw) {
  final trimmed = raw?.trim() ?? '';
  return isValidSpeakTargetLanguage(trimmed)
      ? trimmed
      : defaultSpeakTargetLanguage;
}

String speakTargetShortLabel(String code) {
  switch (code) {
    case 'English':
      return 'EN';
    case '日本語':
      return 'JA';
    case '한국어':
      return 'KO';
    case 'Français':
      return 'FR';
    case 'Deutsch':
      return 'DE';
    case 'Español':
      return 'ES';
    default:
      return 'EN';
  }
}

/// Global synchronous coordination flags bound to `audioGen` so
/// `vowifi_audio_exchange.dart` and Session A's pacer can enforce fail-closed
/// policy invariants without forcing `bilingualSpeakProvider` init in OFF mode.
int _globalUplinkPolicyEpoch = 0;
int currentGlobalUplinkPolicyEpoch() => _globalUplinkPolicyEpoch;
int bumpGlobalUplinkPolicyEpoch() => ++_globalUplinkPolicyEpoch;

int? _speakerPttPlaybackPausedAudioGen;
bool get isSpeakerPttPlaybackPaused => _speakerPttPlaybackPausedAudioGen != null;
bool isSpeakerPttPlaybackPausedFor(int audioGen) =>
    _speakerPttPlaybackPausedAudioGen != null &&
    (_speakerPttPlaybackPausedAudioGen == -1 ||
        _speakerPttPlaybackPausedAudioGen == audioGen);
void setSpeakerPttPlaybackPaused(bool paused, [int? audioGen]) {
  if (paused) {
    _speakerPttPlaybackPausedAudioGen = audioGen ?? -1;
  } else if (audioGen == null ||
      _speakerPttPlaybackPausedAudioGen == audioGen ||
      _speakerPttPlaybackPausedAudioGen == -1) {
    _speakerPttPlaybackPausedAudioGen = null;
  }
}

int? _pendingMicFifoScrubAudioGen;
int _pendingMicFifoScrubGen = 0;
bool get hasPendingMicFifoScrub => _pendingMicFifoScrubAudioGen != null;
int? pendingMicFifoScrubGenFor(int audioGen) =>
    (_pendingMicFifoScrubAudioGen != null &&
            (_pendingMicFifoScrubAudioGen == -1 ||
                _pendingMicFifoScrubAudioGen == audioGen))
        ? _pendingMicFifoScrubGen
        : null;
bool hasPendingMicFifoScrubFor(int audioGen) =>
    pendingMicFifoScrubGenFor(audioGen) != null;
int markPendingMicFifoScrub([int? audioGen]) {
  _pendingMicFifoScrubAudioGen = audioGen ?? -1;
  return ++_pendingMicFifoScrubGen;
}
bool clearPendingMicFifoScrub(int? audioGen, {int? expectedScrubGen}) {
  final matchesGen = audioGen == null ||
      _pendingMicFifoScrubAudioGen == audioGen ||
      _pendingMicFifoScrubAudioGen == -1;
  final matchesScrub =
      expectedScrubGen == null || _pendingMicFifoScrubGen == expectedScrubGen;
  if (_pendingMicFifoScrubAudioGen != null && matchesGen && matchesScrub) {
    _pendingMicFifoScrubAudioGen = null;
    return true;
  }
  return false;
}
void resetGlobalSpeakFlagsForAudioGen(int audioGen) {
  setSpeakerPttPlaybackPaused(false, audioGen);
  clearPendingMicFifoScrub(audioGen);
}

/// Phase 5B PTT speaking state machine.
/// Every state other than [off] synchronously suppresses raw mic uplink (`pcm = ''`)
/// (Codex P0-1), including `connecting` and `error` (interrupt/abort resets via
/// `error`/`connecting` while staying armed).
enum BilingualSpeakPhase {
  off,
  connecting,
  idle,
  capturing,
  translating,
  injecting,
  error,
}

@immutable
class BilingualSpeakIdentity {
  const BilingualSpeakIdentity({
    required this.deviceId,
    required this.sessionEpoch,
    required this.callId,
    required this.streamId,
    required this.audioGeneration,
    required this.callRateHz,
  });

  final String deviceId;
  final int sessionEpoch;
  final String callId;
  final String streamId;
  final int audioGeneration;
  final int callRateHz;

  bool matchesAudio({
    required String callId,
    required String streamId,
    required int audioGeneration,
  }) =>
      this.callId == callId &&
      this.streamId == streamId &&
      this.audioGeneration == audioGeneration;
}

@immutable
class BilingualSpeakState {
  const BilingualSpeakState({
    this.phase = BilingualSpeakPhase.off,
    this.boundCallId = '',
    this.boundStreamId = '',
    this.uplinkPolicyEpoch = 0,
    this.speakTurnGen = 0,
    this.capturingPreRoll = false,
    this.holdElapsedMs = 0,
    this.injectedMs = 0,
    this.speakerPttBlocked = false,
    this.myBubbles = const <BilingualBubble>[],
    this.statusText = '未开启传译发声',
    this.errorKind,
    this.errorText,
  });

  static const int maxBubbles = 80;

  final BilingualSpeakPhase phase;
  final String boundCallId;
  final String boundStreamId;
  final int uplinkPolicyEpoch;
  final int speakTurnGen;
  final bool capturingPreRoll;
  final int holdElapsedMs;
  final int injectedMs;
  final bool speakerPttBlocked;
  final List<BilingualBubble> myBubbles;
  final String statusText;
  final BilingualErrorKind? errorKind;
  final String? errorText;

  bool get isArmed => phase != BilingualSpeakPhase.off;

  bool get canPressPtt =>
      phase == BilingualSpeakPhase.idle || phase == BilingualSpeakPhase.error;

  bool get isBusyTurn =>
      phase == BilingualSpeakPhase.capturing ||
      phase == BilingualSpeakPhase.translating ||
      phase == BilingualSpeakPhase.injecting;

  bool isBoundTo(String callId) =>
      isArmed && boundCallId.isNotEmpty && boundCallId == callId;

  BilingualSpeakState copyWith({
    BilingualSpeakPhase? phase,
    String? boundCallId,
    String? boundStreamId,
    int? uplinkPolicyEpoch,
    int? speakTurnGen,
    bool? capturingPreRoll,
    int? holdElapsedMs,
    int? injectedMs,
    bool? speakerPttBlocked,
    List<BilingualBubble>? myBubbles,
    String? statusText,
    BilingualErrorKind? errorKind,
    String? errorText,
    bool clearError = false,
  }) {
    return BilingualSpeakState(
      phase: phase ?? this.phase,
      boundCallId: boundCallId ?? this.boundCallId,
      boundStreamId: boundStreamId ?? this.boundStreamId,
      uplinkPolicyEpoch: uplinkPolicyEpoch ?? this.uplinkPolicyEpoch,
      speakTurnGen: speakTurnGen ?? this.speakTurnGen,
      capturingPreRoll: capturingPreRoll ?? this.capturingPreRoll,
      holdElapsedMs: holdElapsedMs ?? this.holdElapsedMs,
      injectedMs: injectedMs ?? this.injectedMs,
      speakerPttBlocked: speakerPttBlocked ?? this.speakerPttBlocked,
      myBubbles: myBubbles ?? this.myBubbles,
      statusText: statusText ?? this.statusText,
      errorKind: clearError ? null : (errorKind ?? this.errorKind),
      errorText: clearError ? null : (errorText ?? this.errorText),
    );
  }

  @override
  String toString() =>
      'BilingualSpeakState(phase=$phase, bound=$boundCallId, '
      'policyEpoch=$uplinkPolicyEpoch, turnGen=$speakTurnGen, '
      'myBubbles=${myBubbles.length}, error=$errorKind)';
}
