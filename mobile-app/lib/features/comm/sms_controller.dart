import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/sms_models.dart';
import '../../core/network/api_client.dart';
import '../../core/state/connection_controller.dart';

part 'sms_state.dart';
part 'sms_tracker_store.dart';
part 'sms_send_ops.dart';
part 'sms_manage_ops.dart';

/// Active sub-tab inside CommPage (0 = SMS, 1 = Dialer, 2 = VoWiFi).
final StateProvider<int> commSubTabProvider = StateProvider<int>((ref) => 0);

final NotifierProvider<SmsInboxController, SmsInboxState> smsInboxProvider =
    NotifierProvider<SmsInboxController, SmsInboxState>(
  SmsInboxController.new,
);

const String _trackerVaultKey = 'pending_sms_trackers_v1';
const String _smsSwrVaultKey = 'sms_inbox_swr_v1';
const int _maxCacheEntries = 500;
const int _maxSwrThreads = 30;
const int _maxKnownSent = 200;
const int _maxPendingTrackers = 100;
const int _commTabIndex = 2;

abstract class _SmsInboxControllerBase extends Notifier<SmsInboxState> {
  final Map<String, SmsMessageItem> _itemCache = {};
  final Set<String> _inFlightTrackerOps = {};
  Future<void> _trackerTail = Future<void>.value();
  Timer? _pollTimer;
  int _sessionGen = 0;
  int _scopeGen = 0;
  int _loadSeq = 0;
  int _loadMoreSeq = 0;
  int _sendLinesSeq = 0;
  int _selectThreadSeq = 0;
  int _actionSeq = 0;
  bool _disposed = false;
  bool _refreshInFlight = false;
  bool _loadingMoreInFlight = false;
  bool _sendLinesLoaded = false;
  bool _trackerStoreCorrupted = false;
  bool _hasLiveInboxResult = false;
  DateTime? _lastRefreshAt;

  bool get _isOnSmsTab {
    final conn = ref.read(connectionProvider);
    final tab = ref.read(activeTabIndexProvider);
    final subTab = ref.read(commSubTabProvider);
    final active = ref.read(appLifecycleProvider);
    return conn.isAuthenticated && active && tab == _commTabIndex && subTab == 0;
  }

  bool _isSessionValid(int sessionGen) =>
      !_disposed && sessionGen == _sessionGen;

  void _resetForSession(U30ConnectionState next) {
    _sessionGen++;
    _scopeGen++;
    _loadSeq = 0;
    _loadMoreSeq++;
    _sendLinesSeq++;
    _selectThreadSeq++;
    _actionSeq = 0;
    _refreshInFlight = false;
    _loadingMoreInFlight = false;
    _sendLinesLoaded = false;
    _hasLiveInboxResult = false;
    _lastRefreshAt = null;
    _itemCache.clear();
    _stopPolling();
    state = SmsInboxState(trackerStoreCorrupted: _trackerStoreCorrupted);
    if (next.isAuthenticated) {
      final sGen = _sessionGen;
      final devId = next.activeDeviceId ?? '';
      Future.microtask(() {
        if (!_isSessionValid(sGen)) return;
        _restoreTrackersForDevice(devId, sGen);
        unawaited(_restoreSwrForDevice(devId, sGen));
        _syncPolling(triggerImmediate: true);
      });
    } else {
      unawaited(_clearSwrSnapshot());
    }
  }

  Future<void> _clearSwrSnapshot() async {
    try {
      await ref.read(secureVaultProvider).writeMetadata(_smsSwrVaultKey, '');
    } catch (_) {}
  }

