import 'dart:convert';
import 'dart:typed_data';

const String geminiLiveBidiPath =
    '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent';
const int maxGeminiAudioChunkBytes = 524288; // 512 KiB per audio part
const int maxGeminiFrameChars = 1048576; // 1 MiB per WS frame
const int maxGeminiPartsPerTurn = 16;
const int maxGeminiTranscriptChars = 4096;

final RegExp _pcmIntRe = RegExp(r'^\d+$');

/// Parsed events emitted by Gemini Live `BidiGenerateContent` server frames.
sealed class GeminiServerEvent {
  const GeminiServerEvent();
}

final class GeminiSetupCompleteEvent extends GeminiServerEvent {
  const GeminiSetupCompleteEvent();
}

final class GeminiAudioChunkEvent extends GeminiServerEvent {
  const GeminiAudioChunkEvent({
    required this.sampleRateHz,
    required this.pcm16Le,
  });

  final int sampleRateHz;
  final Uint8List pcm16Le;
}

final class GeminiInputTranscriptEvent extends GeminiServerEvent {
  const GeminiInputTranscriptEvent(this.text);
  final String text;
}

final class GeminiOutputTranscriptEvent extends GeminiServerEvent {
  const GeminiOutputTranscriptEvent(this.text);
  final String text;
}

final class GeminiTurnCompleteEvent extends GeminiServerEvent {
  const GeminiTurnCompleteEvent();
}

final class GeminiInterruptedEvent extends GeminiServerEvent {
  const GeminiInterruptedEvent();
}

final class GeminiGoAwayEvent extends GeminiServerEvent {
  const GeminiGoAwayEvent(this.timeLeft);
  final String? timeLeft;
}

final class GeminiUnknownEvent extends GeminiServerEvent {
  const GeminiUnknownEvent();
}

/// Builds the mandatory first `setup` JSON frame for Peer -> Me translation.
String buildGeminiSetupMessage({
  required String modelSlug,
  required String peerLanguage,
  required String nativeLanguage,
}) {
  final targetName =
      nativeLanguage == 'zh-Hant' ? 'Traditional Chinese' : 'Simplified Chinese';
  final sourceClause = (peerLanguage == 'auto' || peerLanguage.trim().isEmpty)
      ? 'the caller'
      : peerLanguage.trim();
  final instruction =
      'You are a real-time phone call simultaneous interpreter. '
      'Only translate what $sourceClause says into natural $targetName. '
      'Preserve tone and exact numbers, dates, postcodes, and names. '
      'Do NOT answer questions, greet, comment, or add extra words.';

  return jsonEncode(<String, dynamic>{
    'setup': <String, dynamic>{
      'model': 'models/${modelSlug.trim()}',
      'generationConfig': <String, dynamic>{
        'responseModalities': <String>['AUDIO'],
      },
      'systemInstruction': <String, dynamic>{
        'parts': <Map<String, String>>[
          <String, String>{'text': instruction},
        ],
      },
      'inputAudioTranscription': const <String, dynamic>{},
      'outputAudioTranscription': const <String, dynamic>{},
    },
  });
}

/// Builds the mandatory first `setup` JSON frame for Phase 5B Me -> Peer PTT.
/// Caller must validate [targetLanguage] against the explicit non-`auto` whitelist.
String buildGeminiSpeakSetupMessage({
  required String modelSlug,
  required String nativeLanguage,
  required String targetLanguage,
  bool manualActivity = true,
}) {
  final sourceName =
      nativeLanguage == 'zh-Hant' ? 'Traditional Chinese' : 'Simplified Chinese';
  final cleanTarget = targetLanguage.trim();
  if (cleanTarget.isEmpty || cleanTarget == 'auto') {
    throw ArgumentError.value(targetLanguage, 'targetLanguage', 'Must be explicit');
  }
  final instruction =
      'You are a real-time phone call simultaneous interpreter. '
      'Only translate what the speaker says in $sourceName into natural $cleanTarget. '
      'Preserve tone and exact numbers, dates, postcodes, and names. '
      'Do NOT answer questions, greet, explain, comment, or add extra words.';

  final setup = <String, dynamic>{
    'model': 'models/${modelSlug.trim()}',
    'generationConfig': <String, dynamic>{
      'responseModalities': <String>['AUDIO'],
    },
    'systemInstruction': <String, dynamic>{
      'parts': <Map<String, String>>[
        <String, String>{'text': instruction},
      ],
    },
    'inputAudioTranscription': const <String, dynamic>{},
    'outputAudioTranscription': const <String, dynamic>{},
  };
  if (manualActivity) {
    setup['realtimeInputConfig'] = <String, dynamic>{
      'automaticActivityDetection': <String, dynamic>{'disabled': true},
    };
  }
  return jsonEncode(<String, dynamic>{'setup': setup});
}

String buildGeminiActivityStartMessage() =>
    jsonEncode(const <String, dynamic>{'realtimeInput': <String, dynamic>{'activityStart': <String, dynamic>{}}});

String buildGeminiActivityEndMessage() =>
    jsonEncode(const <String, dynamic>{'realtimeInput': <String, dynamic>{'activityEnd': <String, dynamic>{}}});

String buildGeminiAudioStreamEndMessage() =>
    jsonEncode(const <String, dynamic>{'realtimeInput': <String, dynamic>{'audioStreamEnd': true}});

