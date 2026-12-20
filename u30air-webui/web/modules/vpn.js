// U30 Air WebUI — VPN Module (Adaptive Multi-Group Summary, Nodes, Subscriptions, Profiles & Mihomo Updater)
// Lazy-loaded native ES module; zero inline event attributes; zero personal strings.

let vpnEnabledState = false;
let vpnKillswitchState = false;
let _vpnNodesReqSeq = 0;

const GROUP_CARD_THEMES = [
  {
    card: 'bg-indigo-500/10 border-indigo-500/30 hover:border-indigo-400 text-indigo-300',
    badge: 'bg-indigo-500/20 text-indigo-300',
    exit: 'text-emerald-400'
  },
  {
    card: 'bg-cyan-500/10 border-cyan-500/30 hover:border-cyan-400 text-cyan-300',
    badge: 'bg-cyan-500/20 text-cyan-300',
    exit: 'text-cyan-300'
  },
  {
    card: 'bg-amber-500/10 border-amber-500/30 hover:border-amber-400 text-amber-300',
    badge: 'bg-amber-500/20 text-amber-300',
    exit: 'text-amber-300'
  },
  {
    card: 'bg-emerald-500/10 border-emerald-500/30 hover:border-emerald-400 text-emerald-300',
    badge: 'bg-emerald-500/20 text-emerald-300',
    exit: 'text-emerald-300'
  }
];

const VPN_SUBTABS = ['nodes', 'subs', 'profiles', 'engines', 'logs'];
let vpnCurrentSubTab = 'nodes';

function getActiveVpnSubtab() {
  return vpnCurrentSubTab || 'nodes';
}

function switchVpnSubTab(subId, opts = {}) {
  const options = (opts && typeof opts === 'object' && !opts.nodeType) ? opts : {};
  const targetSub = VPN_SUBTABS.includes(subId) ? subId : 'nodes';
  vpnCurrentSubTab = targetSub;

  document.querySelectorAll('.vpn-sub-panel').forEach(p => p.classList.add('hidden'));
  document.querySelectorAll('.vpn-subtab').forEach(b => {
    b.classList.remove('subtab-active');
    b.classList.add('bg-slate-900', 'text-slate-400');
  });

  const p = document.getElementById(`vpn-sub-${targetSub}`);
  if (p) p.classList.remove('hidden');

  const b = document.querySelector(`[data-sub="${targetSub}"]`);
  if (b) {
    b.classList.add('subtab-active');
    b.classList.remove('bg-slate-900', 'text-slate-400');
  }

  const vpnPanel = document.getElementById('panel-vpn');
  if (!options.skipHashSync && vpnPanel && !vpnPanel.classList.contains('hidden')) {
    window.syncUrlHash?.('vpn', targetSub === 'nodes' ? '' : targetSub, !!options.replaceHash);
  }

  if (targetSub === 'subs') loadVpnSubs();
  if (targetSub === 'profiles') loadVpnProfiles();
  if (targetSub === 'engines') loadVpnEngines();
  if (targetSub === 'logs') fetchVpnLogs();
}

async function loadFullVpnData() {
  const res = await apiCall('vpn.status');
  if (res && res.status) {
    const s = res.status;
    const enabled = !!s.enabled;
    const running = !!s.running;
    vpnEnabledState = enabled;

    if (res.ui_meta) applyUiMeta(res.ui_meta);

    const activeBadge = document.getElementById('vpn-active-badge');
    if (activeBadge) {
      activeBadge.innerText = running ? '已连接 · 运行中' : (enabled ? '正在连接...' : '服务已停止');
      activeBadge.className = running
        ? 'px-2 py-0.5 rounded text-[11px] font-bold bg-emerald-500/10 text-emerald-400 border border-emerald-500/20 whitespace-nowrap shrink-0'
        : 'px-2 py-0.5 rounded text-[11px] font-bold bg-slate-800 text-slate-400 border border-slate-700 whitespace-nowrap shrink-0';
    }

    const toggleBtn = document.getElementById('btn-vpn-main-toggle');
    if (toggleBtn) {
      toggleBtn.innerText = enabled ? '停止 VPN' : '启动 VPN';
      toggleBtn.className = enabled
        ? 'px-3.5 py-1.5 bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/20 rounded-xl text-xs font-semibold transition whitespace-nowrap'
        : 'px-3.5 py-1.5 bg-emerald-500 hover:bg-emerald-400 text-black rounded-xl text-xs font-bold transition whitespace-nowrap';
    }

    const ks = s.kill_switch || {};
    vpnKillswitchState = !!ks.setting;
    const ksBtn = document.getElementById('btn-vpn-ks');
    if (ksBtn) ksBtn.innerText = '断网保护: ' + (ks.setting ? '开启' : '关闭');

    if (s.profile) {
      window.currentVpnProfileId = s.profile.id;
      const metaLabel = window.currentUiMeta && window.currentUiMeta.profile_label;
      const profLabel = (s.profile.id === 'mihomo' && metaLabel)
        ? metaLabel
        : ((s.profile.name || s.profile.id) + ' (' + (s.profile.type || 'mihomo') + ')');
      const curProfEl = document.getElementById('vpn-cur-profile');
      if (curProfEl) curProfEl.innerText = profLabel;
    }
    if (s.engine) {
      const engEl = document.getElementById('vpn-engine-name');
      if (engEl) engEl.innerText = typeof s.engine === 'object' ? s.engine.name : s.engine;
    }
    if (s.tunnel) {
      const tunEl = document.getElementById('vpn-tunnel-status');
      if (tunEl) tunEl.innerText = (s.tunnel.iface || 'tun') + (s.tunnel.up ? ' (UP)' : ' (DOWN)');
    }
    if (s.exit_ip) {
      const exitEl = document.getElementById('vpn-exit-ip');
      if (exitEl) exitEl.innerText = s.exit_ip;
    }

    const profRes = await apiCall('vpn.profiles');
    if (profRes && profRes.profiles) {
      const select = document.getElementById('vpn-select-profile');
      if (select) {
        const metaLabel = window.currentUiMeta && window.currentUiMeta.profile_label;
        select.innerHTML = profRes.profiles.map(p => {
          const disp = (p.id === 'mihomo' && metaLabel) ? metaLabel : `${p.name || p.id} (${p.type})`;
          return `<option value="${escapeHtml(p.id)}" ${p.id === window.currentVpnProfileId ? 'selected' : ''}>${escapeHtml(disp)}</option>`;
        }).join('');
      }
    }

    loadVpnNodes(window.currentVpnProfileId);
  }
}

