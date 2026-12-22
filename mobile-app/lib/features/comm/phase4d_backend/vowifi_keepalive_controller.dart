import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/state/connection_controller.dart';
import '../phase4d_models.dart';

final NotifierProvider<VoWifiKeepaliveController, KeepaliveListState>
    vowifiKeepaliveProvider =
    NotifierProvider<VoWifiKeepaliveController, KeepaliveListState>(
  VoWifiKeepaliveController.new,
);

class VoWifiKeepaliveController extends Notifier<KeepaliveListState> {
  int _generation = 0;
  int _readSeq = 0;

  @override
  KeepaliveListState build() {
    ref.listen(
        connectionProvider.select((s) => (
              s.activeDeviceId,
              s.sessionEpoch,
              s.authStatus,
              s.isAuthenticated
            )), (_, __) {
      _generation++;
      state = const KeepaliveListState();
    });
    ref.onDispose(() => _generation++);
    return const KeepaliveListState();
  }

  List<KeepaliveRuleItem> _items(List raw) =>
      List<KeepaliveRuleItem>.unmodifiable(raw.whereType<Map>().map(
            (item) =>
                KeepaliveRuleItem.fromJson(Map<String, dynamic>.from(item)),
          ));

  Future<void> refresh({bool silent = false}) async {
    final session = ref.read(connectionProvider);
    if (!session.isAuthenticated || state.saving) return;
    final gen = _generation;
    final seq = ++_readSeq;
    state = state.copyWith(loading: !silent, clearError: true);
    try {
      final env = await ref.read(connectionProvider.notifier).executeSafeRead(
            rpcMethod: 'vowifi.keepalive_list',
            expectedDeviceId: session.activeDeviceId,
            expectedEpoch: session.sessionEpoch,
          );
      if (gen != _generation || seq != _readSeq) return;
      final raw = env?.data['items'];
      if (env?.ok == true && raw is List) {
        state = state.copyWith(loading: false, items: _items(raw));
        return;
      }
    } catch (_) {}
    if (gen == _generation && seq == _readSeq) {
      state = state.copyWith(loading: false, error: '保号规则读取失败，请刷新重试');
    }
  }

  Future<({bool ok, String message})> saveRule({
    required String key,
    required String label,
    required int cycleDays,
    required String lastActivity,
    required bool enabled,
    required String note,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    if (label.trim().runes.length > 48 || cycleDays < 7 || cycleDays > 730) {
      return (ok: false, message: '标签最多 48 字，保号周期须为 7 至 730 天');
    }
    return _write(expectedDeviceId, expectedEpoch, touch: false, params: {
      'key': key.trim(),
      'label': label.trim(),
      'cycle_days': cycleDays,
      'last_activity': lastActivity.trim(),
      'enabled': enabled,
      'note': note.trim(),
    });
  }

  Future<({bool ok, String message})> touchRule({
    required String key,
    String? lastActivity,
    String? note,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    final date = lastActivity?.trim() ?? '';
    return _write(expectedDeviceId, expectedEpoch, touch: true, params: {
      'key': key.trim(),
      'last_activity': date.isEmpty
          ? DateTime.now().toIso8601String().split('T').first
          : date,
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
    });
  }

  Future<({bool ok, String message})> _write(
    String deviceId,
    int epoch, {
    required bool touch,
    required Map<String, dynamic> params,
  }) async {
    const stale = (ok: false, message: '设备会话已变化，请重新打开保号规则');
    final session = ref.read(connectionProvider);
    if (!session.isAuthenticated ||
        session.activeDeviceId != deviceId ||
        session.sessionEpoch != epoch) {
      return stale;
    }
    if (state.saving) return (ok: false, message: '正在提交保号规则');
    final key = params['key'] as String;
    if (key.isEmpty ||
        key.runes.length > 100 ||
        !isValidKeepaliveDate(params['last_activity'] as String) ||
        (params['note'] as String? ?? '').runes.length > 160) {
      return (ok: false, message: '请检查规则标识、活动日期和备注长度');
    }
    final gen = _generation;
    _readSeq++;
    state = state.copyWith(
        saving: true, loading: false, clearError: true, clearLastMessage: true);
    const failed = '提交未确认，请刷新保号规则核对';
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod:
                    touch ? 'vowifi.keepalive_touch' : 'vowifi.keepalive_set',
                targetScope: touch ? '保号规则打卡' : '保号规则保存',
                expectedDeviceId: deviceId,
                expectedEpoch: epoch,
                params: params,
              );
      if (gen != _generation) return stale;
      if (env != null && env.ok) {
        final raw = env.data['items'];
        final message = touch ? '已打卡' : '保号规则已保存';
        state = state.copyWith(
            saving: false,
            lastMessage: message,
            items: raw is List ? _items(raw) : null);
        if (raw is! List) await refresh(silent: true);
        return gen == _generation ? (ok: true, message: message) : stale;
      }
    } catch (_) {}
    if (gen != _generation) return stale;
    state = state.copyWith(saving: false, error: failed);
    return (ok: false, message: failed);
  }

  void clearNotices() {
    state = state.copyWith(clearError: true, clearLastMessage: true);
  }
}
