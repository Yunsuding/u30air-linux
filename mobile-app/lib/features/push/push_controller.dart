import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/connection_controller.dart';
import 'push_models.dart';
import 'push_patch_builder.dart';

export 'push_models.dart';

final NotifierProvider<PushCenterController, PushCenterState>
    pushCenterProvider =
    NotifierProvider<PushCenterController, PushCenterState>(
  PushCenterController.new,
);

class PushCenterController extends Notifier<PushCenterState> {
  int _sessionGen = 0;
  int _lifecycleGen = 0;
  int _loadSeq = 0;
  int _writeGen = 0;
  int? _activeSilentSeq;
  bool _writeInFlight = false;
  bool _disposed = false;

  bool _isValid(int sGen) => !_disposed && sGen == _sessionGen;

  bool _hasUnresolvedBlockingWrite(String method) =>
      hasUnresolvedPushBlockingWrite(
        ref.read(connectionProvider).activePendingWrites,
        method,
      );

  @override
  PushCenterState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _lifecycleGen++;
      _loadSeq++;
      _writeGen++;
      _activeSilentSeq = null;
      _writeInFlight = false;
    });
    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changed = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changed) {
        _sessionGen++;
        _lifecycleGen++;
        _loadSeq++;
        _writeGen++;
        _activeSilentSeq = null;
        _writeInFlight = false;
        state = const PushCenterState();
      }
    });
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      if (prev != resumed) {
        _lifecycleGen++;
        _activeSilentSeq = null;
      }
    });
    return const PushCenterState();
  }

  /// On-demand refresh (NO periodic background timers; deduplicates silent reads).
  Future<bool> refresh({bool silent = false}) async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated || !ref.read(appLifecycleProvider)) {
      if (!silent) {
        state = state.copyWith(
          loading: false,
          configKnown: false,
          retryQueueKnown: false,
          clearConfig: true,
          clearRetryQueue: true,
        );
      }
      return false;
    }
    if (_writeInFlight || state.busy) {
      if (!silent && state.loading) state = state.copyWith(loading: false);
      return false;
    }
    if (silent && _activeSilentSeq != null) return false;
    final reqDevId = conn.activeDeviceId;
    final reqEpoch = conn.sessionEpoch;
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    final writeGenAtStart = _writeGen;
    final seq = ++_loadSeq;
    if (silent) {
      _activeSilentSeq = seq;
    } else {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'comm.push_get',
            params: const {},
            expectedDeviceId: reqDevId,
            expectedEpoch: reqEpoch,
            receiveTimeout: const Duration(seconds: 12),
          );
      if (!_isValid(sGen) ||
          lifeGen != _lifecycleGen ||
          seq != _loadSeq ||
          writeGenAtStart != _writeGen ||
          _writeInFlight ||
          state.busy ||
          !ref.read(appLifecycleProvider)) {
        return false;
      }
      if (env == null || !env.ok) {
        state = state.copyWith(
          loading: false,
          configKnown: false,
          retryQueueKnown: false,
          clearConfig: true,
          clearRetryQueue: true,
          clearBoundIdentity: true,
          error: silent
              ? state.error
              : sanitizePushDisplayText(env?.errorMessage ?? '未能读取推送配置'),
        );
        return false;
      }
      return _applyCommView(
        env.data,
        silent: silent,
        deviceId: reqDevId,
        epoch: reqEpoch,
      );
    } finally {
      if (silent && _isValid(sGen) && _activeSilentSeq == seq) {
        _activeSilentSeq = null;
      }
      if (_isValid(sGen) && !_writeInFlight && seq == _loadSeq && state.loading) {
        state = state.copyWith(loading: false);
      }
    }
  }

  bool _applyCommView(
    Map<String, dynamic> data, {
    required String? deviceId,
    required int epoch,
    bool silent = false,
  }) {
    final parsed = parseCommPushViewPayload(data);
    if (parsed.config == null) {
      state = state.copyWith(
        loading: false,
        configKnown: false,
        retryQueueKnown: parsed.retryQueue != null,
        clearConfig: true,
        retryQueue: parsed.retryQueue,
        clearRetryQueue: parsed.retryQueue == null,
        clearBoundIdentity: true,
        error: silent ? state.error : '服务端返回了不完整的推送配置',
      );
      return false;
    }
    state = state.copyWith(
      loading: false,
      configKnown: true,
      retryQueueKnown: parsed.retryQueue != null,
      config: parsed.config,
      retryQueue: parsed.retryQueue,
      clearRetryQueue: parsed.retryQueue == null,
      tgBot: parsed.tgBot,
      cardCandidates: parsed.cardCandidates,
      cardRoutes: parsed.cardRoutes,
      events: parsed.events,
      dataVersion: state.dataVersion + 1,
      boundDeviceId: deviceId,
      boundEpoch: epoch,
      clearError: !silent,
    );
    return parsed.retryQueue != null;
  }

  /// Strict 3-state secret save: blank omits field (keeps server value),
  /// masked previews are rejected, explicit `clear_*` flags clear server secret.
  Future<({bool ok, String message})> savePushConfig({
    required bool enabled,
    required bool pushSms,
    required bool pushCalls,
    required bool autoHangupCalls,
    required bool tgBotEnabled,
    required String keywordBlocklist,
    String barkUrl = '',
    bool clearBark = false,
    String tgBotToken = '',
    String? tgChatId,
    String? tgApiBase,
    bool clearTg = false,
    String webhookUrl = '',
    String webhookSecret = '',
    bool clearWebhook = false,
    String pushplusToken = '',
    bool clearPushplus = false,
    String? smtpHost,
    int? smtpPort,
    String? smtpUser,
    String smtpPass = '',
    String? smtpFrom,
    String? smtpTo,
    String? smtpTls,
    bool clearSmtp = false,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    final cur = state.config;
    if (!state.configKnown || cur == null) {
      return (ok: false, message: '请先刷新读取当前推送配置后再保存');
    }
    final built = buildPushConfigPatch(
      current: cur,
      enabled: enabled,
      pushSms: pushSms,
      pushCalls: pushCalls,
      autoHangupCalls: autoHangupCalls,
      tgBotEnabled: tgBotEnabled,
      keywordBlocklist: keywordBlocklist,
      barkUrl: barkUrl,
      clearBark: clearBark,
      tgBotToken: tgBotToken,
      tgChatId: tgChatId,
      tgApiBase: tgApiBase,
      clearTg: clearTg,
      webhookUrl: webhookUrl,
      webhookSecret: webhookSecret,
      clearWebhook: clearWebhook,
      pushplusToken: pushplusToken,
      clearPushplus: clearPushplus,
      smtpHost: smtpHost,
      smtpPort: smtpPort,
      smtpUser: smtpUser,
      smtpPass: smtpPass,
      smtpFrom: smtpFrom,
      smtpTo: smtpTo,
      smtpTls: smtpTls,
      clearSmtp: clearSmtp,
    );
    if (built.error != null || built.patch == null) {
      return (ok: false, message: built.error ?? '推送配置参数无效');
    }
    return _runPushWrite(
      method: 'comm.push_set',
      params: built.patch!,
      scope: 'comm:push_set',
      fallbackOk: '通知推送与来电规则已保存',
      applyViewOnOk: true,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
    );
  }

  Future<({bool ok, String message})> testPush({
    String channel = '',
    String? cardId,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) {
    final cleanCh = channel.trim();
    final cleanCard = cardId?.trim() ?? '';
    return _runPushWrite(
      method: 'comm.push_test',
      params: {
        if (cleanCh.isNotEmpty) 'channel': cleanCh,
        if (cleanCard.isNotEmpty) 'card_id': cleanCard,
      },
      scope: cleanCard.isNotEmpty
          ? 'comm:push_test:card'
          : (cleanCh.isNotEmpty ? 'comm:push_test:$cleanCh' : 'comm:push_test'),
      fallbackOk: '已发送测试推送，请在接收端查收',
      timeout: const Duration(seconds: 30),
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
    );
  }

  Future<({bool ok, String message})> testTgBot({
    String? cardId,
    String draftToken = '',
    String draftApiBase = '',
    required String expectedDeviceId,
    required int expectedEpoch,
  }) {
    final cleanCard = cardId?.trim() ?? '';
    final built = buildTgTestParams(
      state: state,
      cardId: cleanCard,
      draftToken: draftToken,
      draftApiBase: draftApiBase,
    );
    if (built.error != null || built.params == null) {
      return Future.value((ok: false, message: built.error ?? 'TG 测试参数无效'));
    }
    return _runPushWrite(
      method: 'comm.tg_test',
      params: built.params!,
      scope: cleanCard.isNotEmpty ? 'comm:tg_test:card' : 'comm:tg_test',
      fallbackOk: 'Telegram Bot 连通正常',
      timeout: const Duration(seconds: 20),
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
    );
  }

  Future<({bool ok, String message})> retryQueueNow({
    required String expectedDeviceId,
    required int expectedEpoch,
  }) =>
      _runPushWrite(
        method: 'comm.push_retry_now',
        params: const {},
        scope: 'comm:push_retry_now',
        fallbackOk: '已触发重发待重试通知',
        applyViewOnOk: true,
        timeout: const Duration(seconds: 45),
        expectedDeviceId: expectedDeviceId,
        expectedEpoch: expectedEpoch,
      );

  Future<({bool ok, String message})> saveCardRoute({
    required String cardId,
    required bool enabled,
    String label = '',
    String webhookUrl = '',
    String webhookSecret = '',
    bool clearWebhook = false,
    bool clearWebhookSecret = false,
    String? tgChatId,
    String? tgApiBase,
    String tgBotToken = '',
    bool clearTg = false,
    bool clearTgToken = false,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) {
    final built = buildCardRoutePayload(
      cardId: cardId,
      existing: state.cardRoutes[cardId.trim()],
      enabled: enabled,
      label: label,
      webhookUrl: webhookUrl,
      webhookSecret: webhookSecret,
      clearWebhook: clearWebhook,
      clearWebhookSecret: clearWebhookSecret,
      tgChatId: tgChatId,
      tgApiBase: tgApiBase,
      tgBotToken: tgBotToken,
      clearTg: clearTg,
      clearTgToken: clearTgToken,
    );
    if (built.error != null || built.payload == null) {
      return Future.value((ok: false, message: built.error ?? '单卡路由参数无效'));
    }
    return _runPushWrite(
      method: 'comm.card_route_set',
      params: built.payload!,
      scope: 'comm:card_route_set',
      fallbackOk: '已保存独立转发通道',
      applyViewOnOk: true,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
    );
  }

  Future<({bool ok, String message})> deleteCardRoute(
    String cardId, {
    required String expectedDeviceId,
    required int expectedEpoch,
  }) {
    final cleanCard = cardId.trim();
    if (cleanCard.isEmpty) return Future.value((ok: false, message: '缺少目标卡片标识'));
    return _runPushWrite(
      method: 'comm.card_route_delete',
      params: {'card_id': cleanCard},
      scope: 'comm:card_route_delete',
      fallbackOk: '已移除独立转发配置',
      applyViewOnOk: true,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
    );
  }

  Future<({bool ok, String message})> _runPushWrite({
    required String method,
    required Map<String, dynamic> params,
    required String scope,
    required String fallbackOk,
    bool applyViewOnOk = false,
    Duration timeout = const Duration(seconds: 25),
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    final conn = ref.read(connectionProvider);
    final cleanDevId = expectedDeviceId.trim();
    if (cleanDevId.isEmpty || expectedEpoch <= 0 || cleanDevId != conn.activeDeviceId || expectedEpoch != conn.sessionEpoch) {
      return (ok: false, message: '设备会话未就绪或已切换，已取消本次推送操作');
    }
    if (state.busy) return (ok: false, message: '正在执行其他推送操作');
    if (_hasUnresolvedBlockingWrite(method)) return (ok: false, message: '存在未核实的同类型操作记录，请先在配置中心核对或归档后再试');
    if (!ref.read(appLifecycleProvider)) return (ok: false, message: '应用不在前台，暂不允许执行推送操作');
    final sGen = _sessionGen;
    final lifeGen = _lifecycleGen;
    _writeInFlight = true;
    _writeGen++;
    _loadSeq++;
    _activeSilentSeq = null;
    state = state.copyWith(busy: true, loading: false, clearError: true, clearNotice: true);
    var needFollowupRefresh = false;
    late ({bool ok, String message}) result;
    try {
      final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
            rpcMethod: method,
            params: params,
            targetScope: scope,
            expectedDeviceId: cleanDevId,
            expectedEpoch: expectedEpoch,
            receiveTimeout: timeout,
            preDispatchGuard: () {
              if (lifeGen != _lifecycleGen || !ref.read(appLifecycleProvider)) {
                return '应用已切换前后台，已中止操作';
              }
              if (_hasUnresolvedBlockingWrite(method)) {
                return '存在未核实的同类型操作记录，已中止重复提交';
              }
              return null;
            },
          );
      if (!_isValid(sGen) ||
          lifeGen != _lifecycleGen ||
          !ref.read(appLifecycleProvider) ||
          env == null) {
        result = (ok: false, message: '会话或前后台已切换，请刷新核实结果');
      } else {
        final outcome = classifyWriteOutcome(
          env,
          action: method,
          isDefinitiveCheck: ConnectionController.isDefinitiveWriteResponse,
        );
        if (outcome.kind == WriteOutcomeKind.succeeded) {
          if (applyViewOnOk && env.data['config'] is Map) {
            _applyCommView(
              env.data,
              silent: true,
              deviceId: cleanDevId,
              epoch: expectedEpoch,
            );
          } else if (applyViewOnOk) {
            needFollowupRefresh = true;
          }
          final msg = formatPushSuccessMessage(env.data, fallbackOk);
          state = state.copyWith(notice: msg);
          result = (ok: true, message: msg);
        } else if (outcome.kind == WriteOutcomeKind.unknown) {
          const msg = '操作结果未知，请勿重复发送；请刷新核实或前往配置中心归档';
          state = state.copyWith(error: msg);
          result = (ok: false, message: msg);
        } else {
          final err = sanitizePushDisplayText(
            env.errorMessage ?? pStr(env.data['error']),
          );
          final msg = err.isNotEmpty ? err : '推送操作失败';
          state = state.copyWith(error: msg);
          result = (ok: false, message: msg);
        }
      }
    } finally {
      if (_isValid(sGen)) {
        _writeInFlight = false;
        _writeGen++;
        _loadSeq++;
        state = state.copyWith(busy: false);
      }
    }
    if (needFollowupRefresh &&
        _isValid(sGen) &&
        lifeGen == _lifecycleGen &&
        ref.read(appLifecycleProvider)) {
      unawaited(refresh(silent: true));
    }
    return result;
  }

  void clearMessages() {
    state = state.copyWith(clearError: true, clearNotice: true);
  }
}
