import 'package:flutter/foundation.dart';

import 'bilingual_speak_models.dart';

const String defaultGeminiBaseUrl = 'wss://generativelanguage.googleapis.com';
const String defaultGeminiLiveModel = 'gemini-2.5-flash-native-audio-preview';

/// Preset native-audio Live models (excludes high-retirement-risk legacy 2.0 slugs).
const List<String> presetGeminiLiveModels = <String>[
  'gemini-2.5-flash-native-audio-preview',
  'gemini-2.5-flash-native-audio-preview-09-2025',
];

const List<({String code, String label})> bilingualPeerLanguages =
    <({String code, String label})>[
  (code: 'auto', label: '自动识别'),
  (code: 'English', label: 'English'),
  (code: '日本語', label: '日本語'),
  (code: '한국어', label: '한국어'),
  (code: 'Français', label: 'Français'),
  (code: 'Deutsch', label: 'Deutsch'),
  (code: 'Español', label: 'Español'),
];

const List<({String code, String label})> bilingualNativeLanguages =
    <({String code, String label})>[
  (code: 'zh-Hans', label: '简体中文'),
  (code: 'zh-Hant', label: '繁體中文'),
];

/// Receive-side mode for Phase 5A. Kept separate from future Phase 5B send mode
/// so listening and speaking can be modeled independently.
enum BilingualReceiveMode { off, subtitlesOnly, whisper }

enum BilingualConnectionPhase { idle, connecting, ready, reconnecting, error }

/// Fixed sanitized error categories (never exposes raw exceptions, URLs, or keys).
enum BilingualErrorKind {
  missingKey,
  invalidUrl,
  invalidModel,
  redirectBlocked,
  tlsError,
  authFailed,
  networkError,
  protocolError,
  unsupportedAudio,
  sessionExpired,
  routeUnverified,
  serverGoAway,
  queueOverflowDegraded,
}

/// Non-secret user preferences for Gemini Live bilingual interpretation.
/// Deliberately contains NO raw API key field so secrets never enter state logs.
@immutable
class BilingualConfig {
  const BilingualConfig({
    this.baseUrl = defaultGeminiBaseUrl,
    this.modelSlug = defaultGeminiLiveModel,
    this.peerLanguage = 'auto',
    this.nativeLanguage = 'zh-Hans',
    this.duckingRatio = 0.25,
    this.speakTargetLanguage = defaultSpeakTargetLanguage,
    this.speakManualActivity = true,
    this.hasGoogleKey = false,
    this.hasRelayKey = false,
    this.relayAuthorizedOrigin = '',
  });

  final String baseUrl;
  final String modelSlug;
  final String peerLanguage;
  final String nativeLanguage;

  /// Original peer audio attenuation ratio while whisper plays (0.10..0.50).
  final double duckingRatio;

  /// Explicit non-`auto` target language for Phase 5B PTT speech translation.
  final String speakTargetLanguage;

  /// Primary PTT turn signaling (`automaticActivityDetection.disabled: true`).
  final bool speakManualActivity;
  final bool hasGoogleKey;
  final bool hasRelayKey;

  /// Normalized custom relay origin explicitly authorized with a stored relay key.
  final String relayAuthorizedOrigin;

  bool get isOfficialEndpoint => baseUrl == defaultGeminiBaseUrl;

  bool get hasActiveKey => isOfficialEndpoint
      ? hasGoogleKey
      : (hasRelayKey && relayAuthorizedOrigin == baseUrl);

  String get nativeShortLabel => nativeLanguage == 'zh-Hant' ? '繁' : '中';

  String get peerShortLabel {
    switch (peerLanguage) {
      case 'auto':
        return '自动';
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
        return peerLanguage;
    }
  }

  String get langPairLabel => '$peerShortLabel → $nativeShortLabel';

  String get speakPairLabel =>
      '$nativeShortLabel → ${speakTargetShortLabel(speakTargetLanguage)}';

  BilingualConfig copyWith({
    String? baseUrl,
    String? modelSlug,
    String? peerLanguage,
    String? nativeLanguage,
    double? duckingRatio,
    String? speakTargetLanguage,
    bool? speakManualActivity,
    bool? hasGoogleKey,
    bool? hasRelayKey,
    String? relayAuthorizedOrigin,
  }) {
    final nextRatio = (duckingRatio ?? this.duckingRatio).clamp(0.10, 0.50);
    return BilingualConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      modelSlug: modelSlug ?? this.modelSlug,
      peerLanguage: peerLanguage ?? this.peerLanguage,
      nativeLanguage: nativeLanguage ?? this.nativeLanguage,
      duckingRatio: nextRatio,
      speakTargetLanguage: speakTargetLanguage != null
          ? normalizeSpeakTargetLanguage(speakTargetLanguage)
          : this.speakTargetLanguage,
      speakManualActivity: speakManualActivity ?? this.speakManualActivity,
      hasGoogleKey: hasGoogleKey ?? this.hasGoogleKey,
      hasRelayKey: hasRelayKey ?? this.hasRelayKey,
      relayAuthorizedOrigin:
          relayAuthorizedOrigin ?? this.relayAuthorizedOrigin,
    );
  }

  @override
  String toString() =>
      'BilingualConfig(official=$isOfficialEndpoint, model=$modelSlug, '
      'peer=$peerLanguage, native=$nativeLanguage, duck=${(duckingRatio * 100).round()}%, '
      'speakTarget=$speakTargetLanguage, manual=$speakManualActivity, '
      'hasActiveKey=$hasActiveKey)';
}

