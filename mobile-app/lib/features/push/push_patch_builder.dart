import '../../core/models/device_profile.dart';
import 'push_models.dart';

/// Builds a validated `comm.push_set` patch enforcing 3-state secret handling
/// (blank omits field, masked previews rejected, explicit `clear_*` clears).
({Map<String, dynamic>? patch, String? error}) buildPushConfigPatch({
  required PushConfigView current,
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
}) {
  if (!clearBark && looksLikeMaskedPreview(barkUrl, current.barkPreview)) {
    return (patch: null, error: '检测到脱敏预览值，请留空保持原 Bark 地址或填写完整新地址');
  }
  if (!clearTg && looksLikeMaskedPreview(tgBotToken, current.tgTokenPreview)) {
    return (patch: null, error: '检测到脱敏预览值，请留空保持原 TG Token 或填写完整新 Token');
  }
  if (!clearWebhook &&
      (looksLikeMaskedPreview(webhookUrl, current.webhookPreview) ||
          looksLikeMaskedPreview(webhookSecret, ''))) {
    return (patch: null, error: '检测到脱敏预览值，请留空保持原 Webhook 或填写完整新值');
  }
  if (!clearPushplus &&
      looksLikeMaskedPreview(pushplusToken, current.pushplusPreview)) {
    return (patch: null, error: '检测到脱敏预览值，请留空保持原 PushPlus Token 或填写完整新 Token');
  }
  if (!clearSmtp && looksLikeMaskedPreview(smtpPass, '')) {
    return (patch: null, error: '检测到脱敏预览值，请留空保持原 SMTP 密码或填写完整新密码');
  }
  final patch = <String, dynamic>{
    'enabled': enabled,
    'push_sms': pushSms,
    'push_calls': pushCalls,
    'auto_hangup_calls': autoHangupCalls,
    'tg_bot_enabled': tgBotEnabled,
    'keyword_blocklist': keywordBlocklist.trim(),
    if (clearBark)
      'clear_bark': true
    else if (barkUrl.trim().isNotEmpty)
      'bark_url': barkUrl.trim(),
    if (clearTg)
      'clear_tg': true
    else ...{
      if (tgBotToken.trim().isNotEmpty) 'tg_bot_token': tgBotToken.trim(),
      if (tgChatId != null) 'tg_chat_id': tgChatId.trim(),
      if (tgApiBase != null) 'tg_api_base': tgApiBase.trim(),
    },
    if (clearWebhook)
      'clear_webhook': true
    else ...{
      if (webhookUrl.trim().isNotEmpty) 'webhook_url': webhookUrl.trim(),
      if (webhookSecret.trim().isNotEmpty) 'webhook_secret': webhookSecret.trim(),
    },
    if (clearPushplus)
      'clear_pushplus': true
    else if (pushplusToken.trim().isNotEmpty)
      'pushplus_token': pushplusToken.trim(),
    if (clearSmtp)
      'clear_smtp': true
    else ...{
      if (smtpHost != null) 'smtp_host': smtpHost.trim(),
      if (smtpPort != null) 'smtp_port': smtpPort,
      if (smtpUser != null) 'smtp_user': smtpUser.trim(),
      if (smtpPass.trim().isNotEmpty) 'smtp_pass': smtpPass,
      if (smtpFrom != null) 'smtp_from': smtpFrom.trim(),
      if (smtpTo != null) 'smtp_to': smtpTo.trim(),
      if (smtpTls != null) 'smtp_tls': smtpTls,
    },
  };
  return (patch: patch, error: null);
}

/// Builds a validated `comm.card_route_set` payload with 3-state secret checks.
({Map<String, dynamic>? payload, String? error}) buildCardRoutePayload({
  required String cardId,
  required CardRouteEntry? existing,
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
}) {
  final cleanCard = cardId.trim();
  if (cleanCard.isEmpty) return (payload: null, error: '缺少目标卡片标识');
  if (!clearWebhook &&
      looksLikeMaskedPreview(webhookUrl, existing?.webhookPreview ?? '')) {
    return (payload: null, error: '请留空保持原 Webhook 地址或填写完整新地址');
  }
  if (!clearWebhookSecret &&
      !clearWebhook &&
      looksLikeMaskedPreview(webhookSecret, '')) {
    return (payload: null, error: '请留空保持原 Webhook Secret 或填写完整新值');
  }
  if (!clearTg &&
      !clearTgToken &&
      looksLikeMaskedPreview(tgBotToken, existing?.tgTokenPreview ?? '')) {
    return (payload: null, error: '请留空保持原 TG Token 或填写完整新 Token');
  }
  final req = <String, dynamic>{
    'card_id': cleanCard,
    'enabled': enabled,
    if (label.trim().isNotEmpty) 'label': label.trim(),
    if (clearWebhook)
      'clear_webhook': true
    else ...{
      if (webhookUrl.trim().isNotEmpty) 'webhook_url': webhookUrl.trim(),
      if (clearWebhookSecret)
        'clear_webhook_secret': true
      else if (webhookSecret.trim().isNotEmpty)
        'webhook_secret': webhookSecret.trim(),
    },
    if (clearTg)
      'clear_tg': true
    else ...{
      if (tgChatId != null) 'tg_chat_id': tgChatId.trim(),
      if (tgApiBase != null) 'tg_api_base': tgApiBase.trim(),
      if (clearTgToken)
        'clear_tg_token': true
      else if (tgBotToken.trim().isNotEmpty)
        'tg_bot_token': tgBotToken.trim(),
    },
  };
  return (payload: req, error: null);
}

