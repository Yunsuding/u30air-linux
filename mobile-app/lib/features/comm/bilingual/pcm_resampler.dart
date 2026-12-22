import 'dart:math';
import 'dart:typed_data';

/// Stateful pure-Dart PCM16LE resampler with Hamming-windowed sinc low-pass FIR
/// anti-aliasing for 24kHz -> 8kHz (3:1) and 24kHz -> 16kHz (3:2) downsampling.
/// Maintains delay line and integer phase across arbitrary chunk boundaries.
class PcmResampler {
  PcmResampler({required this.inputRate, required this.outputRate}) {
    if (inputRate == 24000 && outputRate == 8000) {
      _fir = _buildLowpassFir(taps: 15, cutoffNormalized: 3400.0 / 24000.0);
      _history = Float64List(_fir!.length);
    } else if (inputRate == 24000 && outputRate == 16000) {
      _fir = _buildLowpassFir(taps: 15, cutoffNormalized: 7000.0 / 24000.0);
      _history = Float64List(_fir!.length);
    } else if ((inputRate == 8000 && outputRate == 16000) ||
        inputRate == outputRate) {
      _fir = null;
      _history = Float64List(0);
    } else {
      throw ArgumentError('Unsupported PCM rate pair: $inputRate -> $outputRate');
    }
  }

  final int inputRate;
  final int outputRate;

  late final Float64List? _fir;
  late final Float64List _history;
  int _histPos = 0;
  int _phase = 0;
  bool _hasPrev = false;
  int _prevSample = 0;
  double _prevFiltered = 0.0;

  static Float64List _buildLowpassFir({
    required int taps,
    required double cutoffNormalized,
  }) {
    final h = Float64List(taps);
    final mid = (taps - 1) / 2.0;
    var sum = 0.0;
    for (var i = 0; i < taps; i++) {
      final n = i - mid;
      final sinc = n == 0.0
          ? 2.0 * cutoffNormalized
          : sin(2.0 * pi * cutoffNormalized * n) / (pi * n);
      final win = 0.54 - 0.46 * cos((2.0 * pi * i) / (taps - 1));
      final v = sinc * win;
      h[i] = v;
      sum += v;
    }
    for (var i = 0; i < taps; i++) {
      h[i] /= sum;
    }
    return h;
  }

  Uint8List process(Uint8List pcm16Le) {
    final usable = pcm16Le.length - (pcm16Le.length % 2);
    if (usable <= 0) return Uint8List(0);
    final samples = usable ~/ 2;
    final inData =
        ByteData.sublistView(pcm16Le, 0, usable);

    if (inputRate == outputRate) {
      return Uint8List.fromList(pcm16Le.sublist(0, usable));
    }

    if (inputRate == 8000 && outputRate == 16000) {
      return _upsample2x(inData, samples);
    }

    if (inputRate == 24000 && outputRate == 8000) {
      return _downsample3to1(inData, samples);
    }

    return _downsample3to2(inData, samples);
  }

  Uint8List _upsample2x(ByteData inData, int samples) {
    final outSamples = samples * 2;
    final out = Uint8List(outSamples * 2);
    final outData = ByteData.sublistView(out);
    var oi = 0;
    for (var i = 0; i < samples; i++) {
      final cur = inData.getInt16(i * 2, Endian.little);
      final mid = _hasPrev ? ((_prevSample + cur) ~/ 2) : cur;
      outData.setInt16(oi, _clamp16(mid), Endian.little);
      oi += 2;
      outData.setInt16(oi, _clamp16(cur), Endian.little);
      oi += 2;
      _prevSample = cur;
      _hasPrev = true;
    }
    return out;
  }

  double _pushAndFilter(int sample) {
    final fir = _fir!;
    final len = fir.length;
    _history[_histPos] = sample.toDouble();
    var acc = 0.0;
    var idx = _histPos;
    for (var k = 0; k < len; k++) {
      acc += fir[k] * _history[idx];
      idx--;
      if (idx < 0) idx = len - 1;
    }
    _histPos++;
    if (_histPos >= len) _histPos = 0;
    return acc;
  }

  Uint8List _downsample3to1(ByteData inData, int samples) {
    final outCap = (samples ~/ 3) + 1;
    final out = Uint8List(outCap * 2);
    final outData = ByteData.sublistView(out);
    var oi = 0;
    for (var i = 0; i < samples; i++) {
      final y = _pushAndFilter(inData.getInt16(i * 2, Endian.little));
      if (_phase == 0) {
        outData.setInt16(oi, _clamp16(y.round()), Endian.little);
        oi += 2;
      }
      _phase = (_phase + 1) % 3;
    }
    return oi == out.length ? out : Uint8List.sublistView(out, 0, oi);
  }

  Uint8List _downsample3to2(ByteData inData, int samples) {
    final outCap = ((samples * 2) ~/ 3) + 2;
    final out = Uint8List(outCap * 2);
    final outData = ByteData.sublistView(out);
    var oi = 0;
    for (var i = 0; i < samples; i++) {
      final y = _pushAndFilter(inData.getInt16(i * 2, Endian.little));
      if (_phase == 0) {
        outData.setInt16(oi, _clamp16(y.round()), Endian.little);
        oi += 2;
        _prevFiltered = y;
        _phase = 1;
      } else if (_phase == 1) {
        _prevFiltered = y;
        _phase = 2;
      } else {
        final interp = 0.5 * (_prevFiltered + y);
        outData.setInt16(oi, _clamp16(interp.round()), Endian.little);
        oi += 2;
        _phase = 0;
      }
    }
    return oi == out.length ? out : Uint8List.sublistView(out, 0, oi);
  }