async function loadVpnNodes(profileId) {
  const pid = profileId || window.currentVpnProfileId || 'mihomo';
  const reqSeq = ++_vpnNodesReqSeq;
  const tbody = document.getElementById('vpn-nodes-tbody');
  if (tbody) {
    tbody.innerHTML = '<tr><td colspan="4" class="py-6 text-center text-slate-500 font-sans">正在加载代理节点与策略组...</td></tr>';
  }

  const res = await apiCall('vpn.nodes', { id: pid });
  if (reqSeq !== _vpnNodesReqSeq) return;
  if (res && res.ok && Array.isArray(res.groups) && res.groups.length) {
    window.currentVpnNodesData = res;
    if (res.policies) window.currentLanPolicies = res.policies;
    const meta = applyUiMeta(res.ui_meta || (res.policies && res.policies.ui_meta) || null);
    syncGroupSelectOptions(res.groups, meta);
    updateDualGroupSummary(res);
    renderNodesForCurrentGroup();
  } else if (tbody) {
    tbody.innerHTML = `<tr><td colspan="4" class="py-6 text-center text-slate-400 font-sans">${escapeHtml((res && (res.error || res.detail)) || '暂无可用节点，请先在「订阅管理」中添加订阅链接')}</td></tr>`;
  }
}

function updateDualGroupSummary(res) {
  const grid = document.getElementById('vpn-groups-summary-grid');
  if (!grid || !res || !Array.isArray(res.groups)) return;
  const groups = res.groups;
  const policies = res.policies || window.currentLanPolicies || {};
  const meta = applyUiMeta(res.ui_meta || policies.ui_meta || null);
  const defGrp = meta.default_group || policies.default_group || (groups.length ? groups[groups.length - 1].name : 'PROXY');
  const clients = Array.isArray(policies.clients) ? policies.clients : [];
  const namesSet = new Set(groups.map(g => g.name));

  const totalCards = groups.length + 1;
  if (totalCards >= 4) {
    grid.className = 'grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3 text-xs';
  } else if (totalCards === 3) {
    grid.className = 'grid grid-cols-1 sm:grid-cols-3 gap-3 text-xs';
  } else {
    grid.className = 'grid grid-cols-1 sm:grid-cols-2 gap-3 text-xs';
  }

  const groupCards = groups.map((g, idx) => {
    const isDefault = g.name === defGrp;
    const theme = GROUP_CARD_THEMES[idx % GROUP_CARD_THEMES.length];
    const icon = getGroupIcon(g.name, meta);
    const nodeCnt = countRealGroupNodes(g, namesSet);
    const customSub = meta.group_subtitles && meta.group_subtitles[g.name];
    const descLine = customSub
      || (isDefault ? '未单独绑定的局域网终端默认走此策略组' : '可在设备管理中将指定终端 IP 分流至此策略组');

    return `
      <button type="button" data-action="quickSwitchVpnGroup" ${dataArgs(g.name)} class="w-full text-left block p-3.5 rounded-2xl border cursor-pointer transition ${theme.card}">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <span class="font-bold min-w-0 break-words">${escapeHtml(icon)} ${escapeHtml(g.name)} ${isDefault ? '<span class="text-[10px] opacity-80">(默认出口)</span>' : ''}</span>
          <span class="text-[10px] px-2 py-0.5 rounded font-mono shrink-0 ${theme.badge}">${nodeCnt} 节点</span>
        </div>
        <div class="mt-1.5 font-mono text-white font-semibold truncate">当前: ${escapeHtml(g.selected || '--')}</div>
        <div class="mt-1 text-[11px] font-mono ${theme.exit} truncate" id="vpn-grp-exit-${idx}" data-exit-group="${escapeAttr(g.name)}">出口校验: 点击右上角「出口探测」</div>
        <div class="mt-0.5 text-[11px] text-slate-400 truncate" title="${escapeAttr(descLine)}">${escapeHtml(descLine)}</div>
      </button>
    `;
  });

  // 动态统计各策略组绑定的终端数
  let boundSummary = `共 ${clients.length} 条设备绑定`;
  if (clients.length > 0) {
    const countsByGrp = new Map();
    clients.forEach(c => {
      const grp = c.group || defGrp;
      countsByGrp.set(grp, (countsByGrp.get(grp) || 0) + 1);
    });
    const parts = Array.from(countsByGrp.entries())
      .slice(0, 2)
      .map(([grp, cnt]) => `${cnt} 台${grp}`);
    if (parts.length) {
      boundSummary = `${parts.join(' / ')} (共 ${clients.length} 条)`;
    }
  }

  const policyCard = `
    <div class="p-3.5 rounded-2xl bg-slate-900/70 border border-slate-800 flex flex-col justify-between">
      <div>
        <div class="font-bold text-white flex items-center justify-between gap-2">
          <span>📌 终端 IP 分流规则</span>
          <span class="text-[11px] text-emerald-400 font-mono truncate" id="vpn-bound-summary">${escapeHtml(boundSummary)}</span>
        </div>
        <p class="text-[11px] text-slate-400 mt-1">支持按 MAC 分配固定 IP 并指定走任意策略组或纯直连 (DIRECT)</p>
      </div>
      <button type="button" data-action="jumpToLanPolicyCard" class="mt-2 w-full py-1.5 bg-slate-800 hover:bg-slate-700 text-cyan-300 rounded-xl text-xs font-medium border border-slate-700 transition">
        管理设备固定 IP 与策略组分流 &rarr;
      </button>
    </div>
  `;

  grid.innerHTML = groupCards.join('') + policyCard;
}

function quickSwitchVpnGroup(groupName) {
  const groupSelect = document.getElementById('vpn-select-group');
  if (groupSelect) {
    groupSelect.value = groupName;
    renderNodesForCurrentGroup();
  }
}

async function jumpToLanPolicyCard() {
  await switchTab('wifi');
  setTimeout(() => {
    const card = document.getElementById('lan-policy-card');
    if (card) card.scrollIntoView({ behavior: 'smooth', block: 'start' });
  }, 150);
}

