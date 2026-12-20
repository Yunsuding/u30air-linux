// U30 Air WebUI — LAN & Wi-Fi Module (SoftAP, Connected Stations, Static DHCP & ui_meta Policy Group Routing, MAC Blocklist)
// Lazy-loaded native ES module; zero inline event attributes; zero personal strings.

let currentBlocklist = [];
let currentLanSubnet = '192.168.78.';

const QUICK_BTN_PALETTE = [
  'bg-indigo-500/20 hover:bg-indigo-500/30 text-indigo-300 border-indigo-500/40',
  'bg-cyan-500/15 hover:bg-cyan-500/25 text-cyan-300 border-cyan-500/30',
  'bg-amber-500/15 hover:bg-amber-500/25 text-amber-300 border-amber-500/30',
  'bg-emerald-500/15 hover:bg-emerald-500/25 text-emerald-300 border-emerald-500/30'
];

function _resolveQuickGroups(defGrp) {
  const m = window.currentUiMeta || {};
  const out = [];
  const pushUnique = (g) => {
    if (g && !out.includes(g)) out.push(g);
  };
  if (Array.isArray(m.quick_groups) && m.quick_groups.length) {
    m.quick_groups.forEach(pushUnique);
  } else if (window.currentVpnNodesData && Array.isArray(window.currentVpnNodesData.groups) && window.currentVpnNodesData.groups.length) {
    window.currentVpnNodesData.groups.forEach(g => pushUnique(g.name));
    pushUnique('DIRECT');
  } else {
    pushUnique(defGrp || 'PROXY');
    pushUnique('DIRECT');
  }
  return out;
}

function _renderGroupBadge(groupName, defGrp, roundedFull = true) {
  const shape = roundedFull ? 'px-2 py-0.5 rounded-full text-[10px]' : 'px-2 py-0.5 rounded';
  if (groupName === 'DIRECT') {
    return `<span class="${shape} font-bold bg-emerald-500/20 text-emerald-300 border border-emerald-500/40">⚡ 纯直连</span>`;
  }
  const m = window.currentUiMeta || {};
  const icon = getGroupIcon(groupName, m);
  const qList = _resolveQuickGroups(defGrp).filter(x => x !== 'DIRECT');
  const gIdx = qList.indexOf(groupName);
  let colorCls = 'bg-cyan-500/15 text-cyan-300 border border-cyan-500/30';
  if (groupName !== defGrp) {
    colorCls = gIdx === 2
      ? 'bg-amber-500/20 text-amber-300 border border-amber-500/40'
      : 'bg-indigo-500/20 text-indigo-300 border border-indigo-500/40';
  }
  return `<span class="${shape} font-bold ${colorCls}">${escapeHtml(icon)} ${escapeHtml(groupName)}</span>`;
}

function renderClientGroupQuickButtons(mac, ip, name, currentGroup, defGrp, compact = false) {
  const m = window.currentUiMeta || {};
  const candidates = _resolveQuickGroups(defGrp);
  const padCls = compact
    ? 'px-2.5 py-1 rounded-lg border text-xs font-medium transition'
    : 'px-2.5 py-1.5 rounded-lg border text-xs font-semibold transition';

  const targets = candidates.filter(g => g !== currentGroup);
  if (!targets.length) return '';

  // 当可选分流组 <= 3 个时直接展示一键直达按钮；超过 3 个时采用轮换按钮避免窄屏拥挤
  if (targets.length <= 3) {
    return targets.map(grp => {
      const idx = Math.max(0, candidates.indexOf(grp));
      const cls = grp === 'DIRECT'
        ? QUICK_BTN_PALETTE[3]
        : QUICK_BTN_PALETTE[idx % 3];
      const icon = getGroupIcon(grp, m);
      const shortName = grp === 'DIRECT' ? '纯直连' : grp;
      const label = compact ? `${icon} 切${shortName}` : `${icon} 切${shortName}`;
      return `<button type="button" data-action="quickSetClientGroup" ${dataArgs(mac || '', ip || '', name || '', grp)} class="${padCls} ${cls}" title="一键将该终端绑定固定 IP 并切换分流组">${escapeHtml(label)}</button>`;
    }).join('');
  }

  const curIdx = candidates.indexOf(currentGroup);
  const nextGrp = candidates[(curIdx + 1) % candidates.length] || candidates[0];
  const icon = getGroupIcon(nextGrp, m);
  return `<button type="button" data-action="quickSetClientGroup" ${dataArgs(mac || '', ip || '', name || '', nextGrp)} class="${padCls} ${QUICK_BTN_PALETTE[0]}" title="一键将该终端绑定固定 IP 并切换分流组">${escapeHtml(icon)} 切至 ${escapeHtml(nextGrp)}</button>`;
}

