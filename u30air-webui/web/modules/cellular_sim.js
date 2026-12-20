// U30 Air WebUI — 5G Cellular Network, Dual-SIM Hot-Switch, Per-ICCID Traffic Ledger & NFC Module
// Lazy-loaded native ES module; zero inline event attributes; zero personal strings.

let simOverviewCache = null;
let apnSlotInitialized = false;
let slotProbeOutputs = {};

async function loadCellularHealth(manual = false) {
  if (manual) showToast('正在执行 5 步蜂窝链路端到端体检...');
  const res = await apiCall('cellular.health');
  if (!res || !res.ok) return;
  const badge = document.getElementById('net-health-overall');
  if (badge) {
    if (res.overall === 'healthy') {
      badge.innerText = `✅ ${res.score}/5 链路健康 (SIM ${res.slot} · ${res.iface})`;
      badge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-emerald-500/15 text-emerald-300 border border-emerald-500/30 font-mono';
    } else if (res.overall === 'degraded') {
      badge.innerText = `⚠️ ${res.score}/5 部分受限 (SIM ${res.slot})`;
      badge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-amber-500/15 text-amber-300 border border-amber-500/30 font-mono';
    } else {
      badge.innerText = `❌ ${res.score}/5 链路离线 (SIM ${res.slot})`;
      badge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-rose-500/15 text-rose-300 border border-rose-500/30 font-mono';
    }
  }
  const box = document.getElementById('net-health-steps');
  if (box && Array.isArray(res.steps)) {
    box.innerHTML = res.steps.map(s => {
      const stCls = s.status === 'ok'
        ? 'border-emerald-500/30 bg-emerald-950/20 text-emerald-300'
        : (s.status === 'warn' ? 'border-amber-500/30 bg-amber-950/20 text-amber-300' : 'border-rose-500/35 bg-rose-950/25 text-rose-300');
      const dot = s.status === 'ok' ? '🟢' : (s.status === 'warn' ? '🟡' : '🔴');
      return `
        <div class="p-3 rounded-xl border ${stCls} space-y-1">
          <div class="font-bold text-white flex items-center justify-between text-xs">
            <span>${escapeHtml(s.title)}</span>
            <span>${dot}</span>
          </div>
          <div class="text-[11px] leading-snug opacity-95 font-mono break-all">${escapeHtml(s.summary || '')}</div>
        </div>
      `;
    }).join('');
  }
}

async function fastRedialCellular() {
  return withBusy('btn-fast-redial', async () => {
    showToast('正在执行秒级快速重拨，刷新运营商公网 IP...');
    const res = await apiCall('cellular.redial', {}, { timeout: 65000 });
    if (res && res.ok) {
      const ipDiff = (res.old_ipv4 && res.new_ipv4 && res.old_ipv4 !== res.new_ipv4)
        ? ` (${res.old_ipv4} → ${res.new_ipv4})`
        : (res.new_ipv4 ? ` (当前 IP: ${res.new_ipv4})` : '');
      showToast(`快速重拨成功，耗时 ${res.elapsed_s}s${ipDiff}`);
      loadNetworkTab();
      fetchOverview(true);
    } else {
      showToast('快速重拨失败: ' + ((res && res.error) || ''), false);
    }
  }, '⏳ 正在重拨换 IP...', 'cellular.redial');
}

async function toggleAirplaneMode() {
  if (blockStandbyAction()) return;
  const isOff = simOverviewCache && simOverviewCache.airplane_mode;
  const nextState = isOff ? 'on' : 'off';
  if (!isOff && !confirm('开启飞行模式将关闭双卡射频并断开蜂窝数据（仅保留 Wi-Fi 局域网管理），确认继续？')) return;
  return withBusy('btn-airplane-mode', async () => {
    showToast(isOff ? '正在关闭飞行模式并恢复基带射频...' : '正在开启飞行模式...');
    const res = await apiCall('radio.set', { slot: 'all', state: nextState });
    if (res && res.ok) {
      showToast(isOff ? '基带射频已恢复' : '已进入飞行模式');
      setTimeout(() => { loadSimOverview(false); loadCellularHealth(false); fetchOverview(true); }, 1800);
    } else {
      showToast('切换飞行模式失败: ' + ((res && res.error) || ''), false);
    }
  }, '', 'radio.airplane');
}

const standbyStates = {
  starting: '正在启动副卡',
  deferred: '等待主卡上线后启动副卡',
  ready: '副卡通道就绪',
  missing_sim: '未检测到副卡',
  sms_unavailable: '副卡短信存储不可用，已保留主卡',
  locked: '副卡已锁定',
  radio_disabled: '副卡射频许可已关闭',
  not_ready: '副卡尚未就绪',
  not_cold: '本次不是正常开机，未启动双待',
  broker_missing: '副卡通信通道不可用',
  urc_missing: '短信事件通道未就绪，已保留主卡',
  modes_unknown: '无法核实基带模式',
  route_unknown: '无法核实数据路由',
  radio_rejected: '基带未接受副卡射频设置',
  timeout: '等待副卡超时',
  primary_failed: '主卡启动失败',
  primary_only: '当前仅启用主卡',
  off: '双待已关闭',
  pending: '设置等待下次正常开机生效',
};

function blockStandbyAction(slot = 2) {
  if (!sim2Standby.protected || Number(slot) === 1) return false;
  showToast('双待保护期间暂停切卡、飞行模式及副卡网络设置', false);
  return true;
}

function renderApnProtection(slot) {
  const locked = sim2Standby.protected && Number(slot) === 2;
  for (const id of ['btn-save-apn', 'apn-name', 'apn-pdp', 'apn-auth', 'apn-user', 'apn-pass', 'apn-roaming']) {
    const el = document.getElementById(id);
    if (el) {
      el.disabled = locked;
      el.classList.toggle('opacity-50', locked);
    }
  }
}

function renderSimStandby() {
  const { enabled, active, supported, radio, registration, registered, state } = sim2Standby.info;
  const available = (supported === true || enabled === true) && typeof enabled === 'boolean' && typeof active === 'boolean';
  const mode = value => value === true ? '双卡双待' : value === false ? '普通模式' : '未知';
  const label = (id, text) => {
    const el = document.getElementById('sim-standby-' + id);
    if (el) el.textContent = text;
  };
  label('current', mode(active));
  label('next', mode(enabled));
  label('radio', radio === 'on' ? '已开启' : radio === 'off' ? '已关闭' : '未知');
  label('registration', registration || (registered === true ? '已注册' : '未知'));
  const details = [standbyStates[state] || '双待状态未知'];
  if (available && enabled !== active && state !== 'pending') details.push(standbyStates.pending);
  if (sim2Standby.protected) details.push('已暂停切卡、闪切、触点检测与副卡网络设置');
  label('state', details.join(' · '));
  const button = document.getElementById('btn-sim-standby');
  if (button) {
    button.disabled = !available || sim2Standby.saving;
    button.textContent = sim2Standby.saving ? '正在保存…' : !available
      ? (supported === false ? '此设备不支持双待' : '双待设置不可用')
      : enabled ? '下次开机关闭双待' : '下次开机启用双待';
  }
  for (const id of ['btn-enable-sim-hot', 'btn-airplane-mode']) {
    const el = document.getElementById(id);
    if (el) {
      el.disabled = sim2Standby.protected;
      el.classList.toggle('opacity-50', el.disabled);
    }
  }
  for (const option of document.querySelectorAll('option[value="switch_sim"]')) option.disabled = sim2Standby.protected;
  renderApnProtection(document.getElementById('apn-target-slot')?.value);
  if (simOverviewCache) renderSimSlotCards(simOverviewCache);
}

async function toggleSimStandby() {
  const status = sim2Standby.info;
  if (sim2Standby.saving || (!status.enabled && status.supported !== true) || typeof status.enabled !== 'boolean' ||
      typeof status.active !== 'boolean') return;
  const enabled = !status.enabled;
  if (enabled && !confirm('下次正常开机启用双卡双待？将固定 SIM 1 上网，SIM 2 只驻网，不拨号。副卡可能接入漫游网络，请提前选好号码。Wi-Fi 通话将暂缓启动，需手动确认号码已激活。')) return;
  sim2Standby.saving = true;
  ++sim2Standby.revision;
  renderSimStandby();
  let result;
  try {
    result = await apiCall('sim.standby_set', { enabled });
  } finally {
    sim2Standby.saving = false;
    ++sim2Standby.revision;
    sim2Standby.update(result?.sim2_standby, sim2Standby.revision);
    renderSimStandby();
  }
  if (!result?.ok || result.sim2_standby?.enabled !== enabled) {
    return showToast(result?.error || '未确认双待设置，请刷新核对', false);
  }
  showToast('已保存下次开机设置，当前网络保持不变');
}

