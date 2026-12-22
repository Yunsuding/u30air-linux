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
  Widget _buildStatusCard(BuildContext context, VpnState vpn) {
    final s = vpn.status;
    final statusReady = s != null;
    final running = s?.running == true;
    final enabled = s?.enabled == true;
    final ks = s?.killSwitchEnabled == true;
    final statusColor = !statusReady
        ? Colors.grey
        : (running
            ? const Color(0xFF34D399)
            : (enabled ? const Color(0xFFFBBF24) : Colors.grey));

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.shield_rounded, color: statusColor, size: 22),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        !statusReady
                            ? '状态未读取'
                            : (running
                                ? 'Mihomo 运行中'
                                : (enabled ? '正在连接...' : 'VPN 已停止')),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        '${s?.displayProfileLabel ?? 'mihomo'} · ${s?.tunnelIface ?? 'tun'}'
                        '${s?.tunnelUp == true ? ' (UP)' : ''}',
                        style: Theme.of(context).textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: enabled,
                  onChanged: (vpn.actionBusy || !statusReady)
                      ? null
                      : (v) =>
                          ref.read(vpnProvider.notifier).toggleVpnService(v),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilterChip(
                  label: Text(!statusReady ? '断网保护: 未知' : '断网保护: ${ks ? '开' : '关'}'),
                  selected: ks,
                  onSelected: (vpn.actionBusy || !statusReady)
                      ? null
                      : (v) =>
                          ref.read(vpnProvider.notifier).toggleKillSwitch(v),
                ),
                ActionChip(
                  avatar: vpn.probingExitIps
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.public_rounded, size: 16),
                  label: const Text('出口探测'),
                  onPressed: (vpn.probingExitIps || !running)
                      ? null
                      : () => ref.read(vpnProvider.notifier).probeExitIps(),
                ),
                ActionChip(
                  avatar: const Icon(Icons.troubleshoot_rounded, size: 16),
                  label: const Text('网络诊断'),
                  onPressed: () => _openDiagnosticsSheet(context),
                ),
              ],
            ),
            if (vpn.exitIps.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final entry in vpn.exitIps.values)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    entry.ip.isNotEmpty
                        ? '${entry.group}: ${entry.ip} '
                            '(${entry.country}${entry.isp.isNotEmpty ? ' · ${entry.isp}' : ''}'
                            '${entry.isResidential == true ? ' · 住宅ISP' : ''})'
                        : '${entry.group}: 探测超时',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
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

    final activeGroup = vpn.selectedGroup ?? groups.first;
    final uiMeta = data?.uiMeta ?? const VpnUiMeta();
    final partitioned = sortAndPartitionVpnNodes(
      activeGroup.nodes,
      selectedName: activeGroup.selected,
      sortByDelay: _sortNodesByDelay,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Dynamic group selector chips
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final g in groups) ...[
                ChoiceChip(
                  selected: g.name == activeGroup.name,
                  label: Text('${uiMeta.iconFor(g.name)} ${g.name}'),
                  onSelected: (_) {
                    if (_showFailedNodes) {
                      setState(() => _showFailedNodes = false);
                    }
                    ref.read(vpnProvider.notifier).selectGroup(g.name);
                  },
                ),
                const SizedBox(width: 8),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),

        Card(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${activeGroup.name}（${activeGroup.nodes.length}）',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          Text(
                            '当前: ${activeGroup.selected.isNotEmpty ? activeGroup.selected : '--'}',
                            style: Theme.of(context).textTheme.bodySmall,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: vpn.testingGroupDelay
                          ? null
                          : () => ref
                              .read(vpnProvider.notifier)
                              .testGroupNodesDelay(activeGroup.name),
                      icon: vpn.testingGroupDelay
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.speed_rounded, size: 16),
                      label: Text(
                        vpn.testingGroupDelay ? '测速中...' : '一键测速',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilterChip(
                      visualDensity: VisualDensity.compact,
                      label: const Text('按延迟排序', style: TextStyle(fontSize: 11.5)),
                      selected: _sortNodesByDelay,
                      onSelected: (v) => setState(() => _sortNodesByDelay = v),
                    ),
                    FilterChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(
                        _gridNodeView ? '双列网格' : '单列列表',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      selected: _gridNodeView,
                      onSelected: (v) => setState(() => _gridNodeView = v),
                    ),
                    if (partitioned.failed.isNotEmpty)
                      Text(
                        '${partitioned.primary.length} 可用/待测 · ${partitioned.failed.length} 超时',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              fontSize: 11,
                            ),
                      ),
                  ],
                ),
                const Divider(height: 14),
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
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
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
        ),
      ],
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

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '在线终端（${lan.stations.length}）· 默认 ${lan.defaultGroup}',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            FilledButton.tonalIcon(
              onPressed: vpn.actionBusy ? null : () => _openLanBindDialog(lanData: lan),
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('新增绑定', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        const SizedBox(height: 8),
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
                          child: Text(
                            st.name,
                            style: const TextStyle(fontWeight: FontWeight.bold),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (st.vendor.isNotEmpty)
                          Text(
                            st.vendor,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${st.ip.isNotEmpty ? st.ip : '待分配'} · ${st.mac}'
                      '${st.isStatic ? ' · 固定IP' : ' · 动态DHCP'}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                    ),
                    if (st.activeConns > 0)
                      Text(
                        '活跃 ${st.activeConns} 连接 · 命中 ${st.activeGroup}'
                        '${st.activeNode.isNotEmpty ? ' (${st.activeNode})' : ''}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFF34D399),
                        ),
                      ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final grp in availableGroups)
                          ChoiceChip(
                            label: Text(
                              grp == 'DIRECT' ? '纯直连' : grp,
                              style: const TextStyle(fontSize: 11),
                            ),
                            selected: st.policyGroup == grp,
                            onSelected: (vpn.actionBusy || st.policyGroup == grp)
                                ? null
                                : (_) {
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
                                  },
                          ),
                        ActionChip(
                          label: const Text('编辑绑定', style: TextStyle(fontSize: 11)),
                          onPressed: vpn.actionBusy
                              ? null
                              : () => _openLanBindDialog(
                                    lanData: lan,
                                    station: st,
                                  ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        const SizedBox(height: 12),
        Text(
          '已保存规则（${lan.boundRules.length}）',
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 6),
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
              child: ListTile(
                dense: true,
                title: Text('${rule.name}  [${rule.group}]'),
                subtitle: Text(
                  '${rule.ip.isNotEmpty ? rule.ip : '动态IP'}'
                  '${rule.mac.isNotEmpty ? ' · ${rule.mac}' : ''}',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '编辑',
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