function renderProtoBadge(node) {
  const proto = String((node && node.type) || '').toLowerCase();
  const cap = String((node && node.udp_cap) || ((node && node.xudp) ? 'xudp' : ((node && node.udp) ? 'udp' : ''))).toLowerCase();
  if (cap === 'xudp') {
    return `<span class="inline-flex items-center px-2 py-0.5 rounded-md bg-slate-800/80 border border-slate-700/70 text-[11px] font-mono text-slate-200" title="支持 XUDP/UDP 转发">${escapeHtml(proto)}<span class="text-slate-500 mx-1">/</span><span class="text-cyan-300">xudp</span></span>`;
  }
  if (cap === 'udp') {
    return `<span class="inline-flex items-center px-2 py-0.5 rounded-md bg-slate-800/80 border border-slate-700/70 text-[11px] font-mono text-slate-200" title="支持 UDP 转发">${escapeHtml(proto)}<span class="text-slate-500 mx-1">/</span><span class="text-emerald-300">udp</span></span>`;
  }
  const titleTxt = (proto === 'http' || proto === 'socks5') ? '仅 TCP 转发' : '代理协议';
  return `<span class="font-mono text-xs text-slate-400" title="${titleTxt}">${escapeHtml(proto || '--')}</span>`;
}

let _renderedVpnGroupName = '';
const _vpnIdEncoder = typeof TextEncoder === 'function' ? new TextEncoder() : null;

function renderNodesForCurrentGroup() {
  const nodesData = window.currentVpnNodesData;
  if (!nodesData || !Array.isArray(nodesData.groups) || !nodesData.groups.length) return;
  const groupSel = document.getElementById('vpn-select-group');
  const groupName = groupSel ? groupSel.value : '';
  const g = nodesData.groups.find(x => x.name === groupName) || nodesData.groups[0];
  const tbody = document.getElementById('vpn-nodes-tbody');
  if (!tbody || !g) return;
  _renderedVpnGroupName = g.name;
  const selectedNode = g.selected;

  tbody.innerHTML = (g.nodes || []).map(n => {
    const isSel = n.name === selectedNode;
    const rowBg = isSel ? 'bg-cyan-500/10' : '';
    const delayTxt = n.delay ? `${n.delay} ms` : (n.tested ? '超时' : '未测');
    const delayColor = n.delay ? (n.delay < 150 ? 'text-emerald-400' : 'text-amber-400') : (n.tested ? 'text-rose-400' : 'text-slate-500');

    return `
      <tr class="${rowBg} hover:bg-slate-800/40 transition">
        <td class="py-3 pl-2 font-medium break-words ${isSel ? 'text-cyan-300 font-bold' : 'text-white'}">
          ${isSel ? '<span class="inline-block w-2 h-2 rounded-full bg-cyan-400 mr-1.5 animate-pulse"></span>' : ''}
          ${escapeHtml(n.name)}
        </td>
        <td class="py-3">${renderProtoBadge(n)}</td>
        <td class="py-3 font-mono ${delayColor}" id="delay-${safeId(n.name)}">${delayTxt}</td>
        <td class="py-3 pr-2 text-right space-x-1.5 font-sans">
          <button type="button" data-action="testSingleNodeDelay" ${dataArgs(g.name, n.name)} class="px-2.5 py-1 bg-slate-800 hover:bg-slate-700 text-slate-300 hover:text-white rounded-lg text-xs transition">测速</button>
          <button type="button" data-action="selectVpnNode" ${dataArgs(g.name, n.name)} class="px-2.5 py-1 ${isSel ? 'bg-emerald-500/20 text-emerald-400 border border-emerald-500/30' : 'bg-cyan-600 hover:bg-cyan-500 text-black font-semibold'} rounded-lg text-xs transition" ${isSel ? 'disabled' : ''}>
            ${isSel ? '当前选中' : '选择'}
          </button>
        </td>
      </tr>
    `;
  }).join('');
}

const _vpnNodeDelaySeq = new Map();

function safeId(str) {
  const s = String(str ?? '');
  if (_vpnIdEncoder) {
    const bytes = _vpnIdEncoder.encode(s);
    let hex = 'n_';
    for (let i = 0; i < bytes.length; i++) {
      hex += bytes[i].toString(16).padStart(2, '0');
    }
    return hex;
  }
  return 'u_' + Array.from({ length: s.length }, (_, i) => s.charCodeAt(i).toString(16).padStart(4, '0')).join('');
}

async function testSingleNodeDelay(groupName, nodeName) {
  const profileId = window.currentVpnProfileId;
  const reqKey = `${profileId || ''}\0${groupName}\0${nodeName}`;
  const seq = (_vpnNodeDelaySeq.get(reqKey) || 0) + 1;
  _vpnNodeDelaySeq.set(reqKey, seq);

  const cellId = `delay-${safeId(nodeName)}`;
  const activeBefore = document.getElementById('vpn-select-group')?.value || _renderedVpnGroupName;
  if (!activeBefore || activeBefore === groupName) {
    const cellBefore = document.getElementById(cellId);
    if (cellBefore) cellBefore.innerText = '测速中...';
  }

  const res = await apiCall('vpn.node_delay', { id: profileId, group: groupName, node: nodeName });
  if ((window.currentVpnProfileId || '') !== (profileId || '') || seq !== _vpnNodeDelaySeq.get(reqKey)) return;

  const delayVal = (res && Number(res.delay) > 0) ? Number(res.delay) : 0;
  const groupObj = window.currentVpnNodesData?.groups?.find(x => x.name === groupName);
  const nodeObj = groupObj?.nodes?.find(x => x.name === nodeName);
  if (nodeObj) {
    nodeObj.tested = true;
    nodeObj.delay = delayVal;
  }

  const activeAfter = document.getElementById('vpn-select-group')?.value || _renderedVpnGroupName;
  if (activeAfter && activeAfter !== groupName) return;

  const cellAfter = document.getElementById(cellId);
  if (cellAfter) {
    if (delayVal > 0) {
      cellAfter.innerText = `${delayVal} ms`;
      cellAfter.className = 'py-3 font-mono ' + (delayVal < 150 ? 'text-emerald-400' : 'text-amber-400');
    } else {
      cellAfter.innerText = '超时/失败';
      cellAfter.className = 'py-3 font-mono text-rose-400';
    }
  }
}

