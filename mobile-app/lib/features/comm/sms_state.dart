part of 'sms_controller.dart';

enum SmsSendOutcome { notSent, pending, sent, failed }

class SmsInboxState {
  const SmsInboxState({
    this.loading = false,
    this.loadingMore = false,
    this.actionBusy = false,
    this.cellularOk = true,
    this.sim2StandbyProtected,
    this.trackerStoreCorrupted = false,
    this.totalUnread = 0,
    this.totalCount = 0,
    this.viewMode = 'threads',
    this.selectedChannel = 'all',
    this.selectedCard = '',
    this.searchQuery = '',
    this.onlyUnread = false,
    this.onlyOtp = false,
    this.showingCachedSnapshot = false,
    this.revision = '',
    this.selectedThreadId,
    this.nextCursor,
    this.cards = const [],
    this.threads = const [],
    this.itemKeys = const [],
    this.items = const [],
    this.sendLines = const [],
    this.pendingTrackers = const [],
    this.error,
    this.refreshError,
    this.lastMessage,
  });

  final bool loading;
  final bool loadingMore;
  final bool actionBusy;
  final bool cellularOk;
  final bool? sim2StandbyProtected;
  final bool trackerStoreCorrupted;
  final int totalUnread;
  final int totalCount;
  final String viewMode; // 'threads' | 'timeline'
  final String selectedChannel; // 'all' | 'cellular' | 'vowifi'
  final String selectedCard;
  final String searchQuery;
  final bool onlyUnread;
  final bool onlyOtp;
  final bool showingCachedSnapshot;
  final String revision;
  final String? selectedThreadId;
  final String? nextCursor;
  final List<SmsCardBucket> cards;
  final List<SmsThreadSummary> threads;
  final List<String> itemKeys;
  final List<SmsMessageItem> items;
  final List<SmsSendLineOption> sendLines;
  final List<PendingSmsTracker> pendingTrackers;
  final String? error;
  final String? refreshError;
  final String? lastMessage;

  SmsInboxState copyWith({
    bool? loading,
    bool? loadingMore,
    bool? actionBusy,
    bool? cellularOk,
    bool? sim2StandbyProtected,
    bool clearSim2StandbyProtected = false,
    bool? trackerStoreCorrupted,
    int? totalUnread,
    int? totalCount,
    String? viewMode,
    String? selectedChannel,
    String? selectedCard,
    String? searchQuery,
    bool? onlyUnread,
    bool? onlyOtp,
    bool? showingCachedSnapshot,
    String? revision,
    String? selectedThreadId,
    bool clearSelectedThreadId = false,
    String? nextCursor,
    bool clearNextCursor = false,
    List<SmsCardBucket>? cards,
    List<SmsThreadSummary>? threads,
    List<String>? itemKeys,
    List<SmsMessageItem>? items,
    List<SmsSendLineOption>? sendLines,
    List<PendingSmsTracker>? pendingTrackers,
    String? error,
    bool clearError = false,
    String? refreshError,
    bool clearRefreshError = false,
    String? lastMessage,
    bool clearLastMessage = false,
  }) {
    return SmsInboxState(
      loading: loading ?? this.loading,
      loadingMore: loadingMore ?? this.loadingMore,
      actionBusy: actionBusy ?? this.actionBusy,
      cellularOk: cellularOk ?? this.cellularOk,
      sim2StandbyProtected: clearSim2StandbyProtected
          ? null
          : (sim2StandbyProtected ?? this.sim2StandbyProtected),
      trackerStoreCorrupted:
          trackerStoreCorrupted ?? this.trackerStoreCorrupted,
      totalUnread: totalUnread ?? this.totalUnread,
      totalCount: totalCount ?? this.totalCount,
      viewMode: viewMode ?? this.viewMode,
      selectedChannel: selectedChannel ?? this.selectedChannel,
      selectedCard: selectedCard ?? this.selectedCard,
      searchQuery: searchQuery ?? this.searchQuery,
      onlyUnread: onlyUnread ?? this.onlyUnread,
      onlyOtp: onlyOtp ?? this.onlyOtp,
      showingCachedSnapshot:
          showingCachedSnapshot ?? this.showingCachedSnapshot,
      revision: revision ?? this.revision,
      selectedThreadId: clearSelectedThreadId
          ? null
          : (selectedThreadId ?? this.selectedThreadId),
      nextCursor: clearNextCursor ? null : (nextCursor ?? this.nextCursor),
      cards: cards ?? this.cards,
      threads: threads ?? this.threads,
      itemKeys: itemKeys ?? this.itemKeys,
      items: items ?? this.items,
      sendLines: sendLines ?? this.sendLines,
      pendingTrackers: pendingTrackers ?? this.pendingTrackers,
      error: clearError ? null : (error ?? this.error),
      refreshError:
          clearRefreshError ? null : (refreshError ?? this.refreshError),
      lastMessage: clearLastMessage ? null : (lastMessage ?? this.lastMessage),
    );
  }
}