function toggleBlocklistPanel() {
  const panel = document.getElementById('blocklist-panel');
  if (panel) panel.classList.toggle('hidden');
}

async function fetchWifiClients(manual = false) {
  if (manual) showToast('正在刷新在线终端与策略状态...');
  try {
    const res = await fetchJson('/api/wifi/clients' + (manual ? '?force=1' : ''));
    if (res && res.ok) {
      const clients = res.clients || [];
      currentBlocklist = res.blocklist || [];
      if (res.lan_subnet) currentLanSubnet = res.lan_subnet;

      const meta = res.ui_meta || (res.policies && res.policies.ui_meta) || null;
      if (meta) {
        const mergedMeta = applyUiMeta(meta);
        if (!window.currentVpnNodesData && Array.isArray(mergedMeta.quick_groups) && mergedMeta.quick_groups.length) {
          const synthGroups = mergedMeta.quick_groups
            .filter(g => g && g !== 'DIRECT')
            .map(name => ({ name, nodes: [] }));
          if (synthGroups.length) syncGroupSelectOptions(synthGroups, mergedMeta);
        }
      }

      if (res.policies) {
        window.currentLanPolicies = res.policies;
        renderLanPolicies(res.policies);
      }

      const badge = document.getElementById('wifi-clients-badge');
      if (badge) {
        badge.innerText = `${clients.length} 台设备在线`;
        badge.className = clients.length > 0
          ? 'px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-emerald-500/15 text-emerald-400 border border-emerald-500/30'
          : 'px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-slate-800 text-slate-400 border border-slate-700';
      }
      const blkCnt = document.getElementById('blocklist-count');
      if (blkCnt) blkCnt.innerText = currentBlocklist.length;

      const container = document.getElementById('wifi-clients-container');
      if (container) {
        if (clients.length === 0) {
          const curSsid = (document.getElementById('wifi-ssid') && document.getElementById('wifi-ssid').value) || '--';
          container.innerHTML = `
            <div class="text-center py-7 text-xs bg-slate-900/40 rounded-xl border border-slate-800/40 space-y-1">
              <div class="text-slate-400 font-medium">当前暂无无线设备连接至本热点</div>
              <div class="text-slate-500 font-mono text-[11px]">热点名称 (SSID): ${escapeHtml(curSsid)}</div>
            </div>`;
        } else {
          const policies = window.currentLanPolicies || {};
          const defGrp = (window.currentUiMeta && window.currentUiMeta.default_group) || policies.default_group || 'PROXY';
          container.innerHTML = clients.map(c => {
            const sig = (c.signal !== null && c.signal !== undefined) ? `${c.signal} dBm` : (c.online ? '在线良好' : '租约记录');
            const sigColor = (c.signal && c.signal >= -65) ? 'text-emerald-400' : ((c.signal && c.signal >= -78) ? 'text-cyan-400' : 'text-emerald-400');
            const pGroup = c.policy_group || defGrp;
            const isCustom = pGroup !== defGrp && pGroup !== 'DIRECT';
            const groupBadge = _renderGroupBadge(pGroup, defGrp, true);
            const staticBadge = c.is_static
              ? '<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/30">📌 固定IP</span>'
              : '<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700">动态DHCP</span>';
            const connBadge = c.active_conns > 0
              ? `<span class="px-1.5 py-0.5 rounded text-[10px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30 max-w-full break-anywhere" title="Mihomo 实时活跃连接与命中策略">⚡ ${Number(c.active_conns) || 0} 连接 · 命中:${escapeHtml(c.active_group || pGroup)}${c.active_node ? ' (' + escapeHtml(c.active_node) + ')' : ''}</span>`
              : '';
            const pendingIpNote = c.pending_rebind
              ? `<span class="text-amber-300 text-[11px]" title="已通过双 IP 映射立即按新策略分流；重连 Wi-Fi 后将切换至新固定 IP">(当前在线 IP: ${escapeHtml(c.live_ip)} 已同步分流)</span>`
              : '';
            const quickSwitchBtns = renderClientGroupQuickButtons(c.mac || '', c.ip || '', c.name || '', pGroup, defGrp, false);

            return `
            <div class="p-3 sm:p-4 rounded-xl bg-slate-900/60 border border-slate-800/80 hover:border-slate-700 transition flex flex-col lg:flex-row lg:items-center justify-between gap-3">
              <div class="flex items-center gap-3 min-w-0 flex-1">
                <div class="w-10 h-10 rounded-xl ${isCustom ? 'bg-indigo-500/15 border-indigo-500/30 text-indigo-300' : 'bg-cyan-500/10 border-cyan-500/20 text-cyan-400'} border flex items-center justify-center flex-shrink-0">
                  <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24"><path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M12 18h.01M8 21h8a2 2 0 002-2V5a2 2 0 00-2-2H8a2 2 0 00-2 2v14a2 2 0 002 2z"></path></svg>
                </div>
                <div class="min-w-0 flex-1">
                  <div class="flex flex-wrap items-center gap-1.5">
                    <span class="text-sm font-bold text-white tracking-tight break-all">${escapeHtml(c.name || '无线终端')}</span>
                    <span class="px-1.5 py-0.5 rounded text-[10px] font-medium bg-slate-800 text-cyan-300 border border-slate-700 font-mono">${escapeHtml(c.vendor || '')}</span>
                    ${groupBadge}
                    ${staticBadge}
                    ${connBadge}
                  </div>
                  <div class="flex flex-wrap items-center gap-x-3 gap-y-0.5 mt-1 text-xs text-slate-400 font-mono">
                    <span class="text-emerald-400 font-semibold">${escapeHtml(c.ip || '待分配IP')}</span>
                    ${pendingIpNote}
                    <span class="text-slate-500">${escapeHtml(c.mac || '')}</span>
                    <span class="${sigColor} flex items-center gap-1 font-sans">
                      <span class="w-1.5 h-1.5 rounded-full bg-emerald-400"></span>
                      ${escapeHtml(sig)}
                    </span>
                  </div>
                </div>
              </div>

              <div class="flex flex-wrap items-center justify-between lg:justify-end gap-2 pt-2 lg:pt-0 border-t lg:border-t-0 border-slate-800/60">
                ${quickSwitchBtns}
                <button type="button" data-action="prefillBindForm" ${dataArgs(c.mac || '', c.ip || '', c.name || '', pGroup)} class="px-2.5 py-1.5 rounded-lg bg-slate-800 hover:bg-slate-700 text-slate-200 border border-slate-700 text-xs font-medium transition">
                  📌 固定IP/分流
                </button>
                <button type="button" data-action="kickClient" ${dataArgs(c.mac || '', c.name || '')} class="px-2.5 py-1.5 rounded-lg bg-amber-500/10 hover:bg-amber-500/20 text-amber-400 border border-amber-500/30 text-xs font-medium transition">
                  踢下线
                </button>
                <button type="button" data-action="blockClient" ${dataArgs(c.mac || '', c.name || '', c.ip || '')} class="px-2.5 py-1.5 rounded-lg bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/30 text-xs font-medium transition">
                  拉黑
                </button>
              </div>
            </div>`;
          }).join('');
        }
      }

      renderBlocklist(currentBlocklist);
      if (manual) showToast(`终端列表已更新 (${clients.length} 台在线)`);
    }
  } catch (e) {
    console.error('fetchWifiClients error', e);
  }
}