async function testAllNodesDelay() {
  const nodesData = window.currentVpnNodesData;
  if (!nodesData || !Array.isArray(nodesData.groups)) return;
  const groupName = document.getElementById('vpn-select-group')?.value || '';
  const g = nodesData.groups.find(x => x.name === groupName);
  if (!g || !g.nodes || !g.nodes.length) return;

  const btn = document.getElementById('btn-test-all-nodes');
  if (btn) {
    btn.disabled = true;
    btn.innerText = '正在并发测速...';
  }

  const nodes = g.nodes;
  let idx = 0;
  async function worker() {
    while (idx < nodes.length) {
      const n = nodes[idx++];
      await testSingleNodeDelay(groupName, n.name);
    }
  }

  try {
    await Promise.all([worker(), worker(), worker()]);
    showToast(`【${groupName}】全部节点测速完毕`);
  } finally {
    if (btn) {
      btn.disabled = false;
      btn.innerText = '一键测速当前组';
    }
  }
}

async function selectVpnNode(groupName, nodeName) {
  showToast(`正在将【${groupName}】切换至: ${nodeName}...`);
  const res = await apiCall('vpn.node_select', { id: window.currentVpnProfileId, group: groupName, node: nodeName }, { timeout: 90000 });
  if (res?.ok && res.applied && !res.warning && res.actual === nodeName) {
    showToast(`【${groupName}】已切换至: ${nodeName}`);
    if (!res.ui_meta && window.currentUiMeta) res.ui_meta = window.currentUiMeta;
    window.currentVpnNodesData = res;
    updateDualGroupSummary(res);
    renderNodesForCurrentGroup();
  } else {
    showToast('切换失败: ' + (res?.error || res?.warning || '控制器未确认'), false);
    await loadVpnNodes(window.currentVpnProfileId);
  }
}

async function changeVpnProfile(profId) {
  showToast(`正在切换到配置: ${profId}...`);
  const res = await apiCall('vpn.use', { id: profId });
  if (res && res.ok) {
    showToast('配置切换成功');
    loadFullVpnData();
  } else {
    showToast('切换失败: ' + ((res && res.error) || '错误'), false);
  }
}

async function fetchExitIp() {
  const el = document.getElementById('vpn-exit-ip');
  const btn = document.getElementById('btn-probe-ip');
  if (el) el.innerText = '正在并发探测出口 IP...';
  document.querySelectorAll('[data-exit-group]').forEach(node => {
    const gName = node.getAttribute('data-exit-group') || '策略组';
    node.innerText = `正在探测【${gName}】真实出口 IP 与 ISP...`;
  });
  if (btn) btn.disabled = true;

  try {
    const res = await apiCall('vpn.group_exit_ips');
    if (res && res.ok) {
      const list = (Array.isArray(res.groups) && res.groups.length)
        ? res.groups
        : [res.home, res.direct, res.backup].filter(Boolean);

      list.forEach((item, idx) => {
        if (!item) return;
        let targetEl = null;
        if (item.group) {
          targetEl = Array.from(document.querySelectorAll('[data-exit-group]'))
            .find(n => n.getAttribute('data-exit-group') === item.group) || null;
        }
        if (!targetEl) targetEl = document.getElementById(`vpn-grp-exit-${idx}`);
        if (!targetEl) return;

        if (item.ip) {
          const loc = [item.country, item.region].filter(Boolean).join('·');
          const ispTag = item.is_residential ? '🏡住宅/非机房ISP' : (item.hosting === true ? '🏢机房/数据中心' : '🌐ISP');
          targetEl.innerText = `出口: ${item.ip} (${loc || '海外'} · ${item.isp || item.org || 'ISP'} · ${ispTag})`;
        } else {
          targetEl.innerText = `出口: 探测超时 (请切换${item.group ? '【' + item.group + '】' : '该组'}节点后再试)`;
        }
      });

      if (el) {
        const anyIp = list.some(x => x && x.ip);
        const summaryParts = list.filter(Boolean).map((x, idx) => `${x.group || ('组' + (idx + 1))}:${x.ip || '超时'}`);
        el.innerText = (anyIp && summaryParts.length) ? summaryParts.join(' | ') : '探测超时';
        el.title = list.filter(Boolean).map((x, idx) => {
          const gLabel = x.group || ('策略组 ' + (idx + 1));
          return `${gLabel}: ${x.ip || '超时'}${x.isp ? ' (' + x.isp + ')' : ''}`;
        }).join('\n');
      }
      showToast('策略组出口 IP 探测完成');
      return;
    }
  } catch (_e) {
  } finally {
    if (btn) btn.disabled = false;
  }

  if (el) el.innerText = '未获取到出口 IP';
}

async function toggleVpnService(op) {
  return withBusy('btn-vpn-main-toggle', async () => {
    let realOp = op;
    if (op === 'toggle') {
      realOp = vpnEnabledState ? 'off' : 'on';
    }
    showToast(`正在下发 VPN 指令: ${realOp}...`);
    const res = await apiCall('vpn.service', { op: realOp });
    if (res && res.ok) {
      showToast('操作成功');
      setTimeout(loadFullVpnData, 1500);
    } else {
      showToast('操作失败: ' + ((res && res.error) || ''), false);
    }
  }, '执行中...', 'vpn.service');
}

async function toggleVpnKillswitch() {
  const nextVal = vpnKillswitchState ? 'off' : 'on';
  const res = await apiCall('vpn.killswitch', { value: nextVal });
  if (res && res.ok) {
    showToast(`断网保护已${nextVal === 'on' ? '开启' : '关闭'}`);
  } else {
    showToast('切换断网保护失败: ' + ((res && res.error) || ''), false);
  }
  loadFullVpnData();
}

