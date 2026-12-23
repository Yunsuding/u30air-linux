part of 'vpn_page.dart';

/// Partitions timed-out/failed nodes into a collapsible bucket while keeping
/// the currently selected node visible in [primary], optionally sorting healthy
/// nodes fastest-first.
({List<VpnNodeItem> primary, List<VpnNodeItem> failed})
    sortAndPartitionVpnNodes(
  List<VpnNodeItem> nodes, {
  required String selectedName,
  required bool sortByDelay,
}) {
  final primary = <(int idx, VpnNodeItem node)>[];
  final failed = <VpnNodeItem>[];
  for (var i = 0; i < nodes.length; i++) {
    final n = nodes[i];
    final isBad = n.delayStatus == VpnNodeDelayStatus.timeout ||
        n.delayStatus == VpnNodeDelayStatus.failed;
    if (isBad && n.name != selectedName) {
      failed.add(n);
    } else {
      primary.add((i, n));
    }
  }
  if (sortByDelay) {
    int bucket(VpnNodeItem n) {
      if (n.delayStatus == VpnNodeDelayStatus.ok && n.delayMs != null) return 0;
      if (n.delayStatus == VpnNodeDelayStatus.untested ||
          n.delayStatus == VpnNodeDelayStatus.testing) {
        return 1;
      }
      return 2;
    }

    primary.sort((a, b) {
      final bDiff = bucket(a.$2).compareTo(bucket(b.$2));
      if (bDiff != 0) return bDiff;
      if (bucket(a.$2) == 0) {
        final dDiff = (a.$2.delayMs ?? 999999).compareTo(b.$2.delayMs ?? 999999);
        if (dDiff != 0) return dDiff;
      }
      return a.$1.compareTo(b.$1);
    });
  }
  return (
    primary: [for (final item in primary) item.$2],
    failed: failed,
  );
}

