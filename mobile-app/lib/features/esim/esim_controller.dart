import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/esim_models.dart';
import '../../core/platform/platform_adapters.dart';
import '../../core/state/connection_controller.dart';

part 'esim_state.dart';
part 'esim_download_ops.dart';
part 'esim_download_poll.dart';
part 'esim_profile_ops.dart';

final NotifierProvider<EsimController, EsimState> esimProvider =
    NotifierProvider<EsimController, EsimState>(EsimController.new);

const int _maxTransientPollErrors = 8;
const int _maxUint32 = 4294967295;
final RegExp _digitsOnlyRe = RegExp(r'^[0-9]+$');

/// Strictly matches whether [message] duplicates [job]'s exact status text so
/// warning-augmented or distinct completion banners are never hidden or cleared.
bool isDuplicateEsimJobMessage(EuiccDownloadJob? job, String? message) {
  if (job == null || message == null) return false;
  final m = message.trim();
  final jm = job.msg.trim();
  return m.isNotEmpty && jm.isNotEmpty && m == jm;
}

abstract class _EsimControllerBase extends Notifier<EsimState> {
  static const String _swrVaultKey = 'u30_swr_esim_v1';
  Timer? _dlPollTimer;
  Timer? _opPollTimer;
  String _activeDlOpId = '';
  int _activeDlSlot = 0;
  int _sessionGen = 0;
  int _loadSeq = 0;
  int _dlStateVersion = 0;
  int _writeSeq = 0;
  int _parseSeq = 0;
  int _dlPollSeq = 0;
  int _activeOpTimerSeq = 0;
  bool _disposed = false;
  bool _dlPollInFlight = false;
  bool _opPollInFlight = false;

  bool _isSessionValid(int gen) => !_disposed && gen == _sessionGen;

  void _stopAllPolls() {
    _stopDlPoll();
    _opPollSeqBump();
  }

  void _stopDlPoll() {
    _dlPollSeq++;
    _dlPollTimer?.cancel();
    _dlPollTimer = null;
    _activeDlOpId = '';
    _activeDlSlot = 0;
    _dlPollInFlight = false;
  }

  void _opPollSeqBump() {
    _activeOpTimerSeq++;
    _opPollTimer?.cancel();
    _opPollTimer = null;
    _opPollInFlight = false;
  }

  void _stopOpPollIfOwned(int ownerSeq) {
    if (ownerSeq == _activeOpTimerSeq) {
      _opPollSeqBump();
    }
  }

  void _resetForSession(U30ConnectionState next) {
    _sessionGen++;
    _loadSeq = 0;
    _dlStateVersion++;
    _writeSeq = 0;
    _parseSeq = 0;
    _stopAllPolls();
    state = const EsimState();
    if (next.isAuthenticated) {
      final sGen = _sessionGen;
      final devId = next.activeDeviceId ?? '';
      Future.microtask(() {
        if (_isSessionValid(sGen) &&
            _loadSeq == 0 &&
            ref.read(connectionProvider).isAuthenticated) {
          unawaited(_restoreSwrForDevice(devId, state.selectedSlot, sGen));
          loadOverview(force: false);
        }
      });
    } else {
      unawaited(_clearSwrSnapshot());
    }
  }

  Future<void> _clearSwrSnapshot() async {
    try {
      await ref.read(secureVaultProvider).writeMetadata(_swrVaultKey, '');
    } catch (_) {}
  }

  Future<void> _saveSwrSnapshot(
    String deviceId,
    int slot,
    Map<String, dynamic> rawData,
  ) async {
    if (deviceId.isEmpty) return;
    try {
      await ref.read(secureVaultProvider).writeMetadata(
            _swrVaultKey,
            jsonEncode({'deviceId': deviceId, 'slot': slot, 'data': rawData}),
          );
    } catch (_) {}
  }

  Future<void> _restoreSwrForDevice(String deviceId, int slot, int sGen) async {
    if (deviceId.isEmpty ||
        !_isSessionValid(sGen) ||
        state.overview != null ||
        state.selectedSlot != slot) {
      return;
    }
    try {
      final raw = await ref.read(secureVaultProvider).readMetadata(_swrVaultKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map ||
          decoded['deviceId']?.toString() != deviceId ||
          (decoded['slot'] as num?)?.toInt() != slot) {
        return;
      }
      final data = decoded['data'];
      if (data is! Map) return;
      if (!_isSessionValid(sGen) ||
          state.overview != null ||
          state.selectedSlot != slot) {
        return;
      }
      final ov = EuiccOverviewData.fromJson(
        Map<String, dynamic>.from(data),
        fallbackSlot: slot,
      );
      if (ov.slot != slot) return;
      // Display cached profiles as read-only preview without trusting old download locks.
      state = state.copyWith(overview: ov, showingCachedSnapshot: true);
    } catch (_) {}
  }