@immutable
class BilingualBubble {
  const BilingualBubble({
    required this.id,
    required this.turnId,
    required this.isPeer,
    required this.langPair,
    this.originalText = '',
    this.translatedText = '',
    required this.timestampMs,
    this.finalized = false,
  });

  final String id;
  final int turnId;
  final bool isPeer;
  final String langPair;
  final String originalText;
  final String translatedText;
  final int timestampMs;
  final bool finalized;

  BilingualBubble copyWith({
    String? originalText,
    String? translatedText,
    bool? finalized,
  }) {
    return BilingualBubble(
      id: id,
      turnId: turnId,
      isPeer: isPeer,
      langPair: langPair,
      originalText: originalText ?? this.originalText,
      translatedText: translatedText ?? this.translatedText,
      timestampMs: timestampMs,
      finalized: finalized ?? this.finalized,
    );
  }
}

@immutable
class BilingualSessionIdentity {
  const BilingualSessionIdentity({
    required this.deviceId,
    required this.sessionEpoch,
    required this.callId,
    required this.streamId,
    required this.audioGeneration,
    required this.bilingualGeneration,
  });

  final String deviceId;
  final int sessionEpoch;
  final String callId;
  final String streamId;
  final int audioGeneration;
  final int bilingualGeneration;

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
class BilingualState {
  const BilingualState({
    this.configLoaded = false,
    this.config = const BilingualConfig(),
    this.receiveMode = BilingualReceiveMode.off,
    this.phase = BilingualConnectionPhase.idle,
    this.panelExpanded = false,
    this.boundCallId = '',
    this.boundStreamId = '',
    this.latencyMs,
    this.bubbles = const <BilingualBubble>[],
    this.statusText = '未开启同传',
    this.errorKind,
    this.errorText,
    this.probeBusy = false,
    this.lastProbeMessage,
    this.lastProbeOk,
  });

  static const int maxBubbles = 80;

  final bool configLoaded;
  final BilingualConfig config;
  final BilingualReceiveMode receiveMode;
  final BilingualConnectionPhase phase;
  final bool panelExpanded;
  final String boundCallId;
  final String boundStreamId;
  final int? latencyMs;
  final List<BilingualBubble> bubbles;
  final String statusText;
  final BilingualErrorKind? errorKind;
  final String? errorText;
  final bool probeBusy;
  final String? lastProbeMessage;
  final bool? lastProbeOk;

  bool get isActive => receiveMode != BilingualReceiveMode.off;

  bool isBoundTo(String callId) =>
      isActive && boundCallId.isNotEmpty && boundCallId == callId;

  BilingualState copyWith({
    bool? configLoaded,
    BilingualConfig? config,
    BilingualReceiveMode? receiveMode,
    BilingualConnectionPhase? phase,
    bool? panelExpanded,
    String? boundCallId,
    String? boundStreamId,
    int? latencyMs,
    bool clearLatency = false,
    List<BilingualBubble>? bubbles,
    String? statusText,
    BilingualErrorKind? errorKind,
    String? errorText,
    bool clearError = false,
    bool? probeBusy,
    String? lastProbeMessage,
    bool? lastProbeOk,
    bool clearProbe = false,
  }) {
    return BilingualState(
      configLoaded: configLoaded ?? this.configLoaded,
      config: config ?? this.config,
      receiveMode: receiveMode ?? this.receiveMode,
      phase: phase ?? this.phase,
      panelExpanded: panelExpanded ?? this.panelExpanded,
      boundCallId: boundCallId ?? this.boundCallId,
      boundStreamId: boundStreamId ?? this.boundStreamId,
      latencyMs: clearLatency ? null : (latencyMs ?? this.latencyMs),
      bubbles: bubbles ?? this.bubbles,
      statusText: statusText ?? this.statusText,
      errorKind: clearError ? null : (errorKind ?? this.errorKind),
      errorText: clearError ? null : (errorText ?? this.errorText),
      probeBusy: probeBusy ?? this.probeBusy,
      lastProbeMessage:
          clearProbe ? null : (lastProbeMessage ?? this.lastProbeMessage),
      lastProbeOk: clearProbe ? null : (lastProbeOk ?? this.lastProbeOk),
    );
  }

  @override
  String toString() =>
      'BilingualState(mode=$receiveMode, phase=$phase, bound=$boundCallId, '
      'bubbles=${bubbles.length}, latencyMs=$latencyMs, error=$errorKind)';
}

/// Formats active bilingual transcript bubbles into a clean plain-text summary.
String formatBilingualTranscriptSummary({
  required String peerLabel,
  required List<BilingualBubble> bubbles,
}) {
  final buf = StringBuffer();
  buf.writeln('U30Air 双语同传纪要 · $peerLabel');
  buf.writeln('────────────────────');
  for (final b in bubbles) {
    final role = b.isPeer ? '对方' : '我方';
    final orig = b.originalText.trim();
    final trans = b.translatedText.trim();
    if (orig.isEmpty && trans.isEmpty) continue;
    if (orig.isNotEmpty) buf.writeln('[$role] $orig');
    if (trans.isNotEmpty) buf.writeln('  ↳ $trans');
  }
  return buf.toString().trimRight();
}
