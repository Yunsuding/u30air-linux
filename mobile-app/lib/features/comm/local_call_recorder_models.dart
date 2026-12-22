import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

const int kMaxCallRecordingSeconds = 30 * 60;
const int kMaxSavedCallRecordings = 50;

/// Resolves a persistent app-private directory isolated from `u30air_rec_priv`
/// so temporary playback sweeps never delete saved call recordings.
final Provider<Directory> localCallRecordingsDirProvider = Provider<Directory>(
  (ref) {
    final sep = Platform.pathSeparator;
    final parent = Directory.systemTemp.parent.path;
    final androidOhosFiles = Directory('$parent${sep}files');
    if (androidOhosFiles.existsSync()) {
      return Directory('${androidOhosFiles.path}${sep}u30air_call_recs');
    }
    final iosDocs = Directory('$parent${sep}Documents');
    if (iosDocs.existsSync()) {
      return Directory('${iosDocs.path}${sep}u30air_call_recs');
    }
    return Directory('${Directory.systemTemp.path}${sep}u30air_call_recs');
  },
);

/// Mixes little-endian mono PCM16 uplink and downlink frames using saturating addition.
Uint8List mixPcm16Le(Uint8List? uplink, Uint8List? downlink) {
  final upLen = (uplink?.length ?? 0) & ~1;
  final downLen = (downlink?.length ?? 0) & ~1;
  final outLen = max(upLen, downLen);
  if (outLen <= 0) return Uint8List(0);
  final out = Uint8List(outLen);
  final outData = ByteData.sublistView(out);
  final upData = upLen > 0 ? ByteData.sublistView(uplink!, 0, upLen) : null;
  final downData =
      downLen > 0 ? ByteData.sublistView(downlink!, 0, downLen) : null;
  for (var i = 0; i < outLen; i += 2) {
    final u = (upData != null && i < upLen) ? upData.getInt16(i, Endian.little) : 0;
    final d =
        (downData != null && i < downLen) ? downData.getInt16(i, Endian.little) : 0;
    var mixed = u + d;
    if (mixed > 32767) mixed = 32767;
    if (mixed < -32768) mixed = -32768;
    outData.setInt16(i, mixed, Endian.little);
  }
  return out;
}

/// Builds a canonical 44-byte RIFF/WAVE PCM16LE mono header.
Uint8List buildWavHeader({required int sampleRate, required int dataBytes}) {
  final bytes = Uint8List(44);
  final h = ByteData.sublistView(bytes);
  final clampedData = dataBytes < 0 ? 0 : dataBytes;
  bytes[0] = 0x52; // R
  bytes[1] = 0x49; // I
  bytes[2] = 0x46; // F
  bytes[3] = 0x46; // F
  h.setUint32(4, 36 + clampedData, Endian.little);
  bytes[8] = 0x57; // W
  bytes[9] = 0x41; // A
  bytes[10] = 0x56; // V
  bytes[11] = 0x45; // E
  bytes[12] = 0x66; // f
  bytes[13] = 0x6D; // m
  bytes[14] = 0x74; // t
  bytes[15] = 0x20; // ' '
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, 1, Endian.little);
  h.setUint32(24, sampleRate, Endian.little);
  h.setUint32(28, sampleRate * 2, Endian.little);
  h.setUint16(32, 2, Endian.little);
  h.setUint16(34, 16, Endian.little);
  bytes[36] = 0x64; // d
  bytes[37] = 0x61; // a
  bytes[38] = 0x74; // t
  bytes[39] = 0x61; // a
  h.setUint32(40, clampedData, Endian.little);
  return bytes;
}

String formatCallDuration(int seconds) {
  final safe = seconds < 0 ? 0 : seconds;
  final m = (safe ~/ 60).toString().padLeft(2, '0');
  final s = (safe % 60).toString().padLeft(2, '0');
  return '$m:$s';
}

class LocalCallRecordingMeta {
  const LocalCallRecordingMeta({
    required this.id,
    required this.fileName,
    required this.filePath,
    required this.peer,
    required this.lineLabel,
    required this.sampleRate,
    required this.durationSec,
    required this.sizeBytes,
    required this.createdAtIso,
  });

  final String id;
  final String fileName;
  final String filePath;
  final String peer;
  final String lineLabel;
  final int sampleRate;
  final int durationSec;
  final int sizeBytes;
  final String createdAtIso;

  Map<String, dynamic> toJson() => {
        'id': id,
        'file_name': fileName,
        'peer': peer,
        'line_label': lineLabel,
        'sample_rate': sampleRate,
        'duration_sec': durationSec,
        'size_bytes': sizeBytes,
        'created_at': createdAtIso,
      };

  static LocalCallRecordingMeta? fromJson(
    Map<String, dynamic> json,
    Directory dir,
  ) {
    final id = json['id']?.toString().trim() ?? '';
    final fileName = json['file_name']?.toString().trim() ?? '';
    if (id.isEmpty ||
        fileName.isEmpty ||
        fileName.contains('/') ||
        fileName.contains('\\') ||
        fileName.contains('..') ||
        !fileName.toLowerCase().endsWith('.wav')) {
      return null;
    }
    final rate = (json['sample_rate'] as num?)?.toInt() ?? 8000;
    final dur = (json['duration_sec'] as num?)?.toInt() ?? 0;
    final size = (json['size_bytes'] as num?)?.toInt() ?? 0;
    return LocalCallRecordingMeta(
      id: id,
      fileName: fileName,
      filePath: '${dir.path}${Platform.pathSeparator}$fileName',
      peer: json['peer']?.toString() ?? '',
      lineLabel: json['line_label']?.toString() ?? '',
      sampleRate: rate > 0 ? rate : 8000,
      durationSec: dur < 0 ? 0 : dur,
      sizeBytes: size < 0 ? 0 : size,
      createdAtIso: json['created_at']?.toString() ?? '',
    );
  }
}

class LocalCallRecorderState {
  const LocalCallRecorderState({
    this.isRecording = false,
    this.busy = false,
    this.callId = '',
    this.peer = '',
    this.lineLabel = '',
    this.sampleRate = 0,
    this.elapsedSec = 0,
    this.dataBytes = 0,
    this.items = const [],
    this.error,
    this.notice,
  });

  final bool isRecording;
  final bool busy;
  final String callId;
  final String peer;
  final String lineLabel;
  final int sampleRate;
  final int elapsedSec;
  final int dataBytes;
  final List<LocalCallRecordingMeta> items;
  final String? error;
  final String? notice;

  LocalCallRecorderState copyWith({
    bool? isRecording,
    bool? busy,
    String? callId,
    String? peer,
    String? lineLabel,
    int? sampleRate,
    int? elapsedSec,
    int? dataBytes,
    List<LocalCallRecordingMeta>? items,
    String? error,
    String? notice,
    bool clearError = false,
    bool clearNotice = false,
  }) {
    return LocalCallRecorderState(
      isRecording: isRecording ?? this.isRecording,
      busy: busy ?? this.busy,
      callId: callId ?? this.callId,
      peer: peer ?? this.peer,
      lineLabel: lineLabel ?? this.lineLabel,
      sampleRate: sampleRate ?? this.sampleRate,
      elapsedSec: elapsedSec ?? this.elapsedSec,
      dataBytes: dataBytes ?? this.dataBytes,
      items: items ?? this.items,
      error: clearError ? null : (error ?? this.error),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}