// =========================================================================
// 订阅管理 (完整增删改查 + 逐项自动巡检摘要)
// =========================================================================
async function loadVpnSubs() {
  const box = document.getElementById('vpn-subs-list');
  const autoBox = document.getElementById('vpn-sub-auto-info');
  if (box) box.innerHTML = '<div class="text-slate-500 text-center py-6">正在加载订阅源...</div>';
  const [res, autoRes] = await Promise.all([
    apiCall('vpn.subs'),
    apiCall('vpn.sub_auto_status').catch(() => null)
  ]);
  if (autoBox && autoRes && autoRes.ok && autoRes.state) {
    const st = autoRes.state;
    const lastChk = st.last_check_at ? escapeHtml(st.last_check_at) : '尚未检测';
    const lastChg = st.last_change_at ? escapeHtml(st.last_change_at) : '暂无变更记录';
    const nextChk = st.enabled === false ? '自动刷新已关闭' : (st.next_check_at ? escapeHtml(st.next_check_at) : '暂无计划');
    autoBox.innerHTML = `⏰ 按订阅间隔检测：上次检测 <span class="text-slate-200 font-mono">${lastChk}</span> · 上次实质变更 <span class="text-emerald-300 font-mono">${lastChg}</span> · 下次巡检 <span class="text-cyan-300 font-mono">${nextChk}</span>`;
  }
  if (!box) return;
  if (res && Array.isArray(res.subscriptions) && res.subscriptions.length) {
    box.innerHTML = res.subscriptions.map(s => `
      <div class="p-3 bg-slate-900/60 border border-slate-800 rounded-xl flex flex-col sm:flex-row sm:items-center justify-between gap-2.5 sm:gap-3">
        <div class="min-w-0 flex-1">
          <div class="flex flex-wrap items-center gap-2">
            <span class="font-bold text-white text-xs min-w-0 max-w-full break-anywhere">${escapeHtml(s.name || s.id)}</span>
            <span class="px-2 py-0.5 rounded bg-indigo-500/20 text-indigo-300 border border-indigo-500/30 text-[10px] font-mono min-w-0 max-w-full break-anywhere">策略组: ${escapeHtml(s.group || s.name || s.id)}</span>
          </div>
          <div class="text-[11px] text-slate-400 font-mono mt-0.5 break-all sm:truncate max-w-full sm:max-w-md">${escapeHtml(s.host || '')} · 包含 ${Number(s.count) || 0} 个节点 · ${Number(s.interval) > 0 ? Number(s.interval) + ' 小时' : '手动'}</div>
        </div>
        <div class="flex flex-wrap items-center justify-end gap-2 shrink-0">
          <button type="button" data-action="editSubscription" ${dataArgs(s.id, s.name, s.group, s.interval)} class="px-2.5 py-1 bg-slate-800 text-cyan-300 rounded-lg text-xs">编辑</button>
          <button type="button" data-action="refreshSingleSub" ${dataArgs(s.id)} class="px-2.5 py-1 bg-cyan-600 hover:bg-cyan-500 text-black font-bold text-xs rounded-lg transition">更新</button>
          <button type="button" data-action="deleteSingleSub" ${dataArgs(s.id)} class="px-2.5 py-1 bg-slate-800 hover:bg-rose-950 text-rose-400 rounded-lg text-xs transition">删除</button>
        </div>
      </div>
    `).join('');
  } else {
    box.innerHTML = '<div class="text-slate-500 text-center py-6">暂无订阅，请在「添加 / 更新订阅」中填写 Clash / Mihomo 订阅链接</div>';
  }
}

async function refreshAllSubs() {
  return withBusy(null, async () => {
    showToast('正在检测并更新全部订阅源...');
    const res = await apiCall('vpn.sub_refresh', { id: 'all' }, { timeout: 120000 });
    if (!res || !res.ok) {
      showToast('订阅更新失败: ' + ((res && (res.error || res.detail)) || '请检查网络'), false);
      return;
    }
    if (res.changed === false) {
      showToast('全部订阅内容无变化，保持当前配置不动');
    } else {
      const chg = (res.changed_ids && res.changed_ids.length) ? res.changed_ids.join(', ') : '全部';
      showToast(res.merged?.msg || `已更新订阅配置 (${chg})`);
      loadVpnNodes(window.currentVpnProfileId);
    }
    loadVpnSubs();
  }, '⏳ 更新中...', 'vpn.sub_refresh_all');
}

async function refreshSingleSub(id) {
  return withBusy(null, async () => {
    showToast(`正在检测订阅 ${id}...`);
    const res = await apiCall('vpn.sub_refresh', { id }, { timeout: 120000 });
    if (!res || !res.ok) {
      showToast(`订阅 ${id} 更新失败: ` + ((res && (res.error || res.detail)) || '请检查网络'), false);
      return;
    }
    if (res.changed === false) {
      showToast(`订阅 ${id} 内容无变化，未改动配置`);
    } else {
      showToast(res.merged?.msg || `订阅 ${id} 配置已更新`);
      loadVpnNodes(window.currentVpnProfileId);
    }
    loadVpnSubs();
  }, '⏳ 更新中...', `vpn.sub_refresh:${id}`);
}

async function deleteSingleSub(id) {
  if (!confirm(`确定删除订阅 ${id} 吗？`)) return;
  return withBusy(null, async () => {
    const res = await apiCall('vpn.sub_remove', { id }, { timeout: 120000 });
    if (!res || !res.ok) {
      showToast((res && res.error) || '删除订阅失败', false);
      return;
    }
    if (editingSubscriptionId === id) cancelSubscriptionEdit();
    showToast('订阅已删除');
    loadVpnSubs();
    loadVpnNodes(window.currentVpnProfileId);
  }, '', `vpn.sub_remove:${id}`);
}

let editingSubscriptionId = '';

function editSubscription(id, name, group, interval) {
  editingSubscriptionId = id;
  document.getElementById('sub-add-name').value = name;
  document.getElementById('sub-add-group').value = group;
  document.getElementById('sub-add-int').value = interval;
  const url = document.getElementById('sub-add-url');
  url.value = '';
  url.placeholder = '留空沿用原地址';
  document.getElementById('sub-edit-cancel')?.classList.remove('hidden');
  document.getElementById('sub-add-name').focus();
}

function cancelSubscriptionEdit() {
  editingSubscriptionId = '';
  document.getElementById('sub-add-name').value = '';
  document.getElementById('sub-add-group').value = '';
  document.getElementById('sub-add-int').value = '24';
  const url = document.getElementById('sub-add-url');
  url.value = '';
  url.placeholder = 'https://...';
  document.getElementById('sub-edit-cancel')?.classList.add('hidden');
}

