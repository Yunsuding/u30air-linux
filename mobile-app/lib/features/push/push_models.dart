import '../../core/state/write_outcome.dart';

/// Strips URLs, bot tokens, secret key-value pairs (including quoted values with
/// spaces), and control characters from external server messages.
String sanitizePushDisplayText(String raw, {int maxLen = 140}) =>
    sanitizeLedgerText(raw, maxLen: maxLen);

String pStr(dynamic v) => v == null ? '' : v.toString().trim();

bool pBool(dynamic v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v == 1 || v == '1' || v == 'true') return true;
  if (v == 0 || v == '0' || v == 'false') return false;
  return fallback;
}

int? pStrictInt(dynamic v) => v is int ? v : null;

/// Rejects accidental write-back of masked previews from `comm.push_get`.
bool looksLikeMaskedPreview(String input, String preview) {
  final clean = input.trim();
  if (clean.isEmpty) return false;
  if (preview.isNotEmpty && clean == preview.trim()) return true;
  return clean.contains('***') || clean.contains('••') || clean.contains('…');
}

class PushRetryQueueStats {
  const PushRetryQueueStats({
    this.pending,
    this.maxItems = 0,
    this.oldestAgeSec = 0,
    this.lastError = '',
    this.waitingSms = 0,
    this.retrying = 0,
    this.failed = 0,
    this.expired = 0,
  });

  /// Strictly integer `retry_queue.pending` ONLY (never summed with retrying/failed/expired).
  final int? pending;
  final int maxItems;
  final int oldestAgeSec;
  final String lastError;
  final int waitingSms;
  final int retrying;
  final int failed;
  final int expired;

  static PushRetryQueueStats? tryParse(dynamic raw) {
    if (raw is! Map) return null;
    final pend = raw['pending'];
    if (pend is! int || pend < 0) return null;
    return PushRetryQueueStats(
      pending: pend,
      maxItems: pStrictInt(raw['max_items']) ?? 0,
      oldestAgeSec: pStrictInt(raw['oldest_age_s']) ?? 0,
      lastError: sanitizePushDisplayText(pStr(raw['last_error'])),
      waitingSms: pStrictInt(raw['waiting_sms']) ?? 0,
      retrying: pStrictInt(raw['retrying']) ?? 0,
      failed: pStrictInt(raw['failed']) ?? 0,
      expired: pStrictInt(raw['expired']) ?? 0,
    );
  }
}

class TgBotStatusInfo {
  const TgBotStatusInfo({
    this.enabled = false,
    this.configured = false,
    this.running = false,
    this.lastError = '',
    this.lastPollAt = '',
    this.handledCount = 0,
  });

  final bool enabled;
  final bool configured;
  final bool running;
  final String lastError;
  final String lastPollAt;
  final int handledCount;

  factory TgBotStatusInfo.fromJson(Map<String, dynamic> j) => TgBotStatusInfo(
        enabled: pBool(j['enabled']),
        configured: pBool(j['configured']),
        running: pBool(j['running']),
        lastError: sanitizePushDisplayText(pStr(j['last_error'])),
        lastPollAt: sanitizeLedgerText(pStr(j['last_poll_at']), maxLen: 40),
        handledCount: pStrictInt(j['handled_count']) ?? 0,
      );
}

class CardRouteEntry {
  const CardRouteEntry({
    required this.cardId,
    this.lineId = '',
    this.label = '',
    this.iccidMasked = '',
    this.phone = '',
    this.slot = 0,
    this.enabled = false,
    this.active = false,
    this.webhookConfigured = false,
    this.webhookPreview = '',
    this.webhookSecretSet = false,
    this.tgChatId = '',
    this.tgApiBase = '',
    this.tgTokenSet = false,
    this.tgTokenPreview = '',
    this.tgUsesGlobalToken = false,
    this.tgMissingToken = false,
    this.tgConfigured = false,
    this.updatedAt = '',
  });

  final String cardId;
  final String lineId;
  final String label;
  final String iccidMasked;
  final String phone;
  final int slot;
  final bool enabled;
  final bool active;
  final bool webhookConfigured;
  final String webhookPreview;
  final bool webhookSecretSet;
  final String tgChatId;
  final String tgApiBase;
  final bool tgTokenSet;
  final String tgTokenPreview;
  final bool tgUsesGlobalToken;
  final bool tgMissingToken;
  final bool tgConfigured;
  final String updatedAt;

