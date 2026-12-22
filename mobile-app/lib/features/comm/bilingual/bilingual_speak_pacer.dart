import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import '../../../core/platform/platform_adapters.dart';
import 'bilingual_models.dart';
import 'bilingual_speak_models.dart';

/// Fixed-capacity FIFO PCM16LE queue that REFUSES overflow instead of dropping
/// old audio (Codex P1-2: losing sentence starts can alter numbers/negations).
class StrictCapacityPcmQueue {
  StrictCapacityPcmQueue(int capacityBytes)
      : assert(capacityBytes > 0 && capacityBytes.isEven),
        _buf = Uint8List(capacityBytes);

  final Uint8List _buf;
  int _head = 0;
  int _tail = 0;
  int _length = 0;

  int get capacityBytes => _buf.length;
  int get bufferedBytes => _length;
  int get freeBytes => _buf.length - _length;
  bool get isEmpty => _length == 0;

  /// Writes [pcm] atomically if enough free space exists.
  /// Returns `false` WITHOUT modifying buffered data if it would overflow.
  bool tryWrite(Uint8List pcm) {
    final usable = pcm.length - (pcm.length % 2);
    if (usable <= 0) return true;
    if (usable > freeBytes) return false;
    final cap = _buf.length;
    final first = min(usable, cap - _tail);
    _buf.setRange(_tail, _tail + first, pcm, 0);
    if (first < usable) {
      _buf.setRange(0, usable - first, pcm, first);
    }
    _tail = (_tail + usable) % cap;
    _length += usable;
    return true;
  }

  /// Reads up to [maxBytes] (aligned down to even PCM16LE sample boundaries).
  Uint8List read(int maxBytes) {
    final aligned = maxBytes - (maxBytes % 2);
    if (aligned <= 0 || _length == 0) return Uint8List(0);
    final take = min(aligned, _length);
    final out = Uint8List(take);
    final cap = _buf.length;
    final first = min(take, cap - _head);
    out.setRange(0, first, _buf, _head);
    if (first < take) {
      out.setRange(first, take, _buf, 0);
    }
    _head = (_head + take) % cap;
    _length -= take;
    return out;
  }

  /// Zeroes backing memory to scrub residual voice data on abort/teardown.
  void clearAndZero() {
    _buf.fillRange(0, _buf.length, 0);
    _head = 0;
    _tail = 0;
    _length = 0;
  }
}

/// Bounded sample-unit Token Bucket enforcing <= 1.0x real-time uplink pacing
/// (Codex P0-5):
/// - Waits for 100ms prebuffer (unless [turnComplete] is true).
/// - Grants a single 80ms initial credit once per turn.
/// - Advances monotonic clock on EVERY tick (including empty/no-send ticks).
/// - Never borrows credit or accumulates catch-up bursts during empty queues.
class UplinkTokenBucket {
  UplinkTokenBucket({
    required this.sampleRateHz,
    this.prebufferMs = speakPrebufferMs,
    this.initialCreditMs = speakNominalFrameMs,
    this.maxCreditMs = speakMaxFrameMs,
    this.minFrameMs = speakMinFrameMs,
  }) : assert(sampleRateHz == 8000 || sampleRateHz == 16000);

  final int sampleRateHz;
  final int prebufferMs;
  final int initialCreditMs;
  final int maxCreditMs;
  final int minFrameMs;

  bool _primed = false;
  bool _hadQueuedData = false;
  int _lastClockMs = 0;
  double _creditSamples = 0;

  bool get isPrimed => _primed;

  /// Re-anchors the monotonic clock when the queue transitions empty -> non-empty
  /// so time elapsed while idle cannot accumulate catch-up credit (Codex R2 P1-4).
  void onQueueBecameNonEmpty(int nowMs) {
    if (_primed && !_hadQueuedData) {
      _hadQueuedData = true;
      _lastClockMs = nowMs;
      _creditSamples = 0;
    }
  }

  void reset() {
    _primed = false;
    _hadQueuedData = false;
    _lastClockMs = 0;
    _creditSamples = 0;
  }

