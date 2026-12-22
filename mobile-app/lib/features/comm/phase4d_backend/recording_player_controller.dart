import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/platform/platform_adapters.dart';
import '../../../core/state/connection_controller.dart';
import '../local_call_recorder.dart';
import '../phase4d_models.dart';
import '../sms_controller.dart';
import '../vowifi_audio_session.dart';
import '../vowifi_controller.dart';

final NotifierProvider<RecordingPlayerController, RecordingPlayerState>
    recordingPlayerProvider =
    NotifierProvider<RecordingPlayerController, RecordingPlayerState>(
  RecordingPlayerController.new,
);

Directory _privateDir() => Directory(
    '${Directory.systemTemp.path}${Platform.pathSeparator}u30air_rec_priv');

Future<void> _delete(File? file) async {
  try {
    await file?.delete();
  } on FileSystemException {/* Best effort, including already removed files. */}
}

Future<void> _sweep(Directory dir) async {
  try {
    await dir.create(recursive: true);
    await for (final entry in dir.list(followLinks: false)) {
      try {
        await entry.delete(recursive: true);
      } on FileSystemException {
        /* Best effort, including already removed files. */
      }
    }
  } on FileSystemException {/* Best effort, including already removed files. */}
}

bool _hasBlockingCallOrAudio(VoWifiState vo, VoWifiAudioState audio) =>
    audio.isActive ||
    vo.bundle?.anyActiveOrRingingCall == true ||
    vo.bundle?.anyVoiceRecording == true ||
    vo.pendingDial != null ||
    vo.pendingCellularDial != null ||
    vo.cellularCallsBySlot.values.any((s) => s.calls.isNotEmpty);

class RecordingPlayerController extends Notifier<RecordingPlayerState> {
  late RecordingPlayerBridge _bridge;
  late Directory _dir;
  late Future<void> _ready;
  CancelToken? _download;
  File? _file;
  int _generation = 0;
  int _session = 0;
  bool _disposed = false;
  bool _nativeActive = false;
  bool _deleteFileOnRelease = true;
  static const _cancelled = (ok: false, message: '已取消播放');
  static const _stale = (ok: false, message: '设备会话已变化，请重新打开消息');
  static const _call = '通话进行中，已停止录音播放';

  bool get _blocked => _hasBlockingCallOrAudio(
      ref.read(vowifiProvider), ref.read(vowifiAudioProvider));

  @override
  RecordingPlayerState build() {
    _disposed = false;
    _bridge = ref.read(recordingPlayerBridgeProvider);
    _dir = _privateDir();
    _ready = _sweep(_dir);
    _bridge.setEventListener(_onEvent);
    if (_bridge.isSupported) unawaited(_loadCapabilities());
    ref.listen(vowifiProvider, (_, __) => _syncBlock());
    ref.listen(vowifiAudioProvider, (_, __) => _syncBlock());
    ref.listen(
        connectionProvider.select((s) => (
              s.activeDeviceId,
              s.sessionEpoch,
              s.authStatus,
              s.isAuthenticated
            )), (_, __) {
      _session++;
      unawaited(stopAndCleanup());
      state = state.copyWith(
          retranscribingMessageId: '', clearRetranscribeNotice: true);
    });
    ref.listen(appLifecycleProvider, (_, resumed) {
      if (!resumed) unawaited(stopAndCleanup());
    });
    ref.onDispose(() {
      _disposed = true;
      _session++;
      _generation++;
      _bridge.setEventListener(null);
      unawaited(_release());
    });
    return RecordingPlayerState(blockedByCall: _blocked);
  }

  Future<void> _loadCapabilities() async {
    try {
      final caps = await _bridge.getCapabilities();
      if (!_disposed) state = state.copyWith(capabilities: caps);
    } catch (_) {
      // A platform may only be able to determine support when preparing media.
    }
  }