  Future<void> _restoreSwrForDevice(String deviceId, int sGen) async {
    if (deviceId.isEmpty ||
        !_isSessionValid(sGen) ||
        _hasLiveInboxResult ||
        state.threads.isNotEmpty) {
      return;
    }
    try {
      final raw =
          await ref.read(secureVaultProvider).readMetadata(_smsSwrVaultKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['deviceId']?.toString() != deviceId) {
        return;
      }
      if (!_isSessionValid(sGen) ||
          _hasLiveInboxResult ||
          state.threads.isNotEmpty) {
        return;
      }
      final rawCards = decoded['cards'];
      final rawThreads = decoded['threads'];
      if (rawThreads is! List || rawThreads.isEmpty) return;
      final cards = rawCards is List
          ? rawCards
              .whereType<Map>()
              .map((m) => SmsCardBucket.fromJson(Map<String, dynamic>.from(m)))
              .toList()
          : const <SmsCardBucket>[];
      final threads = rawThreads
          .whereType<Map>()
          .map((m) => SmsThreadSummary.fromJson(Map<String, dynamic>.from(m)))
          .toList();
      if (threads.isEmpty) return;
      final totalUnread = decoded['totalUnread'] is num
          ? (decoded['totalUnread'] as num).toInt()
          : 0;
      final totalCount = decoded['totalCount'] is num
          ? (decoded['totalCount'] as num).toInt()
          : threads.length;
      state = state.copyWith(
        totalUnread: totalUnread,
        totalCount: totalCount,
        cards: List<SmsCardBucket>.unmodifiable(cards),
        threads: List<SmsThreadSummary>.unmodifiable(threads),
        showingCachedSnapshot: true,
      );
    } catch (_) {}
  }

  Future<void> _persistSwrSnapshot(
    String deviceId,
    SmsInboxPageData page,
  ) async {
    if (deviceId.isEmpty) return;
    try {
      final payload = <String, dynamic>{
        'deviceId': deviceId,
        'savedAt': DateTime.now().millisecondsSinceEpoch,
        'totalUnread': page.totalUnread,
        'totalCount': page.count,
        'cards': [
          for (final c in page.cards)
            {
              'key': c.key,
              'line_id': c.lineId,
              'label': c.label,
              'iccid_masked': c.iccidMasked,
              'slot': c.slot,
              'card_phone': c.cardPhone,
              'count': c.count,
              'unread': c.unread,
            },
        ],
        'threads': [
          for (final t in page.threads.take(_maxSwrThreads))
            {
              'thread_id': t.threadId,
              'peer': t.peer,
              'slot': t.slot,
              'line_id': t.lineId,
              'iccid_masked': t.iccidMasked,
              'card_label': t.cardLabel,
              'card_phone': t.cardPhone,
              'channels': t.channels,
              'total_count': t.totalCount,
              'unread_count': t.unreadCount,
              'last_time': t.lastTime,
              'last_text': t.lastText,
              'last_direction': t.lastDirection,
              'last_kind': t.lastKind,
              'last_otp': t.lastOtp,
            },
        ],
      };
      await ref
          .read(secureVaultProvider)
          .writeMetadata(_smsSwrVaultKey, jsonEncode(payload));
    } catch (_) {}
  }

  void _syncPolling({bool triggerImmediate = false}) {
    if (_disposed || !_isOnSmsTab) {
      _stopPolling();
      return;
    }
    const staleThreshold = Duration(seconds: 5);
    final isStale = _lastRefreshAt == null ||
        DateTime.now().difference(_lastRefreshAt!) >= staleThreshold;
    if (triggerImmediate && !_refreshInFlight && (_loadSeq == 0 || isStale)) {
      // Defer loadSendLines() until the initial inbox read settles so AT checks do not contend.
      unawaited(refreshInbox());
    } else if (!_sendLinesLoaded && !_refreshInFlight) {
      unawaited(loadSendLines());
    }
    if (_pollTimer != null) return;
    _pollTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!_disposed &&
          !_refreshInFlight &&
          !_loadingMoreInFlight &&
          !state.loadingMore) {
        unawaited(refreshInbox());
      }
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _evictCacheIfNeeded() {
    while (_itemCache.length > _maxCacheEntries) {
      _itemCache.remove(_itemCache.keys.first);
    }
  }