  /// Returns exact even byte count to dequeue and send now (`0` means hold).
  int takeAllowedBytes({
    required int nowMs,
    required int queuedBytes,
    required int maxFrameBytes,
    required bool turnComplete,
  }) {
    final queuedSamples = queuedBytes ~/ 2;
    final maxSamples = maxFrameBytes ~/ 2;
    final prebufferSamples = (sampleRateHz * prebufferMs) ~/ 1000;
    final maxCreditSamples = (sampleRateHz * maxCreditMs) / 1000.0;
    final minSamples = (sampleRateHz * minFrameMs) ~/ 1000;

    if (!_primed) {
      _lastClockMs = nowMs;
      if (queuedSamples <= 0) return 0;
      if (!turnComplete && queuedSamples < prebufferSamples) return 0;
      _primed = true;
      _hadQueuedData = true;
      _creditSamples = (sampleRateHz * initialCreditMs) / 1000.0;
    } else {
      final elapsedMs = max(0, nowMs - _lastClockMs);
      _lastClockMs = nowMs;
      if (queuedSamples <= 0) {
        // Prevent accumulating catch-up credit during empty-queue stalls.
        _creditSamples = 0;
        _hadQueuedData = false;
        return 0;
      }
      if (!_hadQueuedData) {
        // Re-anchor clock on empty -> non-empty transitions so idle stalls
        // cannot accumulate catch-up credit (Codex R2 P1-4).
        _hadQueuedData = true;
        _creditSamples = 0;
        return 0;
      }
      _creditSamples = min(
        _creditSamples + (elapsedMs * sampleRateHz) / 1000.0,
        maxCreditSamples,
      );
    }

    final available = min(_creditSamples.floor(), min(queuedSamples, maxSamples));
    if (available <= 0) return 0;
    final isTail = turnComplete && available == queuedSamples;
    if (!isTail && available < minSamples) return 0;
    // Immediately wipe residual credit when a dequeue drains the queue so a
    // mid-turn refill cannot burst using historical credit (Codex R1 P1-2).
    if (available == queuedSamples) {
      _creditSamples = 0;
      _hadQueuedData = false;
    } else {
      _creditSamples -= available;
    }
    return available * 2;
  }
}

/// Zeroes a temporary list in place and returns its length.
int zeroUint8List(Uint8List buf) {
  buf.fillRange(0, buf.length, 0);
  return buf.length;
}

/// Per-engine FIFO serializer for `drainMicPcm` so exchange reads, FIFO
/// scrubs, and PTT tail cutoffs never overlap or reorder (Codex R3 P0-2 / R4 P1).
/// - Caller [timeout] covers BOTH queue wait and execution.
/// - `_tail` stays held until an invoked `op()` actually settles, so a timed-out
///   native Future can never overlap a subsequent drain.
/// - `onStarted` runs inside `try/finally` so callback throws never deadlock `_tail`.
class MicDrainSerializer {
  static const int maxQueued = 4;
  final List<void Function()> _resetRejectors = <void Function()>[];
  Future<void>? _tail;
  int _seq = 0;
  int _queued = 0;
  int _epoch = 0;
  bool _activeTimedOut = false;

  int get latestSeq => _seq;

  /// Clears poisoned state and immediately fails pending/queued callers after
  /// an engine session close/reset (Codex R5 P1-1 / R6 P1-2).
  void reset() {
    final rejectors = List<void Function()>.from(_resetRejectors);
    _resetRejectors.clear();
    _epoch++;
    _tail = null;
    _queued = 0;
    _activeTimedOut = false;
    for (final reject in rejectors) {
      reject();
    }
  }

  Future<T> runSerialized<T>(
    Future<T> Function() op, {
    Duration? timeout,
    void Function(int seq)? onStarted,
  }) {
    if (_activeTimedOut || _queued >= maxQueued) {
      return Future<T>.error(
        TimeoutException('Mic drain busy or timed out', timeout),
      );
    }
    final completer = Completer<T>();
    final prev = _tail;
    final settled = Completer<void>();
    final myEpoch = _epoch;
    _tail = settled.future;
    _queued++;
    var started = false;
    var timedOut = false;
    Timer? deadlineTimer;
    void onReset() {
      deadlineTimer?.cancel();
      if (!completer.isCompleted) {
        completer.completeError(StateError('Mic drain serializer reset'));
      }
    }

    _resetRejectors.add(onReset);
    if (timeout != null) {
      deadlineTimer = Timer(timeout, () {
        timedOut = true;
        if (started && myEpoch == _epoch) _activeTimedOut = true;
        if (!completer.isCompleted) {
          completer.completeError(
            TimeoutException('Mic drain timed out', timeout),
          );
        }
      });
    }
    void finishSlot() {
      deadlineTimer?.cancel();
      _resetRejectors.remove(onReset);
      if (myEpoch == _epoch && identical(_tail, settled.future)) _tail = null;
      if (!settled.isCompleted) settled.complete();
    }

    void start() async {
      if (myEpoch == _epoch && _queued > 0) _queued--;
      if (timedOut || myEpoch != _epoch) {
        if (!completer.isCompleted) {
          completer.completeError(StateError('Mic drain serializer reset'));
        }
        finishSlot();
        return;
      }
      try {
        started = true;
        final mySeq = ++_seq;
        onStarted?.call(mySeq);
        final res = await op();
        if (myEpoch != _epoch || completer.isCompleted) {
          if (res is Uint8List) zeroUint8List(res);
          if (!completer.isCompleted) {
            completer.completeError(StateError('Mic drain serializer reset'));
          }
        } else {
          completer.complete(res);
        }
      } on Object catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      } finally {
        if (myEpoch == _epoch) _activeTimedOut = false;
        finishSlot();
      }
    }