  void _syncBlock() {
    final blocked = _blocked;
    if (state.blockedByCall == blocked) return;
    state = state.copyWith(blockedByCall: blocked, clearError: !blocked);
    if (blocked) unawaited(stopAndCleanup(reason: _call));
  }

  String _unsupported(String ext) =>
      '当前平台不支持播放 .$ext 录音格式，请使用 Web 控制台播放或重新识别文字';

  void _onEvent(RecordingPlaybackEvent event) {
    if (_disposed || !_nativeActive || _file == null) return;
    if (event.completed) {
      unawaited(stopAndCleanup());
    } else if (event.errorCode != null || event.errorMessage != null) {
      _fail(event.errorCode == 'UNSUPPORTED_FORMAT'
          ? _unsupported(state.audioId.split('.').last)
          : '录音播放失败');
    } else if (event.becameNoisy) {
      state = state.copyWith(
          phase: RecordingPlaybackPhase.paused, error: '音频设备已断开，播放已暂停');
      unawaited(_pauseOnDisconnect(_generation));
    } else if (state.phase != RecordingPlaybackPhase.downloading) {
      state = state.copyWith(
          positionMs: event.positionMs,
          durationMs: event.durationMs,
          phase: event.playing == false ? RecordingPlaybackPhase.paused : null);
    }
  }

  Future<void> _pauseOnDisconnect(int gen) async {
    try {
      await _bridge.pause();
    } catch (_) {
      if (gen == _generation) await stopAndCleanup(reason: '音频输出已改变，已停止播放');
    }
  }

  bool _matches(String id, int epoch) {
    final s = ref.read(connectionProvider);
    return s.isAuthenticated &&
        s.activeDeviceId == id &&
        s.sessionEpoch == epoch;
  }

  Future<void> _release() async {
    _download?.cancel();
    _download = null;
    final old = _file;
    final shouldDelete = _deleteFileOnRelease;
    _file = null;
    _nativeActive = false;
    _deleteFileOnRelease = true;
    try {
      if (_bridge.isSupported) await _bridge.stop();
    } catch (_) {}
    if (shouldDelete) await _delete(old);
  }

  Future<void> stopAndCleanup({String? reason}) {
    _generation++;
    state = RecordingPlayerState(
      error: reason,
      capabilities: state.capabilities,
      blockedByCall: state.blockedByCall,
      retranscribingMessageId: state.retranscribingMessageId,
      retranscribeNotice: state.retranscribeNotice,
    );
    return _release();
  }

  Future<({bool ok, String message})> _fail(String message) async {
    _generation++;
    state = state.copyWith(phase: RecordingPlaybackPhase.error, error: message);
    await _release();
    return (ok: false, message: message);
  }

