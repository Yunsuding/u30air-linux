import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import 'local_call_recorder_models.dart';
import 'vowifi_audio_session.dart';

export 'local_call_recorder_models.dart';

final NotifierProvider<LocalCallRecorderController, LocalCallRecorderState>
    localCallRecorderProvider =
    NotifierProvider<LocalCallRecorderController, LocalCallRecorderState>(
  LocalCallRecorderController.new,
);

Future<void> _bestEffortDelete(File? file) async {
  if (file == null) return;
  try {
    await file.delete();
  } on FileSystemException {
    // Best-effort cleanup; file may already be gone.
  }
}

class LocalCallRecorderController extends Notifier<LocalCallRecorderState> {
  static final Random _rng = Random();
  late Directory _dir;
  Future<void> _ioTail = Future<void>.value();
  Timer? _timer;
  RandomAccessFile? _handle;
  File? _partFile;
  String _activeId = '', _activeFileName = '', _activePeer = '';
  String _activeLineLabel = '', _activeCreatedIso = '', _activeDeviceId = '';
  int _activeEpoch = 0, _activeRate = 0, _activeDataBytes = 0, _recGen = 0;
  bool _disposed = false, _autoStopTriggered = false, _acceptingFrames = false;

  File get _indexFile => File('${_dir.path}${Platform.pathSeparator}index.json');

