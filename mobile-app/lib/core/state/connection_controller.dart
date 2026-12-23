import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/device_profile.dart';
import '../network/api_client.dart';
import '../platform/platform_adapters.dart';
import 'pending_writes.dart';
import 'write_reconciliation.dart';

export 'write_reconciliation.dart';

part 'connection_state.dart';
part 'connection_storage.dart';
part 'connection_identity.dart';
part 'connection_auth.dart';
part 'connection_password.dart';
part 'connection_reads.dart';
part 'connection_recording.dart';
part 'connection_rpc.dart';
part 'connection_writes.dart';

final Provider<SecureVault> secureVaultProvider =
    Provider<SecureVault>((ref) => FlutterSecureVaultAdapter());

final Provider<U30ApiClient> apiClientProvider = Provider<U30ApiClient>((ref) {
  final client = U30ApiClient();
  ref.onDispose(client.dispose);
  return client;
});

final Provider<PendingWriteStore> pendingWriteStoreProvider =
    Provider<PendingWriteStore>(
  (ref) => PendingWriteStore(ref.watch(secureVaultProvider)),
);

/// True while the app is on screen. Transient focus loss
/// (AppLifecycleState.inactive) does not count as leaving the foreground.
final StateProvider<bool> appLifecycleProvider =
    StateProvider<bool>((ref) => true);

/// Active outer navigation tab index (0 = Overview, 1 = VPN, ...).
final StateProvider<int> activeTabIndexProvider =
    StateProvider<int>((ref) => 0);

final NotifierProvider<ConnectionController, U30ConnectionState>
    connectionProvider =
    NotifierProvider<ConnectionController, U30ConnectionState>(
  ConnectionController.new,
);

const String _devicesKey = 'devices_v1';
const String _activeDeviceKey = 'active_device_id_v1';
const Set<String> _singleShotReadMethods = {
  'vpn.node_delay',
  'vpn.group_exit_ips',
  'vpn.exit_ip',
  'euicc.overview',
  'vowifi.export_messages',
  'vowifi.sim_check',
};
const Set<String> _realtimeRpcMethods = {
  'vowifi.audio',
};

abstract class _ConnectionControllerBase extends Notifier<U30ConnectionState> {
  final SessionEpochGuard _epochGuard = SessionEpochGuard(deviceId: '', epoch: 0);
  int _sessionGen = 0;
  int _credentialVersion = 0;
  int _idSeq = 0;
  final Map<String, int> _endpointVersions = {};
  final Map<String, _VerifiedEndpointIdentity> _verifiedIdentities = {};
  final Map<String, _PendingPasswordChange> _pendingPasswordChanges = {};
  final Set<String> _activeReconcileIds = <String>{};
  final Set<String> _activeWriteIds = <String>{};
  Future<void> _storageTail = Future<void>.value();
  CancelToken _epochCancelToken = CancelToken();
  bool _disposed = false;

  SecureVault get _vault => ref.read(secureVaultProvider);
  U30ApiClient get _api => ref.read(apiClientProvider);
  PendingWriteStore get _writeStore => ref.read(pendingWriteStoreProvider);

  CancelToken _activeEpochCancelToken() {
    if (_epochCancelToken.isCancelled) {
      _epochCancelToken = CancelToken();
    }
    return _epochCancelToken;
  }

  void _rotateEpochCancelToken(String reason) {
    final prev = _epochCancelToken;
    _epochCancelToken = CancelToken();
    if (!prev.isCancelled) {
      prev.cancel(reason);
    }
  }

  String _nextId(String prefix) =>
      '${prefix}_${DateTime.now().microsecondsSinceEpoch}_${++_idSeq}';

  int _bumpSessionGen(String deviceId) {
    final next = ++_sessionGen;
    _credentialVersion++;
    _epochGuard.switchTo(newDeviceId: deviceId, newEpoch: next);
    _rotateEpochCancelToken('session epoch changed');
    return next;
  }

  int _endpointVersion(String endpointId) => _endpointVersions[endpointId] ?? 1;

  int _bumpEndpointVersion(String endpointId) {
    final next = _endpointVersion(endpointId) + 1;
    _endpointVersions[endpointId] = next;
    _verifiedIdentities.remove(endpointId);
    return next;
  }

  Future<T> _serializedStorage<T>(Future<T> Function() action);

  Future<void> _writeDevicesUnlocked(
    List<DeviceProfile> devices, {
    required String? activeDeviceId,
  });

  void _recordVerifiedIdentity(
    DeviceProfile dev,
    ServerEndpoint ep,
    int epVersion,
    PingResult ping,
  );

  bool _isEndpointDeviceMismatched(ServerEndpoint ep);

  Future<({bool ok, bool unreachable, String? error})>
      _verifyIdentityForCredentialEgress(
    DeviceProfile dev,
    ServerEndpoint ep,
    ({String deviceId, int epoch}) snap,
  );

  Future<void> probeActiveDevice();

  ({String warning, String? newDeviceId})? _detectMismatch(DeviceProfile dev);

  Future<void> _validateStoredSession(
    ({String deviceId, int epoch}) snap,
    String token,
  );

  Future<String?> _revokeSessionFailSafe({
    required String deviceId,
    required ({String deviceId, int epoch}) snap,
    String? targetToken,
    int? expectedCredVer,
    required String reason,
    String? secondaryRollbackToken,
  });

  Future<void> _handleUnauthorized(
    ({String deviceId, int epoch}) snap, {
    String? usedToken,
  });
}