  factory CardRouteEntry.fromJson(String key, Map<String, dynamic> j) =>
      CardRouteEntry(
        cardId: pStr(j['card_id']).isNotEmpty ? pStr(j['card_id']) : key,
        lineId: pStr(j['line_id']),
        label: pStr(j['label']),
        iccidMasked: pStr(j['iccid_masked']),
        phone: pStr(j['phone']),
        slot: pStrictInt(j['slot']) ?? 0,
        enabled: pBool(j['enabled']),
        active: pBool(j['active']),
        webhookConfigured: pBool(j['webhook_configured']),
        webhookPreview: pStr(j['webhook_preview']),
        webhookSecretSet: pBool(j['webhook_secret_set']),
        tgChatId: pStr(j['tg_chat_id']),
        tgApiBase: pStr(j['tg_api_base']),
        tgTokenSet: pBool(j['tg_token_set']),
        tgTokenPreview: pStr(j['tg_token_preview']),
        tgUsesGlobalToken: pBool(j['tg_uses_global_token']),
        tgMissingToken: pBool(j['tg_missing_token']),
        tgConfigured: pBool(j['tg_configured']),
        updatedAt: pStr(j['updated_at']),
      );
}

class CardPushCandidate {
  const CardPushCandidate({
    required this.cardId,
    this.lineId = '',
    this.label = '',
    this.iccidMasked = '',
    this.phone = '',
    this.slot = 0,
    this.routeConfigured = false,
    this.route,
  });

  final String cardId;
  final String lineId;
  final String label;
  final String iccidMasked;
  final String phone;
  final int slot;
  final bool routeConfigured;
  final CardRouteEntry? route;

  factory CardPushCandidate.fromJson(Map<String, dynamic> j) {
    final cid = pStr(j['card_id']);
    final rRaw = j['route'];
    final configured = pBool(j['route_configured']) && rRaw is Map;
    return CardPushCandidate(
      cardId: cid,
      lineId: pStr(j['line_id']),
      label: pStr(j['label']),
      iccidMasked: pStr(j['iccid_masked']),
      phone: pStr(j['phone']),
      slot: pStrictInt(j['slot']) ?? 0,
      routeConfigured: configured,
      route: configured
          ? CardRouteEntry.fromJson(cid, Map<String, dynamic>.from(rRaw))
          : null,
    );
  }
}

class PushEventItem {
  const PushEventItem({
    this.kind = '',
    this.title = '',
    this.detail = '',
    this.time = '',
    this.ok = true,
  });

  final String kind;
  final String title;
  final String detail;
  final String time;
  final bool ok;

  factory PushEventItem.fromJson(Map<String, dynamic> j) => PushEventItem(
        kind: pStr(j['kind']),
        title: sanitizePushDisplayText(pStr(j['title']), maxLen: 80),
        detail: sanitizePushDisplayText(pStr(j['detail']), maxLen: 120),
        time: pStr(j['time']).isNotEmpty ? pStr(j['time']) : pStr(j['at']),
        ok: j['ok'] == 1 || j['ok'] == true || j['ok'] == '1',
      );
}

class PushConfigView {
  const PushConfigView({
    this.enabled = false,
    this.pushSms = true,
    this.pushCalls = true,
    this.autoHangupCalls = false,
    this.tgBotEnabled = false,
    this.keywordBlocklist = '',
    this.barkConfigured = false,
    this.barkPreview = '',
    this.tgConfigured = false,
    this.tgTokenSet = false,
    this.tgTokenPreview = '',
    this.tgChatId = '',
    this.tgApiBase = '',
    this.webhookConfigured = false,
    this.webhookPreview = '',
    this.webhookSecretSet = false,
    this.pushplusConfigured = false,
    this.pushplusPreview = '',
    this.smtpConfigured = false,
    this.smtpHost = '',
    this.smtpPort = 465,
    this.smtpUser = '',
    this.smtpFrom = '',
    this.smtpTo = '',
    this.smtpTls = 'ssl',
    this.smtpPassSet = false,
    this.cardRouteCount = 0,
  });

  final bool enabled;
  final bool pushSms;
  final bool pushCalls;
  final bool autoHangupCalls;
  final bool tgBotEnabled;
  final String keywordBlocklist;
  final bool barkConfigured;
  final String barkPreview;
  final bool tgConfigured;
  final bool tgTokenSet;
  final String tgTokenPreview;
  final String tgChatId;
  final String tgApiBase;
  final bool webhookConfigured;
  final String webhookPreview;
  final bool webhookSecretSet;
  final bool pushplusConfigured;
  final String pushplusPreview;
  final bool smtpConfigured;
  final String smtpHost;
  final int smtpPort;
  final String smtpUser;
  final String smtpFrom;
  final String smtpTo;
  final String smtpTls;
  final bool smtpPassSet;
  final int cardRouteCount;

  int get activeChannelCount =>
      (barkConfigured ? 1 : 0) +
      (tgConfigured ? 1 : 0) +
      (webhookConfigured ? 1 : 0) +
      (pushplusConfigured ? 1 : 0) +
      (smtpConfigured ? 1 : 0);