function renderLanPolicies(policies) {
  const box = document.getElementById('lan-policies-list');
  if (!box) return;
  if (policies && policies.ui_meta) applyUiMeta(policies.ui_meta);
  const m = window.currentUiMeta || {};
  const list = (policies && Array.isArray(policies.clients)) ? policies.clients : [];
  const defGrp = m.default_group || (policies && policies.default_group) || 'PROXY';
  const defIcon = getGroupIcon(defGrp, m);

  const badge = document.getElementById('policy-rules-badge');
  if (badge) {
    if (!list.length && m.lan_default_badge) {
      badge.innerText = m.lan_default_badge;
    } else if (list.length > 0) {
      const counts = new Map();
      list.forEach(x => {
        const g = x.group || defGrp;
        counts.set(g, (counts.get(g) || 0) + 1);
      });
      const summary = Array.from(counts.entries()).map(([g, n]) => `${n} 台${g}`).join(' / ');
      badge.innerText = `已设 ${summary} · 其余默认走 ${defGrp}`;
    } else {
      badge.innerText = `默认其余连接走：${defGrp}`;
    }
  }

  if (!list.length) {
    box.innerHTML = `<div class="text-slate-500 text-center py-3 px-3 bg-slate-900/30 rounded-xl border border-slate-800/50 break-anywhere">暂无自定义固定 IP 分流规则，所有连接默认走【${escapeHtml(defIcon)} ${escapeHtml(defGrp)}】</div>`;
    return;
  }

  box.innerHTML = list.map(item => {
    const grp = item.group || defGrp;
    const grpBadge = _renderGroupBadge(grp, defGrp, false);
    const policySwitchBtns = renderClientGroupQuickButtons(item.mac || '', item.ip || '', item.name || '', grp, defGrp, true);
    return `
      <div class="p-3 rounded-xl bg-slate-900/80 border border-slate-800 flex flex-col sm:flex-row sm:items-center justify-between gap-2">
        <div class="flex flex-wrap items-center gap-2 min-w-0">
          ${grpBadge}
          <span class="font-bold text-white min-w-0 break-anywhere">${escapeHtml(item.name || '绑定终端')}</span>
          <span class="font-mono text-emerald-400 font-semibold">${escapeHtml(item.ip || '未指定IP')}</span>
          ${item.mac ? `<span class="font-mono text-slate-400 text-[11px]">MAC: ${escapeHtml(item.mac)}</span>` : '<span class="text-slate-500 text-[11px]">(纯IP分流)</span>'}
        </div>
        <div class="flex flex-wrap items-center gap-2 self-end sm:self-auto">
          ${policySwitchBtns}
          <button type="button" data-action="prefillBindForm" ${dataArgs(item.mac || '', item.ip || '', item.name || '', grp, item.policy_id || '')} class="px-2.5 py-1 rounded-lg bg-slate-800 hover:bg-slate-700 text-slate-300 border border-slate-700 transition">
            编辑
          </button>
          <button type="button" data-action="removeClientBind" ${dataArgs(item.mac || '', item.ip || '', item.policy_id || '')} class="px-2.5 py-1 rounded-lg bg-rose-500/10 hover:bg-rose-500/20 text-rose-400 border border-rose-500/30 transition">
            删除
          </button>
        </div>
      </div>
    `;
  }).join('');
}

