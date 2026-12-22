part of 'phase4d_models.dart';

class KeepaliveRuleItem {
  const KeepaliveRuleItem({
    required this.key,
    required this.iccidMasked,
    required this.iccidSuffix,
    required this.label,
    required this.cycleDays,
    required this.daysLeft,
    required this.lastActivity,
    required this.dueDate,
    required this.enabled,
    required this.status,
    required this.note,
    required this.phone,
  });

  final String key;
  final String iccidMasked;
  final String iccidSuffix;
  final String label;
  final int cycleDays;
  final int daysLeft;
  final String lastActivity;
  final String dueDate;
  final bool enabled;
  final String status;
  final String note;
  final String phone;

  factory KeepaliveRuleItem.fromJson(Map<String, dynamic> json) {
    final key = _p4Str(json['key']);
    final masked = _p4Str(json['iccid_masked']);
    return KeepaliveRuleItem(
      key: key.isNotEmpty ? key : masked,
      iccidMasked: masked.isNotEmpty ? masked : key,
      iccidSuffix: _p4Str(json['iccid_suffix']),
      label: _p4Str(json['label']).isNotEmpty ? _p4Str(json['label']) : key,
      cycleDays: _p4Int(json['cycle_days'], 180),
      daysLeft: _p4IntOrNull(json['days_left']) ?? 0,
      lastActivity: _p4Str(json['last_activity']),
      dueDate: _p4Str(json['due_date']),
      enabled: _p4Bool(json['enabled'], true),
      status: _p4Str(json['status']).isNotEmpty ? _p4Str(json['status']) : 'ok',
      note: _p4Str(json['note']),
      phone: _p4Str(json['phone']),
    );
  }
}

class KeepaliveListState {
  const KeepaliveListState({
    this.loading = false,
    this.saving = false,
    this.items = const [],
    this.error,
    this.lastMessage,
  });

  final bool loading;
  final bool saving;
  final List<KeepaliveRuleItem> items;
  final String? error;
  final String? lastMessage;

  KeepaliveListState copyWith({
    bool? loading,
    bool? saving,
    List<KeepaliveRuleItem>? items,
    String? error,
    bool clearError = false,
    String? lastMessage,
    bool clearLastMessage = false,
  }) {
    return KeepaliveListState(
      loading: loading ?? this.loading,
      saving: saving ?? this.saving,
      items: items ?? this.items,
      error: clearError ? null : (error ?? this.error),
      lastMessage: clearLastMessage ? null : (lastMessage ?? this.lastMessage),
    );
  }
}

enum RecordingPlaybackPhase { idle, downloading, playing, paused, error }

class RecordingPlayerState {
  const RecordingPlayerState({
    this.phase = RecordingPlaybackPhase.idle,
    this.messageId = '',
    this.audioId = '',
    this.positionMs = 0,
    this.durationMs = 0,
    this.downloadedBytes = 0,
    this.error,
    this.retranscribingMessageId = '',
    this.retranscribeNotice,
    this.capabilities,
    this.blockedByCall = false,
  });

  final RecordingPlaybackPhase phase;
  final String messageId;
  final String audioId;
  final int positionMs;
  final int durationMs;
  final int downloadedBytes;
  final String? error;
  final String retranscribingMessageId;
  final String? retranscribeNotice;
  final RecordingCapabilities? capabilities;
  final bool blockedByCall;

  bool isActiveFor(String id) =>
      messageId == id && phase != RecordingPlaybackPhase.idle;

  RecordingPlayerState copyWith({
    RecordingPlaybackPhase? phase,
    String? messageId,
    String? audioId,
    int? positionMs,
    int? durationMs,
    int? downloadedBytes,
    String? error,
    bool clearError = false,
    String? retranscribingMessageId,
    String? retranscribeNotice,
    bool clearRetranscribeNotice = false,
    RecordingCapabilities? capabilities,
    bool? blockedByCall,
  }) {
    return RecordingPlayerState(
      phase: phase ?? this.phase,
      messageId: messageId ?? this.messageId,
      audioId: audioId ?? this.audioId,
      positionMs: positionMs ?? this.positionMs,
      durationMs: durationMs ?? this.durationMs,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      error: clearError ? null : (error ?? this.error),
      retranscribingMessageId:
          retranscribingMessageId ?? this.retranscribingMessageId,
      retranscribeNotice: clearRetranscribeNotice
          ? null
          : (retranscribeNotice ?? this.retranscribeNotice),
      capabilities: capabilities ?? this.capabilities,
      blockedByCall: blockedByCall ?? this.blockedByCall,
    );
  }
}