async function loadSimOverview(refreshActive = false, opts = {}) {
  const revision = sim2Standby.revision;
  const res = await apiCall('sim.overview', { refresh: !!refreshActive });
  if (!res || !res.ok) return null;
  simOverviewCache = res;
  sim2Standby.update(res.sim2_standby, revision);

  const hotBadge = document.getElementById('sim-hot-badge');
  const btnHot = document.getElementById('btn-enable-sim-hot');
  const allBrokersUp = Array.isArray(res.slots) && res.slots.every(s => s.broker_up);
  if (hotBadge) {
    if (res.available && allBrokersUp) {
      hotBadge.innerText = `双卡通信通道可用 · 上网卡 SIM ${res.active_slot}`;
      hotBadge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-mono bg-emerald-500/15 text-emerald-300 border border-emerald-500/30';
      if (btnHot) btnHot.classList.add('hidden');
    } else {
      hotBadge.innerText = '⚠️ 副卡通信通道未就绪';
      hotBadge.className = 'px-2.5 py-0.5 rounded-full text-[11px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/30';
      if (btnHot) btnHot.classList.remove('hidden');
    }
  }

  const btnAir = document.getElementById('btn-airplane-mode');
  if (btnAir) {
    btnAir.innerText = res.airplane_mode ? '✈️ 飞行模式: 已开启 (点此恢复)' : '✈️ 飞行模式: 关';
    btnAir.className = res.airplane_mode
      ? 'px-3 py-1.5 rounded-xl bg-amber-500 text-black font-bold text-xs transition'
      : 'px-3 py-1.5 rounded-xl bg-slate-800 hover:bg-amber-500/20 text-slate-300 hover:text-amber-300 border border-slate-700 text-xs font-medium transition';
  }

  if (!opts?.skipApnAutoLoad && !apnSlotInitialized && document.getElementById('apn-target-slot')) {
    apnSlotInitialized = true;
    document.getElementById('apn-target-slot').value = String(res.active_slot || 1);
    loadSlotApnForm(res.active_slot || 1);
  }

  renderSimSwitchBanner(res.switch, res.flash);
  renderSimStandby();
  if ((res.switch && res.switch.running) || (res.flash && res.flash.running)) {
    startSimSwitchPolling();
  }
  return res;
}

function renderSimSwitchBanner(sw, fl) {
  const banner = document.getElementById('sim-switch-banner');
  const titleEl = document.getElementById('sim-switch-title');
  const descEl = document.getElementById('sim-switch-desc');
  const cdEl = document.getElementById('sim-flash-countdown');
  const cancelBtn = document.getElementById('btn-cancel-flash');
  const spinEl = document.getElementById('sim-switch-spinner');
  if (!banner) return;

  if (fl && fl.running) {
    banner.classList.remove('hidden');
    banner.className = 'p-3.5 rounded-xl bg-amber-950/50 border border-amber-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-3 text-xs';
    if (spinEl) spinEl.className = 'w-2.5 h-2.5 rounded-full bg-amber-400 animate-ping shrink-0';
    if (titleEl) titleEl.innerText = `⏱️ 闪切接码运行中 (${fl.phase === 'listening' ? '正在副卡驻网监听短信' : '正在尝试切回主卡'})`;
    if (descEl) descEl.innerText = fl.msg || '';
    if (cdEl) { cdEl.classList.remove('hidden'); cdEl.innerText = `${fl.remaining_s || 0}s`; }
    if (cancelBtn) cancelBtn.classList.remove('hidden');
  } else if (sw && sw.running) {
    banner.classList.remove('hidden');
    banner.className = 'p-3.5 rounded-xl bg-cyan-950/50 border border-cyan-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-3 text-xs';
    if (spinEl) spinEl.className = 'w-2.5 h-2.5 rounded-full bg-cyan-400 animate-ping shrink-0';
    if (titleEl) titleEl.innerText = `⚡ 正在热切换蜂窝主卡: SIM ${sw.from_slot} → SIM ${sw.target_slot} (已用时 ${sw.elapsed_s || 0}s)`;
    if (descEl) descEl.innerText = sw.msg || '目标卡联网超时后，设备会尝试切回原来已联网的卡。';
    if (cdEl) cdEl.classList.add('hidden');
    if (cancelBtn) cancelBtn.classList.add('hidden');
  } else {
    banner.classList.add('hidden');
  }
}