  /// Resolves all `itemKeys` strictly against the exact frozen `sentKnownSet`
  /// sent in that request (`vowifi_inbox.go:330-342`). Returns `null` if any
  /// key cannot be deterministically mapped so the caller reloads cleanly without cache.
  List<SmsMessageItem>? _mapPageItems({
    required List<String> itemKeys,
    required List<SmsMessageItem> changedItems,
    required Map<String, SmsMessageItem> knownSnapshot,
    required Set<String> sentKnownSet,
  }) {
    if (itemKeys.toSet().length != itemKeys.length) {
      return null;
    }
    final mapped = <String, SmsMessageItem>{};
    if (changedItems.length == itemKeys.length) {
      for (var i = 0; i < itemKeys.length; i++) {
        mapped[itemKeys[i]] = changedItems[i];
      }
    } else {
      final missing =
          itemKeys.where((k) => !sentKnownSet.contains(k)).toList();
      if (missing.length != changedItems.length) {
        return null;
      }
      for (var i = 0; i < missing.length; i++) {
        mapped[missing[i]] = changedItems[i];
      }
    }

    final resolved = <SmsMessageItem>[];
    for (final k in itemKeys) {
      final hit = mapped[k] ?? knownSnapshot[k];
      if (hit == null) {
        return null;
      }
      resolved.add(hit);
    }
    for (final entry in mapped.entries) {
      _itemCache[entry.key] = entry.value;
    }
    _evictCacheIfNeeded();
    return resolved;
  }

  Future<void> _restoreTrackersForDevice(String deviceId, int sGen);
  Future<({bool ok, String error})> _upsertTrackerPersisted(
    PendingSmsTracker tracker, {
    bool requireExisting = false,
  });
  Future<bool> _removeTrackerPersisted(String deviceId, String opId);
  Future<bool> refreshInbox({
    bool forceCellular = false,
    bool resetCursor = true,
    bool bypassCache = false,
    bool isFallbackRetry = false,
  });
  Future<void> loadSendLines();
}