/// Builds a `realtimeInput.audio` frame (never legacy deprecated `mediaChunks`).
String buildGeminiRealtimeAudioMessage(Uint8List pcm16k) {
  return jsonEncode(<String, dynamic>{
    'realtimeInput': <String, dynamic>{
      'audio': <String, dynamic>{
        'mimeType': 'audio/pcm;rate=16000',
        'data': base64Encode(pcm16k),
      },
    },
  });
}

/// Parses a single WebSocket server frame (`String` or UTF-8 `List<int>`)
/// into zero or more ordered typed events. Corrupt base64/MIME chunks are dropped
/// safely without crashing the active call.
List<GeminiServerEvent> parseGeminiServerFrame(Object? rawFrame) {
  String text;
  if (rawFrame is String) {
    if (rawFrame.length > maxGeminiFrameChars) {
      return const <GeminiServerEvent>[GeminiUnknownEvent()];
    }
    text = rawFrame;
  } else if (rawFrame is List<int>) {
    if (rawFrame.length > maxGeminiFrameChars) {
      return const <GeminiServerEvent>[GeminiUnknownEvent()];
    }
    try {
      text = utf8.decode(rawFrame, allowMalformed: false);
    } on FormatException {
      return const <GeminiServerEvent>[GeminiUnknownEvent()];
    }
  } else {
    return const <GeminiServerEvent>[GeminiUnknownEvent()];
  }

  Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const <GeminiServerEvent>[GeminiUnknownEvent()];
  }
  if (decoded is! Map) {
    return const <GeminiServerEvent>[GeminiUnknownEvent()];
  }

  final events = <GeminiServerEvent>[];
  if (decoded.containsKey('setupComplete') && decoded['setupComplete'] is Map) {
    events.add(const GeminiSetupCompleteEvent());
  }

  final goAway = decoded['goAway'];
  if (goAway is Map) {
    final timeLeft = goAway['timeLeft']?.toString();
    events.add(GeminiGoAwayEvent(timeLeft));
  }

  final serverContent = decoded['serverContent'];
  if (serverContent is Map) {
    if (serverContent['interrupted'] == true) {
      events.add(const GeminiInterruptedEvent());
    }

    final inTrans = serverContent['inputTranscription'];
    if (inTrans is Map) {
      final raw = inTrans['text']?.toString() ?? '';
      final t = raw.length > maxGeminiTranscriptChars
          ? raw.substring(0, maxGeminiTranscriptChars)
          : raw;
      if (t.isNotEmpty) {
        events.add(GeminiInputTranscriptEvent(t));
      }
    }

    final outTrans = serverContent['outputTranscription'];
    if (outTrans is Map) {
      final raw = outTrans['text']?.toString() ?? '';
      final t = raw.length > maxGeminiTranscriptChars
          ? raw.substring(0, maxGeminiTranscriptChars)
          : raw;
      if (t.isNotEmpty) {
        events.add(GeminiOutputTranscriptEvent(t));
      }
    }

    final modelTurn = serverContent['modelTurn'];
    if (modelTurn is Map && modelTurn['parts'] is List) {
      final parts = modelTurn['parts'] as List<dynamic>;
      final limit =
          parts.length > maxGeminiPartsPerTurn ? maxGeminiPartsPerTurn : parts.length;
      for (var i = 0; i < limit; i++) {
        final rawPart = parts[i];
        if (rawPart is! Map) continue;
        final inlineData = rawPart['inlineData'];
        if (inlineData is! Map) continue;
        final chunk = _decodeInlineAudio(inlineData);
        if (chunk != null) {
          events.add(chunk);
        }
      }
    }

    if (serverContent['turnComplete'] == true) {
      events.add(const GeminiTurnCompleteEvent());
    }
  }

  if (events.isEmpty) {
    events.add(const GeminiUnknownEvent());
  }
  return events;
}

GeminiAudioChunkEvent? _decodeInlineAudio(Map<dynamic, dynamic> inlineData) {
  final mime = (inlineData['mimeType']?.toString() ?? '').trim().toLowerCase();
  if (mime.isEmpty) return null;
  final segments = mime.split(';');
  if (segments.first.trim() != 'audio/pcm') return null;

  // Phase 5A strictly accepts negotiated 24kHz PCM16LE output and rejects
  // duplicate/conflicting or malformed `rate` parameters (R5 P2-a).
  int? parsedRate;
  for (var i = 1; i < segments.length; i++) {
    final part = segments[i].trim();
    if (part.isEmpty) return null;
    final eqIdx = part.indexOf('=');
    if (eqIdx <= 0) return null;
    final key = part.substring(0, eqIdx).trim();
    final val = part.substring(eqIdx + 1).trim();
    if (key.isEmpty || val.isEmpty) return null;
    if (key == 'rate') {
      if (parsedRate != null || !_pcmIntRe.hasMatch(val)) return null;
      parsedRate = int.tryParse(val);
      if (parsedRate == null) return null;
    }
  }
  if ((parsedRate ?? 24000) != 24000) {
    return null;
  }

  final dataB64 = inlineData['data']?.toString() ?? '';
  if (dataB64.isEmpty || dataB64.length > ((maxGeminiAudioChunkBytes * 4) ~/ 3) + 16) {
    return null;
  }

  Uint8List bytes;
  try {
    bytes = base64Decode(dataB64);
  } on FormatException {
    return null;
  }
  if (bytes.isEmpty || bytes.length.isOdd || bytes.length > maxGeminiAudioChunkBytes) {
    return null;
  }
  return GeminiAudioChunkEvent(sampleRateHz: 24000, pcm16Le: bytes);
}