function renderSimSlotCards(ov) {
  const grid = document.getElementById('sim-slots-grid');
  if (!grid || !Array.isArray(ov.slots)) return;

  grid.innerHTML = ov.slots.map(s => {
    const isAct = !!s.active;
    const switchGuard = sim2Standby.protected ? 'disabled title="双待保护期间不可操作"' : '';
    const slotGuard = Number(s.slot) === 2 ? switchGuard : '';
    const prof = s.profile || {};
    const tr = s.traffic || {};
    const cardBorder = isAct
      ? 'border-emerald-500/50 bg-gradient-to-br from-slate-900/95 to-emerald-950/20 shadow-lg shadow-emerald-950/20'
      : 'border-slate-800 bg-slate-900/75 hover:border-slate-700';

    const statusBadge = isAct
      ? '<span class="px-2 py-0.5 rounded-full text-[10px] font-bold bg-emerald-500 text-black">🟢 当前上网主卡</span>'
      : '<span class="px-2 py-0.5 rounded-full text-[10px] font-medium bg-slate-800 text-slate-300 border border-slate-700">⚪ 副卡</span>';
    const bootBadge = s.boot_default
      ? '<span class="px-2 py-0.5 rounded text-[10px] font-mono bg-cyan-500/15 text-cyan-300 border border-cyan-500/30">开机默认</span>'
      : '';
    const euiccBadge = s.is_euicc
      ? '<span class="px-2 py-0.5 rounded text-[10px] font-bold bg-purple-500/20 text-purple-300 border border-purple-500/40">✨ eUICC (9eSIM/ESTK 就绪)</span>'
      : '';
    const cpinCls = s.cpin === 'READY'
      ? 'text-emerald-300 bg-emerald-500/10 border-emerald-500/30'
      : (s.cpin === 'UNPROBED' ? 'text-slate-400 bg-slate-800 border-slate-700' : 'text-rose-300 bg-rose-500/15 border-rose-500/30');
    const cpinLabel = s.cpin === 'READY' ? '触点正常 · READY' : (s.cpin === 'UNPROBED' ? '待点触点检测' : `卡状态: ${s.cpin}`);

    const titleName = prof.nickname || s.label;
    const carrierStr = s.carrier || '待识别运营商';
    const capBytes = Number(tr.cap_bytes || 0);
    const usedBytes = Number(tr.cycle_bytes || 0);
    const usedPct = capBytes > 0 ? Math.min(100, Number(tr.used_pct || 0)) : 0;
    const overAct = prof.over_limit_action || 'none';
    const overTag = overAct === 'switch_sim'
      ? '<span class="text-[10px] text-amber-300 font-mono">' + (sim2Standby.protected ? '超额切卡已暂停' : '⚡超额自动切副卡') + '</span>'
      : (overAct === 'cut_data' ? '<span class="text-[10px] text-rose-300 font-mono">🛑超额断网</span>' : '');

    const probeHtml = slotProbeOutputs[s.slot] || '';

    return `
      <div class="p-4 rounded-2xl border ${cardBorder} space-y-3.5 text-xs transition flex flex-col justify-between">
        <div class="space-y-3">
          <div class="flex flex-wrap items-center justify-between gap-1.5">
            <div class="flex flex-wrap items-center gap-1.5">
              <span class="font-mono font-black text-sm text-white">SIM ${s.slot}</span>
              ${statusBadge}
              ${bootBadge}
              ${euiccBadge}
            </div>
            <span class="px-2 py-0.5 rounded border text-[10px] font-mono ${cpinCls}">${escapeHtml(cpinLabel)}</span>
          </div>

          <div class="flex flex-wrap items-start justify-between gap-2">
            <div class="min-w-0 flex-1">
              <div class="text-sm font-bold text-white break-words">${escapeHtml(titleName)}</div>
              <div class="text-[11px] text-slate-400 mt-0.5 flex flex-wrap items-center gap-x-2 gap-y-0.5">
                <span class="text-cyan-300 font-medium">${escapeHtml(carrierStr)}</span>
                <span class="font-mono text-slate-500">接口: ${escapeHtml(s.iface)}</span>
                ${prof.phone ? `<button data-action="copyText" ${dataArgs(prof.phone)} class="px-1.5 py-0.5 rounded bg-emerald-500/15 hover:bg-emerald-500/25 text-emerald-300 border border-emerald-500/35 font-mono transition" title="点击复制号码">📞 ${escapeHtml(prof.phone)} 📋</button>` : ''}
              </div>
              ${prof.notes ? `<div class="text-[11px] text-slate-400 mt-1 break-words">📝 ${escapeHtml(prof.notes)}</div>` : ''}
            </div>
            <button data-action="openSimProfileModal" ${dataArgs(s.slot)} class="px-2.5 py-1 rounded-lg bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 text-[11px] shrink-0 transition">
              ✏️ 档案/限额
            </button>
          </div>

          <div class="p-2.5 rounded-xl bg-slate-950/80 border border-slate-800/80 space-y-2">
            <div class="flex flex-wrap items-center justify-between gap-1.5 text-[11px]">
              <span class="text-slate-400">卡片 ICCID</span>
              ${s.iccid
                ? `<button data-action="copyText" ${dataArgs(s.iccid)} class="font-mono text-slate-200 hover:text-cyan-300 underline decoration-dotted" title="点击复制完整 20 位 ICCID">${escapeHtml(s.iccid_masked)} 📋</button>`
                : '<span class="font-mono text-slate-500">未读取 (点击下方检测卡槽触点)</span>'}
            </div>
            <div class="space-y-1">
              <div class="flex flex-wrap items-center justify-between gap-x-2 gap-y-0.5 text-[11px]">
                <span class="text-slate-400">本卡独立账期已用 (今日 ${formatBytes(tr.today_bytes || 0)})</span>
                <span class="font-mono font-semibold text-white">${formatBytes(usedBytes)} / ${capBytes > 0 ? formatBytes(capBytes) : '不限额'} ${overTag}</span>
              </div>
              ${capBytes > 0 ? `
                <div class="w-full h-1.5 bg-slate-800 rounded-full overflow-hidden">
                  <div class="h-full ${usedPct >= 90 ? 'bg-rose-500' : (usedPct >= 75 ? 'bg-amber-400' : 'bg-cyan-400')}" style="width:${usedPct}%"></div>
                </div>
              ` : ''}
            </div>
          </div>

          <!-- 射频 / VoLTE / VoNR 独立快捷开关 -->
          <div class="flex flex-wrap items-center gap-2 text-[11px]">
            <button data-action="toggleSlotRadio" ${slotGuard} ${dataArgs(s.slot, !s.radio_enabled)} class="disabled:opacity-50 px-2.5 py-1 rounded-lg border font-mono transition ${s.radio_enabled ? 'bg-emerald-500/15 border-emerald-500/35 text-emerald-300' : 'bg-slate-800 border-slate-700 text-slate-400'}">
              射频许可: ${s.radio_enabled ? '开启' : '关闭'}
            </button>
            <button data-action="toggleSlotVoice" ${slotGuard} ${dataArgs(s.slot, 'volte', !s.volte)} class="disabled:opacity-50 px-2.5 py-1 rounded-lg border font-mono transition ${s.volte ? 'bg-cyan-500/15 border-cyan-500/35 text-cyan-300' : 'bg-slate-800 border-slate-700 text-slate-400'}">
              VoLTE: ${s.volte ? '开' : '关'}
            </button>
            <button data-action="toggleSlotVoice" ${slotGuard} ${dataArgs(s.slot, 'vonr', !s.vonr)} class="disabled:opacity-50 px-2.5 py-1 rounded-lg border font-mono transition ${s.vonr ? 'bg-indigo-500/20 border-indigo-500/40 text-indigo-300' : 'bg-slate-800 border-slate-700 text-slate-400'}">
              5G VoNR: ${s.vonr ? '开' : '关'}
            </button>
            <span class="text-slate-500 font-mono ml-auto">APN: ${escapeHtml((s.apn_conf && s.apn_conf.apn) || '自动默认')}</span>
          </div>

          ${tr.warning ? `<div class="text-amber-300">${escapeHtml(tr.warning)}，暂停自动选卡</div>` : ''}
          ${tr.yearly_cap_bytes ? `<div class="text-slate-400">年度 ${tr.yearly_bytes == null ? '未知' : formatBytes(tr.yearly_bytes)} / ${formatBytes(tr.yearly_cap_bytes)}</div>` : ''}
          ${probeHtml}
        </div>

        <!-- 底部核心操作按钮组 -->
        <div class="flex flex-wrap items-center gap-2 pt-2.5 border-t border-slate-800/80">
          <button data-action="probeSimSlot" ${switchGuard} ${dataArgs(s.slot)} id="btn-probe-slot-${s.slot}" class="disabled:opacity-50 px-3 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-cyan-300 border border-slate-700 font-semibold transition">
            🔍 检测卡槽触点 (不断网)
          </button>
          ${s.is_euicc ? `
            <button data-action="jumpToEsimTab" ${dataArgs(s.slot)} class="px-3 py-1.5 rounded-xl bg-purple-500/20 hover:bg-purple-500/30 text-purple-200 border border-purple-500/40 font-bold transition">
              ✨ ${s.slot === 2 && sim2Standby.active ? '查看 eSIM' : 'eSIM 写卡/切号'}
            </button>
          ` : ''}
          ${!isAct ? `
            <button data-action="switchActiveSim" ${switchGuard} ${dataArgs(s.slot)} class="disabled:opacity-50 px-3 py-1.5 rounded-xl bg-emerald-500 hover:bg-emerald-400 text-black font-bold transition">
              ⚡ 切换至此卡上网
            </button>
            <button data-action="openFlashSwitchModal" ${switchGuard} ${dataArgs(s.slot)} class="disabled:opacity-50 px-3 py-1.5 rounded-xl bg-amber-500/20 hover:bg-amber-500/30 text-amber-300 border border-amber-500/40 font-semibold transition">
              ⏱️ 闪切接码
            </button>
          ` : `
            <span class="px-3 py-1.5 rounded-xl bg-emerald-500/10 text-emerald-300 border border-emerald-500/25 font-semibold">
              ✅ 当前正在承担全机流量
            </span>
          `}
          ${!s.boot_default ? `
            <button data-action="setDefaultSimSlot" ${switchGuard} ${dataArgs(s.slot)} class="disabled:opacity-50 px-2.5 py-1.5 rounded-xl bg-slate-800/80 hover:bg-slate-700 text-slate-300 border border-slate-700 transition ml-auto">
              设为开机默认
            </button>
          ` : ''}
        </div>
      </div>
    `;
  }).join('');
}

async function enableDualSimHot() {
  if (blockStandbyAction()) return;
  showToast('正在启动 SIM 2 独立 AT Broker (nr4/nr5) 并开启热切就绪态...');
  const res = await apiCall('sim.enable_live');
  if (res && res.ok) {
    showToast(res.msg || '双卡在线热切通道已激活！');
    loadSimOverview(true);
  } else {
    showToast('激活失败: ' + ((res && (res.error || res.msg)) || '未知错误'), false);
  }
}