function fillQuickStaticIp(suffix) {
  const ipInput = document.getElementById('bind-dev-ip');
  if (ipInput) ipInput.value = `${currentLanSubnet}${suffix}`;
}

let editingPolicyId = '';
function clearBindForm() {
  editingPolicyId = '';
  if (document.getElementById('bind-dev-name')) document.getElementById('bind-dev-name').value = '';
  if (document.getElementById('bind-dev-mac')) document.getElementById('bind-dev-mac').value = '';
  if (document.getElementById('bind-dev-ip')) document.getElementById('bind-dev-ip').value = '';
}

function prefillBindForm(mac, ip, name, group, policyId = '') {
  editingPolicyId = policyId;
  if (document.getElementById('bind-dev-name')) document.getElementById('bind-dev-name').value = name || '';
  if (document.getElementById('bind-dev-mac')) document.getElementById('bind-dev-mac').value = mac || '';
  if (document.getElementById('bind-dev-ip')) document.getElementById('bind-dev-ip').value = ip || `${currentLanSubnet}10`;
  const sel = document.getElementById('bind-dev-group');
  if (sel && group) {
    if (!Array.from(sel.options).some(o => o.value === group)) {
      const opt = document.createElement('option');
      opt.value = group;
      opt.textContent = `${getGroupIcon(group)} ${group}`;
      sel.appendChild(opt);
    }
    sel.value = group;
  }
  const card = document.getElementById('lan-policy-card');
  if (card) card.scrollIntoView({ behavior: 'smooth', block: 'center' });
}