  void invalidatePendingParse() {
    _parseSeq++;
    if (state.parsing || state.parsedLpa != null) {
      state = state.copyWith(parsing: false, clearParsedLpa: true);
    }
  }

  bool _isValidProxyId(String proxyId, EuiccOverviewData? ov) {
    if (proxyId == 'default' || proxyId == 'vowifi') return true;
    if (proxyId.isEmpty || ov == null) return false;
    return ov.downloadProxies.any((p) => p.id == proxyId);
  }

  bool _hasValidChipForSlot(
    EuiccOverviewData? ov,
    int slot,
    String expectedEid,
  ) {
    return ov != null &&
        ov.slot == slot &&
        ov.isEuicc &&
        ov.chip != null &&
        isValidEuiccEid(expectedEid) &&
        isValidEuiccEid(ov.chip!.eid) &&
        ov.chip!.eid == expectedEid;
  }

  EuiccProfileItem? _resolveUniqueProfile(
    EuiccOverviewData ov,
    EuiccProfileItem target,
  ) {
    if (target.iccid.isEmpty) return null;
    if (target.isdpAid.isNotEmpty) {
      final exact = ov.profiles
          .where((p) => p.iccid == target.iccid && p.isdpAid == target.isdpAid)
          .toList();
      return exact.length == 1 ? exact.first : null;
    }
    if (!ov.profilesOk || target.iccidAmbiguous) return null;
    final byIccid = ov.profiles.where((p) => p.iccid == target.iccid).toList();
    if (byIccid.length != 1) return null;
    return byIccid.first.iccidAmbiguous ? null : byIccid.first;
  }

  Future<void> loadOverview({bool force = false});
  Future<void> _handleDownloadTerminal(
    EuiccDownloadJob job, {
    required String devId,
    required int slot,
    required int sGen,
  });
  void _ensureDlPoll(String operationId, int slot, String devId, int epoch);
}