class ConnectionController extends _ConnectionControllerBase
    with
        _ConnectionStorageMixin,
        _ConnectionIdentityMixin,
        _ConnectionAuthMixin,
        _ConnectionPasswordMixin,
        _ConnectionReadsMixin,
        _ConnectionRecordingMixin,
        _ConnectionRpcMixin,
        _ConnectionWritesMixin {
  @override
  U30ConnectionState build() {
    _disposed = false;
    _epochCancelToken = CancelToken();
    listenSelf((prev, next) {
      if (prev != null &&
          (prev.sessionEpoch != next.sessionEpoch ||
              prev.activeDeviceId != next.activeDeviceId)) {
        _rotateEpochCancelToken('session epoch changed');
      }
    });
    ref.onDispose(() {
      _disposed = true;
      if (!_epochCancelToken.isCancelled) {
        _epochCancelToken.cancel('disposed');
      }
    });
    return const U30ConnectionState();
  }

  /// Validates an endpoint URL and transport trust configuration before saving.
  static String? validateEndpointInput({
    required String baseUrl,
    required EndpointTrustLevel trustLevel,
    String? pinnedCertSha256,
  }) {
    final uri = Uri.tryParse(baseUrl.trim());
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      return '请输入有效的服务器地址（含 http:// 或 https://）';
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return '仅支持 http:// 或 https:// 协议';
    }
    if (uri.userInfo.isNotEmpty) {
      return '地址中不能包含明文账号密码';
    }
    if (uri.scheme == 'http' && !isPrivateOrTunnelHost(uri.host)) {
      return '公网地址禁止使用明文 HTTP，请使用自有域名 HTTPS';
    }
    if (trustLevel == EndpointTrustLevel.trustedHttps && uri.scheme != 'https') {
      return '自有域名 HTTPS 模式必须使用 https://';
    }
    if (trustLevel == EndpointTrustLevel.trustedTailscale &&
        uri.scheme != 'https') {
      return 'Tailscale 模式当前要求使用 https://';
    }
    if (trustLevel == EndpointTrustLevel.pinnedHttps) {
      if (uri.scheme != 'https') {
        return '指纹钉扎模式必须使用 https://';
      }
      final pin = pinnedCertSha256?.trim() ?? '';
      if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(pin)) {
        return '请输入有效的 64 位 SHA-256 证书指纹（hex）';
      }
    }
    return null;
  }

  /// Unified definitive-outcome check shared by the write ledger and feature controllers.
  /// Returns `false` whenever execution outcome is uncertain, partial, pending, mismatched,
  /// missing/invalid `ok`, non-JSON 2xx, redirect, 202, 5xx, or transport failure.
  static bool isDefinitiveWriteResponse(
    ApiResponseEnvelope env, {
    String? expectedTrackingId,
    bool allowCommBusyRefusal = false,
    bool treatAsyncAcceptAsPending = false,
  }) {
    if (env.partial || env.data['partial'] == true) {
      return false;
    }
    if (env.httpStatus == 202) {
      // Async accepted response requires follow-up verification.
      return false;
    }
    final delivery =
        env.data['delivery_status']?.toString().trim().toLowerCase() ?? '';
    if (env.data['pending'] == true ||
        env.data['needs_confirmation'] == true ||
        delivery == 'unknown' ||
        delivery == 'pending') {
      return false;
    }
    if (treatAsyncAcceptAsPending) {
      if (env.data['accepted'] == true ||
          env.data['started'] == true ||
          (env.httpStatus >= 200 && env.httpStatus < 300 && env.ok)) {
        return false;
      }
    } else if (env.data['accepted'] == true && env.data['started'] == true) {
      return false;
    }
    if (!env.ok && env.data['parts'] is List) {
      // Partial multipart SMS deletion outcome must stay pending verification.
      return false;
    }
    final download = env.data['download'];
    if (download is Map &&
        (download['running'] == true ||
            download['needs_confirmation'] == true)) {
      return false;
    }
    final cleanExpected = expectedTrackingId?.trim() ?? '';
    if (cleanExpected.isNotEmpty) {
      final opEcho = env.data['operation_id']?.toString().trim() ?? '';
      final trEcho = env.data['tracking_id']?.toString().trim() ?? '';
      final dlEcho = download is Map
          ? (download['operation_id']?.toString().trim() ?? '')
          : '';
      if ((opEcho.isNotEmpty && opEcho != cleanExpected) ||
          (trEcho.isNotEmpty && trEcho != cleanExpected) ||
          (dlEcho.isNotEmpty && dlEcho != cleanExpected)) {
        return false;
      }
    }
    if (env.httpStatus >= 200 && env.httpStatus < 300) {
      final strictOk = _parseStrictOk(env.data);
      if (strictOk == null) {
        return false;
      }
      if (strictOk && (env.busy || env.data['busy'] == true)) {
        return false;
      }
      // Match Go `commBusy()` pre-operation refusal in comm.go:78-80.
      if (allowCommBusyRefusal &&
          !strictOk &&
          env.errorKind == ApiErrorKind.busy &&
          env.data['messages'] is List &&
          (env.data['messages'] as List).isEmpty &&
          env.data['pending'] != true) {
        return true;
      }
      if (!env.ok &&
          (env.errorKind != ApiErrorKind.businessError ||
              env.errorMessage == '响应格式无效（非 JSON 对象）' ||
              env.data.isEmpty)) {
        return false;
      }
      return true;
    }
    if (env.httpStatus >= 400 && env.httpStatus < 500) {
      return true;
    }
    return false;
  }

  void clearError() {
    if (state.lastError != null) {
      state = state.copyWith(clearLastError: true);
    }
  }
}

extension _FirstOrNullExt<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
