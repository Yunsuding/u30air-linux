part of 'comm_page.dart';

mixin _CommSmsTabMixin on _CommPageStateBase {
  Widget _buildCommTopBar(
    BuildContext context,
    _CommTab subTab,
    int totalUnread,
    int? pushBadgeCount,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
      child: Row(
        children: [
          Expanded(
            child: U30SegmentedBar<_CommTab>(
              dense: true,
              items: [
                U30SegmentItem(
                  value: _CommTab.sms,
                  label: '短信',
                  badgeText: totalUnread > 0 ? '$totalUnread' : null,
                ),
                const U30SegmentItem(value: _CommTab.dialer, label: '拨号盘'),
                const U30SegmentItem(value: _CommTab.vowifi, label: 'VoWiFi'),
              ],
              selected: subTab,
              onChanged: _setSubTab,
            ),
          ),
          if (widget.onOpenPush != null) ...[
            const SizedBox(width: 8),
            U30IconBoxButton(
              icon: Icons.notifications_outlined,
              tooltip: '消息转发与推送',
              badgeCount: pushBadgeCount,
              size: 36,
              onPressed: widget.onOpenPush,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSmsInbox(
    BuildContext context,
    U30ConnectionState conn,
    SmsInboxState state,
  ) {
    if (!conn.isAuthenticated) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.sms_outlined, color: Color(0xFF06B6D4)),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '统一短信收件箱',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '连接并登录设备后，可聚合查看 SIM 1/2 与 VoWiFi 线路短信、一键复制验证码、安全发信与状态核查。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: widget.onOpenConfig,
                    icon: const Icon(Icons.hub_outlined, size: 18),
                    label: const Text('打开接口配置中心'),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    final ctrl = ref.read(smsInboxProvider.notifier);

    return RefreshIndicator(
      onRefresh: () async {
        await ctrl.refreshInbox(forceCellular: true, resetCursor: true);
        await ctrl.loadSendLines();
      },
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 88),
        children: [
          if (state.error != null)
            _inlineBanner(
              color: const Color(0xFFFB7185),
              icon: Icons.error_outline_rounded,
              text: state.error!,
              actionLabel: '重试',
              onAction: () => ctrl.refreshInbox(resetCursor: true),
            ),
          if (state.refreshError != null)
            _inlineBanner(
              color: const Color(0xFFF59E0B),
              icon: Icons.warning_amber_rounded,
              text: state.refreshError!,
              actionLabel: '关闭',
              onAction: ctrl.clearBanner,
            ),
          if (state.lastMessage != null)
            _inlineBanner(
              color: const Color(0xFF10B981),
              icon: Icons.check_circle_outline_rounded,
              text: state.lastMessage!,
              actionLabel: '关闭',
              onAction: ctrl.clearBanner,
            ),
          if (!state.cellularOk)
            _inlineBanner(
              color: const Color(0xFFF59E0B),
              icon: Icons.sim_card_alert_outlined,
              text: '蜂窝短信通道暂忙或未返回完整列表（当前展示已缓存的 VoWiFi 与历史记录）',
            ),

          for (final tracker in state.pendingTrackers)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: BorderSide(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.hourglass_top_rounded,
                          size: 18,
                          color: Color(0xFFF59E0B),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '短信结果待核实（勿重复发送）· ${maskPhoneForSummary(tracker.to)}',
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      tracker.statusText,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonal(
                          onPressed: () async {
                            final msg = await ctrl.queryPendingSms(tracker);
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(msg)),
                            );
                          },
                          child: const Text('查询发送状态'),
                        ),
                        TextButton(
                          onPressed: () async {
                            final res = await ctrl.dismissTracker(tracker);
                            if (!context.mounted || res.ok) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(res.message)),
                            );
                          },
                          child: const Text('已人工核对，忽略'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),

          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜索号码、内容或验证码',
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    suffixIcon: _searchCtrl.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear_rounded, size: 16),
                            onPressed: () {
                              _searchCtrl.clear();
                              ctrl.setFilters(query: '');
                            },
                          )
                        : null,
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (v) => ctrl.setFilters(query: v),
                ),
              ),
              const SizedBox(width: 8),
              Builder(
                builder: (btnCtx) {
                  final isDark = Theme.of(btnCtx).brightness == Brightness.dark;
                  final scheme = Theme.of(btnCtx).colorScheme;
                  return Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: isDark
                          ? const Color(0xFF131B2B)
                          : const Color(0xFFFFFFFF),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: isDark
                            ? const Color(0xFF263552)
                            : const Color(0xFFE2E8F0),
                      ),
                    ),
                    child: PopupMenuButton<({String action, String devId, int epoch})>(
                      key: ValueKey(
                        '${conn.isAuthenticated}:${conn.activeDeviceId ?? ''}:${conn.sessionEpoch}',
                      ),
                      tooltip: '更多操作',
                      padding: EdgeInsets.zero,
                      icon: Icon(
                        Icons.more_vert_rounded,
                        size: 19,
                        color: scheme.onSurfaceVariant,
                      ),
                      onSelected: (choice) async {
                        final live = ref.read(connectionProvider);
                        if (!live.isAuthenticated ||
                            live.activeDeviceId != choice.devId ||
                            live.sessionEpoch != choice.epoch) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('设备会话已变化，请重新打开菜单')),
                            );
                          }
                          return;
                        }
                        switch (choice.action) {
                          case 'read_all':
                            await ctrl.markAllRead(
                              expectedDeviceId: choice.devId,
                              expectedEpoch: choice.epoch,
                            );
                          case 'force_cell':
                            await ctrl.refreshInbox(
                              forceCellular: true,
                              resetCursor: true,
                            );
                          case 'sim1_del':
                            await _openRawSimManager(1);
                          case 'sim2_del':
                            await _openRawSimManager(2);
                          case 'export_csv':
                            await _exportAndCopy('csv');
                          case 'export_json':
                            await _exportAndCopy('json');
                          case 'clear_vo':
                            await _confirmClearVoWifi();
                        }
                      },
                      itemBuilder: (_) {
                        final snapDevId = conn.activeDeviceId ?? '';
                        final snapEpoch = conn.sessionEpoch;
                        return [
                          PopupMenuItem(
                            value: (
                              action: 'read_all',
                              devId: snapDevId,
                              epoch: snapEpoch,
                            ),
                            child: const Text('全部标为已读'),
                          ),
                          PopupMenuItem(
                            value: (
                              action: 'force_cell',
                              devId: snapDevId,
                              epoch: snapEpoch,
                            ),
                            child: const Text('强制刷新蜂窝短信'),
                          ),
                          const PopupMenuDivider(),
                          PopupMenuItem(
                            value: (
                              action: 'sim1_del',
                              devId: snapDevId,
                              epoch: snapEpoch,
                            ),
                            child: const Text('SIM 1 实体卡短信管理'),
                          ),
                          PopupMenuItem(
                            value: (
                              action: 'sim2_del',
                              devId: snapDevId,
                              epoch: snapEpoch,
                            ),
                            child: const Text('SIM 2 实体卡短信管理'),
                          ),
                          const PopupMenuDivider(),
                          PopupMenuItem(
                            value: (
                              action: 'export_csv',
                              devId: snapDevId,
                              epoch: snapEpoch,
                            ),
                            child: const Text('导出记录（CSV）'),
                          ),
                          PopupMenuItem(
                            value: (
                              action: 'export_json',
                              devId: snapDevId,
                              epoch: snapEpoch,
                            ),
                            child: const Text('导出记录（JSON）'),
                          ),
                          PopupMenuItem(
                            value: (
                              action: 'clear_vo',
                              devId: snapDevId,
                              epoch: snapEpoch,
                            ),
                            child: const Text(
                              '清空 VoWiFi 历史',
                              style: TextStyle(color: Color(0xFFFB7185)),
                            ),
                          ),
                        ];
                      },
                    ),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 8),

          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('会话'),
                  selected: state.viewMode == 'threads',
                  onSelected: (_) => ctrl.setFilters(viewMode: 'threads'),
                ),
                const SizedBox(width: 6),
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('时间线'),
                  selected: state.viewMode == 'timeline',
                  onSelected: (_) => ctrl.setFilters(viewMode: 'timeline'),
                ),
                Container(
                  width: 1,
                  height: 18,
                  margin: const EdgeInsets.symmetric(horizontal: 10),
                  color: Theme.of(context).dividerColor,
                ),
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('全部'),
                  selected: state.selectedChannel == 'all',
                  onSelected: (_) => ctrl.setFilters(channel: 'all'),
                ),
                const SizedBox(width: 6),
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('蜂窝'),
                  selected: state.selectedChannel == 'cellular',
                  onSelected: (_) => ctrl.setFilters(channel: 'cellular'),
                ),
                const SizedBox(width: 6),
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('VoWiFi'),
                  selected: state.selectedChannel == 'vowifi',
                  onSelected: (_) => ctrl.setFilters(channel: 'vowifi'),
                ),
                Container(
                  width: 1,
                  height: 18,
                  margin: const EdgeInsets.symmetric(horizontal: 10),
                  color: Theme.of(context).dividerColor,
                ),
                FilterChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('仅看未读'),
                  selected: state.onlyUnread,
                  onSelected: (v) => ctrl.setQuickFilters(onlyUnread: v),
                ),
                const SizedBox(width: 6),
                FilterChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('仅看验证码'),
                  selected: state.onlyOtp,
                  onSelected: (v) => ctrl.setQuickFilters(onlyOtp: v),
                ),
                if (state.totalUnread > 0) ...[
                  const SizedBox(width: 6),
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    avatar: const Icon(Icons.done_all_rounded, size: 15),
                    label: const Text('全部已读'),
                    onPressed: () {
                      final live = ref.read(connectionProvider);
                      if (!live.isAuthenticated) return;
                      ctrl.markAllRead(
                        expectedDeviceId: live.activeDeviceId ?? '',
                        expectedEpoch: live.sessionEpoch,
                      );
                    },
                  ),
                ],
              ],
            ),
          ),

          if (state.cards.isNotEmpty) ...[
            const SizedBox(height: 6),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    label: Text('全部卡 (${state.totalCount})'),
                    selected: state.selectedCard.isEmpty,
                    onSelected: (_) => ctrl.setFilters(card: ''),
                  ),
                  for (final card in state.cards) ...[
                    const SizedBox(width: 6),
                    FilterChip(
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      label: Text(
                        card.unread > 0
                            ? '${card.label} · ${card.unread}未读'
                            : '${card.label} (${card.count})',
                      ),
                      selected: state.selectedCard == card.key,
                      onSelected: (_) => ctrl.setFilters(
                        card: state.selectedCard == card.key ? '' : card.key,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),

          if (state.showingCachedSnapshot)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.6),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '已显示本地快照 · 正在同步最新短信…',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontSize: 11,
                          color: const Color(0xFF22D3EE),
                        ),
                  ),
                ],
              ),
            ),
          if (state.loading && state.threads.isEmpty && state.items.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 48),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 12),
                    Text('正在加载短信…', style: TextStyle(fontSize: 12)),
                  ],
                ),
              ),
            )
          else if (state.viewMode == 'threads') ...[
            Builder(
              builder: (_) {
                final q = _searchCtrl.text.trim().toLowerCase();
                final visibleThreads = state.threads.where((t) {
                  if (state.onlyUnread && t.unreadCount <= 0) return false;
                  if (state.onlyOtp && t.lastOtp.isEmpty) return false;
                  if (q.isEmpty) return true;
                  return t.peer.toLowerCase().contains(q) ||
                      t.lastText.toLowerCase().contains(q) ||
                      t.lastOtp.toLowerCase().contains(q) ||
                      t.cardLabel.toLowerCase().contains(q);
                }).toList();
                if (visibleThreads.isEmpty) {
                  return _emptyCard(
                    state.onlyUnread || state.onlyOtp || q.isNotEmpty
                        ? '无匹配会话'
                        : '暂无短信会话',
                    state.onlyUnread || state.onlyOtp || q.isNotEmpty
                        ? '当前筛选或搜索条件下没有符合的会话'
                        : '下拉刷新或点击右下角「写短信」发起第一条消息',
                  );
                }
                return Column(
                  children: [
                    for (final th in visibleThreads)
                      _buildThreadCard(context, th),
                  ],
                );
              },
            ),
          ] else ...[
            Builder(
              builder: (_) {
                final q = _searchCtrl.text.trim().toLowerCase();
                final visibleItems = state.items.where((m) {
                  if (state.onlyUnread && !m.unread) return false;
                  if (state.onlyOtp && m.otpCode.isEmpty) return false;
                  if (q.isEmpty) return true;
                  return m.peer.toLowerCase().contains(q) ||
                      m.text.toLowerCase().contains(q) ||
                      m.otpCode.toLowerCase().contains(q) ||
                      m.cardLabel.toLowerCase().contains(q);
                }).toList();
                if (visibleItems.isEmpty) {
                  return _emptyCard(
                    state.onlyUnread || state.onlyOtp || q.isNotEmpty
                        ? '无匹配消息'
                        : '暂无消息记录',
                    state.onlyUnread || state.onlyOtp || q.isNotEmpty
                        ? '当前筛选或搜索条件下没有符合的消息'
                        : '下拉刷新或调整筛选条件',
                  );
                }
                return Column(
                  children: [
                    for (final item in visibleItems)
                      _buildMessageCard(context, item),
                  ],
                );
              },
            ),
            if (state.nextCursor != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: OutlinedButton(
                  onPressed: state.loadingMore ? null : ctrl.loadMore,
                  child: Text(state.loadingMore ? '加载中…' : '加载更多'),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