class SmsInboxController extends _SmsInboxControllerBase
    with _SmsTrackerStoreMixin, _SmsSendOpsMixin, _SmsManageOpsMixin {
  @override
  SmsInboxState build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _sessionGen++;
      _scopeGen++;
      _stopPolling();
    });

    ref.listen<U30ConnectionState>(connectionProvider, (prev, next) {
      final changedSession = prev?.activeDeviceId != next.activeDeviceId ||
          prev?.sessionEpoch != next.sessionEpoch ||
          prev?.isAuthenticated != next.isAuthenticated;
      if (changedSession) {
        _resetForSession(next);
      } else {
        _syncPolling();
      }
    });
    ref.listen<int>(activeTabIndexProvider, (prev, next) {
      _syncPolling(triggerImmediate: next == _commTabIndex && prev != next);
    });
    ref.listen<int>(commSubTabProvider, (prev, next) {
      _syncPolling(triggerImmediate: next == 0 && prev != next);
    });
    ref.listen<bool>(appLifecycleProvider, (prev, resumed) {
      _syncPolling(triggerImmediate: prev == false && resumed);
    });

    final conn = ref.read(connectionProvider);
    if (conn.isAuthenticated) {
      final sGen = _sessionGen;
      final devId = conn.activeDeviceId ?? '';
      Future.microtask(() {
        if (!_isSessionValid(sGen)) return;
        _restoreTrackersForDevice(devId, sGen);
        unawaited(_restoreSwrForDevice(devId, sGen));
        _syncPolling(triggerImmediate: true);
      });
    }
    return SmsInboxState(trackerStoreCorrupted: _trackerStoreCorrupted);
  }

  @override
  Future<bool> refreshInbox({
    bool forceCellular = false,
    bool resetCursor = true,
    bool bypassCache = false,
    bool isFallbackRetry = false,
  }) async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated) return false;
    if (!isFallbackRetry && _loadingMoreInFlight) {
      // Cancel in-flight pagination before replacing home page scope.
      _scopeGen++;
      _loadMoreSeq++;
      _loadingMoreInFlight = false;
      state = state.copyWith(loadingMore: false);
    }

    final sGen = _sessionGen;
    final scopeGen = resetCursor ? ++_scopeGen : _scopeGen;
    final reqSeq = ++_loadSeq;
    _refreshInFlight = true;
    final hasData = state.threads.isNotEmpty || state.items.isNotEmpty;
    state = state.copyWith(
      loading: !hasData,
      clearError: true,
      clearRefreshError: true,
    );

    try {
      final knownSnapshot = bypassCache
          ? const <String, SmsMessageItem>{}
          : Map<String, SmsMessageItem>.from(_itemCache);
      final sentKnownKeys = bypassCache
          ? const <String>[]
          : knownSnapshot.keys.take(_maxKnownSent).toList();
      final sentKnownSet = sentKnownKeys.toSet();

      final params = <String, dynamic>{
        'compact': true,
        'page_size': 40,
        'view': state.viewMode,
        if (state.selectedCard.isNotEmpty) 'card': state.selectedCard,
        if (state.selectedChannel != 'all') 'channel': state.selectedChannel,
        if (state.searchQuery.trim().isNotEmpty)
          'query': state.searchQuery.trim(),
        if (state.selectedThreadId != null && state.viewMode == 'threads')
          'thread_id': state.selectedThreadId,
        if (!bypassCache &&
            !forceCellular &&
            resetCursor &&
            state.revision.isNotEmpty)
          'revision': state.revision,
        if (forceCellular) 'force_cellular': true,
        if (sentKnownKeys.isNotEmpty) 'known': sentKnownKeys,
      };
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'vowifi.inbox',
            params: params,
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 25),
          );
      if (!_isSessionValid(sGen) || reqSeq != _loadSeq || scopeGen != _scopeGen) {
        return false;
      }
      if (env == null || !env.ok) {
        final msg = env?.errorMessage ?? '无法读取短信收件箱';
        state = state.copyWith(
          loading: false,
          error: hasData ? null : msg,
          refreshError: hasData ? msg : null,
        );
        return false;
      }
      final page = SmsInboxPageData.fromJson(env.data);
      if (page.unchanged) {
        _hasLiveInboxResult = true;
        _lastRefreshAt = DateTime.now();
        state = state.copyWith(
          loading: false,
          showingCachedSnapshot: false,
          cellularOk: page.cellularOk,
          revision: page.revision,
          clearError: true,
          clearRefreshError: true,
        );
        return true;
      }

      final resolved = _mapPageItems(
        itemKeys: page.itemKeys,
        changedItems: page.changedItems,
        knownSnapshot: knownSnapshot,
        sentKnownSet: sentKnownSet,
      );
      if (resolved == null) {
        if (!isFallbackRetry) {
          _itemCache.clear();
          _refreshInFlight = false;
          return refreshInbox(
            forceCellular: forceCellular,
            resetCursor: resetCursor,
            bypassCache: true,
            isFallbackRetry: true,
          );
        }
        state = state.copyWith(
          loading: false,
          refreshError: '收件箱增量校验失败，请下拉刷新',
        );
        return false;
      }

      _hasLiveInboxResult = true;
      _lastRefreshAt = DateTime.now();
      final isDefaultHomeScope = resetCursor &&
          state.viewMode == 'threads' &&
          state.selectedCard.isEmpty &&
          state.selectedChannel == 'all' &&
          state.searchQuery.trim().isEmpty;
      state = state.copyWith(
        loading: false,
        showingCachedSnapshot: false,
        cellularOk: page.cellularOk,
        totalUnread: page.totalUnread,
        totalCount: page.count,
        revision: page.revision,
        selectedThreadId: page.selectedThreadId,
        clearSelectedThreadId: page.selectedThreadId == null,
        nextCursor: page.nextCursor,
        clearNextCursor: page.nextCursor == null,
        cards: List<SmsCardBucket>.unmodifiable(page.cards),
        threads: List<SmsThreadSummary>.unmodifiable(page.threads),
        itemKeys: List<String>.unmodifiable(page.itemKeys),
        items: List<SmsMessageItem>.unmodifiable(resolved),
        clearError: true,
        clearRefreshError: true,
      );
      if (isDefaultHomeScope) {
        unawaited(_persistSwrSnapshot(conn.activeDeviceId ?? '', page));
      }
      return true;
    } finally {
      if (_isSessionValid(sGen) && reqSeq == _loadSeq) {
        _refreshInFlight = false;
        if (state.loading) {
          state = state.copyWith(loading: false);
        }
        if (_isOnSmsTab && !_sendLinesLoaded) {
          unawaited(loadSendLines());
        }
      }
    }
  }

  Future<void> loadMore({
    bool bypassCache = false,
    bool isFallbackRetry = false,
  }) async {
    final cursor = state.nextCursor;
    if (cursor == null || cursor.isEmpty) return;
    if (!isFallbackRetry && (_refreshInFlight || _loadingMoreInFlight)) return;
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated) return;

    final sGen = _sessionGen;
    final scopeGen = _scopeGen;
    final mySeq = ++_loadMoreSeq;
    final viewMode = state.viewMode;
    final threadId = state.selectedThreadId;
    final cardFilter = state.selectedCard;
    final channelFilter = state.selectedChannel;
    final queryFilter = state.searchQuery.trim();

    _loadingMoreInFlight = true;
    state = state.copyWith(loadingMore: true, clearRefreshError: true);
    try {
      final knownSnapshot = bypassCache
          ? const <String, SmsMessageItem>{}
          : Map<String, SmsMessageItem>.from(_itemCache);
      final sentKnownKeys = bypassCache
          ? const <String>[]
          : knownSnapshot.keys.take(_maxKnownSent).toList();
      final sentKnownSet = sentKnownKeys.toSet();

      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'vowifi.inbox',
            params: <String, dynamic>{
              'compact': true,
              'page_size': 40,
              'view': viewMode,
              'before': cursor,
              if (cardFilter.isNotEmpty) 'card': cardFilter,
              if (channelFilter != 'all') 'channel': channelFilter,
              if (queryFilter.isNotEmpty) 'query': queryFilter,
              if (threadId != null && viewMode == 'threads')
                'thread_id': threadId,
              if (sentKnownKeys.isNotEmpty) 'known': sentKnownKeys,
            },
            expectedDeviceId: conn.activeDeviceId,
            expectedEpoch: conn.sessionEpoch,
            receiveTimeout: const Duration(seconds: 25),
          );
      if (!_isSessionValid(sGen) ||
          mySeq != _loadMoreSeq ||
          scopeGen != _scopeGen ||
          state.nextCursor != cursor ||
          state.viewMode != viewMode ||
          state.selectedThreadId != threadId ||
          state.selectedCard != cardFilter ||
          state.selectedChannel != channelFilter ||
          state.searchQuery.trim() != queryFilter) {
        return;
      }
      if (env == null || !env.ok) {
        state = state.copyWith(
          refreshError: env?.errorMessage ?? '加载更多消息失败',
        );
        return;
      }
      final page = SmsInboxPageData.fromJson(env.data);
      // Backend resets to page 1 when cursor anchor is gone (`before` echo omitted or differs).
      if (page.beforeEcho != cursor) {
        state = state.copyWith(
          revision: '',
          clearNextCursor: true,
          refreshError: '消息列表已更新，请刷新后重试翻页',
        );
        return;
      }
      if (viewMode == 'threads' &&
          threadId != null &&
          page.selectedThreadId != threadId) {
        state = state.copyWith(
          revision: '',
          clearNextCursor: true,
          refreshError: '目标会话已变化，请重新打开会话',
        );
        return;
      }
      final resolvedPage = _mapPageItems(
        itemKeys: page.itemKeys,
        changedItems: page.changedItems,
        knownSnapshot: knownSnapshot,
        sentKnownSet: sentKnownSet,
      );
      if (resolvedPage == null) {
        if (!isFallbackRetry) {
          _itemCache.clear();
          _loadingMoreInFlight = false;
          await loadMore(bypassCache: true, isFallbackRetry: true);
          return;
        }
        state = state.copyWith(
          revision: '',
          clearNextCursor: true,
          refreshError: '历史消息增量校验失败，请刷新收件箱',
        );
        return;
      }

      final mergedKeys = <String>[...state.itemKeys];
      final mergedItems = <SmsMessageItem>[...state.items];
      final seen = mergedKeys.toSet();
      var added = 0;
      for (var i = 0; i < page.itemKeys.length; i++) {
        if (seen.add(page.itemKeys[i])) {
          mergedKeys.add(page.itemKeys[i]);
          mergedItems.add(resolvedPage[i]);
          added++;
        }
      }
      final nextCursor = (added == 0 || page.nextCursor == cursor)
          ? null
          : page.nextCursor;
      state = state.copyWith(
        itemKeys: List<String>.unmodifiable(mergedKeys),
        items: List<SmsMessageItem>.unmodifiable(mergedItems),
        nextCursor: nextCursor,
        clearNextCursor: nextCursor == null,
      );
    } finally {
      if (_isSessionValid(sGen) && mySeq == _loadMoreSeq) {
        _loadingMoreInFlight = false;
        state = state.copyWith(loadingMore: false);
      }
    }
  }

  Future<void> setFilters({
    String? viewMode,
    String? channel,
    String? card,
    String? query,
  }) async {
    _scopeGen++;
    _loadMoreSeq++;
    _selectThreadSeq++;
    _loadingMoreInFlight = false;
    state = state.copyWith(
      loadingMore: false,
      viewMode: viewMode ?? state.viewMode,
      selectedChannel: channel ?? state.selectedChannel,
      selectedCard: card ?? state.selectedCard,
      searchQuery: query ?? state.searchQuery,
      revision: '',
      clearNextCursor: true,
      clearSelectedThreadId: viewMode == 'timeline',
      threads: const [],
      items: const [],
      itemKeys: const [],
    );
    await refreshInbox(resetCursor: true, bypassCache: false);
  }

  Future<bool> selectThread(String threadId) async {
    _scopeGen++;
    _loadMoreSeq++;
    _loadingMoreInFlight = false;
    final sGen = _sessionGen;
    final mySelSeq = ++_selectThreadSeq;
    state = state.copyWith(
      loadingMore: false,
      viewMode: 'threads',
      selectedThreadId: threadId,
      revision: '',
      clearNextCursor: true,
      items: const [],
      itemKeys: const [],
    );
    final ok = await refreshInbox(resetCursor: true);
    if (!_isSessionValid(sGen) || mySelSeq != _selectThreadSeq) return false;
    if (!ok || state.selectedThreadId != threadId) {
      state = state.copyWith(
        clearSelectedThreadId: true,
        items: const [],
        itemKeys: const [],
      );
      return false;
    }
    return true;
  }

  @override
  Future<void> loadSendLines() async {
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated) return;
    final sGen = _sessionGen;
    final seq = ++_sendLinesSeq;
    final ctrl = ref.read(connectionProvider.notifier);
    final results = await Future.wait([
      ctrl.executeSafeRead(
        rpcMethod: 'vowifi.status',
        expectedDeviceId: conn.activeDeviceId,
        expectedEpoch: conn.sessionEpoch,
      ),
      ctrl.executeSafeRead(
        rpcMethod: 'sim.overview',
        expectedDeviceId: conn.activeDeviceId,
        expectedEpoch: conn.sessionEpoch,
      ),
    ]);
    if (!_isSessionValid(sGen) || seq != _sendLinesSeq) return;
    final voEnv = results[0];
    final simEnv = results[1];
    final parsed = buildSmsSendLines(
      voStatusJson: (voEnv != null && voEnv.ok) ? voEnv.data : null,
      simOverviewJson: (simEnv != null && simEnv.ok) ? simEnv.data : null,
    );
    _sendLinesLoaded = voEnv != null && voEnv.ok;
    state = state.copyWith(
      sendLines: List<SmsSendLineOption>.unmodifiable(parsed.lines),
      sim2StandbyProtected: parsed.sim2StandbyProtected,
      clearSim2StandbyProtected: parsed.sim2StandbyProtected == null,
    );
  }

  void setQuickFilters({bool? onlyUnread, bool? onlyOtp}) {
    state = state.copyWith(
      onlyUnread: onlyUnread ?? state.onlyUnread,
      onlyOtp: onlyOtp ?? state.onlyOtp,
    );
  }

  void clearBanner() {
    state = state.copyWith(clearLastMessage: true, clearRefreshError: true);
  }
}

extension _SmsFirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