async function addSubscription() {
  const name = (document.getElementById('sub-add-name')?.value || '').trim();
  const group = (document.getElementById('sub-add-group')?.value || '').trim();
  const url = (document.getElementById('sub-add-url')?.value || '').trim();
  const interval = Number(document.getElementById('sub-add-int')?.value || '24');
  if (!Number.isInteger(interval) || interval < 0 || interval > 720) return showToast('请输入 0–720 的整数小时', false);
  if (!name || (!editingSubscriptionId && !url)) return showToast('请输入订阅名称和 URL', false);
  const req = { name, group: group || name, url, interval };
  if (editingSubscriptionId) Object.assign(req, { id: editingSubscriptionId, edit: true });
  return withBusy(null, async () => {
    showToast('正在校验并拉取订阅节点...');
    const res = await apiCall('vpn.sub_add', req, { timeout: 120000 });
    if (res?.ok) {
      showToast(res.refresh?.warning || res.refresh?.merged?.msg || '订阅已保存', !res.refresh?.warning);
      cancelSubscriptionEdit();
      loadVpnSubs();
      loadFullVpnData();
    } else {
      showToast('订阅保存失败: ' + (res?.error || '未收到响应'), false);
    }
  }, '⏳ 拉取中...', 'vpn.sub_add');
}

// =========================================================================
// Profiles 配置与链接导入
// =========================================================================
async function loadVpnProfiles() {
  const box = document.getElementById('vpn-profiles-list');
  if (!box) return;
  box.innerHTML = '<div class="text-slate-500 text-center py-6">正在读取配置文件...</div>';
  const res = await apiCall('vpn.profiles');
  if (res && Array.isArray(res.profiles) && res.profiles.length) {
    box.innerHTML = res.profiles.map(p => `
      <div class="p-3 bg-slate-900/60 border border-slate-800 rounded-xl flex flex-col sm:flex-row sm:items-center justify-between gap-2">
        <div class="min-w-0 flex-1">
          <div class="font-bold text-white text-xs break-words">${escapeHtml(p.name || p.id)} ${p.active ? '<span class="px-1.5 py-0.5 rounded bg-emerald-500/20 text-emerald-400 text-[10px] ml-1">当前在用</span>' : ''}</div>
          <div class="text-[11px] text-slate-400 font-mono mt-0.5 break-all">类型: ${escapeHtml(p.type)} · 核心: ${escapeHtml(p.engine)}</div>
        </div>
        <div class="flex flex-wrap items-center justify-end gap-2 shrink-0">
          ${!p.active ? `<button type="button" data-action="changeVpnProfile" ${dataArgs(p.id)} class="px-2.5 py-1 bg-indigo-600 hover:bg-indigo-500 text-white rounded-lg text-xs">启用</button>` : ''}
          <button type="button" data-action="removeVpnProfile" ${dataArgs(p.id)} class="px-2 py-1 text-rose-400 hover:underline text-xs">删除</button>
        </div>
      </div>
    `).join('');
  } else {
    box.innerHTML = '<div class="text-slate-500 text-center py-6">暂无配置文件</div>';
  }
}

async function addProfileDirect() {
  const d = (document.getElementById('profile-add-data')?.value || '').trim();
  const name = (document.getElementById('profile-add-name')?.value || '').trim();
  if (!d) return showToast('请粘贴配置或节点分享链接', false);
  showToast('正在解析并导入配置...');
  const isLink = /^(vless|vmess|trojan|ss|hysteria2|hy2|tuic|wireguard|wg):\/\//.test(d);
  const req = { source: isLink ? 'link' : 'text', data: d };
  if (name) req.name = name;
  const res = await apiCall('vpn.add', req);
  if (res && res.ok) {
    showToast('导入成功');
    const dataEl = document.getElementById('profile-add-data');
    if (dataEl) dataEl.value = '';
    loadVpnProfiles();
  } else {
    showToast('导入失败: ' + ((res && res.error) || ''), false);
  }
}

async function removeVpnProfile(id) {
  if (!confirm(`确定删除配置 ${id} 吗？`)) return;
  const res = await apiCall('vpn.remove', { id });
  if (!res?.ok) return showToast(res?.detail || res?.error || '删除配置失败', false);
  showToast('配置已删除');
  loadVpnProfiles();
}

// =========================================================================
// 核心引擎与 Mihomo / GeoIP 在线升级中心
// =========================================================================
async function loadVpnEngines() {
  const tbody = document.getElementById('vpn-engines-tbody');
  if (tbody) tbody.innerHTML = '<tr><td colspan="5" class="py-6 text-center text-slate-500 font-sans">正在读取核心引擎状态...</td></tr>';
  checkMihomoUpdate(false);
  const res = await apiCall('vpn.engines');
  if (res && Array.isArray(res.engines) && tbody) {
    tbody.innerHTML = res.engines.map(e => {
      let actionHtml = '';
      if (!e.installed) {
        actionHtml = `<button type="button" data-action="installVpnEngine" ${dataArgs(e.name)} class="px-2.5 py-1 bg-cyan-600 hover:bg-cyan-500 text-black font-bold rounded-lg text-xs">一键安装</button>`;
      } else if (e.name === 'mihomo') {
        if (e.has_update && e.latest_version) {
          actionHtml = `<button type="button" data-action="startMihomoUpdate" ${dataArgs('all')} class="px-2.5 py-1 bg-amber-400 hover:bg-amber-300 text-black font-bold rounded-lg text-xs">⬆️ 升至 v${escapeHtml(e.latest_version)}</button>`;
        } else {
          actionHtml = `<button type="button" data-action="checkMihomoUpdate" ${dataArgs(true)} class="px-2.5 py-1 bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 rounded-lg text-xs">检测/更新</button>`;
        }
      } else {
        actionHtml = '<span class="text-xs text-slate-500">已安装</span>';
      }
      return `
      <tr class="hover:bg-slate-800/40 transition">
        <td class="py-3 font-bold text-white font-sans">${escapeHtml(e.name)}</td>
        <td class="py-3">${e.installed ? '<span class="text-emerald-400">已就绪</span>' : '<span class="text-slate-500">未安装</span>'}</td>
        <td class="py-3 text-slate-300">${escapeHtml(e.version || '--')}</td>
        <td class="py-3 text-slate-400">${e.size ? formatBytes(e.size) : '--'}</td>
        <td class="py-3 text-right font-sans">${actionHtml}</td>
      </tr>
    `;
    }).join('');
  }
  return res;
}