async function probeSimSlot(slotNum) {
  if (blockStandbyAction()) return;
  const btn = document.getElementById(`btn-probe-slot-${slotNum}`);
  if (btn) { btn.disabled = true; btn.innerText = '🔍 正在读取触点...'; }
  showToast(`正在无损探测 SIM ${slotNum} 物理触点、ICCID 与 eUICC ISD-R 通道（主卡不断网）...`);
  try {
    const res = await apiCall('sim.probe_slot', { slot: slotNum, power_sim: true, check_euicc: true });
    if (res && res.ok) {
      const okContact = !!res.contact_ok;
      const aidStr = (res.aids && res.aids.length)
        ? res.aids.map(a => `${a.type}(${a.aid.slice(0, 10)}..)`).join(', ')
        : '标准 USIM';
      const euiccLine = res.is_euicc
        ? '✨ 检测到 ISD-R (A0000005591010...)：支持 9eSIM / ESTK / 5ber 写卡管理！'
        : '普通实体 SIM / USIM 卡（未检出 eUICC ISD-R 容器）';
      slotProbeOutputs[slotNum] = `
        <div class="p-2.5 rounded-xl border font-mono text-[11px] space-y-1 ${okContact ? 'bg-emerald-950/30 border-emerald-500/40 text-emerald-200' : 'bg-rose-950/30 border-rose-500/40 text-rose-200'}">
          <div class="font-bold font-sans">${okContact ? '✅ 8 触点通信全部正常！' : '❌ 未检测到有效 SIM 响应（请检查卡托方向或焊接触点）'}</div>
          <div>CPIN: ${escapeHtml(res.cpin || '--')} · 运营商: ${escapeHtml(res.carrier || '--')}</div>
          <div>ICCID: ${escapeHtml(res.iccid_masked || '无')} · IMSI: ${escapeHtml(res.imsi_masked || '无')}</div>
          <div>应用目录: ${escapeHtml(aidStr)}</div>
          <div class="text-cyan-300 font-sans">${escapeHtml(euiccLine)}</div>
        </div>
      `;
      showToast(okContact ? `SIM ${slotNum} 触点与读卡检测通过！` : `SIM ${slotNum} 未读到卡片 (${res.cpin})`, okContact);
      await loadSimOverview(false);
    } else {
      showToast('探测失败: ' + ((res && res.error) || ''), false);
    }
  } finally {
    if (btn) { btn.disabled = sim2Standby.protected; btn.innerText = '🔍 检测卡槽触点 (不断网)'; }
  }
}

async function switchActiveSim(targetSlot) {
  if (blockStandbyAction()) return;
  const msg = `确定立即将蜂窝上网主卡热切换至【SIM ${targetSlot} (${targetSlot === 2 ? 'sipa_eth8' : 'sipa_eth0'})】吗？\n\n` +
    `• 若改装后您在卡 2 插入了流量卡，切换后全机 Wi-Fi 与 Tailscale 将立即改走卡 ${targetSlot} 流量；\n` +
    `• 安全防失联保护：原卡已联网时，目标卡拨号超时会尝试回退。两卡均无网时保留目标卡。开机默认卡不变。`;
  if (!confirm(msg)) return;
  return withBusy(null, async () => {
    showToast(`已下发切卡任务：正在热切换至 SIM ${targetSlot}...`);
    const res = await apiCall('sim.switch', { slot: targetSlot, wan_wait: 45, make_default: false }, { timeout: 120000 });
    if (res && res.ok) {
      startSimSwitchPolling();
    } else {
      showToast('启动切卡失败: ' + ((res && res.error) || ''), false);
    }
  }, '⏳ 切换中...', 'sim.switch');
}

function startSimSwitchPolling() {
  startManagedPoll('sim_switch', async () => {
    const st = await apiCall('sim.switch_status');
    if (!st || !st.ok) return { error: true }; // 切卡期间短暂重连容错，指数退避重试
    const sw = st.switch || {};
    const fl = st.flash || {};
    renderSimSwitchBanner(sw, fl);
    if (!sw.running && !fl.running) {
      if (fl.finished_at && fl.finished_at >= (sw.finished_at || 0)) {
        showToast(fl.msg || '闪切结束，请确认当前卡槽和数据状态', !!fl.ok);
      } else if (sw.finished_at) {
        showToast(sw.msg || '双卡切换流程已结束', !!sw.ok);
      }
      loadNetworkTab();
      fetchOverview(true);
      return { stop: true };
    }
    return { stop: false };
  }, 2500, {
    maxErrors: 18,
    errorToast: '双卡切换状态轮询超时，请手动刷新检查当前驻网状态',
    onMaxErrors: () => {
      renderSimSwitchBanner(null, null);
      loadNetworkTab();
    }
  });
}

function openFlashSwitchModal(targetSlot) {
  if (blockStandbyAction()) return;
  document.getElementById('sim-flash-target-slot').value = String(targetSlot);
  document.getElementById('sim-flash-modal').classList.remove('hidden');
}

function closeFlashSwitchModal() {
  document.getElementById('sim-flash-modal').classList.add('hidden');
}

async function submitFlashSwitch() {
  if (blockStandbyAction()) return;
  const targetSlot = parseInt(document.getElementById('sim-flash-target-slot').value, 10) || 2;
  const durationSec = parseInt(document.getElementById('sim-flash-duration').value, 10) || 120;
  const returnOnSms = document.getElementById('sim-flash-early-return').checked;
  const radioOnly = document.getElementById('sim-flash-radio-only').checked;
  return withBusy(null, async () => {
    closeFlashSwitchModal();
    showToast(`正在启动 SIM ${targetSlot} 闪切接码模式（最长 ${durationSec}s 后尝试切回）...`);
    const res = await apiCall('sim.flash_switch', {
      slot: targetSlot,
      duration_sec: durationSec,
      return_on_sms: returnOnSms,
      radio_only: radioOnly,
    }, { timeout: 120000 });
    if (res && res.ok) {
      startSimSwitchPolling();
    } else {
      showToast('启动闪切失败: ' + ((res && res.error) || ''), false);
    }
  }, '⏳ 启动中...', 'sim.flash_switch');
}

async function cancelFlashSwitch() {
  showToast('正在通知后台提前结束监听并切回主流量卡...');
  await apiCall('sim.flash_cancel');
}

async function setDefaultSimSlot(slotNum) {
  if (blockStandbyAction()) return;
  const res = await apiCall('sim.select', { slot: slotNum });
  if (res && res.ok) {
    showToast(`已将 SIM ${slotNum} 设为开机默认主卡`);
    loadSimOverview(false);
  } else {
    showToast('设置默认卡失败: ' + ((res && res.error) || ''), false);
  }
}

async function toggleSlotRadio(slotNum, turnOn) {
  if (blockStandbyAction(slotNum)) return;
  if (!turnOn && simOverviewCache && simOverviewCache.active_slot === slotNum) {
    if (!confirm(`SIM ${slotNum} 是当前上网主卡，关闭其射频会暂停蜂窝网络，确定继续？`)) return;
  }
  showToast(`正在${turnOn ? '开启' : '关闭'} SIM ${slotNum} 射频...`);
  const res = await apiCall('radio.set', { slot: slotNum, state: turnOn ? 'on' : 'off' });
  if (res && res.ok) {
    showToast(`SIM ${slotNum} 射频已${turnOn ? '开启' : '关闭'}`);
    loadSimOverview(false);
  } else {
    showToast('操作失败: ' + ((res && res.error) || ''), false);
  }
}

async function toggleSlotVoice(slotNum, kind, turnOn) {
  if (blockStandbyAction(slotNum)) return;
  const label = kind === 'vonr' ? '5G VoNR' : 'VoLTE';
  showToast(`正在设置 SIM ${slotNum} ${label}: ${turnOn ? '开启' : '关闭'}...`);
  const res = await apiCall('voice.set', { slot: slotNum, kind, state: turnOn ? 'on' : 'off' });
  if (res && res.ok) {
    showToast(`SIM ${slotNum} ${label} 已${turnOn ? '开启' : '关闭'}`);
    loadSimOverview(false);
  } else {
    showToast('设置失败: ' + ((res && res.error) || ''), false);
  }
}

function openSimProfileModal(slotNum) {
  const s = (simOverviewCache && Array.isArray(simOverviewCache.slots))
    ? simOverviewCache.slots.find(x => x.slot === slotNum)
    : null;
  if (!s || !s.iccid) {
    showToast(`请先点击 SIM ${slotNum} 的「🔍 检测卡槽触点」读取卡片 ICCID 后再编辑档案`, false);
    return;
  }
  const p = s.profile || {};
  const tr = s.traffic || {};
  document.getElementById('sim-prof-slot').value = String(slotNum);
  document.getElementById('sim-prof-raw-iccid').value = s.iccid;
  document.getElementById('sim-prof-modal-title').innerText = `编辑 SIM ${slotNum} 卡片档案与独立流量策略`;
  document.getElementById('sim-prof-modal-iccid').innerText = `绑定 ICCID: ${s.iccid_masked} (${s.carrier || '自动识别'})`;
  document.getElementById('sim-prof-nickname').value = p.nickname || '';
  document.getElementById('sim-prof-phone').value = p.phone || '';
  document.getElementById('sim-prof-carrier').value = p.carrier_custom || '';
  document.getElementById('sim-prof-notes').value = p.notes || '';
  document.getElementById('sim-prof-reset-day').value = p.reset_day || tr.reset_day || 1;
  const capGb = p.cap_gb || (tr.cap_bytes ? +(tr.cap_bytes / 1073741824).toFixed(1) : 0);
  document.getElementById('sim-prof-cap-gb').value = capGb;
  document.getElementById('sim-prof-daily-gb').value = p.daily_gb || 0;
  document.getElementById('sim-prof-warn-pct').value = p.warn_pct || tr.warn_pct || 85;
  document.getElementById('sim-prof-over-action').value = p.over_limit_action || 'none';
  document.getElementById('sim-profile-modal').classList.remove('hidden');
}