async function quickSetClientGroup(mac, ip, name, group) {
  return withBusy(null, async () => {
    let targetIp = ip;
    if (!targetIp && mac) {
      targetIp = `${currentLanSubnet}${Math.floor(10 + Math.random() * 80)}`;
    }
    showToast(`正在将【${name || targetIp || mac}】设为固定 IP (${targetIp}) 并分配至【${group}】...`);
    const res = await fetchJson('/api/lan/bind', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        mac,
        ip: targetIp,
        name,
        group,
        static_dhcp: !!mac,
        reconnect: false
      })
    }, { timeout: 120000 });
    if (res && res.ok) {
      showToast(res.msg || '分流策略已生效');
      fetchWifiClients(false);
    } else {
      showToast('设置失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '', `lan.quick_bind:${mac || ip}`);
}

async function submitClientBind() {
  const name = (document.getElementById('bind-dev-name')?.value || '').trim();
  const mac = (document.getElementById('bind-dev-mac')?.value || '').trim().toLowerCase();
  const ip = (document.getElementById('bind-dev-ip')?.value || '').trim();
  const group = document.getElementById('bind-dev-group')?.value || 'PROXY';
  const reconnect = document.getElementById('bind-dev-reconnect') ? document.getElementById('bind-dev-reconnect').checked : false;

  if (!ip) return showToast('请填写要分配的固定局域网 IP (如 192.168.78.10)', false);
  return withBusy(null, async () => {
    showToast('正在保存固定 IP 绑定并同步 Mihomo 策略组分流...');
    const res = await fetchJson('/api/lan/bind', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        name,
        mac,
        ip,
        group,
        static_dhcp: !!mac,
        reconnect,
        policy_id: editingPolicyId
      })
    }, { timeout: 120000 });
    if (res && res.ok) {
      showToast(res.msg || '固定 IP 与策略组分流已生效');
      clearBindForm();
      fetchWifiClients(false);
    } else {
      showToast('保存失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '保存中...', 'lan.bind');
}

async function removeClientBind(mac, ip, policyId = '') {
  if (!confirm(`确定移除设备 (${mac || ip}) 的固定 IP 与策略组绑定吗？移除后将恢复默认策略组。`)) return;
  return withBusy(null, async () => {
    showToast('正在移除绑定并更新分流规则...');
    const res = await fetchJson('/api/lan/unbind', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ mac, ip, policy_id: policyId })
    }, { timeout: 120000 });
    if (res && res.ok) {
      if (editingPolicyId && editingPolicyId === policyId) clearBindForm();
      showToast(res.msg || '已移除绑定');
      fetchWifiClients(false);
    } else {
      showToast('移除失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '', `lan.unbind:${mac || ip}`);
}

function renderBlocklist(list) {
  const box = document.getElementById('blocklist-items');
  if (!box) return;
  if (!list || list.length === 0) {
    box.innerHTML = '<div class="text-slate-500 text-center py-2 text-xs">暂无被拉黑的设备</div>';
    return;
  }
  box.innerHTML = list.map(b => `
    <div class="p-2.5 rounded-lg bg-slate-900 border border-slate-800 flex flex-wrap sm:flex-nowrap items-center justify-between gap-2 text-xs">
      <div class="min-w-0 flex-1">
        <div class="font-bold text-slate-200 break-words">${escapeHtml(b.name || '已封禁设备')}</div>
        <div class="text-[11px] text-slate-500 font-mono break-all">${escapeHtml(b.mac || '')} · 拦截于 ${escapeHtml(b.time || '--')}</div>
      </div>
      <button type="button" data-action="unblockClient" ${dataArgs(b.mac || '')} class="px-2.5 py-1 rounded bg-slate-800 hover:bg-slate-700 text-cyan-400 border border-slate-700 text-xs transition shrink-0 whitespace-nowrap">
        解除拉黑
      </button>
    </div>
  `).join('');
}

async function kickClient(mac, name) {
  if (!confirm(`确认要将设备【${name || mac}】踢出 Wi-Fi 热点吗？`)) return;
  return withBusy(null, async () => {
    showToast('正在踢下线...');
    const res = await fetchJson('/api/wifi/kick', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ mac })
    });
    if (res && res.ok !== 0) {
      showToast(res.msg || '设备已踢下线');
      setTimeout(() => fetchWifiClients(false), 800);
    } else {
      showToast('操作失败: ' + ((res && res.error) || ''), false);
    }
  }, '', `wifi.kick:${mac}`);
}

async function blockClient(mac, name, ip) {
  if (!confirm(`警告：拉黑后将禁止设备【${name || mac}】连接网络并自动踢出，确认拉黑？`)) return;
  return withBusy(null, async () => {
    showToast('正在拉黑设备并拦截...');
    const res = await fetchJson('/api/wifi/block', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ mac, name, ip })
    });
    if (res && res.ok !== 0) {
      showToast(res.msg || '设备已拉黑');
      setTimeout(() => fetchWifiClients(false), 800);
    } else {
      showToast('操作失败: ' + ((res && res.error) || ''), false);
    }
  }, '', `wifi.block:${mac}`);
}