function renderMihomoUpdaterCard(res) {
  if (!res) return;
  const loc = res.local || {};
  const up = res.upstream || {};
  const curVerEl = document.getElementById('mihomo-cur-ver');
  const curMetaEl = document.getElementById('mihomo-cur-meta');
  if (curVerEl) curVerEl.innerText = loc.version ? `v${loc.version}` : (loc.installed ? '已安装' : '未安装');
  if (curMetaEl) {
    const parts = [];
    if (loc.go_version) parts.push(loc.go_version);
    if (loc.rss_mb) parts.push(`常驻 ${loc.rss_mb} MB`);
    if (loc.bin_size) parts.push(`体积 ${formatBytes(loc.bin_size)}`);
    curMetaEl.innerText = parts.join(' · ') || 'ARM64 Linux';
  }

  const geo = loc.geo || {};
  const cInfo = geo['Country.mmdb'] || {};
  const sInfo = geo['GeoSite.dat'] || {};
  const geoSumEl = document.getElementById('mihomo-geo-summary');
  const geoMetaEl = document.getElementById('mihomo-geo-meta');
  if (geoSumEl) {
    if (cInfo.exists && sInfo.exists) {
      geoSumEl.innerText = cInfo.mtime_str ? cInfo.mtime_str.split(' ')[0] : '已就绪';
      geoSumEl.className = res.has_geo_update
        ? 'text-sm font-bold text-amber-300 font-mono truncate'
        : 'text-sm font-bold text-emerald-300 font-mono truncate';
    } else {
      geoSumEl.innerText = '部分缺失';
    }
  }
  if (geoMetaEl) {
    const cSz = cInfo.size ? formatBytes(cInfo.size) : '--';
    const sSz = sInfo.size ? formatBytes(sInfo.size) : '--';
    geoMetaEl.innerText = `MMDB ${cSz} · GeoSite ${sSz}`;
  }

  const badge = document.getElementById('mihomo-upd-badge');
  const latVerEl = document.getElementById('mihomo-latest-ver');
  const latMetaEl = document.getElementById('mihomo-latest-meta');
  const notesBox = document.getElementById('mihomo-release-notes');

  if (res.local_only) {
    if (badge) {
      badge.innerText = '本机版本';
      badge.className = 'px-2 py-0.5 rounded text-[11px] text-slate-300 bg-slate-800';
    }
    if (latVerEl) latVerEl.innerText = '尚未检查';
    if (latMetaEl) latMetaEl.innerText = '点击检测官方更新后联网查询';
    notesBox?.classList.add('hidden');
    if (res.update_state?.running) {
      renderMihomoUpdateState(res.update_state);
      startMihomoUpdatePolling();
    }
    return;
  }

  if (!res.ok) {
    if (badge) {
      badge.innerText = '离线/获取失败';
      badge.className = 'px-2 py-0.5 rounded text-[11px] font-mono bg-rose-500/15 text-rose-300 border border-rose-500/30';
    }
    if (latVerEl) latVerEl.innerText = '网络受限';
    if (latMetaEl) latMetaEl.innerText = res.error || '请检查网络连接';
    return;
  }

  if (latVerEl) latVerEl.innerText = up.latest_version ? `v${up.latest_version}` : '--';
  if (latMetaEl) {
    latMetaEl.innerText = `${up.published_at || ''} 发布 · 压缩包 ${up.asset_size ? formatBytes(up.asset_size) : ''}`;
  }

  if (badge) {
    if (res.has_kernel_update) {
      badge.innerText = `🔥 发现新内核 v${up.latest_version}`;
      badge.className = 'px-2 py-0.5 rounded text-[11px] font-mono font-bold bg-amber-500/20 text-amber-300 border border-amber-500/40';
    } else if (res.has_geo_update) {
      badge.innerText = '🌍 内核已最新 · Geo 库可更新';
      badge.className = 'px-2 py-0.5 rounded text-[11px] font-mono bg-indigo-500/20 text-indigo-300 border border-indigo-500/40';
    } else {
      badge.innerText = '✅ 内核与 Geo 库均为最新';
      badge.className = 'px-2 py-0.5 rounded text-[11px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30';
    }
  }

  if (notesBox) {
    if (res.has_kernel_update && Array.isArray(up.notes) && up.notes.length) {
      notesBox.classList.remove('hidden');
      notesBox.innerHTML = `<div class="text-cyan-300 font-semibold mb-1">📋 v${escapeHtml(up.latest_version)} 官方更新摘要：</div>` +
        up.notes.map(n => `<div>• ${escapeHtml(n)}</div>`).join('');
    } else {
      notesBox.classList.add('hidden');
    }
  }

  if (res.update_state && res.update_state.running) {
    renderMihomoUpdateState(res.update_state);
    startMihomoUpdatePolling();
  }
}

async function checkMihomoUpdate(manual = false) {
  const btn = document.getElementById('btn-mihomo-check');
  if (manual) {
    showToast('正在连接 GitHub 官方仓库检查 Mihomo 与 Geo 最新版本...');
    if (btn) { btn.disabled = true; btn.innerText = '⏳ 检测中...'; }
  }
  try {
    const res = await apiCall('vpn.mihomo_check', { force: !!manual });
    renderMihomoUpdaterCard(res);
    if (manual && res) {
      if (!res.ok) {
        showToast(res.error || '检查更新失败', false);
      } else if (res.has_kernel_update) {
        showToast(`发现新正式版 Mihomo v${res.upstream.latest_version}！可点击「一键更新」升级`);
      } else if (res.has_geo_update) {
        showToast('Mihomo 内核已是最新正式版，Geo 分流规则库有新版可刷');
      } else {
        showToast(`当前 Mihomo v${res.local.version} 与 Geo 规则库均已是最新！`);
      }
    }
  } finally {
    if (manual && btn) { btn.disabled = false; btn.innerText = '🔍 检测官方更新'; }
  }
}

