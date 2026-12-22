import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import '../more/device_ops_controller.dart';
import 'wifi_models.dart';

export 'wifi_models.dart';

final NotifierProvider<WifiHotspotController, WifiHotspotState>
    wifiHotspotProvider =
    NotifierProvider<WifiHotspotController, WifiHotspotState>(
  WifiHotspotController.new,
);

bool? _parseStrictBool(dynamic raw) {
  if (raw is bool) return raw;
  if (raw == 1 || raw == '1' || raw == 'true') return true;
  if (raw == 0 || raw == '0' || raw == 'false') return false;
  return null;
}

class WifiHotspotController extends Notifier<WifiHotspotState> {
  WifiHotspotController({
    this.readbackPowerDelay = const Duration(milliseconds: 2500),
    this.readbackConfigDelay = const Duration(milliseconds: 3500),
  });

  final Duration readbackPowerDelay;
  final Duration readbackConfigDelay;

  Timer? _readbackTimer;
  Completer<bool>? _readbackWaiter;
  int _sessionGen = 0;
  int _lifecycleGen = 0;
  int _loadSeq = 0;
  bool _disposed = false;

  bool _isValid(int sGen) => !_disposed && sGen == _sessionGen;

  void _cancelReadback() {
    _readbackTimer?.cancel();
    _readbackTimer = null;
    final waiter = _readbackWaiter;
    _readbackWaiter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(false);
    }
  }

  Future<bool> _waitReadback(Duration delay, int sGen, int lifeGen) {
    _cancelReadback();
    if (!_isValid(sGen) ||
        lifeGen != _lifecycleGen ||
        !ref.read(appLifecycleProvider)) {
      return Future.value(false);
    }
    final waiter = Completer<bool>();
    _readbackWaiter = waiter;
    _readbackTimer = Timer(delay, () {
      _readbackTimer = null;
      final active = _readbackWaiter;
      _readbackWaiter = null;
      if (active != null && !active.isCompleted) {
        active.complete(
          _isValid(sGen) &&
              lifeGen == _lifecycleGen &&
              ref.read(appLifecycleProvider),
        );
      }
    });
    return waiter.future;
  }

  @override
  WifiHotspotState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _lifecycleGen++;
      _cancelReadback();
    });
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      if (prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated) {
        _sessionGen++;
        _lifecycleGen++;
        _loadSeq = 0;
        _cancelReadback();
        state = const WifiHotspotState();
      }
    });
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (!resumed) {
        _lifecycleGen++;
        _loadSeq++;
        _cancelReadback();
        state = state.copyWith(
          loading: false,
          wifiKnown: false,
          clearEnabled: true,
        );
      } else if (prev == false &&
          resumed &&
          ref.read(connectionProvider).isAuthenticated) {
        unawaited(refreshAll());
      }
    });
    return const WifiHotspotState();
  }

  void clearMessages() {
    state = state.copyWith(clearError: true, clearNotice: true);
  }

  Future<bool> refreshAll({bool includeClients = true}) async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) return false;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final seq = ++_loadSeq;
    state = state.copyWith(loading: true, clearError: true);
    if (includeClients) {
      unawaited(ref.read(deviceOpsProvider.notifier).refreshAll());
    }
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'wifi.get',
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 12),
          );
      if (!_isValid(sGen) ||
          lifeGen != _lifecycleGen ||
          seq != _loadSeq ||
          !ref.read(appLifecycleProvider)) {
        return false;
      }
      if (env == null || !env.ok) {
        state = state.copyWith(
          loading: false,
          wifiKnown: false,
          clearEnabled: true,
          error: env?.errorMessage ?? '未能读取 Wi-Fi 热点状态',
        );
        return false;
      }
      final enabled = _parseStrictBool(env.data['enabled']);
      final rawSsid = env.data['ssid'];
      final rawBand = env.data['band']?.toString().trim() ?? '';
      final rawCountry =
          env.data['country']?.toString().trim().toUpperCase() ?? '';
      final rawCh = env.data['channel']?.toString().trim() ?? '';
      final bandValid = rawBand == '2.4' || rawBand == '5';
      final validOpts = bandValid && rawCountry.isNotEmpty
          ? wifiChannelOptions(rawBand, rawCountry)
          : const <({String value, String label})>[];
      final chValid = validOpts.any((o) => o.value == rawCh);
      if (enabled == null ||
          rawSsid is! String ||
          rawSsid.trim().isEmpty ||
          !bandValid ||
          rawCountry.isEmpty ||
          !chValid) {
        state = state.copyWith(
          loading: false,
          wifiKnown: false,
          clearEnabled: true,
          error: '热点返回字段缺失或异常（enabled/ssid/band/country/channel），已按未知处理',
        );
        return false;
      }
      final rawLive = env.data['channel_live']?.toString().trim() ?? '';
      state = state.copyWith(
        loading: false,
        wifiKnown: true,
        enabled: enabled,
        ssid: rawSsid,
        band: rawBand,
        country: rawCountry,
        channel: rawCh,
        channelLive: rawLive,
        configVersion: state.configVersion + 1,
        powerOutcomeUnknown: false,
        clearError: true,
      );
      return true;
    } finally {
      if (_isValid(sGen) && seq == _loadSeq && state.loading) {
        state = state.copyWith(loading: false);
      }
    }
  }

  Future<({bool ok, String message})> setPower(
    bool enable, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.busy) return (ok: false, message: '正在执行其他热点操作');
    if (!state.wifiKnown || state.enabled == null) {
      return (ok: false, message: '热点当前状态未知，请先刷新核实后再操作');
    }
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许操作热点');
    }
    final conn = ref.read(connectionProvider);
    final devId = expectedDeviceId ?? conn.activeDeviceId ?? '';
    final epoch = expectedEpoch ?? conn.sessionEpoch;
    final opId = 'wifipwr_${DateTime.now().microsecondsSinceEpoch}';
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(busy: true, clearError: true, clearNotice: true);
    try {
      final ctrl = ref.read(connectionProvider.notifier);
      final env = await ctrl.executeTrackedWrite(
        rpcMethod: 'wifi.power',
        params: {'state': enable ? 'on' : 'off'},
        targetScope: 'wifi:power:${enable ? 'on' : 'off'}',
        trackingId: opId,
        keepPendingUntilReadback: true,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        receiveTimeout: const Duration(seconds: 20),
        preDispatchGuard: () {
          if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
            return '应用已切换前后台，已中止热点操作';
          }
          return null;
        },
      );
      if (!_isValid(sGen) || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (env.ok && definitive) {
        final proceeded = await _waitReadback(readbackPowerDelay, sGen, lifeGen);
        if (!proceeded || !_isValid(sGen) || lifeGen != _lifecycleGen) {
          // Leave persisted PendingWriteRecord intact for cold-start/Config Center reconciliation.
          return (
            ok: false,
            message: '热点指令已提交，回读前应用切后台或会话变化，已保留未决记录供核对',
          );
        }
        final ok = await refreshAll(includeClients: false);
        if (!_isValid(sGen) || lifeGen != _lifecycleGen) {
          return (ok: false, message: '会话已切换');
        }
        if (ok && state.wifiKnown && state.enabled == enable) {
          final resolved = await ctrl.resolvePendingWritesByTrackingId(devId, opId);
          if (!_isValid(sGen) || lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
            return (ok: false, message: '会话或前后台已切换');
          }
          if (!resolved) {
            const msg = '设备热点状态已确认，但本地写入账本消账失败，请在配置中心核对/归档';
            state = state.copyWith(powerOutcomeUnknown: true, error: msg);
            return (ok: false, message: msg);
          }
          final msg = enable ? 'Wi-Fi 热点已确认开启' : 'Wi-Fi 热点已确认关闭（5G 蜂窝仍在线）';
          state = state.copyWith(notice: msg, powerOutcomeUnknown: false);
          return (ok: true, message: msg);
        }
        final marked = await ctrl.markPendingWriteUnknownByTrackingId(
          devId,
          opId,
          detailSummary: '热点开关回读未确认（设备不会自动回滚），请核对后知情归档',
        );
        if (!_isValid(sGen) || lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
          return (ok: false, message: '会话或前后台已切换');
        }
        final msg = marked
            ? '已提交，暂未确认热点状态（设备不会自动回滚），请重连后核对'
            : '已提交，暂未确认热点状态且本地账本标记失败，请在配置中心核对';
        state = state.copyWith(
          wifiKnown: false,
          clearEnabled: true,
          powerOutcomeUnknown: true,
          error: msg,
        );
        return (ok: false, message: msg);
      }
      if (!definitive) {
        const msg =
            '热点开关结果待核实（若通过热点直连可能已断联，设备不会自动回滚），请通过备用方式重连后在配置中心只读核对或知情归档';
        state = state.copyWith(
          wifiKnown: false,
          clearEnabled: true,
          powerOutcomeUnknown: true,
          error: msg,
        );
        return (ok: false, message: msg);
      }
      final err =
          env.errorMessage ?? env.data['error']?.toString() ?? '热点开关操作失败';
      state = state.copyWith(error: err);
      return (ok: false, message: err);
    } finally {
      if (_isValid(sGen)) {
        state = state.copyWith(busy: false);
      }
    }
  }

  Future<({bool ok, String message})> saveConfig({
    required String ssid,
    required String band,
    required String channel,
    String country = '',
    String password = '',
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.busy) return (ok: false, message: '正在执行其他热点操作');
    if (!state.wifiKnown || state.configVersion <= 0) {
      return (ok: false, message: '热点当前配置未知，请先刷新核实后再保存');
    }
    if (!ref.read(appLifecycleProvider)) {
      return (ok: false, message: '应用不在前台，暂不允许修改热点配置');
    }
    final cleanSsid = ssid.trim();
    final cleanBand = band.trim();
    final cleanCh = channel.trim();
    final cleanCountry = country.trim().toUpperCase();
    if (cleanSsid.isEmpty || cleanSsid.length > 32) {
      return (ok: false, message: 'SSID 长度需为 1~32 字符');
    }
    if (cleanBand != '5' && cleanBand != '2.4') {
      return (ok: false, message: '频段仅支持 2.4 或 5 GHz');
    }
    final effectiveCountry = cleanCountry.isEmpty ? state.country : cleanCountry;
    if (cleanCh.isEmpty ||
        !wifiChannelOptions(cleanBand, effectiveCountry).any((o) => o.value == cleanCh)) {
      return (ok: false, message: '请选择当前频段与国家码下的有效信道');
    }
    if (password.isNotEmpty && (password.length < 8 || password.length > 63)) {
      return (ok: false, message: 'Wi-Fi 密码需为 8~63 位（留空表示保持原密码）');
    }

    final params = <String, dynamic>{
      'ssid': cleanSsid,
      'band': cleanBand,
      'channel': cleanCh,
      if (cleanCountry.isNotEmpty) 'country': cleanCountry,
      if (password.isNotEmpty) 'password': password,
    };
    final conn = ref.read(connectionProvider);
    final devId = expectedDeviceId ?? conn.activeDeviceId ?? '';
    final epoch = expectedEpoch ?? conn.sessionEpoch;
    final opId = 'wificfg_${DateTime.now().microsecondsSinceEpoch}';
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    state = state.copyWith(busy: true, clearError: true, clearNotice: true);
    try {
      final ctrl = ref.read(connectionProvider.notifier);
      final env = await ctrl.executeTrackedWrite(
        rpcMethod: 'wifi.set',
        params: params,
        // Never persist SSID or password in PendingWriteStore targetScope.
        targetScope: 'wifi:set:${cleanBand}GHz:ch=$cleanCh',
        trackingId: opId,
        keepPendingUntilReadback: true,
        expectedDeviceId: devId,
        expectedEpoch: epoch,
        receiveTimeout: const Duration(seconds: 25),
        preDispatchGuard: () {
          if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
            return '应用已切换前后台，已中止热点配置保存';
          }
          return null;
        },
      );
      if (!_isValid(sGen) || env == null) {
        return (ok: false, message: '会话已切换');
      }
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (env.ok && definitive) {
        final proceeded = await _waitReadback(readbackConfigDelay, sGen, lifeGen);
        if (!proceeded || !_isValid(sGen) || lifeGen != _lifecycleGen) {
          return (
            ok: false,
            message: '热点配置已提交，回读前应用切后台或会话变化，已保留未决记录供核对',
          );
        }
        final ok = await refreshAll(includeClients: false);
        if (!_isValid(sGen) || lifeGen != _lifecycleGen) {
          return (ok: false, message: '会话已切换');
        }
        final matched = ok &&
            state.wifiKnown &&
            state.ssid == cleanSsid &&
            state.band == cleanBand &&
            state.channel == cleanCh &&
            (cleanCountry.isEmpty || state.country == cleanCountry);
        if (matched) {
          final resolved = await ctrl.resolvePendingWritesByTrackingId(devId, opId);
          if (!_isValid(sGen) || lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
            return (ok: false, message: '会话或前后台已切换');
          }
          if (!resolved) {
            const msg = '热点配置已回读匹配，但本地写入账本消账失败，请在配置中心核对/归档';
            state = state.copyWith(powerOutcomeUnknown: true, error: msg);
            return (ok: false, message: msg);
          }
          final msg = password.isNotEmpty
              ? 'SSID/频段/信道已回读确认；密码不可回读验证，如断联请使用新密码重连'
              : 'Wi-Fi 配置已回读确认（未修改密码）';
          state = state.copyWith(notice: msg, powerOutcomeUnknown: false);
          return (ok: true, message: msg);
        }
        final marked = await ctrl.markPendingWriteUnknownByTrackingId(
          devId,
          opId,
          detailSummary: '热点配置回读与预期不符，请进入热点页核对后知情归档',
        );
        if (!_isValid(sGen) || lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
          return (ok: false, message: '会话或前后台已切换');
        }
        final msg = marked
            ? '热点配置回读与目标不一致或暂未生效（设备不会自动回滚），请刷新核对'
            : '热点配置回读不一致且本地账本标记失败，请在配置中心核对';
        state = state.copyWith(
          wifiKnown: false,
          clearEnabled: true,
          powerOutcomeUnknown: true,
          error: msg,
        );
        return (ok: false, message: msg);
      }
      if (!definitive) {
        const msg =
            '热点配置结果待核实（热点重启可能导致断联，设备不会自动回滚且密码不可回读验证），请重连后在配置中心只读核对或知情归档';
        state = state.copyWith(
          wifiKnown: false,
          clearEnabled: true,
          powerOutcomeUnknown: true,
          error: msg,
        );
        return (ok: false, message: msg);
      }
      final err =
          env.errorMessage ?? env.data['error']?.toString() ?? '保存 Wi-Fi 配置失败';
      state = state.copyWith(error: err);
      return (ok: false, message: err);
    } finally {
      if (_isValid(sGen)) {
        state = state.copyWith(busy: false);
      }
    }
  }
}