/// Parses a `comm.push_get` (or write-response) payload into strongly typed views.
({
  PushConfigView? config,
  PushRetryQueueStats? retryQueue,
  TgBotStatusInfo tgBot,
  List<CardPushCandidate> cardCandidates,
  Map<String, CardRouteEntry> cardRoutes,
  List<PushEventItem> events,
}) parseCommPushViewPayload(Map<String, dynamic> data) {
  final rq = PushRetryQueueStats.tryParse(data['retry_queue']);
  final cfgRaw = data['config'];
  final tg = data['tg_bot'] is Map
      ? TgBotStatusInfo.fromJson(
          Map<String, dynamic>.from(data['tg_bot'] as Map),
        )
      : const TgBotStatusInfo();
  if (cfgRaw is! Map) {
    return (
      config: null,
      retryQueue: rq,
      tgBot: tg,
      cardCandidates: const [],
      cardRoutes: const {},
      events: const [],
    );
  }
  final cfgMap = Map<String, dynamic>.from(cfgRaw);
  final cfg = PushConfigView.fromJson(cfgMap);
  final cands = <CardPushCandidate>[];
  if (data['card_candidates'] is List) {
    for (final raw in data['card_candidates'] as List) {
      if (raw is Map) {
        cands.add(CardPushCandidate.fromJson(Map<String, dynamic>.from(raw)));
      }
    }
  }
  final routes = <String, CardRouteEntry>{};
  if (cfgMap['card_routes'] is Map) {
    (cfgMap['card_routes'] as Map).forEach((k, v) {
      if (v is Map) {
        final key = k.toString();
        routes[key] = CardRouteEntry.fromJson(
          key,
          Map<String, dynamic>.from(v),
        );
      }
    });
  }
  final events = <PushEventItem>[];
  if (data['events'] is List) {
    for (final raw in data['events'] as List) {
      if (raw is Map) {
        events.add(PushEventItem.fromJson(Map<String, dynamic>.from(raw)));
      }
    }
  }
  return (
    config: cfg,
    retryQueue: rq,
    tgBot: tg,
    cardCandidates: List<CardPushCandidate>.unmodifiable(cands),
    cardRoutes: Map<String, CardRouteEntry>.unmodifiable(routes),
    events: List<PushEventItem>.unmodifiable(events),
  );
}

final RegExp _tgBotUsernameRe = RegExp(r'^[A-Za-z0-9_]{3,32}$');

/// Formats a successful push/TG RPC reply while strictly allowlisting `bot_username`.
String formatPushSuccessMessage(Map<String, dynamic> data, String fallbackOk) {
  final rawBotUser =
      pStr(data['bot_username']).replaceFirst(RegExp(r'^@+'), '');
  final botUser = _tgBotUsernameRe.hasMatch(rawBotUser) ? rawBotUser : '';
  final rawMsg = sanitizePushDisplayText(pStr(data['msg']));
  if (botUser.isNotEmpty) return 'Bot 连通正常：@$botUser';
  return rawMsg.isNotEmpty ? rawMsg : fallbackOk;
}

/// Validates draft TG test token against card-scoped (or global) masked preview.
({Map<String, dynamic>? params, String? error}) buildTgTestParams({
  required PushCenterState state,
  String? cardId,
  String draftToken = '',
  String draftApiBase = '',
}) {
  final cleanCard = cardId?.trim() ?? '';
  final cardPreview = cleanCard.isNotEmpty
      ? (state.cardRoutes[cleanCard]?.tgTokenPreview ?? '')
      : '';
  final targetPreview =
      cardPreview.isNotEmpty ? cardPreview : (state.config?.tgTokenPreview ?? '');
  if (draftToken.trim().isNotEmpty &&
      looksLikeMaskedPreview(draftToken, targetPreview)) {
    return (
      params: null,
      error: '检测到脱敏预览值，请留空使用已保存 Token 或输入完整新 Token',
    );
  }
  return (
    params: {
      if (cleanCard.isNotEmpty) 'card_id': cleanCard,
      if (draftToken.trim().isNotEmpty) 'tg_bot_token': draftToken.trim(),
      if (draftApiBase.trim().isNotEmpty) 'tg_api_base': draftApiBase.trim(),
    },
    error: null,
  );
}

const List<String> pushConfigWriteActions = [
  'comm.push_set',
  'comm.card_route_set',
  'comm.card_route_delete',
];

/// Returns true if an unresolved (`inFlight` or `needsVerification`) write of
/// the same conflict class blocks dispatching [method].
bool hasUnresolvedPushBlockingWrite(
  Iterable<PendingWriteRecord> writes,
  String method,
) {
  final isConfigMut = pushConfigWriteActions.contains(method);
  return writes.any((r) {
    final unresolved = r.status == PendingWriteStatus.inFlight ||
        r.status == PendingWriteStatus.needsVerification;
    if (!unresolved) return false;
    return isConfigMut ? pushConfigWriteActions.contains(r.action) : r.action == method;
  });
}