mixin _VpnTabViewsMixin on _VpnPageStateBase {
  Widget _compactStatusAction({
    required Key key,
    required Widget leading,
    required String label,
    required VoidCallback? onTap,
    required Color bg,
    required Color border,
    required Color fg,
  }) {
    final disabled = onTap == null;
    return Expanded(
      child: Opacity(
        opacity: disabled ? 0.5 : 1.0,
        child: Material(
          color: bg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(9),
            side: BorderSide(color: border),
          ),
          child: InkWell(
            key: key,
            borderRadius: BorderRadius.circular(9),
            onTap: onTap,
            child: SizedBox(
              height: 34,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    leading,
                    const SizedBox(width: 4),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          label,
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: fg,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStatusCard(BuildContext context, VpnState vpn) {
    final s = vpn.status;
    final statusReady = s != null;
    final running = s?.running == true;
    final enabled = s?.enabled == true;
    final ks = s?.killSwitchEnabled == true;
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final statusColor = !statusReady
        ? Colors.grey
        : (running
            ? const Color(0xFF34D399)
            : (enabled ? const Color(0xFFFBBF24) : Colors.grey));
    final tunUp = s?.tunnelUp == true;
    final neutralBg = isDark
        ? const Color(0xFF182235)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.65);
    final neutralBorder = isDark
        ? const Color(0xFF24324D)
        : scheme.outlineVariant.withValues(alpha: 0.7);
    final neutralFg = isDark ? const Color(0xFFE2E8F0) : scheme.onSurface;
    final dividerColor = isDark
        ? const Color(0xFF1E2A42)
        : scheme.outlineVariant.withValues(alpha: 0.5);

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: statusColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(Icons.shield_rounded, color: statusColor, size: 20),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              !statusReady
                                  ? '状态未读取'
                                  : (running
                                      ? 'Mihomo 运行中'
                                      : (enabled ? '正在连接...' : 'VPN 已停止')),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: tunUp
                                  ? const Color(0xFF10B981)
                                      .withValues(alpha: 0.18)
                                  : scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              tunUp ? 'TUN' : 'OFF',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                fontFamily: 'monospace',
                                color: tunUp
                                    ? const Color(0xFF34D399)
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        s?.displayProfileLabel ?? 'mihomo',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              fontSize: 11.5,
                            ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Transform.scale(
                  scale: 0.9,
                  child: Switch(
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    value: enabled,
                    onChanged: (vpn.actionBusy || !statusReady)
                        ? null
                        : (v) => ref
                            .read(vpnProvider.notifier)
                            .toggleVpnService(v),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(height: 1, color: dividerColor),
            const SizedBox(height: 10),
            Row(
              children: [
                _compactStatusAction(
                  key: const Key('vpn_killswitch_btn'),
                  leading: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: !statusReady
                          ? Colors.grey
                          : (ks
                              ? const Color(0xFF2DD4BF)
                              : scheme.onSurfaceVariant.withValues(alpha: 0.55)),
                    ),
                  ),
                  label: !statusReady ? '断网·未知' : (ks ? '断网·开' : '断网·关'),
                  onTap: (vpn.actionBusy || !statusReady)
                      ? null
                      : () =>
                          ref.read(vpnProvider.notifier).toggleKillSwitch(!ks),
                  bg: ks
                      ? (isDark
                          ? const Color(0xFF0C3A40)
                          : const Color(0xFFCCFBF1))
                      : neutralBg,
                  border: ks
                      ? const Color(0xFF14B8A6).withValues(alpha: 0.45)
                      : neutralBorder,
                  fg: ks
                      ? (isDark
                          ? const Color(0xFF5EEAD4)
                          : const Color(0xFF0F766E))
                      : neutralFg,
                ),
                const SizedBox(width: 6),
                _compactStatusAction(
                  key: const Key('vpn_probe_exit_btn'),
                  leading: vpn.probingExitIps
                      ? const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 1.8),
                        )
                      : Icon(Icons.public_rounded, size: 14, color: neutralFg),
                  label: vpn.probingExitIps ? '探测中' : '出口探测',
                  onTap: (vpn.probingExitIps || !running)
                      ? null
                      : () => ref.read(vpnProvider.notifier).probeExitIps(),
                  bg: neutralBg,
                  border: neutralBorder,
                  fg: neutralFg,
                ),
                const SizedBox(width: 6),
                _compactStatusAction(
                  key: const Key('vpn_diag_btn'),
                  leading:
                      Icon(Icons.troubleshoot_rounded, size: 14, color: neutralFg),
                  label: '网络诊断',
                  onTap: () => _openDiagnosticsSheet(context),
                  bg: neutralBg,
                  border: neutralBorder,
                  fg: neutralFg,
                ),
              ],
            ),
            if (vpn.exitIps.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(10, 4, 4, 6),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF0B1220)
                      : scheme.surfaceContainerHighest.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: dividerColor),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '出口探测结果',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        Tooltip(
                          message: '关闭出口探测结果',
                          child: InkWell(
                            key: const Key('vpn_exit_ips_close_btn'),
                            borderRadius: BorderRadius.circular(8),
                            onTap: () =>
                                ref.read(vpnProvider.notifier).clearExitIps(),
                            child: SizedBox(
                              width: 40,
                              height: 40,
                              child: Icon(
                                Icons.close_rounded,
                                size: 15,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    for (final entry in vpn.exitIps.values)
                      Padding(
                        padding: const EdgeInsets.only(right: 6, top: 1, bottom: 1.5),
                        child: Text(
                          entry.ip.isNotEmpty
                              ? '${entry.group}: ${entry.ip} '
                                  '(${entry.country}${entry.isp.isNotEmpty ? ' · ${entry.isp}' : ''}'
                                  '${entry.isResidential == true ? ' · 住宅ISP' : ''})'
                              : '${entry.group}: 探测超时',
                          style:
                              Theme.of(context).textTheme.bodySmall?.copyWith(
                                    fontFamily: 'monospace',
                                    fontSize: 11,
                                  ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildNodesView(BuildContext context, VpnState vpn) {
    final data = vpn.nodesData;
    final groups = data?.groups ?? const [];
    if (groups.isEmpty) {
      return Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            data?.mergePending == true
                ? '融合配置尚未生成，请切换到「订阅管理」刷新订阅。'
                : '暂无可用策略组或节点。',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final activeGroup = vpn.selectedGroup ?? groups.first;
    final uiMeta = data?.uiMeta ?? const VpnUiMeta();
    final partitioned = sortAndPartitionVpnNodes(
      activeGroup.nodes,
      selectedName: activeGroup.selected,
      sortByDelay: _sortNodesByDelay,
    );
    final dividerColor = isDark
        ? const Color(0xFF1E293B)
        : scheme.outlineVariant.withValues(alpha: 0.5);
    final accentCyan = isDark ? const Color(0xFF22D3EE) : scheme.primary;
    final accentBg = isDark
        ? const Color(0xFF183847)
        : scheme.primaryContainer.withValues(alpha: 0.8);
    final accentFg =
        isDark ? const Color(0xFF67E8F9) : scheme.onPrimaryContainer;
    final idleBtnBg = isDark
        ? const Color(0xFF151E30)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.7);
    final idleBtnBorder = isDark
        ? const Color(0xFF24324D)
        : scheme.outlineVariant.withValues(alpha: 0.7);

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Integrated group tab bar (no duplicate header title, zero checkmarks)
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: dividerColor)),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
              child: Row(
                children: [
                  for (final g in groups) ...[
                    Builder(
                      builder: (_) {
                        final selected = g.name == activeGroup.name;
                        return InkWell(
                          key: Key('vpn_group_tab_${g.name}'),
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(8),
                          ),
                          onTap: () {
                            if (_showFailedNodes) {
                              setState(() => _showFailedNodes = false);
                            }
                            ref.read(vpnProvider.notifier).selectGroup(g.name);
                          },
                          child: Container(
                            padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: selected
                                      ? accentCyan
                                      : Colors.transparent,
                                  width: 2,
                                ),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '${uiMeta.iconFor(g.name)} ${g.name}',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: selected
                                        ? (isDark
                                            ? Colors.white
                                            : scheme.onSurface)
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? accentCyan.withValues(alpha: 0.2)
                                        : scheme.surfaceContainerHighest,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '${g.nodes.length}',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: selected
                                          ? accentFg
                                          : scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                    const SizedBox(width: 2),
                  ],
                ],
              ),
            ),
          ),

          // Single compact toolbar row (current node + speedtest + sort/layout icons)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 10, 6),
            child: Row(
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Color(0xFF34D399),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    activeGroup.selected.isNotEmpty
                        ? activeGroup.selected
                        : '未选择节点',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: isDark
                          ? const Color(0xFFCBD5E1)
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Material(
                  color: accentBg,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                    side: BorderSide(color: accentCyan.withValues(alpha: 0.35)),
                  ),
                  child: InkWell(
                    key: const Key('vpn_speedtest_btn'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: vpn.testingGroupDelay
                        ? null
                        : () => ref
                            .read(vpnProvider.notifier)
                            .testGroupNodesDelay(activeGroup.name),
                    child: SizedBox(
                      height: 30,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            vpn.testingGroupDelay
                                ? SizedBox(
                                    width: 12,
                                    height: 12,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.8,
                                      color: accentFg,
                                    ),
                                  )
                                : Icon(Icons.bolt_rounded,
                                    size: 14, color: accentFg),
                            const SizedBox(width: 3),
                            Text(
                              vpn.testingGroupDelay ? '测速中' : '测速',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: accentFg,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                Tooltip(
                  message: _sortNodesByDelay ? '按延迟排序：开' : '按延迟排序：关',
                  child: Material(
                    color: _sortNodesByDelay ? accentBg : idleBtnBg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: BorderSide(
                        color: _sortNodesByDelay
                            ? accentCyan.withValues(alpha: 0.35)
                            : idleBtnBorder,
                      ),
                    ),
                    child: InkWell(
                      key: const Key('vpn_sort_toggle'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(
                          () => _sortNodesByDelay = !_sortNodesByDelay),
                      child: SizedBox(
                        width: 30,
                        height: 30,
                        child: Icon(
                          Icons.swap_vert_rounded,
                          size: 17,
                          color: _sortNodesByDelay
                              ? accentFg
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                Tooltip(
                  message: _gridNodeView ? '切换为单列列表' : '切换为双列网格',
                  child: Material(
                    color: idleBtnBg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: BorderSide(color: idleBtnBorder),
                    ),
                    child: InkWell(
                      key: const Key('vpn_layout_toggle'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () =>
                          setState(() => _gridNodeView = !_gridNodeView),
                      child: SizedBox(
                        width: 30,
                        height: 30,
                        child: Icon(
                          _gridNodeView
                              ? Icons.grid_view_rounded
                              : Icons.view_list_rounded,
                          size: 16,
                          color: isDark
                              ? const Color(0xFFCBD5E1)
                              : scheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

          Padding(
            padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_gridNodeView)
                  _buildNodeGrid(
                    context,
                    vpn,
                    activeGroup,
                    partitioned.primary,
                  )
                else
                  for (final node in partitioned.primary)
                    _buildNodeRow(context, vpn, activeGroup, node),
                if (partitioned.failed.isNotEmpty) ...[
                  const Divider(height: 12),
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () =>
                        setState(() => _showFailedNodes = !_showFailedNodes),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: 6,
                        horizontal: 4,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            _showFailedNodes
                                ? Icons.expand_less_rounded
                                : Icons.expand_more_rounded,
                            size: 18,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _showFailedNodes
                                ? '收起 ${partitioned.failed.length} 个超时/不可用节点'
                                : '展开 ${partitioned.failed.length} 个超时/不可用节点',
                            style: TextStyle(
                              fontSize: 12,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_showFailedNodes)
                    if (_gridNodeView)
                      Opacity(
                        opacity: 0.65,
                        child: _buildNodeGrid(
                          context,
                          vpn,
                          activeGroup,
                          partitioned.failed,
                        ),
                      )
                    else
                      for (final node in partitioned.failed)
                        Opacity(
                          opacity: 0.65,
                          child: _buildNodeRow(context, vpn, activeGroup, node),
                        ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNodeGrid(
    BuildContext context,
    VpnState vpn,
    VpnGroupInfo group,
    List<VpnNodeItem> nodes,
  ) {
    final scheme = Theme.of(context).colorScheme;
    Widget tile(VpnNodeItem node) {
      final isSelected = node.name == group.selected;
      final bg = isSelected
          ? const Color(0xFF06B6D4).withValues(alpha: 0.14)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.35);
      final border = isSelected
          ? const Color(0xFF22D3EE)
          : scheme.outlineVariant.withValues(alpha: 0.55);
      return Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: border, width: isSelected ? 1.3 : 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: (vpn.actionBusy || isSelected)
              ? null
              : () => ref
                  .read(vpnProvider.notifier)
                  .selectNode(group.name, node.name),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(
                      isSelected
                          ? Icons.check_circle_rounded
                          : Icons.circle_outlined,
                      size: 13,
                      color: isSelected
                          ? const Color(0xFF22D3EE)
                          : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        node.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight:
                              isSelected ? FontWeight.bold : FontWeight.w500,
                          color: isSelected ? const Color(0xFF22D3EE) : null,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        node.typeLabel.isNotEmpty ? node.typeLabel : node.type,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontFamily: 'monospace',
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: node.testing
                          ? null
                          : () => ref
                              .read(vpnProvider.notifier)
                              .testSingleNodeDelay(group.name, node.name),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 1,
                        ),
                        child: Text(
                          _delayText(node),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'monospace',
                            color: _delayColor(node),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        for (var i = 0; i < nodes.length; i += 2) ...[
          if (i > 0) const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: tile(nodes[i])),
              const SizedBox(width: 8),
              if (i + 1 < nodes.length)
                Expanded(child: tile(nodes[i + 1]))
              else
                const Expanded(child: SizedBox()),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildNodeRow(
    BuildContext context,
    VpnState vpn,
    VpnGroupInfo group,
    VpnNodeItem node,
  ) {
    final isSelected = node.name == group.selected;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        isSelected ? Icons.check_circle_rounded : Icons.circle_outlined,
        color: isSelected ? const Color(0xFF22D3EE) : Colors.grey,
        size: 18,
      ),
      title: Text(
        node.name,
        style: TextStyle(
          fontSize: 13,
          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
          color: isSelected ? const Color(0xFF22D3EE) : null,
        ),
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        node.typeLabel.isNotEmpty ? node.typeLabel : node.type,
        style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            onPressed: node.testing
                ? null
                : () => ref
                    .read(vpnProvider.notifier)
                    .testSingleNodeDelay(group.name, node.name),
            child: Text(
              _delayText(node),
              style: TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
                color: _delayColor(node),
              ),
            ),
          ),
        ],
      ),
      onTap: (vpn.actionBusy || isSelected)
          ? null
          : () => ref
              .read(vpnProvider.notifier)
              .selectNode(group.name, node.name),
    );
  }

  Widget _buildLanView(BuildContext context, VpnState vpn) {
    final lan = vpn.lanData;
    if (lan == null) {
      return const Card(
        child: Padding(
          padding: EdgeInsets.all(20),
          child: Text('暂无局域网终端数据，下拉刷新。', textAlign: TextAlign.center),
        ),
      );
    }

    final availableGroups = lan.availableGroups;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;

    Widget buildStrategyTile(LanStationClient st, String grp) {
      final selected = st.policyGroup == grp;
      final disabled = vpn.actionBusy || selected;
      final label = grp == 'DIRECT' ? '纯直连' : grp;
      final bg = selected
          ? (isDark ? const Color(0xFF143245) : const Color(0xFFE0F2FE))
          : (isDark ? const Color(0xFF182235) : const Color(0xFFF1F5F9));
      final border = selected
          ? const Color(0xFF22D3EE).withValues(alpha: isDark ? 0.55 : 0.65)
          : (isDark ? const Color(0xFF24324D) : const Color(0xFFCBD5E1));
      final fg = selected
          ? (isDark ? const Color(0xFF67E8F9) : const Color(0xFF0E7490))
          : (isDark ? const Color(0xFFCBD5E1) : const Color(0xFF334155));

      final tapHandler = disabled
          ? null
          : () {
              if (st.ip.isEmpty) {
                // Never fabricate a colliding .10 IP; let user fill IPv4 explicitly.
                _openLanBindDialog(
                  lanData: lan,
                  station: st,
                  preselectedGroup: grp,
                );
                return;
              }
              ref.read(vpnProvider.notifier).bindLanClient(
                    mac: st.mac,
                    ip: st.ip,
                    name: st.name,
                    group: grp,
                  );
            };
      return Semantics(
        button: true,
        selected: selected,
        enabled: tapHandler != null,
        onTap: tapHandler,
        label: label,
        excludeSemantics: true,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: tapHandler,
            child: SizedBox(
              height: 44,
              child: Center(
                widthFactor: 1,
                child: Container(
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: border),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (selected) ...[
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isDark
                                ? const Color(0xFF22D3EE)
                                : const Color(0xFF0E7490),
                          ),
                        ),
                        const SizedBox(width: 5),
                      ],
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            label,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight:
                                  selected ? FontWeight.w600 : FontWeight.w500,
                              color: fg,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        U30SectionHeader(
          title: '在线终端（${lan.stations.length}）',
          subtitle: '默认 ${lan.defaultGroup}',
          padding: const EdgeInsets.fromLTRB(2, 2, 2, 8),
          trailing: U30CompactActionButton(
            label: '新增绑定',
            icon: Icons.add_rounded,
            tone: U30ActionTone.accent,
            height: 32,
            horizontalPadding: 10,
            onTap: vpn.actionBusy
                ? null
                : () => _openLanBindDialog(lanData: lan),
          ),
        ),
        if (lan.stations.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Text('当前暂无无线终端连接', textAlign: TextAlign.center),
            ),
          )
        else
          for (final st in lan.stations)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  st.name,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w700,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (st.vendor.trim().isNotEmpty &&
                                  !st.name.contains(st.vendor.trim())) ...[
                                const SizedBox(width: 6),
                                Flexible(
                                  child: ConstrainedBox(
                                    constraints:
                                        const BoxConstraints(maxWidth: 100),
                                    child: U30StatusPill(
                                      text: st.vendor.trim(),
                                      fontSize: 10,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        U30CompactActionButton(
                          label: '编辑绑定',
                          icon: Icons.tune_rounded,
                          height: 28,
                          minTouchHeight: 44,
                          horizontalPadding: 8,
                          fontSize: 11,
                          onTap: vpn.actionBusy
                              ? null
                              : () => _openLanBindDialog(
                                    lanData: lan,
                                    station: st,
                                  ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      '${st.ip.isNotEmpty ? st.ip : '待分配'} · ${st.mac}'
                      '${st.isStatic ? ' · 固定IP' : ' · 动态DHCP'}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                    ),
                    if (st.activeConns > 0) ...[
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              color: Color(0xFF34D399),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '活跃 ${st.activeConns} 连接 · 命中 ${st.activeGroup}'
                              '${st.activeNode.isNotEmpty ? ' (${st.activeNode})' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Color(0xFF34D399),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 9),
                    if (availableGroups.length <= 4 &&
                        availableGroups.isNotEmpty)
                      Row(
                        children: [
                          for (var i = 0; i < availableGroups.length; i++) ...[
                            if (i > 0) const SizedBox(width: 6),
                            Expanded(
                              child: buildStrategyTile(st, availableGroups[i]),
                            ),
                          ],
                        ],
                      )
                    else
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final grp in availableGroups)
                            buildStrategyTile(st, grp),
                        ],
                      ),
                  ],
                ),
              ),
            ),
        const SizedBox(height: 10),
        U30SectionHeader(
          title: '已保存规则（${lan.boundRules.length}）',
          padding: const EdgeInsets.fromLTRB(2, 4, 2, 8),
        ),
        if (lan.boundRules.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Text(
                '暂无自定义绑定规则，全部终端默认走 ${lan.defaultGroup}。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          )
        else
          for (final rule in lan.boundRules)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                child: Row(
                  children: [
                    const U30IconBadge(
                      icon: Icons.devices_rounded,
                      color: Color(0xFF22D3EE),
                      size: 32,
                      iconSize: 16,
                      radius: 9,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  rule.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 112),
                                  child: U30StatusPill(
                                    text: rule.group == 'DIRECT'
                                        ? '纯直连'
                                        : rule.group,
                                    color: rule.group == 'DIRECT'
                                        ? const Color(0xFF34D399)
                                        : const Color(0xFF22D3EE),
                                    fontSize: 10,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${rule.ip.isNotEmpty ? rule.ip : '动态IP'}'
                            '${rule.mac.isNotEmpty ? ' · ${rule.mac}' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '编辑',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      onPressed: vpn.actionBusy
                          ? null
                          : () => _openLanBindDialog(
                                lanData: lan,
                                existingRule: rule,
                              ),
                    ),
                    IconButton(
                      tooltip: '删除',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(
                        Icons.delete_outline,
                        size: 18,
                        color: Color(0xFFFB7185),
                      ),
                      onPressed: vpn.actionBusy
                          ? null
                          : () => _confirmUnbind(rule),
                    ),
                  ],
                ),
              ),
            ),
      ],
    );
  }
}