async function unblockClient(mac) {
  return withBusy(null, async () => {
    showToast('正在解除拉黑...');
    const res = await fetchJson('/api/wifi/unblock', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ mac })
    });
    if (res && res.ok !== 0) {
      showToast(res.msg || '已解除封禁');
      setTimeout(() => fetchWifiClients(false), 800);
    } else {
      showToast('操作失败: ' + ((res && res.error) || ''), false);
    }
  }, '', `wifi.unblock:${mac}`);
}

function onWifiBandOrCountryChange(preferredCh) {
  const band = document.getElementById('wifi-band')?.value || '5';
  const cc = (document.getElementById('wifi-country')?.value || 'CN').toUpperCase();
  const chSel = document.getElementById('wifi-channel');
  if (!chSel) return;
  const prev = preferredCh !== undefined ? String(preferredCh) : String(chSel.value || 'auto');
  let opts = [];
  if (band === '2.4') {
    opts = [
      ['auto', 'auto (自动选择信道)'],
      ['1', '1 (2412 MHz · 互不干扰推荐)'],
      ['6', '6 (2437 MHz · 互不干扰推荐)'],
      ['11', '11 (2462 MHz · 互不干扰推荐)'],
      ['2', '2'], ['3', '3'], ['4', '4'], ['5', '5'],
      ['7', '7'], ['8', '8'], ['9', '9'], ['10', '10'], ['12', '12'], ['13', '13']
    ];
  } else if (cc === 'JP' || cc === 'TR') {
    opts = [
      ['auto', 'auto (自动选择 36-48)'],
      ['36', '36 (5180 MHz)'],
      ['40', '40 (5200 MHz)'],
      ['44', '44 (5220 MHz)'],
      ['48', '48 (5240 MHz)']
    ];
  } else {
    opts = [
      ['auto', 'auto (自动选择信道)'],
      ['149', '149 · 5745 MHz'],
      ['153', '153 · 5765 MHz'],
      ['157', '157 · 5785 MHz'],
      ['161', '161 · 5805 MHz'],
      ['165', '165 · 5825 MHz (20MHz)'],
      ['36', '36 · 5180 MHz (室内)'],
      ['40', '40 (5200 MHz)'],
      ['44', '44 (5220 MHz)'],
      ['48', '48 (5240 MHz)']
    ];
  }
  chSel.innerHTML = opts.map(([v, label]) => `<option value="${v}">${label}</option>`).join('');
  chSel.value = opts.some(([v]) => v === prev) ? prev : 'auto';
}

async function loadWifiTab() {
  fetchWifiClients();
  invokeAction('loadNfcStatus', false);
  const res = await apiCall('wifi.get');
  if (res && res.ok) {
    if (document.getElementById('wifi-ssid')) document.getElementById('wifi-ssid').value = res.ssid || '';
    if (document.getElementById('wifi-band') && res.band) document.getElementById('wifi-band').value = res.band;
    if (document.getElementById('wifi-country') && res.country) {
      const ccSel = document.getElementById('wifi-country');
      const ccUp = String(res.country).toUpperCase();
      if (!Array.from(ccSel.options).some(o => o.value === ccUp)) {
        ccSel.insertAdjacentHTML('beforeend', `<option value="${escapeHtml(ccUp)}">${escapeHtml(ccUp)}</option>`);
      }
      ccSel.value = ccUp;
    }
    onWifiBandOrCountryChange(res.channel || 'auto');
    const chBadge = document.getElementById('wifi-live-ch-badge');
    if (chBadge) {
      if (res.enabled) {
        const chDisp = res.channel_live || res.channel || 'auto';
        chBadge.innerText = `CH ${chDisp} · ${res.band || '5'}GHz (${res.country || 'CN'})`;
        chBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30 whitespace-nowrap shrink-0';
      } else {
        chBadge.innerText = '已休眠关闭 (5G蜂窝仍在线)';
        chBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-slate-800 text-slate-400 border border-slate-700 whitespace-nowrap shrink-0';
      }
    }
    const btn = document.getElementById('btn-wifi-toggle');
    if (btn) {
      btn.dataset.enabled = res.enabled ? '1' : '0';
      btn.innerText = res.enabled ? '🟢 Wi-Fi 已开启 (点此关热点省电)' : '⚪ Wi-Fi 已关闭 (点此开启热点)';
      btn.className = res.enabled
        ? 'px-3 py-1.5 rounded-lg bg-emerald-500 hover:bg-emerald-400 text-black font-semibold text-xs transition shrink-0 whitespace-nowrap'
        : 'px-3 py-1.5 rounded-lg bg-slate-800 hover:bg-slate-700 text-cyan-300 font-semibold text-xs border border-slate-700 transition shrink-0 whitespace-nowrap';
    }
  }
  return res;
}