    if (prev == null) {
      start();
    } else {
      prev.whenComplete(start);
    }
    return completer.future;
  }
}

final Expando<MicDrainSerializer> _micDrainSerializers =
    Expando<MicDrainSerializer>('u30_mic_drain');

MicDrainSerializer micDrainSerializerFor(VoiceAudioEngine engine) =>
    _micDrainSerializers[engine] ??= MicDrainSerializer();

/// Drains the native mic FIFO in a bounded, wall-clock-timed loop until an
/// empty chunk confirms the queue is clear, zeroing every discarded byte
/// (Codex R2 P0-1 / R3 P1-3 / R4 P1-2 / R5 P1-2).
Future<bool> scrubNativeMicFifoBounded({
  required Future<Uint8List> Function(int maxBytes) drain,
  required int sampleRateHz,
  MicDrainSerializer? serializer,
  bool Function()? shouldContinue,
  int maxIterations = 16,
  Duration perCallTimeout = const Duration(milliseconds: 400),
  Duration maxTotalDuration = const Duration(milliseconds: 1200),
}) async {
  final chunkCap = (sampleRateHz ~/ 5) * 2;
  final sw = Stopwatch()..start();
  for (var i = 0; i < maxIterations; i++) {
    if (shouldContinue != null && !shouldContinue()) return false;
    final remaining = maxTotalDuration - sw.elapsed;
    if (remaining <= Duration.zero) return false;
    final callTimeout = remaining < perCallTimeout ? remaining : perCallTimeout;
    try {
      final Uint8List chunk;
      if (serializer != null) {
        chunk = await serializer.runSerialized(() {
          if (shouldContinue != null && !shouldContinue()) {
            throw StateError('scrub cancelled');
          }
          return drain(chunkCap);
        }, timeout: callTimeout);
      } else {
        if (shouldContinue != null && !shouldContinue()) return false;
        chunk = await drain(chunkCap).timeout(callTimeout);
      }
      if (chunk.isEmpty) return true;
      zeroUint8List(chunk);
    } on Object {
      return false;
    }
  }
  return false;
}

int _safeSplitEnd(String s, int start, int maxLen) {
  var end = min(s.length, start + maxLen);
  if (end < s.length &&
      end > start &&
      (s.codeUnitAt(end - 1) & 0xFC00) == 0xD800 &&
      (s.codeUnitAt(end) & 0xFC00) == 0xDC00) {
    end--;
  }
  return end;
}