class EsimController extends _EsimControllerBase
    with _EsimDownloadOpsMixin, _EsimDownloadPollMixin, _EsimProfileOpsMixin {
  @override
  EsimState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _stopAllPolls();
    });

    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated) {
        _resetForSession(next);
      }
    });

    final conn = ref.read(connectionProvider);
    if (conn.isAuthenticated) {
      final sGen = _sessionGen;
      final devId = conn.activeDeviceId ?? '';
      Future.microtask(() {
        if (_isSessionValid(sGen) &&
            _loadSeq == 0 &&
            ref.read(connectionProvider).isAuthenticated) {
          unawaited(_restoreSwrForDevice(devId, state.selectedSlot, sGen));
          loadOverview(force: false);
        }
      });
    }
    return const EsimState();
  }

  Future<void> selectSlot(int slot) async {
    if ((slot != 1 && slot != 2) || state.busy) return;
    if (slot == state.selectedSlot && state.overview != null) return;
    _loadSeq++;
    state = state.copyWith(
      selectedSlot: slot,
      loading: false,
      clearOverview: true,
      clearError: true,
      clearRefreshError: true,
      clearLastMessage: true,
    );
    await loadOverview(force: false);
  }

  bool _downloadJobSecurityChanged(
    EuiccDownloadJob? prev,
    EuiccDownloadJob? next,
  ) {
    if (prev == null || next == null) return prev != next;
    return prev.operationId != next.operationId ||
        prev.slot != next.slot ||
        prev.running != next.running ||
        prev.needsConfirmation != next.needsConfirmation ||
        prev.compared != next.compared ||
        prev.phase != next.phase ||
        prev.ok != next.ok ||
        prev.hasInvalidStateFields != next.hasInvalidStateFields;
  }

  ({
    EuiccDownloadJob? job,
    bool clearJob,
    bool allowPoll,
    bool clearAck,
    bool isNewTerminal,
    bool corruptedLock,
  }) _resolveOverviewDownload(EuiccOverviewData data) {
    final dl = data.download;
    final ackEidDrifted = state.verifiedAckSlot != null &&
        data.slot == state.verifiedAckSlot &&
        data.chip?.eid != state.verifiedAckEid;
    final validIncoming =
        dl != null && dl.hasValidIdentity && dl.hasRecognizableState;
    final corruptedIncoming = dl != null &&
        (dl.hasInvalidStateFields ||
            (dl.indicatesActiveOrPending &&
                (!dl.hasValidIdentity || !dl.hasRecognizableState)) ||
            (dl.hasValidIdentity && !dl.hasRecognizableState));
    if (corruptedIncoming) {
      return (
        job: state.downloadJob,
        clearJob: false,
        allowPoll: false,
        clearAck: true,
        isNewTerminal: false,
        corruptedLock: true,
      );
    }
    final locked = state.downloadJob;
    if (locked != null && (locked.running || locked.needsConfirmation)) {
      if (validIncoming &&
          dl.operationId == locked.operationId &&
          dl.slot == locked.slot) {
        final terminal = dl.isTerminalResult;
        final clearAck =
            ackEidDrifted || dl.running || !dl.needsConfirmation || !dl.compared;
        return (
          job: dl,
          clearJob: false,
          allowPoll: dl.running,
          clearAck: clearAck,
          isNewTerminal: terminal,
          corruptedLock: false,
        );
      }
      return (
        job: locked,
        clearJob: false,
        allowPoll: false,
        clearAck: ackEidDrifted,
        isNewTerminal: false,
        corruptedLock: state.corruptedDownloadLocked,
      );
    }
    if (validIncoming) {
      final changed = state.downloadJob?.operationId != dl.operationId ||
          state.downloadJob?.slot != dl.slot;
      final terminal = dl.isTerminalResult;
      final prevTerminalSame = !changed &&
          state.downloadJob != null &&
          state.downloadJob!.isTerminalResult &&
          state.downloadJob!.phase == dl.phase &&
          state.downloadJob!.ok == dl.ok;
      return (
        job: dl,
        clearJob: false,
        allowPoll: dl.running,
        clearAck:
            ackEidDrifted || changed || !dl.needsConfirmation || !dl.compared,
        isNewTerminal: terminal && !prevTerminalSame,
        corruptedLock: false,
      );
    }
    if (data.hasDownloadField && dl == null) {
      return (
        job: null,
        clearJob: true,
        allowPoll: false,
        clearAck: true,
        isNewTerminal: false,
        corruptedLock: false,
      );
    }
    return (
      job: state.downloadJob,
      clearJob: false,
      allowPoll: false,
      clearAck: ackEidDrifted,
      isNewTerminal: false,
      corruptedLock: state.corruptedDownloadLocked,
    );
  }

  /// Quiet reads ALWAYS pass `no_reset: true` and omit `force` so automatic queries
  /// never trigger `sim_reset`. Only explicit user actions may pass `force: true`.
  @override
  Future<void> loadOverview({bool force = false}) async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated) return;
    final slot = state.selectedSlot;
    final sGen = _sessionGen;
    final reqSeq = ++_loadSeq;
    final startDlVer = _dlStateVersion;
    final hasData = state.overview != null;

    state = state.copyWith(
      loading: !hasData,
      clearError: true,
      clearRefreshError: true,
    );

    final ctrl = ref.read(connectionProvider.notifier);
    final env = force
        ? await ctrl.executeSingleShotRead(
            rpcMethod: 'euicc.overview',
            params: <String, dynamic>{
              'slot': slot,
              'no_reset': true,
              'force': true,
            },
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 45),
          )
        : await ctrl.executeSafeRead(
            rpcMethod: 'euicc.overview',
            params: <String, dynamic>{
              'slot': slot,
              'no_reset': true,
            },
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 40),
          );

    if (!_isSessionValid(sGen) || reqSeq != _loadSeq) return;
    if (env == null) {
      state = state.copyWith(loading: false);
      return;
    }

    final data = EuiccOverviewData.fromJson(env.data, fallbackSlot: slot);
    if (env.data.containsKey('slot') &&
        env.data['slot'] != null &&
        data.slot != slot) {
      state = state.copyWith(
        loading: false,
        refreshError: '设备返回卡槽数据与当前 SIM $slot 不匹配，请刷新重试',
      );
      return;
    }
    final staleDlState = startDlVer != _dlStateVersion;
    final ackEidDrifted = state.verifiedAckSlot != null &&
        data.slot == state.verifiedAckSlot &&
        data.chip?.eid != state.verifiedAckEid;
    final merged = staleDlState
        ? (
            job: state.downloadJob,
            clearJob: false,
            allowPoll: false,
            clearAck: ackEidDrifted,
            isNewTerminal: false,
            corruptedLock: state.corruptedDownloadLocked,
          )
        : _resolveOverviewDownload(data);
    final corruptedMsg = merged.corruptedLock
        ? '检测到异常或不完整的写卡任务状态，已保持写卡锁定，请刷新核对'
        : null;
    final hadAckProof =
        state.verifiedAckOpId != null || state.verifiedSlotOverview != null;
    final chipEidChanged = state.overview != null &&
        data.slot == state.overview!.slot &&
        data.chip?.eid != state.overview!.chip?.eid;
    final securityStateChanged = ackEidDrifted ||
        chipEidChanged ||
        (merged.clearAck && hadAckProof) ||
        (!staleDlState &&
            (merged.corruptedLock ||
                merged.corruptedLock != state.corruptedDownloadLocked ||
                (merged.clearJob && state.downloadJob != null) ||
                merged.isNewTerminal ||
                _downloadJobSecurityChanged(state.downloadJob, merged.job)));
    if (securityStateChanged) {
      _dlStateVersion++;
    }

    if (!env.ok) {
      final msg = env.errorMessage ??
          (data.error.isNotEmpty ? data.error : '读取 SIM $slot eUICC 信息失败');
      state = state.copyWith(
        loading: false,
        overview: data.download != null || data.canReset ? data : state.overview,
        downloadJob: merged.job,
        clearDownloadJob: merged.clearJob,
        clearVerifiedAck: merged.clearAck,
        corruptedDownloadLocked: merged.corruptedLock,
        error: hasData ? null : msg,
        refreshError: hasData ? msg : corruptedMsg,
      );
      if (!staleDlState && merged.isNewTerminal && merged.job != null) {
        _stopDlPoll();
        await _handleDownloadTerminal(
          merged.job!,
          devId: conn.activeDeviceId ?? '',
          slot: merged.job!.slot,
          sGen: sGen,
        );
        return;
      }
      final dl = merged.job;
      if (!staleDlState &&
          merged.allowPoll &&
          dl != null &&
          dl.hasValidIdentity &&
          dl.running) {
        _ensureDlPoll(
          dl.operationId,
          dl.slot,
          conn.activeDeviceId ?? '',
          conn.sessionEpoch,
        );
      }
      return;
    }

    state = state.copyWith(
      loading: false,
      showingCachedSnapshot: false,
      overview: data,
      downloadJob: merged.job,
      clearDownloadJob: merged.clearJob,
      clearVerifiedAck: merged.clearAck,
      corruptedDownloadLocked: merged.corruptedLock,
      clearError: true,
      refreshError: corruptedMsg,
      clearRefreshError: corruptedMsg == null,
    );
    if (data.profilesOk && !data.stale) {
      unawaited(_saveSwrSnapshot(conn.activeDeviceId ?? '', slot, env.data));
    }
    if (!staleDlState && merged.isNewTerminal && merged.job != null) {
      _stopDlPoll();
      await _handleDownloadTerminal(
        merged.job!,
        devId: conn.activeDeviceId ?? '',
        slot: merged.job!.slot,
        sGen: sGen,
      );
      return;
    }
    final dl = merged.job;
    if (!staleDlState &&
        merged.allowPoll &&
        dl != null &&
        dl.hasValidIdentity &&
        dl.running) {
      _ensureDlPoll(
        dl.operationId,
        dl.slot,
        conn.activeDeviceId ?? '',
        conn.sessionEpoch,
      );
      return;
    }
    if (!staleDlState &&
        dl == null &&
        !state.busy &&
        conn.activePendingWrites.any((r) => r.action.startsWith('euicc.'))) {
      await _checkPendingEuiccJob(
        devId: conn.activeDeviceId ?? '',
        epoch: conn.sessionEpoch,
        sGen: sGen,
        reqSeq: reqSeq,
      );
    }
  }

  /// Read-only disconnect recovery check when local pending ledger retains an
  /// unresolved `euicc.*` write but `euicc.overview` no longer returns a job.
  Future<void> _checkPendingEuiccJob({
    required String devId,
    required int epoch,
    required int sGen,
    required int reqSeq,
  }) async {
    final env = await ref.read(connectionProvider.notifier).executeSafeRead(
          rpcMethod: 'job.status',
          expectedDeviceId: devId,
          expectedEpoch: epoch,
          receiveTimeout: const Duration(seconds: 10),
        );
    if (!_isSessionValid(sGen) || reqSeq != _loadSeq) return;
    final job = env != null && env.ok && env.data['job'] is Map
        ? Map<String, dynamic>.from(env.data['job'] as Map)
        : null;
    if (job != null && job['running'] == true) {
      final kind = job['kind']?.toString().trim() ?? '';
      if (isEuiccBackgroundJobKind(kind)) {
        final label = kind.isEmpty ? 'euicc' : kind;
        state = state.copyWith(
          refreshError: '检测到设备正在执行后台 eSIM 任务（$label），请稍后刷新核对芯片，切勿重复操作',
        );
        return;
      }
    }
    if (state.refreshError == null) {
      state = state.copyWith(
        refreshError: '检测到上次 eSIM 写入中断，请先点击「强制刷新核对芯片」并在配置中心核对写操作账本',
      );
    }
  }

  void dismissDownloadJob() {
    final job = state.downloadJob;
    if (job == null || job.running || job.needsConfirmation) return;
    final clearMsg = isDuplicateEsimJobMessage(job, state.lastMessage);
    state = state.copyWith(
      clearDownloadJob: true,
      clearLastMessage: clearMsg,
    );
  }

  void clearBanner() {
    state = state.copyWith(clearLastMessage: true, clearRefreshError: true);
  }
}