  void reset() {
    if (_history.isNotEmpty) {
      _history.fillRange(0, _history.length, 0.0);
    }
    _histPos = 0;
    _phase = 0;
    _hasPrev = false;
    _prevSample = 0;
    _prevFiltered = 0.0;
  }
}

/// Even-aligned bounded circular PCM16LE buffer. Drops oldest bytes on overflow
/// and zeroes underlying memory explicitly on clear.
class BoundedPcmRingBuffer {
  BoundedPcmRingBuffer(int capacityBytes)
      : capacityBytes = capacityBytes - (capacityBytes % 2),
        _buf = Uint8List(capacityBytes - (capacityBytes % 2)) {
    if (this.capacityBytes <= 0) {
      throw ArgumentError.value(capacityBytes, 'capacityBytes', 'must be >= 2');
    }
  }

  final int capacityBytes;
  final Uint8List _buf;
  int _head = 0;
  int _tail = 0;
  int _length = 0;

  int get bufferedBytes => _length;
  bool get isEmpty => _length == 0;

  /// Writes PCM bytes, dropping oldest samples if overflowing. Returns dropped bytes.
  int write(Uint8List data) {
    final usable = data.length - (data.length % 2);
    if (usable <= 0) return 0;

    var srcStart = 0;
    var dropped = 0;
    if (usable >= capacityBytes) {
      dropped += _length + (usable - capacityBytes);
      _head = 0;
      _tail = 0;
      _length = 0;
      srcStart = usable - capacityBytes;
    } else if (_length + usable > capacityBytes) {
      final overflow = (_length + usable) - capacityBytes;
      final alignedOverflow = overflow + (overflow % 2);
      final drop = min(alignedOverflow, _length);
      _head = (_head + drop) % capacityBytes;
      _length -= drop;
      dropped += drop;
    }

    final toCopy = usable - srcStart;
    final first = min(toCopy, capacityBytes - _tail);
    _buf.setRange(_tail, _tail + first, data, srcStart);
    final rem = toCopy - first;
    if (rem > 0) {
      _buf.setRange(0, rem, data, srcStart + first);
    }
    _tail = (_tail + toCopy) % capacityBytes;
    _length += toCopy;
    return dropped;
  }

  Uint8List read(int maxBytes) {
    final aligned = maxBytes - (maxBytes % 2);
    if (aligned <= 0 || _length == 0) return Uint8List(0);
    final take = min(aligned, _length);
    final out = Uint8List(take);
    final first = min(take, capacityBytes - _head);
    out.setRange(0, first, _buf, _head);
    final rem = take - first;
    if (rem > 0) {
      out.setRange(first, take, _buf, 0);
    }
    _head = (_head + take) % capacityBytes;
    _length -= take;
    return out;
  }

  void clearAndZero() {
    _buf.fillRange(0, _buf.length, 0);
    _head = 0;
    _tail = 0;
    _length = 0;
  }
}

/// Mixes raw peer PCM and translated whisper PCM into a brand-new buffer
/// (never mutates raw peer bytes) with smooth gain ramping and int16 clamping.
class DuckingPcmMixer {
  DuckingPcmMixer({required int sampleRateHz})
      : _rampStepPerSample = 1.0 / max(1.0, sampleRateHz * 0.020);

  final double _rampStepPerSample;
  double _currentRawGain = 1.0;

  Uint8List mix({
    required Uint8List rawPeerPcm,
    required Uint8List whisperPcm,
    required double duckingRatio,
  }) {
    final rawLen = rawPeerPcm.length - (rawPeerPcm.length % 2);
    final whLen = whisperPcm.length - (whisperPcm.length % 2);
    final outLen = max(rawLen, whLen);
    if (outLen <= 0) return Uint8List(0);

    final out = Uint8List(outLen);
    final outData = ByteData.sublistView(out);
    final rawData = rawLen > 0 ? ByteData.sublistView(rawPeerPcm, 0, rawLen) : null;
    final whData = whLen > 0 ? ByteData.sublistView(whisperPcm, 0, whLen) : null;
    final targetDuck = duckingRatio.clamp(0.10, 0.50);
    final samples = outLen ~/ 2;

    for (var i = 0; i < samples; i++) {
      final hasWhisper = whData != null && (i * 2 + 1) < whLen;
      final targetGain = hasWhisper ? targetDuck : 1.0;
      if (_currentRawGain < targetGain) {
        _currentRawGain = min(targetGain, _currentRawGain + _rampStepPerSample);
      } else if (_currentRawGain > targetGain) {
        _currentRawGain = max(targetGain, _currentRawGain - _rampStepPerSample);
      }
      final gRaw = _currentRawGain;
      final gWhisper = hasWhisper ? (1.0 - gRaw) : 0.0;
      final rawSample = (rawData != null && (i * 2 + 1) < rawLen)
          ? rawData.getInt16(i * 2, Endian.little).toDouble()
          : 0.0;
      final whSample = hasWhisper
          ? whData.getInt16(i * 2, Endian.little).toDouble()
          : 0.0;
      final mixed = (rawSample * gRaw + whSample * gWhisper).round();
      outData.setInt16(i * 2, _clamp16(mixed), Endian.little);
    }
    return out;
  }

  void reset() {
    _currentRawGain = 1.0;
  }
}

int _clamp16(int value) {
  if (value > 32767) return 32767;
  if (value < -32768) return -32768;
  return value;
}