/// Losslessly appends a transcript chunk with UTF-16 surrogate-pair-safe
/// splitting into bounded `<= maxChars` bubbles (capped at [maxBubbles]).
({List<BilingualBubble> bubbles, bool currentTurnHasBubble})
    appendSpeakBubbleChunk({
  required List<BilingualBubble> existingBubbles,
  required bool currentTurnHasBubble,
  required bool isOriginal,
  required String chunk,
  required String langPair,
  required int turnId,
  required int timestampMs,
  required String Function() nextId,
  int maxChars = 2000,
  int maxBubbles = BilingualSpeakState.maxBubbles,
}) {
  if (chunk.isEmpty) {
    return (bubbles: existingBubbles, currentTurnHasBubble: currentTurnHasBubble);
  }
  final list = List<BilingualBubble>.from(existingBubbles);
  var open = currentTurnHasBubble;
  var offset = 0;
  while (offset < chunk.length) {
    final prev = (open && list.isNotEmpty && !list.last.finalized) ? list.last : null;
    if (prev != null) {
      final existing = isOriginal ? prev.originalText : prev.translatedText;
      final avail = maxChars - existing.length;
      if (avail > 0) {
        final end = _safeSplitEnd(chunk, offset, avail);
        if (end > offset) {
          final part = chunk.substring(offset, end);
          final joined = existing.isEmpty ? part : '$existing$part';
          final doneHere = end < chunk.length;
          list[list.length - 1] = isOriginal
              ? prev.copyWith(originalText: joined, finalized: doneHere)
              : prev.copyWith(translatedText: joined, finalized: doneHere);
          offset = end;
          continue;
        }
      }
      list[list.length - 1] = prev.copyWith(finalized: true);
    }
    final end = _safeSplitEnd(chunk, offset, maxChars);
    final piece = chunk.substring(offset, end);
    final hasMore = end < chunk.length;
    open = !hasMore;
    list.add(
      BilingualBubble(
        id: nextId(),
        turnId: turnId,
        isPeer: false,
        langPair: langPair,
        originalText: isOriginal ? piece : '',
        translatedText: isOriginal ? '' : piece,
        timestampMs: timestampMs,
        finalized: hasMore,
      ),
    );
    offset = end;
  }
  if (list.length > maxBubbles) {
    list.removeRange(0, list.length - maxBubbles);
  }
  return (bubbles: List<BilingualBubble>.unmodifiable(list), currentTurnHasBubble: open);
}

/// Aligns Flutter `PointerEvent.timeStamp` onto `MonotonicClock.elapsedMs`.
/// When `sameTimeline` is true (`dev.Timeline.now` sharing the kernel clock),
/// timestamps align with ZERO positive bias and single out-of-range outliers
/// are rejected without degrading future observations.
class PointerClockCalibrator {
  static const int _sameTimelineMinObsMs = -5;
  static const int _sameTimelineMaxObsMs = 30000;
  static const int _skewThresholdMs = 10000;
  static const int _skewConfirmGapMs = 1000;
  int? _minOffsetMs, _firstSkewClockMs;
  int? get minOffsetMs => _minOffsetMs;

  bool _isValidSameTimeline(int eventTsMs, int clockNowMs) {
    if (eventTsMs < 0) return false;
    if (eventTsMs == 0 && clockNowMs > _sameTimelineMaxObsMs) return false;
    final obs = clockNowMs - eventTsMs;
    return obs >= _sameTimelineMinObsMs && obs <= _sameTimelineMaxObsMs;
  }

  void observe(int eventTsMs, int clockNowMs, {bool sameTimeline = false}) {
    if (sameTimeline || eventTsMs < 0) return;
    final obs = clockNowMs - eventTsMs;
    final cur = _minOffsetMs;
    if (cur == null || obs < cur) { _minOffsetMs = obs; _firstSkewClockMs = null; return; }
    if (obs - cur <= _skewThresholdMs) { _firstSkewClockMs = null; return; }
    final first = _firstSkewClockMs;
    if (first == null) { _firstSkewClockMs = clockNowMs; return; }
    if (clockNowMs - first >= _skewConfirmGapMs) { _minOffsetMs = obs; _firstSkewClockMs = null; }
  }

  int? alignOrNull(int eventTsMs, int clockNowMs, {bool sameTimeline = false}) {
    if (sameTimeline) return _isValidSameTimeline(eventTsMs, clockNowMs) ? min(clockNowMs, eventTsMs) : null;
    if (eventTsMs < 0) return null;
    observe(eventTsMs, clockNowMs, sameTimeline: false);
    final off = _minOffsetMs;
    return off == null ? null : min(clockNowMs, eventTsMs + off);
  }

  int align(int eventTsMs, int clockNowMs, {bool sameTimeline = false}) =>
      alignOrNull(eventTsMs, clockNowMs, sameTimeline: sameTimeline) ?? clockNowMs;

  int project(int eventTsMs, int upperBoundMs, {bool sameTimeline = false}) {
    if (eventTsMs < 0) return upperBoundMs;
    if (sameTimeline) return _isValidSameTimeline(eventTsMs, upperBoundMs) ? min(upperBoundMs, eventTsMs) : upperBoundMs;
    final off = _minOffsetMs;
    return off == null ? upperBoundMs : min(upperBoundMs, eventTsMs + off);
  }
}