function renderMihomoUpdateState(st) {
  if (!st) return;
  const wrap = document.getElementById('mihomo-upd-progress-wrap');
  const msgEl = document.getElementById('mihomo-upd-msg');
  const phaseEl = document.getElementById('mihomo-upd-phase');
  const logsEl = document.getElementById('mihomo-upd-logs');
  if (!wrap) return;
  if (st.running || (Array.isArray(st.logs) && st.logs.length)) {
    wrap.classList.remove('hidden');
  }
  if (msgEl) msgEl.innerText = st.msg || '';
  if (phaseEl) {
    if (st.running) {
      phaseEl.innerText = st.phase || 'RUNNING';
      phaseEl.className = 'text-[10px] font-mono px-2 py-0.5 rounded bg-cyan-500/20 text-cyan-300 animate-pulse';
    } else if (st.result_ok) {
      phaseEl.innerText = 'SUCCESS';
      phaseEl.className = 'text-[10px] font-mono px-2 py-0.5 rounded bg-emerald-500/20 text-emerald-300';
    } else {
      phaseEl.innerText = 'ERROR';
      phaseEl.className = 'text-[10px] font-mono px-2 py-0.5 rounded bg-rose-500/20 text-rose-300';
    }
  }
  if (logsEl && Array.isArray(st.logs)) {
    logsEl.innerText = st.logs.join('\n');
    logsEl.scrollTop = logsEl.scrollHeight;
  }
}

function _releaseMihomoUpdateButtons() {
  ['btn-mihomo-upgrade', 'btn-mihomo-geo'].forEach(id => {
    const el = document.getElementById(id);
    if (el) {
      delete el.dataset.keepBusy;
      el.disabled = false;
      el.classList.remove('opacity-60', 'cursor-not-allowed');
    }
  });
}

function startMihomoUpdatePolling() {
  ['btn-mihomo-upgrade', 'btn-mihomo-geo'].forEach(id => {
    const el = document.getElementById(id);
    if (el) {
      el.dataset.keepBusy = '1';
      el.disabled = true;
    }
  });
  startManagedPoll('mihomo_update', async () => {
    const st = await apiCall('vpn.mihomo_update_status');
    if (!st || !st.ok) return { error: true };
    renderMihomoUpdateState(st);
    if (!st.running) {
      _releaseMihomoUpdateButtons();
      if (st.result_ok) {
        showToast(st.msg || 'Mihomo 与 Geo 规则库更新成功！');
      } else {
        showToast('更新未完成: ' + (st.error || st.msg || ''), false);
      }
      loadVpnEngines();
      return { stop: true };
    }
    return { stop: false };
  }, 1500, {
    maxErrors: 12,
    errorToast: 'Mihomo 升级状态轮询超时，请手动刷新核心引擎列表',
    onMaxErrors: _releaseMihomoUpdateButtons
  });
}

async function startMihomoUpdate(mode = 'all') {
  const label = mode === 'geo' ? '刷新最新 Country.mmdb 与 GeoSite.dat 分流库' : '下载并原子升级最新正式版 Mihomo 内核与 Geo 规则库';
  if (!confirm(`确定要执行「${label}」吗？\n\n系统将自动校验官方 SHA256 摘要并执行 mihomo -t 配置预检，完成后平滑重启代理服务（网络闪断约 2~3 秒）。`)) return;

  const targetBtnId = mode === 'geo' ? 'btn-mihomo-geo' : 'btn-mihomo-upgrade';
  return withBusy(targetBtnId, async () => {
    const btnAll = document.getElementById('btn-mihomo-upgrade');
    const btnGeo = document.getElementById('btn-mihomo-geo');
    if (btnAll) btnAll.disabled = true;
    if (btnGeo) btnGeo.disabled = true;

    const res = await apiCall('vpn.mihomo_update', { mode }, { timeout: 120000 });
    if (res && res.ok) {
      showToast('已启动后台安全下载与校验任务，请查看下方实时日志...');
      if (res.state) renderMihomoUpdateState(res.state);
      startMihomoUpdatePolling();
    } else {
      _releaseMihomoUpdateButtons();
      showToast('启动更新失败: ' + ((res && res.error) || ''), false);
    }
  }, '', 'vpn.mihomo_update');
}

async function installVpnEngine(name) {
  return withBusy(null, async () => {
    const started = await apiCall('vpn.engine_install', { name }, { timeout: 120000 });
    if (!started?.ok || started.job !== 'vpn-engine' || !started.job_revision) {
      if (started?.error === 'busy') return showToast('已有安装或维护任务运行中，请稍后再试', false);
      return showToast('未能确认安装任务已受理。' + (started?.detail || started?.error || '请刷新引擎列表'), false);
    }
    showToast(`${name} 安装任务已受理`);
    let jobStart;
    for (let attempt = 0; attempt < 240; attempt++) {
      await new Promise(resolve => setTimeout(resolve, 5000));
      const status = await apiCall('job.status');
      const job = status?.job;
      if (!status?.ok || status.job_revision !== started.job_revision || job?.kind !== started.job ||
          !job.started || (jobStart != null && job.started !== jobStart)) break;
      jobStart = job.started;
      if (job.state === 'running') continue;
      if (job.state !== 'done' || job.rc == null) break;
      if (job.rc !== 0) return showToast(`${name} 安装失败，退出码 ${job.rc}`, false);
      const engines = await loadVpnEngines();
      if (engines?.ok && engines.engines?.some(e => e.name === name && e.installed)) {
        return showToast(`${name} 已安装并核实`);
      }
      break;
    }
    showToast('安装结果待确认，请刷新引擎列表核对', false);
  }, '安装中…', 'vpn.engine_install');
}

async function fetchVpnLogs() {
  const box = document.getElementById('vpn-log-content');
  if (!box) return;
  box.innerText = '正在读取日志...';
  const res = await apiCall('vpn.logs', { lines: 200 });
  if (res && res.log) {
    box.innerText = res.log;
    box.scrollTop = box.scrollHeight;
  } else {
    box.innerText = '暂无运行日志';
  }
}

window.registerActions({
  switchVpnSubTab,
  getActiveVpnSubtab,
  loadFullVpnData,
  loadVpnNodes,
  updateDualGroupSummary,
  quickSwitchVpnGroup,
  jumpToLanPolicyCard,
  renderNodesForCurrentGroup,
  testSingleNodeDelay,
  testAllNodesDelay,
  selectVpnNode,
  changeVpnProfile,
  fetchExitIp,
  toggleVpnService,
  toggleVpnKillswitch,
  loadVpnSubs,
  refreshAllSubs,
  refreshSingleSub,
  deleteSingleSub,
  addSubscription,
  editSubscription,
  cancelSubscriptionEdit,
  loadVpnProfiles,
  addProfileDirect,
  removeVpnProfile,
  loadVpnEngines,
  checkMihomoUpdate,
  startMihomoUpdate,
  installVpnEngine,
  fetchVpnLogs
});