  @override
  LocalCallRecorderState build() {
    _disposed = false;
    _dir = ref.read(localCallRecordingsDirProvider);
    ref.listen<VoWifiAudioState>(vowifiAudioProvider, (_, next) {
      if (!state.isRecording) return;
      final stopped = !next.isActive;
      final switched = next.callId != state.callId;
      final rateChanged = next.rate > 0 && next.rate != state.sampleRate;
      if (stopped || switched || rateChanged) {
        final msg = switched
            ? '通话已切换，已自动保存录音'
            : (rateChanged ? '采样率变化，已自动保存录音' : '语音已断开，已自动保存录音');
        unawaited(stopAndFinalize(reason: msg));
      }
    });
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changed = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changed && state.isRecording) {
        unawaited(stopAndFinalize(reason: '设备会话已变化，已自动保存录音'));
      }
    });
    ref.onDispose(_onDispose);
    _enqueue(_bootstrap);
    return const LocalCallRecorderState();
  }

  void _onDispose() {
    _disposed = true;
    _recGen++;
    _timer?.cancel();
    _timer = null;
    final raf = _handle;
    final part = _partFile;
    final id = _activeId, fn = _activeFileName, peer = _activePeer;
    final line = _activeLineLabel, iso = _activeCreatedIso;
    final rate = _activeRate, bytes = _activeDataBytes;
    _clearHandleRefs();
    if (raf != null) {
      _enqueue(() => _finalizeHandle(
            handle: raf,
            partFile: part,
            id: id,
            fileName: fn,
            peer: peer,
            lineLabel: line,
            sampleRate: rate,
            dataBytes: bytes,
            createdIso: iso,
            discardIfEmpty: bytes == 0,
          ));
    }
  }

  void _clearHandleRefs() {
    _handle = null;
    _partFile = null;
    _activeId = '';
    _activeFileName = '';
    _activePeer = '';
    _activeLineLabel = '';
    _activeCreatedIso = '';
    _activeDeviceId = '';
    _activeEpoch = 0;
    _activeRate = 0;
    _activeDataBytes = 0;
    _autoStopTriggered = false;
    _acceptingFrames = false;
  }

  Future<T> _enqueue<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    final prev = _ioTail;
    _ioTail = prev.then((_) async {
      try {
        completer.complete(await op());
      } on Object catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<void> _bootstrap() async {
    try {
      await _dir.create(recursive: true);
      await for (final entry in _dir.list(followLinks: false)) {
        if (entry is File &&
            (entry.path.endsWith('.wav.part') ||
                entry.path.endsWith('index.json.tmp'))) {
          await _bestEffortDelete(entry);
        }
      }
      final loaded = await _readIndex();
      if (!_disposed) state = state.copyWith(items: loaded);
    } on FileSystemException {
      // Directory unavailable on restricted environments; stay empty cleanly.
    }
  }

  Future<List<LocalCallRecordingMeta>> _readIndex() async {
    try {
      if (!await _indexFile.exists()) return const [];
      final decoded = jsonDecode(await _indexFile.readAsString());
      if (decoded is! List) return const [];
      final out = <LocalCallRecordingMeta>[];
      var pruned = false;
      for (final row in decoded) {
        if (row is! Map) {
          pruned = true;
          continue;
        }
        final item = LocalCallRecordingMeta.fromJson(
          Map<String, dynamic>.from(row),
          _dir,
        );
        if (item == null || !await File(item.filePath).exists()) {
          pruned = true;
          continue;
        }
        out.add(item);
      }
      if (pruned) await _writeIndex(out);
      return out;
    } on Object {
      return const [];
    }
  }

  Future<void> _writeIndex(List<LocalCallRecordingMeta> list) async {
    await _dir.create(recursive: true);
    final tmp = File('${_indexFile.path}.tmp');
    await tmp.writeAsString(
      jsonEncode(list.map((e) => e.toJson()).toList()),
      flush: true,
    );
    await tmp.rename(_indexFile.path);
  }

  Future<({bool ok, String message})> startRecording({
    required String callId,
    required String peer,
    required String lineLabel,
    required int sampleRate,
    required String deviceId,
    required int epoch,
  }) async {
    if (_disposed) return (ok: false, message: '录音器已释放');
    if (sampleRate != 8000 && sampleRate != 16000) {
      return (ok: false, message: '暂不支持当前通话采样率（$sampleRate Hz）');
    }
    if (callId.trim().isEmpty) return (ok: false, message: '缺少有效通话标识');
    if (state.isRecording) {
      if (state.callId == callId) return (ok: true, message: '当前已在录音中');
      await stopAndFinalize(reason: '已结束上一路录音');
    }
    final gen = ++_recGen;
    _acceptingFrames = true;
    final ts = DateTime.now().toUtc();
    final randHex =
        List.generate(6, (_) => _rng.nextInt(16).toRadixString(16)).join();
    final id = 'rec_${ts.millisecondsSinceEpoch}_$randHex';
    final fileName = '$id.wav';
    final partFile = File('${_dir.path}${Platform.pathSeparator}$fileName.part');
    final safePeer = peer.trim().isNotEmpty ? peer.trim() : '未知号码';

    state = state.copyWith(
      isRecording: true,
      busy: true,
      callId: callId,
      peer: safePeer,
      lineLabel: lineLabel.trim(),
      sampleRate: sampleRate,
      elapsedSec: 0,
      dataBytes: 0,
      clearError: true,
      clearNotice: true,
    );

    try {
      await _enqueue(() async {
        if (_disposed || gen != _recGen) return;
        await _dir.create(recursive: true);
        final raf = await partFile.open(mode: FileMode.write);
        try {
          await raf.writeFrom(buildWavHeader(sampleRate: sampleRate, dataBytes: 0));
        } on Object {
          await raf.close();
          await _bestEffortDelete(partFile);
          rethrow;
        }
        if (_disposed || gen != _recGen || !_acceptingFrames) {
          await raf.close();
          await _bestEffortDelete(partFile);
          return;
        }
        _handle = raf;
        _partFile = partFile;
        _activeId = id;
        _activeFileName = fileName;
        _activePeer = safePeer;
        _activeLineLabel = lineLabel.trim();
        _activeCreatedIso = ts.toIso8601String();
        _activeDeviceId = deviceId;
        _activeEpoch = epoch;
        _activeRate = sampleRate;
        _activeDataBytes = 0;
        _autoStopTriggered = false;
      });
    } on Object catch (e) {
      if (!_disposed && gen == _recGen) {
        _clearHandleRefs();
        state = state.copyWith(
          isRecording: false,
          busy: false,
          callId: '',
          peer: '',
          lineLabel: '',
          sampleRate: 0,
          elapsedSec: 0,
          dataBytes: 0,
          error: '无法创建本地录音文件：$e',
        );
      }
      return (ok: false, message: '无法开始录音：$e');
    }

    if (_disposed || gen != _recGen) return (ok: false, message: '录音已取消');
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed || gen != _recGen || !state.isRecording) return;
      final nextSec = state.elapsedSec + 1;
      state = state.copyWith(elapsedSec: nextSec);
      if (nextSec >= kMaxCallRecordingSeconds && !_autoStopTriggered) {
        _autoStopTriggered = true;
        unawaited(stopAndFinalize(reason: '已达单次 30 分钟上限，已自动保存'));
      }
    });
    state = state.copyWith(busy: false, notice: '已开始本地录音');
    return (ok: true, message: '已开始本地录音');
  }

  void appendFrame({
    required String callId,
    required int sampleRate,
    Uint8List? uplinkPcm,
    Uint8List? downlinkPcm,
  }) {
    if (_disposed || !_acceptingFrames || !state.isRecording || state.busy) return;
    if (callId != state.callId || sampleRate != state.sampleRate) return;
    final mixed = mixPcm16Le(uplinkPcm, downlinkPcm);
    if (mixed.isEmpty) return;
    final gen = _recGen;
    final maxBytes = kMaxCallRecordingSeconds * sampleRate * 2;
    unawaited(
      _enqueue(() async {
        final raf = _handle;
        if (_disposed || gen != _recGen || raf == null) return;
        final remaining = maxBytes - _activeDataBytes;
        if (remaining <= 0) {
          if (!_autoStopTriggered) {
            _autoStopTriggered = true;
            unawaited(stopAndFinalize(reason: '已达单次 30 分钟上限，已自动保存'));
          }
          return;
        }
        final writeLen = min(mixed.length, remaining & ~1);
        if (writeLen <= 0) return;
        await raf.writeFrom(
          writeLen == mixed.length
              ? mixed
              : Uint8List.sublistView(mixed, 0, writeLen),
        );
        _activeDataBytes += writeLen;
      }).catchError((Object e) {
        if (!_disposed && gen == _recGen) {
          unawaited(stopAndFinalize(reason: '写入录音失败，已停止：$e'));
        }
      }),
    );
  }

  Future<({bool ok, String message})> stopAndFinalize({
    String? reason,
    bool discardIfEmpty = false,
  }) async {
    _timer?.cancel();
    _timer = null;
    if (_disposed) return (ok: false, message: '录音器已释放');
    final hadRecording = state.isRecording || _handle != null || _acceptingFrames;
    _acceptingFrames = false;
    if (!hadRecording) return (ok: true, message: '当前未在录音');
    state = state.copyWith(
      isRecording: false,
      busy: true,
      callId: '',
      peer: '',
      lineLabel: '',
      sampleRate: 0,
      elapsedSec: 0,
      dataBytes: 0,
    );
    LocalCallRecordingMeta? saved;
    String? ioError;
    await _enqueue(() async {
      final raf = _handle, part = _partFile;
      final id = _activeId, fn = _activeFileName, peer = _activePeer;
      final line = _activeLineLabel, iso = _activeCreatedIso;
      final rate = _activeRate, bytes = _activeDataBytes;
      _clearHandleRefs();
      if (raf == null) return;
      try {
        saved = await _finalizeHandle(
          handle: raf,
          partFile: part,
          id: id,
          fileName: fn,
          peer: peer,
          lineLabel: line,
          sampleRate: rate,
          dataBytes: bytes,
          createdIso: iso,
          discardIfEmpty: discardIfEmpty || bytes == 0,
        );
      } on Object catch (e) {
        ioError = '$e';
      }
    });
    if (_disposed) return (ok: saved != null, message: reason ?? '已停止');
    if (ioError != null) {
      state = state.copyWith(busy: false, error: '保存录音失败：$ioError');
      return (ok: false, message: '保存录音失败：$ioError');
    }
    final refreshed = await _enqueue(_readIndex);
    if (_disposed) return (ok: saved != null, message: reason ?? '已停止');
    final msg = reason ??
        (saved != null
            ? '已保存本地录音（${formatCallDuration(saved!.durationSec)}）'
            : '未录到有效语音数据，已丢弃空文件');
    state = state.copyWith(
      busy: false,
      items: refreshed,
      notice: msg,
      clearError: true,
    );
    return (ok: true, message: msg);
  }

  Future<LocalCallRecordingMeta?> _finalizeHandle({
    required RandomAccessFile handle,
    required File? partFile,
    required String id,
    required String fileName,
    required String peer,
    required String lineLabel,
    required int sampleRate,
    required int dataBytes,
    required String createdIso,
    required bool discardIfEmpty,
  }) async {
    try {
      if (discardIfEmpty || dataBytes <= 0 || partFile == null) {
        await handle.close();
        await _bestEffortDelete(partFile);
        return null;
      }
      await handle.setPosition(0);
      await handle.writeFrom(
        buildWavHeader(sampleRate: sampleRate, dataBytes: dataBytes),
      );
      await handle.flush();
      await handle.close();
      final finalPath = '${_dir.path}${Platform.pathSeparator}$fileName';
      await partFile.rename(finalPath);
      final meta = LocalCallRecordingMeta(
        id: id,
        fileName: fileName,
        filePath: finalPath,
        peer: peer,
        lineLabel: lineLabel,
        sampleRate: sampleRate,
        durationSec: max(1, (dataBytes / (sampleRate * 2)).round()),
        sizeBytes: 44 + dataBytes,
        createdAtIso: createdIso,
      );
      final list = await _readIndex();
      final next = [meta, ...list.where((e) => e.id != meta.id)];
      while (next.length > kMaxSavedCallRecordings) {
        await _bestEffortDelete(File(next.removeLast().filePath));
      }
      await _writeIndex(next);
      return meta;
    } on Object {
      try {
        await handle.close();
      } on Object {
        // Ignore close failure while unwinding write error.
      }
      await _bestEffortDelete(partFile);
      rethrow;
    }
  }

  Future<void> refreshIndex() async {
    final loaded = await _enqueue(_readIndex);
    if (!_disposed) state = state.copyWith(items: loaded);
  }

  Future<bool> deleteRecording(String id) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty) return false;
    final updated = await _enqueue(() async {
      final list = await _readIndex();
      for (final t in list.where((e) => e.id == cleanId)) {
        await _bestEffortDelete(File(t.filePath));
      }
      final next = list.where((e) => e.id != cleanId).toList();
      await _writeIndex(next);
      return next;
    });
    if (!_disposed) state = state.copyWith(items: updated, notice: '已删除本地录音');
    return true;
  }

  Future<void> clearAllRecordings() async {
    final updated = await _enqueue(() async {
      final list = await _readIndex();
      for (final item in list) {
        await _bestEffortDelete(File(item.filePath));
      }
      await _writeIndex(const []);
      return const <LocalCallRecordingMeta>[];
    });
    if (!_disposed) state = state.copyWith(items: updated, notice: '已清空所有本地录音');
  }

  void clearMessages() => state = state.copyWith(clearError: true, clearNotice: true);

  bool isBoundToSession(String deviceId, int epoch) =>
      _activeDeviceId == deviceId && _activeEpoch == epoch;
}