async function saveWifiConfig() {
  const ssid = (document.getElementById('wifi-ssid')?.value || '').trim();
  const pass = document.getElementById('wifi-pass')?.value || '';
  const band = document.getElementById('wifi-band')?.value || '5';
  const country = (document.getElementById('wifi-country')?.value || '').trim().toUpperCase();
  const channel = (document.getElementById('wifi-channel')?.value || 'auto').trim();
  if (!ssid) return showToast('SSID 不能为空', false);
  return withBusy(null, async () => {
    showToast('正在保存 Wi-Fi 热点、国家码与信道配置...');
    const req = { ssid, band, channel };
    if (country) req.country = country;
    if (pass) req.password = pass;
    const res = await apiCall('wifi.set', req);
    if (res && res.ok) {
      showToast('Wi-Fi 配置已生效（热点平滑重启约 3 秒），正在同步 NFC 标签...');
      const passEl = document.getElementById('wifi-pass');
      if (passEl) passEl.value = '';
      setTimeout(() => { loadWifiTab(); invokeAction('loadNfcStatus', true); }, 3500);
    } else {
      showToast('保存失败: ' + ((res && (res.detail || res.error)) || ''), false);
    }
  }, '保存中...', 'wifi.set');
}

async function toggleWifiPower() {
  return withBusy('btn-wifi-toggle', async () => {
    const btn = document.getElementById('btn-wifi-toggle');
    if (!btn || !['0', '1'].includes(btn.dataset.enabled)) {
      await loadWifiTab();
      return showToast('正在确认热点状态，确认后请再操作', false);
    }
    const isUp = btn.dataset.enabled === '1';
    showToast(isUp ? '正在关闭 Wi-Fi 热点...' : '正在开启 Wi-Fi 热点...');
    const res = await apiCall('wifi.power', { state: isUp ? 'off' : 'on' });
    if (!res?.ok) return showToast('切换失败: ' + (res?.detail || res?.error || '未收到响应'), false);
    // 原生接口异步启停服务，操作完成前保持互斥。不要让 withBusy 恢复旧按钮文案。
    await new Promise(resolve => setTimeout(resolve, 2500));
    const actual = await loadWifiTab();
    if (!actual?.ok || !!actual.enabled === isUp) {
      delete btn.dataset.enabled;
      showToast('已提交，暂未确认热点状态，请重新连接后刷新', false);
    }
  }, '', 'wifi.power');
}

