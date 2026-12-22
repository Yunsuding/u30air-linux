part of 'comm_page.dart';

class _RawSimSmsSheet extends ConsumerStatefulWidget {
  const _RawSimSmsSheet({
    required this.slot,
    required this.expectedDeviceId,
    required this.expectedEpoch,
  });

  final int slot;
  final String expectedDeviceId;
  final int expectedEpoch;

  @override
  ConsumerState<_RawSimSmsSheet> createState() => _RawSimSmsSheetState();
}

class _RawSimSmsSheetState extends ConsumerState<_RawSimSmsSheet> {
  bool _loading = true;
  bool _busy = false;
  int _loadSeq = 0;
  String _error = '';
  List<RawSimSmsItem> _items = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final reqSeq = ++_loadSeq;
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      if (widget.slot == 2) {
        await ref.read(smsInboxProvider.notifier).loadSendLines();
        if (!mounted || reqSeq != _loadSeq) return;
      }
      final res = await ref.read(smsInboxProvider.notifier).loadRawSimSms(
            widget.slot,
            expectedDeviceId: widget.expectedDeviceId,
            expectedEpoch: widget.expectedEpoch,
          );
      if (!mounted || reqSeq != _loadSeq) return;
      setState(() {
        _error = res.ok ? '' : res.error;
        _items = res.items;
      });
    } finally {
      if (mounted && reqSeq == _loadSeq) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _deleteSingle(RawSimSmsItem item) async {
    if (!item.canDeleteIndividually) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除单条短信'),
        content: Text(
          '将从 SIM ${widget.slot} 实体卡删除来自 ${maskPhoneForSummary(item.sender)} 的短信（分片 ${item.deletePartIds.join(',')}）。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated ||
        conn.activeDeviceId != widget.expectedDeviceId ||
        conn.sessionEpoch != widget.expectedEpoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('会话已切换，已中止删除')),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final res = await ref.read(smsInboxProvider.notifier).deleteSimSmsSingle(
            slot: widget.slot,
            target: item,
            expectedDeviceId: widget.expectedDeviceId,
            expectedEpoch: widget.expectedEpoch,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message)),
      );
      await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clearAll() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('清空 SIM ${widget.slot} 全部短信'),
        content: Text('将永久删除 SIM ${widget.slot} 实体卡内的全部短信，此操作不可撤销！'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认清空整卡'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final conn = ref.read(connectionProvider);
    if (!conn.isAuthenticated ||
        conn.activeDeviceId != widget.expectedDeviceId ||
        conn.sessionEpoch != widget.expectedEpoch) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('会话已切换，已中止清空')),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final res = await ref.read(smsInboxProvider.notifier).clearAllSimSms(
            slot: widget.slot,
            expectedDeviceId: widget.expectedDeviceId,
            expectedEpoch: widget.expectedEpoch,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message)),
      );
      await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final conn = ref.watch(connectionProvider);
    final sessionChanged = !conn.isAuthenticated ||
        conn.activeDeviceId != widget.expectedDeviceId ||
        conn.sessionEpoch != widget.expectedEpoch;
    final standbyProtected = ref.watch(
      smsInboxProvider.select((s) => s.sim2StandbyProtected),
    );
    final sim2Blocked = widget.slot == 2 && standbyProtected != false;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      maxChildSize: 0.92,
      minChildSize: 0.4,
      builder: (ctx, scrollCtrl) {
        if (sessionChanged) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('设备会话已切换，已隐藏原设备会话内容'),
                  const SizedBox(height: 12),
                  FilledButton.tonal(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ),
          );
        }
        return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                Text(
                  'SIM ${widget.slot} 实体卡短信',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                if (_items.isNotEmpty)
                  TextButton(
                    onPressed: (_busy || sessionChanged || sim2Blocked)
                        ? null
                        : _clearAll,
                    child: const Text(
                      '清空整卡',
                      style: TextStyle(color: Color(0xFFFB7185)),
                    ),
                  ),
                IconButton(
                  tooltip: '刷新',
                  onPressed: (_busy || sessionChanged) ? null : _load,
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
          ),
          if (sim2Blocked)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'SIM 2 处于双待仅接收保护模式或状态未确认，当前仅允许查看，禁止删除。',
                style: TextStyle(color: Color(0xFFF59E0B), fontSize: 12),
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: sessionChanged
                ? const Center(child: Text('设备会话已切换，请关闭此面板'))
                : _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _error.isNotEmpty
                        ? Center(child: Text(_error))
                        : _items.isEmpty
                            ? const Center(child: Text('实体卡内暂无短信'))
                            : ListView.separated(
                                controller: scrollCtrl,
                                padding: const EdgeInsets.all(14),
                                itemCount: _items.length,
                                separatorBuilder: (_, __) =>
                                    const SizedBox(height: 8),
                                itemBuilder: (_, i) {
                                  final item = _items[i];
                                  return Card(
                                    child: ListTile(
                                      title: Text(
                                        '${item.sender} · ${item.time}',
                                      ),
                                      subtitle: Text(
                                        item.text,
                                        maxLines: 3,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      trailing: IconButton(
                                        tooltip: item.canDeleteIndividually
                                            ? '删除该条短信'
                                            : '分片编号异常，禁止单删',
                                        icon: const Icon(
                                          Icons.delete_outline_rounded,
                                          color: Color(0xFFFB7185),
                                        ),
                                        onPressed: (_busy ||
                                                sessionChanged ||
                                                sim2Blocked ||
                                                item.slot != widget.slot ||
                                                !item.canDeleteIndividually)
                                            ? null
                                            : () => _deleteSingle(item),
                                      ),
                                    ),
                                  );
                                },
                              ),
          ),
        ],
      );
      },
    );
  }
}