function closeSimProfileModal() {
  document.getElementById('sim-profile-modal').classList.add('hidden');
}

async function submitSimProfile() {
  const req = {
    slot: parseInt(document.getElementById('sim-prof-slot').value, 10) || 1,
    iccid: document.getElementById('sim-prof-raw-iccid').value,
    nickname: document.getElementById('sim-prof-nickname').value.trim(),
    phone: document.getElementById('sim-prof-phone').value.trim(),
    carrier_custom: document.getElementById('sim-prof-carrier').value.trim(),
    notes: document.getElementById('sim-prof-notes').value.trim(),
    reset_day: parseInt(document.getElementById('sim-prof-reset-day').value, 10) || 1,
    cap_gb: parseFloat(document.getElementById('sim-prof-cap-gb').value) || 0,
    daily_gb: parseFloat(document.getElementById('sim-prof-daily-gb').value) || 0,
    warn_pct: parseInt(document.getElementById('sim-prof-warn-pct').value, 10) || 85,
    over_limit_action: document.getElementById('sim-prof-over-action').value || 'none',
  };
  showToast('正在保存 SIM 卡片档案与独立流量策略...');
  const res = await apiCall('sim.card_save', req);
  if (res && res.ok) {
    closeSimProfileModal();
    showToast(res.msg || 'SIM 卡片档案已保存');
    loadSimOverview(false);
    fetchOverview(true);
  } else {
    showToast('保存失败: ' + ((res && res.error) || ''), false);
  }
}

// =========================================================================
// 移动网络 Tab 完整实现 (双卡中心 + 5步体检 + IP读取 + 频段锁定 + 分卡槽APN)
// =========================================================================
let apnFormSeq = 0;
let apnPassEditSeq = 0;
let networkTabSeq = 0;
let apnLoadedSlot = 0;

const _apnPassListeners = typeof WeakSet === 'function' ? new WeakSet() : null;
function _bindApnPassDirtyListener() {
  const passEl = document.getElementById('apn-pass');
  if (!passEl || typeof passEl.addEventListener !== 'function') return;
  if (_apnPassListeners) {
    if (_apnPassListeners.has(passEl)) return;
    _apnPassListeners.add(passEl);
  } else if (passEl._apnDirtyBound) {
    return;
  } else {
    passEl._apnDirtyBound = true;
  }
  const markDirty = () => {
    apnPassEditSeq++;
    if (passEl.dataset) {
      passEl.dataset.dirty = '1';
      passEl.dataset.slot = String(parseInt(document.getElementById('apn-target-slot')?.value || '1', 10) || 1);
    }
  };
  passEl.addEventListener('input', markDirty);
  passEl.addEventListener('change', markDirty);
}
_bindApnPassDirtyListener();
if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
  const onApnPassDelegatedEdit = ev => {
    const target = ev?.target;
    if (target?.id === 'apn-pass' && target.dataset) {
      apnPassEditSeq++;
      target.dataset.dirty = '1';
      target.dataset.slot = String(parseInt(document.getElementById('apn-target-slot')?.value || '1', 10) || 1);
    }
  };
  document.addEventListener('input', onApnPassDelegatedEdit);
  document.addEventListener('change', onApnPassDelegatedEdit);
}

function _applyApnFormData(res, slot, opts = {}) {
  if (!res || !res.ok) return;
  const sl = Number(slot) || Number(res.slot) || 1;
  apnLoadedSlot = sl;
  if (document.getElementById('apn-name')) document.getElementById('apn-name').value = res.apn || '';
  if (document.getElementById('apn-pdp') && res.pdp) document.getElementById('apn-pdp').value = res.pdp;
  if (document.getElementById('apn-auth') && res.auth) document.getElementById('apn-auth').value = res.auth;
  if (document.getElementById('apn-user')) document.getElementById('apn-user').value = res.user || '';
  const passEl = document.getElementById('apn-pass');
  if (passEl) {
    const passSlot = Number(passEl.dataset?.slot || 0);
    const preserve = Boolean(passEl.dataset?.dirty === '1' && (passSlot === sl || (opts?.preserveDirtyPass && !passSlot)));
    if (!preserve) {
      passEl.value = '';
      if (passEl.dataset) {
        delete passEl.dataset.dirty;
        passEl.dataset.slot = String(sl);
      }
    }
  }
  const passHint = document.getElementById('apn-pass-hint');
  if (passHint) passHint.innerText = res.password_set ? '(已设置密码)' : '';
  const roamCb = document.getElementById('apn-roaming');
  if (roamCb && res.roaming) {
    roamCb.checked = (Array.isArray(res.roaming.slots) && res.roaming.slots.length >= sl)
      ? !!res.roaming.slots[sl - 1]
      : !!res.roaming.allowed;
  }
}

async function loadSlotApnForm(slotVal, opts) {
  _bindApnPassDirtyListener();
  const sl = parseInt(slotVal, 10) || 1;
  const optObj = (opts && typeof opts === 'object' && !opts.nodeType) ? opts : {};
  const preserveDirtyPass = Boolean(optObj.preserveDirtyPass);
  const tabSeq = optObj.tabSeq;
  apnSlotInitialized = true;
  const seq = ++apnFormSeq;
  if (!preserveDirtyPass) {
    apnLoadedSlot = 0;
    const passEl = document.getElementById('apn-pass');
    if (passEl) {
      passEl.value = '';
      if (passEl.dataset) {
        delete passEl.dataset.dirty;
        passEl.dataset.slot = String(sl);
      }
    }
  }
  renderApnProtection(sl);
  const res = await apiCall('data.get', { slot: sl });
  if (seq !== apnFormSeq) return;
  if (tabSeq !== undefined && tabSeq !== networkTabSeq) return;
  const selected = document.getElementById('apn-target-slot')?.value;
  if (selected && Number(selected) !== sl) return;
  _applyApnFormData(res, sl, { preserveDirtyPass });
}