  factory PushConfigView.fromJson(Map<String, dynamic> j) => PushConfigView(
        enabled: pBool(j['enabled']),
        pushSms: pBool(j['push_sms'], true),
        pushCalls: pBool(j['push_calls'], true),
        autoHangupCalls: pBool(j['auto_hangup_calls']),
        tgBotEnabled: pBool(j['tg_bot_enabled']),
        keywordBlocklist: pStr(j['keyword_blocklist']),
        barkConfigured: pBool(j['bark_configured']),
        barkPreview: pStr(j['bark_preview']),
        tgConfigured: pBool(j['tg_configured']),
        tgTokenSet: pBool(j['tg_token_set']),
        tgTokenPreview: pStr(j['tg_token_preview']),
        tgChatId: pStr(j['tg_chat_id']),
        tgApiBase: pStr(j['tg_api_base']),
        webhookConfigured: pBool(j['webhook_configured']),
        webhookPreview: pStr(j['webhook_preview']),
        webhookSecretSet: pBool(j['webhook_secret_set']),
        pushplusConfigured: pBool(j['pushplus_configured']),
        pushplusPreview: pStr(j['pushplus_preview']),
        smtpConfigured: pBool(j['smtp_configured']),
        smtpHost: pStr(j['smtp_host']),
        smtpPort: pStrictInt(j['smtp_port']) ?? 465,
        smtpUser: pStr(j['smtp_user']),
        smtpFrom: pStr(j['smtp_from']),
        smtpTo: pStr(j['smtp_to']),
        smtpTls: pStr(j['smtp_tls']).isNotEmpty ? pStr(j['smtp_tls']) : 'ssl',
        smtpPassSet: pBool(j['smtp_pass_set']),
        cardRouteCount: pStrictInt(j['card_route_count']) ?? 0,
      );
}

class PushCenterState {
  const PushCenterState({
    this.loading = false,
    this.busy = false,
    this.configKnown = false,
    this.retryQueueKnown = false,
    this.config,
    this.retryQueue,
    this.tgBot,
    this.cardCandidates = const [],
    this.cardRoutes = const {},
    this.events = const [],
    this.dataVersion = 0,
    this.boundDeviceId,
    this.boundEpoch,
    this.error,
    this.notice,
  });

  final bool loading;
  final bool busy;
  final bool configKnown;
  final bool retryQueueKnown;
  final PushConfigView? config;
  final PushRetryQueueStats? retryQueue;
  final TgBotStatusInfo? tgBot;
  final List<CardPushCandidate> cardCandidates;
  final Map<String, CardRouteEntry> cardRoutes;
  final List<PushEventItem> events;
  final int dataVersion;
  final String? boundDeviceId;
  final int? boundEpoch;
  final String? error;
  final String? notice;

  /// Backwards-friendly read flag when config and queue are both fresh.
  bool get loaded => configKnown && retryQueueKnown;

  /// Strictly returns `null` when unavailable/unverified/zero so the bell badge
  /// hides instead of displaying a fake `0` or summing retrying/failed/expired.
  int? get badgePendingCount {
    final p = retryQueue?.pending;
    if (!retryQueueKnown || p == null || p <= 0) return null;
    return p;
  }

  PushCenterState copyWith({
    bool? loading,
    bool? busy,
    bool? configKnown,
    bool? retryQueueKnown,
    PushConfigView? config,
    bool clearConfig = false,
    PushRetryQueueStats? retryQueue,
    bool clearRetryQueue = false,
    TgBotStatusInfo? tgBot,
    List<CardPushCandidate>? cardCandidates,
    Map<String, CardRouteEntry>? cardRoutes,
    List<PushEventItem>? events,
    int? dataVersion,
    String? boundDeviceId,
    int? boundEpoch,
    bool clearBoundIdentity = false,
    String? error,
    bool clearError = false,
    String? notice,
    bool clearNotice = false,
  }) {
    return PushCenterState(
      loading: loading ?? this.loading,
      busy: busy ?? this.busy,
      configKnown: configKnown ?? this.configKnown,
      retryQueueKnown: retryQueueKnown ?? this.retryQueueKnown,
      config: clearConfig ? null : (config ?? this.config),
      retryQueue: clearRetryQueue ? null : (retryQueue ?? this.retryQueue),
      tgBot: tgBot ?? this.tgBot,
      cardCandidates: cardCandidates ?? this.cardCandidates,
      cardRoutes: cardRoutes ?? this.cardRoutes,
      events: events ?? this.events,
      dataVersion: dataVersion ?? this.dataVersion,
      boundDeviceId:
          clearBoundIdentity ? null : (boundDeviceId ?? this.boundDeviceId),
      boundEpoch: clearBoundIdentity ? null : (boundEpoch ?? this.boundEpoch),
      error: clearError ? null : (error ?? this.error),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}
