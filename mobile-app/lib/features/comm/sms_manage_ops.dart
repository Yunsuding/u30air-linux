part of 'sms_controller.dart';

mixin _SmsManageOpsMixin on _SmsInboxControllerBase {
  Future<void> markThreadRead(
    SmsThreadSummary thread, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.actionBusy) return;
    final sGen = _sessionGen;
    final opSeq = ++_actionSeq;
    final conn = ref.read(connectionProvider);
    state = state.copyWith(actionBusy: true, clearLastMessage: true);
    try {
      final params = <String, dynamic>{
        'peer': thread.peer,
        if (thread.lineId.isNotEmpty)
          'line_id': thread.lineId
        else ...{
          'slot': thread.slot,
          if (thread.iccidMasked.isNotEmpty) 'iccid_masked': thread.iccidMasked,
        },
      };
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vowifi.mark_read',
                params: params,
                targetScope: 'sms:read:${maskPhoneForSummary(thread.peer)}',
                expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
                expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
              );
      if (!_isSessionValid(sGen) || opSeq != _actionSeq || env == null) return;
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (!definitive) {
        state = state.copyWith(revision: '');
        await refreshInbox(resetCursor: true);
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            refreshError: env.errorMessage ?? '标记已读结果待核实，请刷新确认',
          );
        }
        return;
      }
      if (env.ok) {
        final marked = env.data['marked'];
        final countText =
            marked is num ? '已标记 $marked 条为已读' : '已标记会话为已读';
        state = state.copyWith(revision: '');
        final refreshed = await refreshInbox(resetCursor: true);
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            lastMessage: refreshed ? countText : '$countText（列表刷新失败）',
            refreshError: refreshed ? null : '已标记已读，但列表刷新失败，请下拉重试',
            clearRefreshError: refreshed,
          );
        }
      } else {
        state = state.copyWith(
          refreshError: env.errorMessage ?? '标记已读失败',
        );
      }
    } finally {
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  Future<void> markAllRead({
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    if (state.actionBusy) return;
    final sGen = _sessionGen;
    final opSeq = ++_actionSeq;
    final conn = ref.read(connectionProvider);
    state = state.copyWith(actionBusy: true, clearLastMessage: true);
    try {
      final env =
          await ref.read(connectionProvider.notifier).executeTrackedWrite(
                rpcMethod: 'vowifi.mark_read',
                params: const {'all': true},
                targetScope: 'sms:read_all',
                expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
                expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
              );
      if (!_isSessionValid(sGen) || opSeq != _actionSeq || env == null) return;
      final definitive = ConnectionController.isDefinitiveWriteResponse(env);
      if (!definitive) {
        state = state.copyWith(revision: '');
        await refreshInbox(resetCursor: true);
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            refreshError: env.errorMessage ?? '全部已读结果待核实，请刷新确认',
          );
        }
        return;
      }
      if (env.ok) {
        final marked = env.data['marked'];
        final countText =
            marked is num ? '已将 $marked 条消息标为已读' : '已全部标为已读';
        state = state.copyWith(revision: '');
        final refreshed = await refreshInbox(resetCursor: true);
        if (_isSessionValid(sGen) && opSeq == _actionSeq) {
          state = state.copyWith(
            lastMessage: refreshed ? countText : '$countText（列表刷新失败）',
            refreshError: refreshed ? null : '已全部标为已读，但列表刷新失败，请下拉重试',
            clearRefreshError: refreshed,
          );
        }
      } else {
        state = state.copyWith(refreshError: env.errorMessage ?? '全部已读失败');
      }
    } finally {
      if (_isSessionValid(sGen) && opSeq == _actionSeq) {
        state = state.copyWith(actionBusy: false);
      }
    }
  }

  int? _parseSlotExact(dynamic v) {
    if (v is int) return v;
    if (v is String) return int.tryParse(v.trim());
    return null;
  }

  bool _samePartIds(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<({bool ok, bool busy, String error, List<RawSimSmsItem> items})>
      loadRawSimSms(
    int slot, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final conn = ref.read(connectionProvider);
    final env = await ref.read(connectionProvider.notifier).executeSafeRead(
          rpcMethod: 'sms.list',
          params: {'slot': slot},
          expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
          expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
          receiveTimeout: const Duration(seconds: 25),
        );
    if (env == null) {
      return (ok: false, busy: false, error: '请求已取消', items: <RawSimSmsItem>[]);
    }
    if (!env.ok) {
      return (
        ok: false,
        busy: env.busy || env.data['busy'] == true,
        error: env.errorMessage ?? '读取 SIM $slot 短信失败',
        items: <RawSimSmsItem>[],
      );
    }
    if (env.data.containsKey('slot') && env.data['slot'] != null) {
      final respSlot = _parseSlotExact(env.data['slot']);
      if (respSlot != slot) {
        return (
          ok: false,
          busy: false,
          error: '响应卡槽与请求 SIM $slot 不匹配，请刷新重试',
          items: <RawSimSmsItem>[],
        );
      }
    }
    final raw = env.data['messages'];
    final items = <RawSimSmsItem>[];
    if (raw is List) {
      for (final m in raw) {
        if (m is Map) {
          final parsed =
              RawSimSmsItem.fromJson(Map<String, dynamic>.from(m), slot);
          if (parsed.slot != slot) {
            return (
              ok: false,
              busy: false,
              error: '短信来源卡槽不匹配（期望 SIM $slot），已中止读取',
              items: <RawSimSmsItem>[],
            );
          }
          items.add(parsed);
        }
      }
    }
    return (ok: true, busy: false, error: '', items: items);
  }

  /// Deletes a single SMS (possibly multipart). Re-reads the slot immediately before deleting
  /// to shrink part-ID reuse windows and strictly rejects `'all'` or mismatched metadata.
  Future<({bool ok, String message})> deleteSimSmsSingle({
    required int slot,
    required RawSimSmsItem target,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    if (slot == 2 && state.sim2StandbyProtected != false) {
      return (ok: false, message: 'SIM 2 处于双待仅接收保护模式或状态未知，暂禁删除');
    }
    if (target.slot != slot) {
      return (ok: false, message: '短信来源卡槽与目标 SIM $slot 不匹配，已拦截删除');
    }
    final partIds = target.deletePartIds;
    if (partIds.isEmpty || partIds.length > 255) {
      return (ok: false, message: '无效的短信分片编号');
    }
    for (final p in partIds) {
      if (!isValidSmsPartId(p)) {
        return (ok: false, message: '单条删除仅允许数字分片编号，已拦截异常标识');
      }
    }
    final fresh = await loadRawSimSms(
      slot,
      expectedDeviceId: expectedDeviceId,
      expectedEpoch: expectedEpoch,
    );
    if (!fresh.ok) {
      return (ok: false, message: '删除前复核短信列表失败：${fresh.error}');
    }
    if (slot == 2 && state.sim2StandbyProtected != false) {
      return (ok: false, message: 'SIM 2 保护状态已变化，已中止删除');
    }
    final stillMatches = fresh.items.any(
      (item) =>
          item.slot == slot &&
          _samePartIds(item.deletePartIds, partIds) &&
          item.sender == target.sender &&
          item.time == target.time &&
          item.text == target.text,
    );
    if (!stillMatches) {
      return (
        ok: false,
        message: 'SIM $slot 短信列表已变化或分片编号已复用，已中止删除，请刷新重试',
      );
    }

    final sGen = _sessionGen;
    final idPayload = partIds.length == 1 ? partIds.first : partIds;
    final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
          rpcMethod: 'sms.delete',
          params: {'slot': slot, 'id': idPayload},
          targetScope: 'sms:del:SIM$slot:${partIds.length}p',
          expectedDeviceId: expectedDeviceId,
          expectedEpoch: expectedEpoch,
          receiveTimeout: const Duration(seconds: 35),
        );
    if (!_isSessionValid(sGen)) return (ok: false, message: '会话已切换');
    if (env == null) return (ok: false, message: '操作已中断或会话变化');
    final definitive = ConnectionController.isDefinitiveWriteResponse(env);
    state = state.copyWith(revision: '');
    final refreshed =
        await refreshInbox(forceCellular: true, resetCursor: true);
    if (!_isSessionValid(sGen)) {
      return (ok: definitive && env.ok, message: refreshed ? '已删除并刷新' : '已删除，请刷新列表');
    }
    if (!definitive) {
      final msg = env.errorMessage ?? '删除结果待核实，请刷新核对';
      state = state.copyWith(refreshError: msg);
      return (ok: false, message: msg);
    }
    if (env.ok) {
      final msg = refreshed ? '已删除 SIM $slot 短信' : '已删除 SIM $slot 短信（列表刷新失败）';
      state = state.copyWith(
        lastMessage: msg,
        clearRefreshError: refreshed,
      );
      return (ok: true, message: msg);
    }
    final err = env.errorMessage ?? '删除失败，请刷新列表';
    state = state.copyWith(refreshError: err);
    return (ok: false, message: err);
  }

  /// Explicitly wipes all SMS stored on `slot`. Kept separate from single-item delete.
  Future<({bool ok, String message})> clearAllSimSms({
    required int slot,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    if (slot == 2 && state.sim2StandbyProtected != false) {
      return (ok: false, message: 'SIM 2 处于双待仅接收保护模式或状态未知，暂禁清空');
    }
    final sGen = _sessionGen;
    final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
          rpcMethod: 'sms.delete',
          params: {'slot': slot, 'id': 'all'},
          targetScope: 'sms:clear_all:SIM$slot',
          expectedDeviceId: expectedDeviceId,
          expectedEpoch: expectedEpoch,
          receiveTimeout: const Duration(seconds: 35),
        );
    if (!_isSessionValid(sGen)) return (ok: false, message: '会话已切换');
    if (env == null) return (ok: false, message: '操作已中断或会话变化');
    final definitive = ConnectionController.isDefinitiveWriteResponse(env);
    state = state.copyWith(revision: '');
    final refreshed =
        await refreshInbox(forceCellular: true, resetCursor: true);
    if (!_isSessionValid(sGen)) {
      return (ok: definitive && env.ok, message: refreshed ? '已处理并刷新' : '已处理，请刷新列表');
    }
    if (!definitive) {
      final msg = env.errorMessage ?? '清空结果待核实，请刷新核对';
      state = state.copyWith(refreshError: msg);
      return (ok: false, message: msg);
    }
    if (env.ok) {
      final msg = refreshed ? '已清空 SIM $slot 全部短信' : '已清空整卡短信（列表刷新失败）';
      state = state.copyWith(
        lastMessage: msg,
        clearRefreshError: refreshed,
      );
      return (ok: true, message: msg);
    }
    final rawErr = env.errorMessage ?? '清空失败';
    final msg = rawErr.contains('未确认') ? '$rawErr（请刷新核实整卡状态）' : rawErr;
    state = state.copyWith(refreshError: msg);
    return (ok: false, message: msg);
  }

  Future<({bool ok, String message})> clearVoWifiHistory({
    required bool deleteAudio,
    required String expectedDeviceId,
    required int expectedEpoch,
  }) async {
    final sGen = _sessionGen;
    final env = await ref.read(connectionProvider.notifier).executeTrackedWrite(
          rpcMethod: 'vowifi.messages_clear',
          params: {'delete_audio': deleteAudio},
          targetScope: 'sms:clear_vowifi',
          expectedDeviceId: expectedDeviceId,
          expectedEpoch: expectedEpoch,
        );
    if (!_isSessionValid(sGen)) return (ok: false, message: '会话已切换');
    if (env == null) return (ok: false, message: '操作已中断或会话变化');
    final definitive = ConnectionController.isDefinitiveWriteResponse(env);
    _itemCache.clear();
    state = state.copyWith(revision: '');
    final refreshed = await refreshInbox(resetCursor: true);
    if (!_isSessionValid(sGen)) {
      return (ok: definitive && env.ok, message: refreshed ? '已清空并刷新' : '已清空，请刷新列表');
    }
    if (!definitive) {
      final msg = env.errorMessage ?? '清空结果待核实，请核对历史与录音';
      state = state.copyWith(refreshError: msg);
      return (ok: false, message: msg);
    }
    if (env.ok) {
      final base = env.data['msg']?.toString() ?? '已清空 VoWiFi 消息记录';
      final msg = refreshed ? base : '$base（列表刷新失败）';
      state = state.copyWith(
        lastMessage: msg,
        clearRefreshError: refreshed,
      );
      return (ok: true, message: msg);
    }
    final err = env.errorMessage ?? '清空未完全确认，请核对历史与录音';
    state = state.copyWith(refreshError: err);
    return (ok: false, message: err);
  }

  Future<({bool ok, String filename, String content, String error})>
      exportMessages(
    String format, {
    String? expectedDeviceId,
    int? expectedEpoch,
  }) async {
    final conn = ref.read(connectionProvider);
    final env =
        await ref.read(connectionProvider.notifier).executeSingleShotRead(
              rpcMethod: 'vowifi.export_messages',
              params: {
                'format': format,
                if (state.selectedCard.isNotEmpty) 'card': state.selectedCard,
                if (state.selectedChannel != 'all')
                  'channel': state.selectedChannel,
                if (state.searchQuery.trim().isNotEmpty)
                  'query': state.searchQuery.trim(),
              },
              expectedDeviceId: expectedDeviceId ?? conn.activeDeviceId,
              expectedEpoch: expectedEpoch ?? conn.sessionEpoch,
              receiveTimeout: const Duration(seconds: 25),
            );
    if (env == null || !env.ok) {
      return (
        ok: false,
        filename: '',
        content: '',
        error: env?.errorMessage ?? '导出失败',
      );
    }
    final rawContent = env.data['content'];
    if (rawContent is! String) {
      return (
        ok: false,
        filename: '',
        content: '',
        error: '导出响应缺少有效的文本内容字段',
      );
    }
    return (
      ok: true,
      filename: env.data['filename']?.toString() ?? 'u30air-sms.$format',
      content: rawContent,
      error: '',
    );
  }
}