async function scanWifiNetworks() {
  const box = document.getElementById('wifi-scan-results');
  if (!box) return;
  box.innerHTML = '<div class="text-slate-400 text-center py-4 animate-pulse">正在请求无线网卡扫描周围 Wi-Fi...</div>';
  const res = await apiCall('wificlient.scan');
  let networks = (res && res.networks) || [];
  if (!networks.length && res && res.text) {
    const lines = res.text.split('\n');
    networks = lines.map(line => {
      // wifi-client scan 输出「信号 dBm  加密方式  SSID」，部分底座返回原始 wpa_cli 表格。
      const match = line.match(/^\s*(-?\d+)\s+dBm\s+(\S+)\s+(.+)$/);
      if (match) return { signal: match[1], flags: match[2], ssid: match[3] };
      const parts = line.trim().split(/\t+/);
      if (parts.length >= 5 && !/^bssid/i.test(parts[0])) {
        return { bssid: parts[0], freq: parts[1], signal: parts[2], flags: parts[3], ssid: parts.slice(4).join(' ') };
      }
      return null;
    }).filter(x => x && x.ssid);
  }
  if (networks.length) {
    box.innerHTML = networks.map(n => `
      <div class="p-2.5 bg-slate-900 border border-slate-800 rounded-xl flex flex-wrap sm:flex-nowrap items-center justify-between gap-2 text-xs">
        <div class="min-w-0 flex-1">
          <div class="font-bold text-white break-words">${escapeHtml(n.ssid)}</div>
          <div class="text-[11px] text-slate-400 font-mono break-all">${escapeHtml(n.bssid || '')} · 信号: ${escapeHtml(n.signal || '--')} dBm</div>
        </div>
        <button type="button" data-action="promptJoinWifi" ${dataArgs(n.ssid)} class="px-2.5 py-1 bg-cyan-600 hover:bg-cyan-500 text-black font-bold rounded-lg text-xs shrink-0 whitespace-nowrap">连接</button>
      </div>
    `).join('');
  } else {
    const isApBusy = res && res.detail && (res.detail.includes('access point') || res.detail.includes('driver'));
    box.innerHTML = `
      <div class="p-3 rounded-xl bg-amber-500/10 border border-amber-500/30 text-xs space-y-2">
        <div class="text-amber-300 font-semibold">
          ${isApBusy ? '⚠️ 硬件限制提示：当前正开启 Wi-Fi 热点 (SoftAP)，展锐 SC2355 单无线网卡不支持在发射热点同时扫描周围 Wi-Fi。' : '未扫描到无线网络，您可直接手动输入上级 Wi-Fi 信息进行连接：'}
        </div>
        <div class="flex flex-col sm:flex-row gap-2 pt-1">
          <input type="text" id="manual-join-ssid" placeholder="上级 Wi-Fi 名称 (SSID)" class="flex-1 bg-slate-950 border border-slate-800 rounded-lg px-2.5 py-1.5 text-white text-xs">
          <input type="password" id="manual-join-psk" placeholder="Wi-Fi 密码 (开放留空)" class="flex-1 bg-slate-950 border border-slate-800 rounded-lg px-2.5 py-1.5 text-white text-xs">
          <button type="button" data-action="submitManualJoinWifi" class="px-3 py-1.5 bg-cyan-600 hover:bg-cyan-500 text-black font-bold rounded-lg text-xs shrink-0">连接中继</button>
        </div>
      </div>
    `;
  }
}

async function submitManualJoinWifi() {
  const ssid = (document.getElementById('manual-join-ssid')?.value || '').trim();
  const psk = document.getElementById('manual-join-psk')?.value || '';
  if (!ssid) return showToast('请输入上级 Wi-Fi 名称 (SSID)', false);
  return joinWifiNetwork(ssid, psk);
}

async function promptJoinWifi(ssid) {
  const psk = prompt(`请输入 Wi-Fi【${ssid}】的密码（开放网络留空）：`, '');
  if (psk !== null) return joinWifiNetwork(ssid, psk);
}

async function joinWifiNetwork(ssid, password) {
  return withBusy(null, async () => {
    const req = password ? { ssid, password } : { ssid, open: true };
    const res = await apiCall('wificlient.join', req);
    if (!res?.ok) return showToast('连接失败: ' + (res?.detail || res?.error || '未收到响应'), false);
    showToast(`正在连接上级 Wi-Fi: ${ssid}，热点可能暂时断开`);
    let started;
    for (let i = 0; i < 95; i++) {
      await new Promise(resolve => setTimeout(resolve, 2000));
      const status = await apiCall('job.status');
      const job = status?.job;
      if (!status?.ok || job?.kind !== 'wifi-join' || (started && job.started !== started)) break;
      started = job.started;
      if (job.state === 'running') continue;
      if (job.state === 'done' && job.rc === 0) return showToast(`已成功连接至 ${ssid}`);
      return showToast('连接失败: ' + (job.text?.trim().split('\n').pop() || '任务已中断'), false);
    }
    showToast('连接已提交，暂未确认结果，请重新连接后刷新', false);
  }, '连接中...', 'wificlient.join');
}

window.registerActions({
  toggleBlocklistPanel,
  fetchWifiClients,
  renderLanPolicies,
  fillQuickStaticIp,
  clearBindForm,
  prefillBindForm,
  quickSetClientGroup,
  submitClientBind,
  removeClientBind,
  kickClient,
  blockClient,
  unblockClient,
  onWifiBandOrCountryChange,
  loadWifiTab,
  saveWifiConfig,
  toggleWifiPower,
  scanWifiNetworks,
  submitManualJoinWifi,
  promptJoinWifi
});