async function loadNetworkTab() {
  _bindApnPassDirtyListener();
  const seq = ++networkTabSeq;
  let formSeqBefore = apnFormSeq;
  loadCellularHealth(false);

  const [ovRes, res] = await Promise.all([
    loadSimOverview(false, { skipApnAutoLoad: true }),
    apiCall('data.get')
  ]);
  if (seq !== networkTabSeq) return;

  const activeSlot = Number(ovRes?.active_slot || simOverviewCache?.active_slot || res?.slot || 1);
  const targetSlotEl = document.getElementById('apn-target-slot');
  if (!apnSlotInitialized && targetSlotEl) {
    apnSlotInitialized = true;
    targetSlotEl.value = String(activeSlot);
    renderApnProtection(activeSlot);
  }
  const selSlot = targetSlotEl ? (parseInt(targetSlotEl.value, 10) || activeSlot) : activeSlot;

  if (res && res.ok) {
    const localIpv4 = res.ipv4 || (res.address ? res.address.split('/')[0] : '');
    const pubIpv4 = res.public_ipv4 || '';
    const netIpEl = document.getElementById('net-ip');
    if (netIpEl) netIpEl.innerText = pubIpv4 || localIpv4 || '--';
    const netLocalIpEl = document.getElementById('net-local-ip');
    if (netLocalIpEl) netLocalIpEl.innerText = localIpv4 || '--';
    const netIpv6El = document.getElementById('net-ipv6');
    if (netIpv6El) netIpv6El.innerText = res.ipv6 || '--';
    const netIfaceEl = document.getElementById('net-iface');
    if (netIfaceEl) netIfaceEl.innerText = res.iface || '--';

    if (res.signal) {
      const netOpEl = document.getElementById('net-op');
      if (netOpEl) {
        const opCode = res.signal.operator || '';
        netOpEl.innerText = opCode === '46000' ? '46000 (中国移动)' : (opCode === '46001' ? '46001 (中国联通)' : (opCode === '46011' ? '46011 (中国电信)' : (opCode || '--')));
      }
    }
    const netRoamEl = document.getElementById('net-roaming');
    if (netRoamEl && res.roaming) {
      const activeRoam = (Array.isArray(res.roaming.slots) && res.roaming.slots.length >= activeSlot)
        ? !!res.roaming.slots[activeSlot - 1]
        : !!res.roaming.allowed;
      netRoamEl.innerText = activeRoam ? '已允许' : '已关闭';
      netRoamEl.className = activeRoam ? 'font-bold text-emerald-400 mt-0.5' : 'font-bold text-amber-400 mt-0.5';
    }

    const btnData = document.getElementById('btn-toggle-data');
    if (btnData) {
      btnData.innerText = res.state === 'up' ? '数据已开启' : '数据已关闭';
      btnData.className = res.state === 'up'
        ? 'px-3 py-1.5 sm:py-1 rounded-lg bg-emerald-500 text-black font-semibold text-xs transition whitespace-nowrap'
        : 'px-3 py-1.5 sm:py-1 rounded-lg bg-slate-800 text-slate-400 font-semibold text-xs border border-slate-700 transition whitespace-nowrap';
    }

    if (apnFormSeq === formSeqBefore && document.getElementById('apn-name')) {
      const resSlot = Number(res.slot) || activeSlot;
      if (selSlot === resSlot) {
        if (seq !== networkTabSeq) return;
        formSeqBefore = ++apnFormSeq;
        _applyApnFormData(res, selSlot, { preserveDirtyPass: true });
      } else {
        await loadSlotApnForm(selSlot, { preserveDirtyPass: true, tabSeq: seq });
        if (seq !== networkTabSeq) return;
      }
    }
  } else if (apnFormSeq === formSeqBefore && targetSlotEl) {
    await loadSlotApnForm(selSlot, { preserveDirtyPass: true, tabSeq: seq });
    if (seq !== networkTabSeq) return;
  }

  // 读取频段锁定 (lock.get)
  const lockRes = await apiCall('lock.get');
  if (seq !== networkTabSeq) return;
  if (lockRes && lockRes.data) {
    const nrLocked = String(lockRes.data.nr ? (lockRes.data.nr.locked || '') : '');
    const lteLocked = String(lockRes.data.lte ? (lockRes.data.lte.locked || '') : '');
    const modeVal = lockRes.data.mode ? (lockRes.data.mode.label || lockRes.data.mode.value || lockRes.data.mode.current || 'auto') : 'auto';
    if (modeVal && document.getElementById('net-lock-mode')) {
      document.getElementById('net-lock-mode').value = modeVal;
    }
    const lockBadge = document.getElementById('net-lock-badge');
    if (lockBadge) {
      if (nrLocked) {
        lockBadge.innerText = `已锁 NR: n${nrLocked.replace(/,/g, '/n')}`;
        lockBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-amber-500/15 text-amber-300 border border-amber-500/30 whitespace-nowrap shrink-0';
      } else {
        lockBadge.innerText = 'NR 全频段自动';
        lockBadge.className = 'px-2 py-0.5 rounded text-[10px] font-mono bg-cyan-500/15 text-cyan-300 border border-cyan-500/30 whitespace-nowrap shrink-0';
      }
    }

    document.querySelectorAll('input[name="band-nr"]').forEach(cb => {
      cb.checked = !nrLocked || nrLocked.split(',').includes(cb.value);
    });
    document.querySelectorAll('input[name="band-lte"]').forEach(cb => {
      cb.checked = !lteLocked || lteLocked.split(',').includes(cb.value);
    });
  }

  // 获取签约状态与实时射频
  const qres = await fetchJson('/api/cellular_qos', {}, { timeout: 15000 });
  if (seq !== networkTabSeq) return;
  if (qres && qres.ok && qres.data) {
    const qos = qres.data;
    const elNetOpName = document.getElementById('net-operator-name');
    if (elNetOpName) elNetOpName.innerText = qos.operator_name || '--';
    const elNetRatBadge = document.getElementById('net-rat-badge');
    if (elNetRatBadge) elNetRatBadge.innerText = qos.rat || '--';
    const elNetBandBadge = document.getElementById('net-band-badge');
    if (elNetBandBadge) elNetBandBadge.innerText = qos.band || '--';
    const elNetQci = document.getElementById('net-qci');
    if (elNetQci) elNetQci.innerText = (qos.qci !== undefined && qos.qci !== null && qos.qci !== '') ? ('QCI: ' + qos.qci) : '--';
    const elNetDl = document.getElementById('net-dl-rate');
    if (elNetDl) elNetDl.innerText = qos.dl_rate_str || '--';
    const elNetUl = document.getElementById('net-ul-rate');
    if (elNetUl) elNetUl.innerText = qos.ul_rate_str || '--';
    const hasRsrp = qos.rsrp !== undefined && qos.rsrp !== null && qos.rsrp !== '';
    const hasSinr = qos.sinr !== undefined && qos.sinr !== null && qos.sinr !== '';
    const hasRsrq = qos.rsrq !== undefined && qos.rsrq !== null && qos.rsrq !== '';
    const elNetRsrp = document.getElementById('net-rsrp-val');
    if (elNetRsrp) elNetRsrp.innerText = hasRsrp ? (qos.rsrp + ' dBm') : '--';
    const elNetSinr = document.getElementById('net-sinr-val');
    if (elNetSinr) elNetSinr.innerText = hasSinr ? (qos.sinr + ' dB') : '--';
    const elNetRsrq = document.getElementById('net-rsrq-val');
    if (elNetRsrq) elNetRsrq.innerText = hasRsrq ? (qos.rsrq + ' dB') : '--';

    const rsrpNum = hasRsrp ? parseInt(qos.rsrp, 10) : NaN;
    let activeBars = 0;
    if (!Number.isNaN(rsrpNum)) {
      if (rsrpNum >= -80) activeBars = 5;
      else if (rsrpNum >= -90) activeBars = 4;
      else if (rsrpNum >= -100) activeBars = 3;
      else if (rsrpNum >= -112) activeBars = 2;
      else activeBars = 1;
    }
    const container = document.getElementById('net-sig-bars');
    if (container && container.children) {
      Array.from(container.children).forEach((bar, idx) => {
        if (idx < activeBars) {
          bar.className = bar.className.replace('bg-slate-700', 'bg-cyan-400');
        } else {
          bar.className = bar.className.replace('bg-cyan-400', 'bg-slate-700');
        }
      });
    }
  }
}

async function toggleMobileData() {
  const btn = document.getElementById('btn-toggle-data');
  const isUp = btn && btn.innerText.includes('开启');
  showToast(isUp ? '正在关闭蜂窝移动数据...' : '正在开启蜂窝移动数据...');
  await apiCall('data.power', { state: isUp ? 'off' : 'on' });
  setTimeout(loadNetworkTab, 2500);
}

async function saveBandLock() {
  const allNr = Array.from(document.querySelectorAll('input[name="band-nr"]'));
  const nrBands = allNr.filter(cb => cb.checked).map(cb => cb.value);
  const allLte = Array.from(document.querySelectorAll('input[name="band-lte"]'));
  const lteBands = allLte.filter(cb => cb.checked).map(cb => cb.value);

  showToast('正在向调制解调器下发频段锁定...');
  const nrVal = (nrBands.length === 0 || nrBands.length === allNr.length) ? '' : nrBands.join(',');
  const lteVal = (lteBands.length === 0 || lteBands.length === allLte.length) ? '' : lteBands.join(',');
  const r1 = await apiCall('lock.set', { kind: 'nr', val: nrVal });
  const r2 = await apiCall('lock.set', { kind: 'lte', val: lteVal });
  if ((r1 && r1.ok) || (r2 && r2.ok)) {
    showToast(`频段配置已生效 (NR: ${!nrVal ? '全频段自动' : 'n' + nrVal.replace(/,/g, '/n')})`);
    setTimeout(loadNetworkTab, 1500);
    setTimeout(fetchOverview, 2000);
  } else {
    showToast('频段锁定失败: ' + ((r1 && r1.error) || (r2 && r2.error) || ''), false);
  }
}