  Future<({bool ok, String message})> togglePlay({
    required String messageId,
    required String audioId,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    if (!_matches(expectedDeviceId, expectedEpoch)) return _stale;
    if (_blocked) return (ok: false, message: '通话或录音进行中，暂时无法播放');
    if (!ref.read(appLifecycleProvider)) return _cancelled;
    if (!isValidRecordingId(audioId) || messageId.trim().isEmpty) {
      return (ok: false, message: '无效的录音标识');
    }
    final cleanId = audioId.trim();
    final ext = cleanId.split('.').last;
    if (!_bridge.isSupported ||
        state.capabilities?.supportsExtension(ext) == false) {
      return (ok: false, message: _unsupported(ext));
    }
    final gen = ++_generation;
    bool valid() =>
        gen == _generation &&
        !_disposed &&
        _matches(expectedDeviceId, expectedEpoch) &&
        !_blocked &&
        ref.read(appLifecycleProvider);
    File? temp;
    try {
      final phase = state.phase;
      if (state.messageId == messageId &&
          state.audioId == cleanId &&
          (phase == RecordingPlaybackPhase.playing ||
              phase == RecordingPlaybackPhase.paused)) {
        final pause = phase == RecordingPlaybackPhase.playing;
        if (pause) {
          await _bridge.pause();
        } else {
          await _bridge.resume();
        }
        if (!valid()) return _cancelled;
        state = state.copyWith(
            clearError: true,
            phase: pause
                ? RecordingPlaybackPhase.paused
                : RecordingPlaybackPhase.playing);
        return (ok: true, message: pause ? '已暂停' : '已继续播放');
      }

      state = state.copyWith(
          phase: RecordingPlaybackPhase.downloading,
          messageId: messageId,
          audioId: cleanId,
          positionMs: 0,
          durationMs: 0,
          downloadedBytes: 0,
          clearError: true);
      await _release();
      await _ready;
      if (!valid()) return _cancelled;
      if (state.capabilities?.supportsExtension(ext) == false) {
        return _fail(_unsupported(ext));
      }
      final random = Random.secure();
      final suffix = List.generate(
              12, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'))
          .join();
      temp = File('${_dir.path}${Platform.pathSeparator}rec_$suffix.$ext');
      _file = temp;
      final cancel = _download = CancelToken();
      final result = await ref
          .read(connectionProvider.notifier)
          .downloadAuthorizedRecording(
            audioId: cleanId,
            targetFile: temp,
            cancelToken: cancel,
            expectedDeviceId: expectedDeviceId,
            expectedEpoch: expectedEpoch,
          );
      if (!valid() || cancel.isCancelled) {
        await _delete(temp);
        return _cancelled;
      }
      _download = null;
      if (result == null || !result.ok) {
        return _fail(result?.errorMessage ?? '无法下载录音，请核对设备连接');
      }
      _nativeActive = true;
      final duration = await _bridge.play(temp.path);
      if (!valid()) {
        await _delete(temp);
        return _cancelled;
      }
      state = state.copyWith(
        phase: state.phase == RecordingPlaybackPhase.paused
            ? RecordingPlaybackPhase.paused
            : RecordingPlaybackPhase.playing,
        durationMs: max(0, duration),
        downloadedBytes: result.bytes,
      );
      return (ok: true, message: '已加载录音');
    } on Object catch (e) {
      if (!valid()) {
        await _delete(temp);
        return _cancelled;
      }
      return _fail(e is PlatformException && e.code == 'UNSUPPORTED_FORMAT'
          ? _unsupported(ext)
          : '无法播放录音，请检查设备连接或使用 Web 控制台');
    }
  }

  Future<({bool ok, String message})> togglePlayLocalFile({
    required String recordingId,
    required String filePath,
  }) async {
    if (_blocked) return (ok: false, message: '通话或录音进行中，暂时无法播放');
    if (!ref.read(appLifecycleProvider)) return _cancelled;
    final cleanId = recordingId.trim();
    if (cleanId.isEmpty || !filePath.toLowerCase().endsWith('.wav')) {
      return (ok: false, message: '无效的本地录音文件');
    }
    final localMsgId = 'local:$cleanId';
    final gen = ++_generation;
    bool valid() =>
        gen == _generation &&
        !_disposed &&
        !_blocked &&
        ref.read(appLifecycleProvider);
    try {
      final phase = state.phase;
      if (state.messageId == localMsgId &&
          (phase == RecordingPlaybackPhase.playing ||
              phase == RecordingPlaybackPhase.paused)) {
        final pause = phase == RecordingPlaybackPhase.playing;
        if (pause) {
          await _bridge.pause();
        } else {
          await _bridge.resume();
        }
        if (!valid()) return _cancelled;
        state = state.copyWith(
          clearError: true,
          phase: pause
              ? RecordingPlaybackPhase.paused
              : RecordingPlaybackPhase.playing,
        );
        return (ok: true, message: pause ? '已暂停' : '已继续播放');
      }
      if (!_bridge.isSupported ||
          state.capabilities?.supportsExtension('wav') == false) {
        return (ok: false, message: _unsupported('wav'));
      }
      final baseDir = ref.read(localCallRecordingsDirProvider);
      final target = File(filePath);
      if (!await target.exists() || !await baseDir.exists()) {
        return (ok: false, message: '本地录音文件不存在或已被移除');
      }
      final canonDir = await baseDir.resolveSymbolicLinks();
      final canonFile = await target.resolveSymbolicLinks();
      final prefix = canonDir.endsWith(Platform.pathSeparator)
          ? canonDir
          : '$canonDir${Platform.pathSeparator}';
      if (!canonFile.startsWith(prefix)) {
        return (ok: false, message: '拒绝播放私有目录之外的文件');
      }
      await _release();
      if (!valid()) return _cancelled;
      _file = target;
      _deleteFileOnRelease = false;
      _nativeActive = true;
      state = state.copyWith(
        phase: RecordingPlaybackPhase.downloading,
        messageId: localMsgId,
        audioId: cleanId,
        positionMs: 0,
        durationMs: 0,
        clearError: true,
      );
      final duration = await _bridge.play(canonFile);
      if (!valid()) return _cancelled;
      state = state.copyWith(
        phase: state.phase == RecordingPlaybackPhase.paused
            ? RecordingPlaybackPhase.paused
            : RecordingPlaybackPhase.playing,
        durationMs: max(0, duration),
      );
      return (ok: true, message: '开始播放本地录音');
    } on Object catch (e) {
      if (!valid()) return _cancelled;
      return _fail(e is PlatformException && e.code == 'UNSUPPORTED_FORMAT'
          ? _unsupported('wav')
          : '无法播放本地录音');
    }
  }

  Future<void> seekTo(int positionMs) async {
    if (!_nativeActive || _blocked) return;
    final gen = _generation;
    final target = state.durationMs > 0
        ? positionMs.clamp(0, state.durationMs).toInt()
        : max(0, positionMs);
    try {
      await _bridge.seek(target);
      if (gen == _generation) state = state.copyWith(positionMs: target);
    } catch (_) {
      if (gen == _generation) state = state.copyWith(error: '无法调整播放进度');
    }
  }

  Future<({bool ok, String message})> retranscribe({
    required String messageId,
    required String audioId,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    if (isBusyVoiceRecording(audioId)) {
      return (ok: false, message: '忙时录音仅保存在设备本地，不支持上传转写');
    }
    if (!_matches(expectedDeviceId, expectedEpoch)) return _stale;
    if (messageId.trim().isEmpty || !isValidRecordingId(audioId)) {
      return (ok: false, message: '无效的录音标识');
    }
    if (state.retranscribingMessageId.isNotEmpty) {
      return (ok: false, message: '正在重新识别，请勿重复提交');
    }
    final session = _session;
    state = state.copyWith(
        retranscribingMessageId: messageId, clearRetranscribeNotice: true);
    var notice = '转写结果未确认，请在收件箱核对后再操作';
    var ok = false;
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vowifi.voice_retranscribe',
                params: {'id': messageId},
                targetScope: '语音重新识别',
                expectedDeviceId: expectedDeviceId,
                expectedEpoch: expectedEpoch,
                receiveTimeout: const Duration(seconds: 60),
              );
      if (session != _session) return _stale;
      ok = env?.ok == true;
      if (env?.data['pending'] == true) {
        notice = '录音正在识别中，请稍后查看收件箱，无需重复提交';
      } else if (ok) {
        notice = '已重新识别，请查看收件箱';
      }
      if (ok) {
        // refreshInbox already scopes the request to the selected thread.
        final refreshed = await ref
            .read(smsInboxProvider.notifier)
            .refreshInbox(bypassCache: true);
        if (!refreshed) notice = '已提交识别，请手动刷新收件箱';
      }
    } catch (_) {
      if (ok) notice = '已提交识别，请手动刷新收件箱';
    }
    if (session != _session) return _stale;
    state =
        state.copyWith(retranscribingMessageId: '', retranscribeNotice: notice);
    return (ok: ok, message: notice);
  }

  void clearError() {
    state = state.copyWith(clearError: true, clearRetranscribeNotice: true);
  }
}