async function quickLockBand(preset) {
  if (preset === 'unlock') {
    showToast('正在恢复全频段自动选网...');
    const res = await apiCall('lock.set', { kind: 'reset', val: 'auto' });
    if (res && res.ok) {
      showToast('已恢复全频段自动选网');
      loadNetworkTab();
      setTimeout(fetchOverview, 1500);
    } else {
      showToast('恢复失败: ' + (res.error || ''), false);
    }
    return;
  }
  const targetList = String(preset).split(',');
  document.querySelectorAll('input[name="band-nr"]').forEach(cb => {
    cb.checked = targetList.includes(cb.value);
  });
  const labelStr = 'n' + targetList.join('+n');
  showToast(`正在快速锁定 5G 频段: ${labelStr}...`);
  const res = await apiCall('lock.set', { kind: 'nr', val: preset });
  if (res && res.ok) {
    showToast(`已锁定 5G ${labelStr} 频段`);
    setTimeout(loadNetworkTab, 1500);
    setTimeout(fetchOverview, 2000);
  } else {
    showToast('锁频失败: ' + (res.error || ''), false);
  }
}

async function applyNetMode(mode) {
  showToast(`正在切换网络制式为: ${mode}...`);
  const res = await apiCall('lock.set', { kind: 'mode', val: mode });
  if (res && res.ok) {
    showToast('网络制式切换成功');
    setTimeout(loadNetworkTab, 2000);
  } else {
    showToast('制式切换失败: ' + (res.error || ''), false);
  }
}

async function saveApnConfig() {
  const slot = parseInt((document.getElementById('apn-target-slot') && document.getElementById('apn-target-slot').value) || '1', 10) || 1;
  if (blockStandbyAction(slot)) return;
  if (apnLoadedSlot !== slot) {
    showToast('卡槽参数尚未加载完成，请稍候或重新选择卡槽后再保存', false);
    return;
  }
  const saveSeq = apnFormSeq;
  const savePassSeq = apnPassEditSeq;
  const apn = document.getElementById('apn-name').value.trim();
  const pdp = document.getElementById('apn-pdp').value;
  const auth = document.getElementById('apn-auth').value;
  const user = (document.getElementById('apn-user') && document.getElementById('apn-user').value.trim()) || '';
  const passEl = document.getElementById('apn-pass');
  const passSlot = Number(passEl?.dataset?.slot || 0);
  const pass = (passEl && (!passSlot || passSlot === slot)) ? (passEl.value || '') : '';
  const submittedPass = pass;
  const roaming = document.getElementById('apn-roaming') ? document.getElementById('apn-roaming').checked : true;

  const req = { slot, apn, pdp, auth, user, roaming };
  if (pass) req.password = pass;

  const isAct = !simOverviewCache || simOverviewCache.active_slot === slot;
  showToast(isAct ? `正在保存 SIM ${slot} APN 并重拨生效...` : `正在预存 SIM ${slot} 专属 APN 与漫游设定 (不中断当前主卡网络)...`);
  const res = await apiCall('data.set', req);
  const currentSlot = parseInt((document.getElementById('apn-target-slot') && document.getElementById('apn-target-slot').value) || '1', 10) || 1;
  const formStillCurrent = (saveSeq === apnFormSeq && currentSlot === slot);
  if (res && res.ok) {
    if (formStillCurrent) {
      apnLoadedSlot = slot;
      if (passEl && savePassSeq === apnPassEditSeq && (passEl.value || '') === submittedPass) {
        passEl.value = '';
        if (passEl.dataset) {
          delete passEl.dataset.dirty;
          passEl.dataset.slot = String(slot);
        }
      }
    }
    showToast(isAct ? `SIM ${slot} APN 已应用并正在重连` : `SIM ${slot} 专属 APN 与漫游配置已保存，切换至该卡时将自动生效`);
    if (formStillCurrent) {
      setTimeout(() => { loadNetworkTab(); }, isAct ? 3000 : 600);
    }
  } else {
    showToast('保存失败: ' + (res.error || ''), false);
  }
}

// =========================================================================
// 流量统计 Tab 完整实现 (按 ICCID 独立账本 + 超额自动切备用 SIM 卡联动)
// =========================================================================
const GIB_BYTES = 1073741824;
let trafficCard = null;
let trafficLoadSeq = 0;

async function loadTrafficStats() {
  const revision = sim2Standby.revision;
  const seq = ++trafficLoadSeq;
  trafficCard = null;
  const tbody = document.getElementById('traffic-history-tbody');
  const badgeEl = document.getElementById('traffic-active-sim-badge');
  if (badgeEl) badgeEl.innerText = '正在核对当前账本…';
  if (tbody) tbody.innerHTML = '<tr><td colspan="4" class="py-4 text-center text-slate-500 font-sans">正在读取流量记录...</td></tr>';

  const [res, simOv] = await Promise.all([apiCall('traffic.get'), apiCall('sim.overview')]);
  if (seq !== trafficLoadSeq) return;
  let activeSlotObj = null;
  if (simOv && simOv.ok && Array.isArray(simOv.slots)) {
    simOverviewCache = simOv;
    sim2Standby.update(simOv.sim2_standby, revision);
    renderSimStandby();
    activeSlotObj = simOv.slots.find(x => x.active && x.slot === simOv.active_slot) || null;
    if (activeSlotObj?.iccid && activeSlotObj.iface && res?.ok && res.traffic?.device === activeSlotObj.iface) {
      trafficCard = { slot: activeSlotObj.slot, iccid: activeSlotObj.iccid };
      const nick = (activeSlotObj.profile && activeSlotObj.profile.nickname) || `SIM ${activeSlotObj.slot}`;
      const simId = (activeSlotObj.profile && activeSlotObj.profile.phone) || activeSlotObj.iccid_masked || 'ICCID未读';
      if (badgeEl) badgeEl.innerText = `当前账本绑定: ${nick} · ${simId} (${activeSlotObj.iface})`;
    }
  }
  if (!trafficCard && badgeEl) badgeEl.innerText = '当前卡片或账本无法确认，请刷新后再保存';

  if (res && res.traffic) {
    const t = res.traffic;
    const resetInput = document.getElementById('traffic-reset-day');
    if (resetInput) resetInput.value = t.reset_day || 1;

    const capBytes = (t.cap && t.cap.bytes) ? Number(t.cap.bytes) : 0;
    const capGb = capBytes > 0 ? +(capBytes / GIB_BYTES).toFixed(2) : 0;
    const limitInput = document.getElementById('traffic-limit-gb');
    if (limitInput) limitInput.value = capGb;

    const dailyBytes = (t.daily && t.daily.bytes) ? Number(t.daily.bytes) : 0;
    const dailyGb = dailyBytes > 0 ? +(dailyBytes / GIB_BYTES).toFixed(2) : 0;
    const dailyInput = document.getElementById('traffic-daily-gb');
    if (dailyInput) dailyInput.value = dailyGb;

    const warnInput = document.getElementById('traffic-warn-pct');
    if (warnInput) warnInput.value = (t.cap && t.cap.warn) ? Number(t.cap.warn) : 80;

    const overSelect = document.getElementById('traffic-over-action');
    if (overSelect) {
      const profAct = activeSlotObj && activeSlotObj.profile && activeSlotObj.profile.over_limit_action;
      overSelect.value = t.cap?.cut || t.daily?.cut ? 'cut_data' : (profAct === 'switch_sim' ? profAct : 'none');
    }
    const profile = activeSlotObj?.profile;
    const pending = (profile?.traffic_pending || []).filter(k => k !== 'PLAN');
    if (trafficCard && (pending.length || profile?.traffic_archive_pending)) {
      if (badgeEl) badgeEl.innerText += ' · 策略待同步，自动切卡暂停，请核对后重新保存';
      if (pending.includes('RESET_DAY')) resetInput.value = profile.reset_day;
      if (pending.includes('CAP')) limitInput.value = profile.cap_gb;
      if (pending.includes('DAILY')) dailyInput.value = profile.daily_gb;
      if (pending.includes('WARN')) warnInput.value = profile.warn_pct;
      if (pending.includes('CUT') || pending.includes('DAILY_CUT')) overSelect.value = profile.over_limit_action;
    }

    if (tbody) {
      const days = t.days || [];
      if (days.length > 0) {
        tbody.innerHTML = days.map(d => {
          const rx = Number(d.rx || 0);
          const tx = Number(d.tx || 0);
          const total = rx + tx;
          return `
            <tr class="hover:bg-slate-800/40 transition">
              <td class="py-2.5 font-bold text-white font-sans">${escapeHtml(d.date)}</td>
              <td class="py-2.5 text-cyan-400 font-mono">${formatBytes(rx)}</td>
              <td class="py-2.5 text-purple-400 font-mono">${formatBytes(tx)}</td>
              <td class="py-2.5 text-emerald-400 font-mono font-bold">${formatBytes(total)}</td>
            </tr>
          `;
        }).join('');
      } else {
        tbody.innerHTML = '<tr><td colspan="4" class="py-4 text-center text-slate-500 font-sans">暂无历史流量记录</td></tr>';
      }
    }
  } else {
    if (tbody) tbody.innerHTML = '<tr><td colspan="4" class="py-4 text-center text-slate-500 font-sans">读取流量记录失败</td></tr>';
  }
}

async function saveTrafficQuota() {
  if (!trafficCard) return showToast('请先刷新流量记录，确认当前 SIM 卡和账本', false);
  const fields = ['reset-day', 'limit-gb', 'daily-gb', 'warn-pct'].map(k => document.getElementById('traffic-' + k));
  for (const field of fields) {
    if (!field?.value || !field.reportValidity()) return showToast('请检查重置日、限额和预警比例', false);
  }
  const [reset_day, cap_gb, daily_gb, warn_pct] = fields.map(field => Number(field.value));
  const over_limit_action = document.getElementById('traffic-over-action').value;
  const req = { ...trafficCard, require_active: true, reset_day, cap_gb, daily_gb, warn_pct, over_limit_action };
  return withBusy(null, async () => {
    const res = await apiCall('sim.card_save', req, { timeout: 200000 });
    if (!res?.ok) {
      const prefix = res?.partial ? '部分生效，请核对后重试。' : '未能确认保存。';
      showToast(prefix + (res?.error || '请刷新当前卡片状态'), false);
      if (res?.partial) {
        const badge = document.getElementById('traffic-active-sim-badge');
        if (badge) badge.innerText = '档案已保存，部分流量策略待同步，请重试';
      }
      return;
    }
    showToast(res.msg || '当前 SIM 卡的配额与保护策略已保存');
    await loadTrafficStats();
    fetchOverview(true);
  }, '正在核对卡片并保存…', 'traffic.quota');
}


// =========================================================================
// NFC 一碰连热点与自定义标签配置
// =========================================================================
function renderNfcStatus(st) {
  if (!st) return;
  const card = document.getElementById('nfc-manage-card');
  if (st.supported === false) {
    if (card) card.classList.add('hidden');
    return;
  }
  if (card) card.classList.remove('hidden');

  const summaryEl = document.getElementById('nfc-summary-text');
  const hintEl = document.getElementById('nfc-rf-hint');
  const syncBadge = document.getElementById('nfc-sync-badge');
  const toggleBtn = document.getElementById('btn-nfc-toggle');

  if (summaryEl) summaryEl.innerText = st.summary || st.raw || '--';
  const rfOn = !!st.enabled;
  if (toggleBtn) {
    toggleBtn.dataset.enabled = rfOn ? 'true' : 'false';
    toggleBtn.innerText = rfOn ? 'NFC 射频已开启' : 'NFC 射频已关闭';
    toggleBtn.className = rfOn
      ? 'px-3 py-1 rounded-lg bg-emerald-500 hover:bg-emerald-400 text-black font-semibold text-xs transition whitespace-nowrap shrink-0'
      : 'px-3 py-1 rounded-lg bg-slate-800 hover:bg-slate-700 text-slate-400 font-semibold text-xs border border-slate-700 transition whitespace-nowrap shrink-0';
  }
  if (hintEl) {
    hintEl.innerText = rfOn
      ? '当前射频已开启：手机贴近机身即可读取标签（修改热点名称或密码后自动同步）'
      : '当前射频已静默关闭：手机贴近无任何响应（防公共场合他人碰机连网）';
  }
  if (syncBadge) {
    if (st.mode === 'wifi' && st.in_sync) {
      syncBadge.innerText = '已同步当前热点';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-emerald-500/10 text-emerald-400 border border-emerald-500/20 whitespace-nowrap';
    } else if (st.mode === 'wifi') {
      syncBadge.innerText = st.ssid_matches ? '名称一致，密码未确认' : '未同步当前热点';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-cyan-500/10 text-cyan-400 border border-cyan-500/20 whitespace-nowrap';
    } else if (st.mode === 'url' || st.mode === 'text') {
      syncBadge.innerText = st.mode === 'url' ? '自定义网址模式' : '纯文本模式';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-amber-500/10 text-amber-300 border border-amber-500/20 whitespace-nowrap';
      const modeSel = document.getElementById('nfc-custom-mode');
      const valInput = document.getElementById('nfc-custom-val');
      if (modeSel) modeSel.value = st.mode;
      if (valInput && st.value && !valInput.value) valInput.value = st.value;
    } else {
      syncBadge.innerText = '空白标签';
      syncBadge.className = 'px-2 py-0.5 rounded text-[11px] font-medium bg-slate-800 text-slate-400 border border-slate-700 whitespace-nowrap';
    }
  }
}

async function loadNfcStatus(force = false) {
  const res = await apiCall('nfc.status', { force });
  if (res && res.ok) {
    renderNfcStatus(res);
  } else if (res && res.error) {
    const summaryEl = document.getElementById('nfc-summary-text');
    if (summaryEl) summaryEl.innerText = res.error;
    if (force) showToast(res.error, false);
  }
}

async function toggleNfcPower() {
  const btn = document.getElementById('btn-nfc-toggle');
  const curOn = btn ? btn.dataset.enabled === 'true' : true;
  const desired = !curOn;
  showToast(desired ? '正在开启 NFC 射频...' : '正在关闭 NFC 射频...');
  const res = await apiCall('nfc.toggle', { enable: desired });
  if (res && res.ok) {
    showToast(res.msg || 'NFC 状态已更新');
    if (res.status) renderNfcStatus(res.status);
    else loadNfcStatus(true);
  } else {
    showToast('切换失败: ' + ((res && res.error) || ''), false);
  }
}

async function writeNfcTag(mode) {
  if (mode === 'clear' && !confirm('确定清空 NFC 芯片内存储的数据吗？')) return;
  showToast(mode === 'wifi' ? '正在将当前 Wi-Fi 写入 NFC 芯片...' : '正在清空 NFC 标签...');
  const res = await apiCall('nfc.write', { mode });
  if (res && res.ok) {
    showToast(res.msg || 'NFC 写入成功');
    if (res.status) renderNfcStatus(res.status);
    else loadNfcStatus(true);
  } else {
    showToast('写入失败: ' + ((res && res.error) || ''), false);
  }
}

function onNfcCustomModeChange() {
  const mode = document.getElementById('nfc-custom-mode')?.value || 'url';
  const inp = document.getElementById('nfc-custom-val');
  if (inp) {
    inp.placeholder = mode === 'url'
      ? '如 http://192.168.78.1:8080/ 或 https://...'
      : '输入手机一碰显示的备忘文本';
  }
}

async function writeNfcCustom() {
  const mode = document.getElementById('nfc-custom-mode').value;
  const value = document.getElementById('nfc-custom-val').value.trim();
  if (!value) return showToast('请先输入要写入 NFC 的内容', false);
  showToast('正在写入自定义 NFC 内容...');
  const res = await apiCall('nfc.write', { mode, value });
  if (res && res.ok) {
    showToast(res.msg || '写入成功');
    if (res.status) renderNfcStatus(res.status);
    else loadNfcStatus(true);
  } else {
    showToast('写入失败: ' + ((res && res.error) || ''), false);
  }
}

window.registerActions({
  loadCellularHealth,
  fastRedialCellular,
  toggleAirplaneMode,
  loadSimOverview,
  toggleSimStandby,
  renderSimSwitchBanner,
  renderSimSlotCards,
  enableDualSimHot,
  probeSimSlot,
  switchActiveSim,
  startSimSwitchPolling,
  openFlashSwitchModal,
  closeFlashSwitchModal,
  submitFlashSwitch,
  cancelFlashSwitch,
  setDefaultSimSlot,
  toggleSlotRadio,
  toggleSlotVoice,
  openSimProfileModal,
  closeSimProfileModal,
  submitSimProfile,
  loadSlotApnForm,
  loadNetworkTab,
  toggleMobileData,
  saveBandLock,
  quickLockBand,
  applyNetMode,
  saveApnConfig,
  loadTrafficStats,
  saveTrafficQuota,
  renderNfcStatus,
  loadNfcStatus,
  toggleNfcPower,
  writeNfcTag,
  onNfcCustomModeChange,
  writeNfcCustom
});
