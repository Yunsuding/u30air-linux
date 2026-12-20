// U30 Air WebUI — Power/SQC Limit, Performance/Eco Tuning, Journald Guardian, System Update & Backup Module
// Lazy-loaded native ES module; zero inline event attributes; zero personal strings.

async function quickAction(type) {
  if (type === 'reboot') {
    if (!confirm('确定让 U30 Air 软重启吗？设备断网约 1~2 分钟。')) return;
    return withBusy(null, async () => {
      showToast('正在向设备下发 reboot 重启指令...');
      await apiCall('system.reboot');
    }, '重启中...', 'system.reboot');
  } else if (type === 'reconnect-data') {
    await invokeAction('fastRedialCellular');
  } else if (type === 'restart-modem') {
    return withBusy(null, async () => {
      showToast('正在重启调制解调器射频...');
      await apiCall('modem.restart');
    }, '重启基带...', 'modem.restart');
  }
}


async function loadPowerTab() {
  // 实时电池状态
  try {
    const bData = await fetchJson('/api/battery', {}, { timeout: 15000 });
    if (bData && bData.ok && bData.data) {
      const b = bData.data;
        window._lastBatState = b;
        if (document.getElementById('pwr-bat-cap')) document.getElementById('pwr-bat-cap').innerText = b.capacity == null ? '—' : b.capacity + '%';
        if (document.getElementById('pwr-bat-volt')) document.getElementById('pwr-bat-volt').innerText = b.voltage_v == null ? '—' : Number(b.voltage_v).toFixed(3) + ' V';
        const currEl = document.getElementById('pwr-bat-curr');
        const pwrEl = document.getElementById('pwr-bat-pwr');
        if (currEl) {
          if (b.current_ma == null) {
            currEl.innerText = '—';
            if (pwrEl) pwrEl.innerText = '--';
          } else if (b.plugged && Math.abs(b.current_ma) <= 2 && b.charging === false) {
            currEl.innerText = '0 mA';
            currEl.className = 'text-base sm:text-lg font-bold font-mono text-cyan-300 mt-0.5';
            if (pwrEl) pwrEl.innerText = '零循环直供旁路';
          } else {
            const sign = b.current_ma > 0 ? '+' : '';
            currEl.innerText = `${sign}${b.current_ma} mA`;
            currEl.className = 'text-base sm:text-lg font-bold font-mono mt-0.5 ' + (b.current_ma > 0 ? 'text-emerald-400' : 'text-amber-400');
            if (pwrEl) pwrEl.innerText = b.power_mw != null ? `${(Math.abs(b.power_mw) / 1000).toFixed(2)} W` : '--';
          }
        }
        if (document.getElementById('pwr-bat-source')) {
          const ut = b.usb_type ? ` (${b.usb_type})` : '';
          document.getElementById('pwr-bat-source').innerText = b.plugged === true ? `插电${ut}` : (b.plugged === false ? '内置锂电' : '未知');
        }
        if (document.getElementById('pwr-bat-ilim')) {
          if (b.hiz_active) {
            document.getElementById('pwr-bat-ilim').innerText = 'HIZ 免拔线内部放电中';
          } else if (b.plugged && b.input_limit_ma) {
            const ichg = b.charging && b.charge_current_limit_ma ? ` · 充${b.charge_current_limit_ma}mA` : '';
            document.getElementById('pwr-bat-ilim').innerText = `输入 ${b.input_limit_ma}mA${ichg}`;
          } else {
            document.getElementById('pwr-bat-ilim').innerText = b.plugged ? 'USB 供电在线' : '电池独立放电';
          }
        }
        if (document.getElementById('pwr-bat-temp')) {
          document.getElementById('pwr-bat-temp').innerText = b.temp_c == null ? '未知' : Number(b.temp_c).toFixed(1) + '°C';
        }
        if (document.getElementById('pwr-bat-soh')) {
          document.getElementById('pwr-bat-soh').innerText = b.soh_pct != null ? `${b.soh_pct}%` : '未知';
        }
        if (document.getElementById('pwr-bat-mah')) {
          if (b.charge_full_mah && b.charge_design_mah) {
            document.getElementById('pwr-bat-mah').innerText = `${b.charge_full_mah} / ${b.charge_design_mah}mAh`;
          } else {
            document.getElementById('pwr-bat-mah').innerText = '未知';
          }
        }
        renderBatteryStatus(b, 'pwr');
        const thmGrid = document.getElementById('pwr-thermal-grid');
        if (thmGrid && b.thermal && b.thermal.sensors) {
          thmGrid.innerHTML = b.thermal.sensors.map(s => {
            if (s.temp == null || !Number.isFinite(Number(s.temp))) {
              const last = s.last_valid_at ? '上次有效 ' + new Date(s.last_valid_at * 1000).toLocaleString() : '无有效读数';
              return `<div class="p-3 rounded-xl bg-slate-900/70 text-slate-400 text-xs">${escapeHtml(s.name)} · 未知<div class="mt-2">${escapeHtml(last)}</div></div>`;
            }
            const t = Number(s.temp);
            const color = t >= 62 ? 'text-rose-400' : (t >= 50 ? 'text-amber-400' : (t >= 40 ? 'text-cyan-300' : 'text-emerald-400'));
            const barColor = t >= 62 ? 'bg-rose-500' : (t >= 50 ? 'bg-amber-400' : 'bg-emerald-400');
            const pct = Math.min(100, Math.max(15, Math.round((t / 85) * 100)));
            return `
              <div class="p-3 rounded-xl bg-slate-900/70 border border-slate-800/80 space-y-1.5">
                <div class="flex items-center justify-between gap-2">
                  <span class="font-semibold text-white text-xs min-w-0 break-words">${escapeHtml(s.name)}</span>
                  <span class="font-mono font-bold text-sm shrink-0 ${color}">${t.toFixed(1)}°C</span>
                </div>
                <div class="w-full bg-slate-800 rounded-full h-1 overflow-hidden">
                  <div class="${barColor} h-1 rounded-full transition-all" style="width: ${pct}%"></div>
                </div>
                <div class="text-[10px] text-slate-500 font-mono truncate">${escapeHtml(s.sub)}</div>
              </div>
            `;
          }).join('');
        }
    }
  } catch (e) {}

  const res = await apiCall('power.get');
  if (res && res.ok) {
    const conf = res.conf || res;
    const chargeTo = Number(conf.CHARGE_TO !== undefined ? conf.CHARGE_TO : (res.charge_to ?? 100));
    const rawResume = Number(conf.RESUME_AT !== undefined ? conf.RESUME_AT : (res.resume_at || 0));
    const resumeAt = rawResume > 0 && rawResume < chargeTo ? rawResume : Math.max(0, chargeTo - 5);
    const saverBelow = Number(conf.SAVER_BELOW !== undefined ? conf.SAVER_BELOW : (res.saver_below ?? 20));
    const fullOnce = Number(conf.FULL_ONCE !== undefined ? conf.FULL_ONCE : (res.full_once || 0)) === 1;
    const paused = Number(conf.CHARGE_PAUSE !== undefined ? conf.CHARGE_PAUSE : (res.charge_pause || 0)) === 1;
    const powerOnCharger = Number(conf.POWER_ON_CHARGER !== undefined ? conf.POWER_ON_CHARGER : (res.power_on_charger || 0)) === 1;
    const batWifiIdle = Number(conf.battery_WIFI_IDLE !== undefined ? conf.battery_WIFI_IDLE : (res.battery_wifi_idle ?? 10));
    const plugWifiIdle = Number(conf.plugged_WIFI_IDLE !== undefined ? conf.plugged_WIFI_IDLE : (res.plugged_wifi_idle || 0));
    const saverWifiIdle = Number(conf.saver_WIFI_IDLE ?? 5);
    const autoDrain = res.auto_drain_enabled !== false;
    const hizNow = !!(res.hiz_stop_pending || res.hiz_active);
    window._powerConfState = { chargeTo, resumeAt, saverBelow, fullOnce, paused, powerOnCharger, batWifiIdle, plugWifiIdle, saverWifiIdle, autoDrain, hizNow };

    const chkDrain = document.getElementById('chk-auto-drain');
    if (chkDrain) chkDrain.checked = autoDrain;
    const btnHiz = document.getElementById('btn-hiz-now');
    const hintHiz = document.getElementById('hiz-drain-hint');
    if (btnHiz) {
      if (hizNow) {
        btnHiz.innerText = '停止 HIZ 放电';
        btnHiz.className = 'px-2.5 py-1 rounded-lg bg-amber-500/20 hover:bg-amber-500/30 text-amber-300 border border-amber-500/40 text-[11px] font-semibold transition';
      } else {
        btnHiz.innerText = '立即回落';
        btnHiz.className = 'px-2.5 py-1 rounded-lg bg-cyan-500/20 hover:bg-cyan-500/30 text-cyan-300 border border-cyan-500/40 text-[11px] font-semibold transition';
      }
    }
    if (hintHiz) {
      if (res.hiz_stop_pending) {
        hintHiz.innerText = '停止放电尚未确认，等待守护重试';
      } else if (res.hiz_active == null) {
        hintHiz.innerText = '硬件状态未知，请检查电源服务';
      } else if (hizNow) {
        const curCap = (window._lastBatState && window._lastBatState.capacity != null) ? `${window._lastBatState.capacity}%` : '当前电量';
        hintHiz.innerText = `正在免拔线内部放电：${curCap} → ${chargeTo}%，达标后自动停止放电`;
      } else if (autoDrain) {
        hintHiz.innerText = `已开启：插电电量高于 ${chargeTo}% 达 3% 时自动内部放电回落，达标后停止放电`;
      } else {
        hintHiz.innerText = '已关闭：插电超出上限时仅暂停充电，不主动放电';
      }
    }

    renderPerfAndIdleControls(res.perf || null, window._powerConfState);

    if (document.getElementById('range-charge-cap')) {
      document.getElementById('range-charge-cap').value = chargeTo;
      document.getElementById('txt-charge-cap').innerText = chargeTo + '%';
    }
    if (document.getElementById('range-resume-cap')) {
      document.getElementById('range-resume-cap').value = resumeAt;
      document.getElementById('txt-resume-cap').innerText = (chargeTo >= 100 && !rawResume ? '自动' : resumeAt + '%');
    }
    if (document.getElementById('range-saver-cap')) {
      document.getElementById('range-saver-cap').value = saverBelow;
      document.getElementById('txt-saver-cap').innerText = saverBelow + '%';
    }
    // 范围滑杆可能把原生配置限制到其上下限。只提交本次真正改过的值。
    window._powerConfState.sliders = {};
    for (const key of ['charge', 'resume', 'saver']) {
      window._powerConfState.sliders[key] = document.getElementById('range-' + key + '-cap')?.value;
    }
    const btn60 = document.getElementById('btn-preset-60');
    const btn80 = document.getElementById('btn-preset-80');
    if (btn60) btn60.className = 'p-2.5 rounded-xl text-left transition border ' + (chargeTo === 60 && resumeAt === 50 && !paused ? 'bg-emerald-500/15 border-emerald-500/60' : 'bg-slate-900/80 hover:bg-emerald-500/15 border-slate-800 hover:border-emerald-500/40');
    if (btn80) btn80.className = 'p-2.5 rounded-xl text-left transition border ' + (chargeTo === 80 && resumeAt === 70 && !paused ? 'bg-cyan-500/15 border-cyan-500/60' : 'bg-slate-900/80 hover:bg-cyan-500/15 border-slate-800 hover:border-cyan-500/40');

    const btnFull = document.getElementById('btn-full-once');
    if (btnFull) {
      btnFull.innerText = fullOnce ? '取消单次充满 (恢复限充)' : '出门前单次充满 100%';
      btnFull.className = 'py-2 px-3 rounded-xl font-medium transition border ' + (fullOnce ? 'bg-emerald-500/20 border-emerald-500/50 text-emerald-300' : 'bg-slate-800 hover:bg-slate-700 border-slate-700 text-slate-200');
    }
    const btnPause = document.getElementById('btn-pause-charge');
    if (btnPause) {
      btnPause.innerText = paused ? '恢复自动充电护航' : '手动停充直供';
      btnPause.className = 'py-2 px-3 rounded-xl font-medium transition border ' + (paused ? 'bg-amber-500/20 border-amber-500/50 text-amber-300' : 'bg-slate-800 hover:bg-slate-700 border-slate-700 text-slate-200');
    }
  }

  const cpuRes = await apiCall('cpu.get');
  if (cpuRes && cpuRes.ok && document.getElementById('cpu-governor')) {
    const cpuObj = cpuRes.cpu || cpuRes;
    const prof = cpuObj.profile || (cpuObj.governor === 'performance' ? 'performance' : (cpuObj.governor === 'powersave' ? 'saving' : 'balanced'));
    document.getElementById('cpu-governor').value = prof;
  }

  const zramRes = await apiCall('zram.get');
  if (zramRes && zramRes.ok && document.getElementById('zram-size')) {
    document.getElementById('zram-size').value = zramRes.enabled ? 'on' : 'off';
  }

  const ledRes = await apiCall('led.get');
  if (ledRes && ledRes.ok && document.getElementById('pwr-led-mode')) {
    setLedControl('pwr-led-mode', ledRes);
  }
}

function renderPerfAndIdleControls(perf, pwrState) {
  if (perf) {
    const eco = perf.cpu_eco_active;
    const btnFull = document.getElementById('btn-cpu-full');
    const btnEco = document.getElementById('btn-cpu-eco');
    if (btnFull) {
      btnFull.className = 'p-2.5 rounded-xl text-left transition border ' + (eco === false ? 'bg-cyan-500/15 border-cyan-500/60' : 'bg-slate-900/80 hover:bg-cyan-500/15 border-slate-800 hover:border-cyan-500/40');
    }
    if (btnEco) {
      btnEco.className = 'p-2.5 rounded-xl text-left transition border ' + (eco ? 'bg-emerald-500/15 border-emerald-500/60' : 'bg-slate-900/80 hover:bg-emerald-500/15 border-slate-800 hover:border-emerald-500/40');
    }
    const hint = document.getElementById('cpu-eco-live-hint');
    if (hint) {
      const rssTxt = perf.mihomo_rss_mb ? ` (${perf.mihomo_rss_mb}MB 精简模式)` : '';
      hint.innerText = `目标 ${perf.cpu_eco_requested ? 'Eco' : '均衡'} · ${eco == null ? '实际档位未确认 · ' : ''}CPU7 ${perf.cpu7_online == null ? '未知' : (perf.cpu7_online ? '在线' : '已下线')} · A76 上限 ${perf.big_cluster_max_mhz || '--'}MHz · Mihomo 绑核 ${perf.mihomo_cpus || '4-7'}${rssTxt}`;
    }
    const chkRps = document.getElementById('chk-rps-enable');
    if (chkRps) chkRps.checked = perf.rps_enabled !== false;
    const rpsHint = document.getElementById('rps-live-hint');
    if (rpsHint) {
      rpsHint.innerText = perf.rps_enabled !== false
        ? `已开启: sipa_eth0/wlan0/br-lan → CPU 1-3 · Swappiness=${perf.swappiness ?? 20}`
        : `已关闭: 软中断仅在 CPU 0 · Swappiness=${perf.swappiness ?? 20}`;
    }
  }
  if (pwrState) {
    const btnPoc = document.getElementById('btn-poc-toggle');
    if (btnPoc) {
      btnPoc.innerText = pwrState.powerOnCharger ? '⚡ 已开启: 来电自动进系统' : '⚪ 已关闭: 关机插电仅停充电态';
      btnPoc.className = 'w-full py-2 px-3 rounded-xl font-semibold transition border ' + (pwrState.powerOnCharger
        ? 'bg-emerald-500/20 border-emerald-500/50 text-emerald-300'
        : 'bg-slate-800 hover:bg-slate-700 border-slate-700 text-slate-300');
    }
    const setSelectWithCustom = (id, val) => {
      const sel = document.getElementById(id);
      if (!sel) return;
      const sv = String(val || 0);
      if (!Array.from(sel.options).some(o => o.value === sv)) {
        sel.insertAdjacentHTML('beforeend', `<option value="${escapeHtml(sv)}">${escapeHtml(sv)} 分钟无连接自动休眠</option>`);
      }
      sel.value = sv;
    };
    setSelectWithCustom('sel-bat-wifi-idle', pwrState.batWifiIdle);
    setSelectWithCustom('sel-plug-wifi-idle', pwrState.plugWifiIdle);
    setSelectWithCustom('sel-saver-wifi-idle', pwrState.saverWifiIdle);
  }
}

async function toggleCpuEcoMode(enableEco) {
  showToast(enableEco ? '正在切换至 CPU Eco 低温省电模式...' : '正在恢复 8 核满血智能调度...');
  const res = await apiCall('power.control', { action: enableEco ? 'cpu_eco_on' : 'cpu_eco_off' });
  if (res && res.ok) {
    showToast(res.msg || 'CPU 档位已切换');
    renderPerfAndIdleControls(res.perf || null, window._powerConfState || null);
    await loadPowerTab();
  } else {
    if (res?.perf) renderPerfAndIdleControls(res.perf, null);
    showToast('切换失败: ' + ((res && res.error) || ''), false);
  }
}

async function toggleRpsAccel(enabled) {
  showToast(enabled ? '正在开启多核软中断 RPS 加速 (CPU 1-3)...' : '正在关闭多核 RPS 加速...');
  const res = await apiCall('perf.set', { rps_enabled: !!enabled });
  if (res && res.ok) {
    showToast(res.msg || 'RPS 配置已生效');
    renderPerfAndIdleControls(res, window._powerConfState || null);
  } else {
    showToast('设置失败: ' + ((res && res.error) || ''), false);
  }
}

async function toggleAutoHizDrain(enabled) {
  showToast(enabled ? '正在开启插电超限免拔线自动放电回落...' : '正在关闭自动放电并核实硬件状态...');
  const res = await apiCall('power.control', { action: enabled ? 'auto_drain_on' : 'auto_drain_off' });
  if (res && res.ok) {
    showToast(res.msg || '配置已更新');
    await loadPowerTab();
    fetchOverview(true);
  } else {
    showToast('设置失败: ' + ((res && res.error) || ''), false);
    await loadPowerTab();
  }
}

async function triggerHizDrainAction() {
  const st = window._powerConfState || {};
  const act = st.hizNow ? 'hiz_drain_stop' : 'hiz_drain_now';
  showToast(st.hizNow ? '正在停止 HIZ 放电并核实硬件状态...' : '正在启动免拔线 HIZ 内部放电回落...');
  const res = await apiCall('power.control', { action: act });
  if (res && res.ok) {
    showToast(res.msg || '操作已生效');
    await loadPowerTab();
    fetchOverview(true);
  } else {
    showToast('操作失败: ' + ((res && res.error) || ''), false);
    await loadPowerTab();
  }
}

async function togglePowerOnCharger() {
  const st = window._powerConfState || {};
  const nextAct = st.powerOnCharger ? 'power_on_charger_off' : 'power_on_charger_on';
  const res = await apiCall('power.control', { action: nextAct });
  if (res && res.ok) {
    showToast(res.msg || '来电自动开机策略已更新');
    await loadPowerTab();
  } else {
    showToast('设置失败: ' + ((res && res.error) || ''), false);
  }
}

async function saveWifiIdlePolicy() {
  const state = window._powerConfState;
  if (!state) return showToast('请先读取当前电源策略', false);
  const changes = {};
  for (const [id, key, current] of [
    ['sel-bat-wifi-idle', 'battery_wifi_idle', state.batWifiIdle],
    ['sel-plug-wifi-idle', 'plugged_wifi_idle', state.plugWifiIdle],
    ['sel-saver-wifi-idle', 'saver_wifi_idle', state.saverWifiIdle]
  ]) {
    const value = document.getElementById(id)?.value;
    if (value != null && /^\d{1,4}$/.test(value) && Number(value) !== current) changes[key] = Number(value);
  }
  if (!Object.keys(changes).length) return showToast('Wi-Fi 空闲策略没有变化');
  const res = await apiCall('power.control', { ...changes, idle_only_save: true });
  if (res && res.ok) {
    showToast(res.msg || 'Wi-Fi 空闲省电休眠策略已生效');
    await loadPowerTab();
  } else {
    showToast('保存失败: ' + ((res && res.error) || ''), false);
  }
}

async function quickSetLedMode(mode) {
  if (!['off', 'on', 'breath'].includes(mode)) return;
  const isOn = mode !== 'off';
  showToast(mode === 'off' ? '正在关闭全机状态指示灯 (零光污染)...' : '正在更新机身指示灯策略...');
  const res = await apiCall('led.set', {
    network: isOn,
    wifi: isOn,
    battery: isOn,
    timeout: mode === 'breath' ? 60 : 0
  });
  if (res && res.ok) {
    if (document.getElementById('sys-led')) document.getElementById('sys-led').value = mode;
    sysLoaded.led = mode;
    showToast(mode === 'off' ? '机身指示灯已全部熄灭' : (mode === 'breath' ? '已设为亮 60 秒后自动熄灭' : '已恢复常亮状态指示'));
  } else {
    showToast('设置指示灯失败: ' + ((res && (res.detail || res.error)) || ''), false);
  }
}

function onChargeCapInput(val) {
  const ct = parseInt(val) || 80;
  document.getElementById('txt-charge-cap').innerText = ct + '%';
  const resSlider = document.getElementById('range-resume-cap');
  const resTxt = document.getElementById('txt-resume-cap');
  if (resSlider && resTxt) {
    if (ct >= 100) {
      resTxt.innerText = '自动';
    } else {
      let ra = parseInt(resSlider.value) || 70;
      if (ra >= ct - 2) {
        ra = Math.max(40, ct - 10);
        resSlider.value = ra;
      }
      resTxt.innerText = ra + '%';
    }
  }
}

async function applyPowerPreset(presetAction) {
  showToast('正在切换电池养护模式...');
  const res = await apiCall('power.control', { action: presetAction });
  if (res && res.ok) {
    showToast(res.msg || '电池养护模式已切换');
    await loadPowerTab();
  } else {
    showToast('操作失败: ' + ((res && res.error) || ''), false);
  }
}

async function toggleFullOnceCharge() {
  const st = window._powerConfState || {};
  const act = st.fullOnce ? 'cancel_full_once' : 'full_once';
  const res = await apiCall('power.control', { action: act });
  if (res && res.ok) {
    showToast(res.msg || '操作已生效');
    await loadPowerTab();
  } else {
    showToast('操作失败: ' + ((res && res.error) || ''), false);
  }
}

async function toggleManualChargePause() {
  const st = window._powerConfState || {};
  const act = st.paused ? 'resume' : 'pause';
  const res = await apiCall('power.control', { action: act });
  if (res && res.ok) {
    showToast(res.msg || '操作已生效');
    await loadPowerTab();
  } else {
    showToast('操作失败: ' + ((res && res.error) || ''), false);
  }
}

async function savePowerConfig() {
  const saved = window._powerConfState?.sliders;
  if (!saved) return showToast('请先读取电池保护策略', false);
  const changes = {};
  for (const [key, field] of [['charge','charge_to'], ['resume','resume_at'], ['saver','saver_below']]) {
    const value = document.getElementById('range-' + key + '-cap')?.value;
    if (saved[key] != null && value !== saved[key] && /^\d+$/.test(value)) changes[field] = Number(value);
  }
  if (changes.charge_to === 100) changes.resume_at = 0;
  if (!Object.keys(changes).length) return showToast('电池保护策略没有变化');
  showToast('正在保存电池保护与滞回策略...');
  const res = await apiCall('power.control', changes);
  if (res && res.ok) {
    showToast('电池保护与滞回阈值已生效');
    await loadPowerTab();
  } else {
    showToast('保存失败: ' + ((res && res.error) || ''), false);
  }
}

async function saveCpuConfig() {
  const profile = document.getElementById('cpu-governor').value || 'balanced';
  const zramState = document.getElementById('zram-size').value || 'on';
  showToast('正在应用 CPU 调频与 ZRAM 压缩策略...');
  const r1 = await apiCall('cpu.profile', { name: profile });
  const r2 = await apiCall('zram.set', { state: zramState });
  if ((r1 && r1.ok) || (r2 && r2.ok)) {
    showToast('CPU 与内存策略已生效');
  } else {
    showToast('保存失败: ' + ((r1 && r1.error) || (r2 && r2.error) || ''), false);
  }
}

async function checkBluetoothStatus() {
  const res = await fetchJson('/api/bluetooth/status', {}, { timeout: 15000 });
  if (!res || res.status === 401) return;
  const badge = document.getElementById('bt-status-badge');
  const btn = document.getElementById('btn-bt-toggle');
  const detail = document.getElementById('bt-detail-txt');
  if (!badge || !btn) return;
  if (res.running) {
    badge.innerText = '已开启 (运行中)';
    badge.className = 'px-2.5 py-1 rounded text-xs font-semibold bg-emerald-500/20 text-emerald-400 border border-emerald-500/30';
    btn.innerText = '关闭蓝牙 (省电推荐)';
    btn.className = 'px-4 py-2 bg-rose-600 hover:bg-rose-500 text-white rounded-xl text-xs font-semibold transition';
    if (detail) {
      detail.innerText = 'bluetooth.service & mu300-bluetooth 运行中';
      detail.className = 'text-emerald-400 font-mono';
    }
  } else {
    badge.innerText = '已关闭 (默认省电)';
    badge.className = 'px-2.5 py-1 rounded text-xs font-semibold bg-slate-800 text-slate-400 border border-slate-700';
    btn.innerText = '开启蓝牙服务';
    btn.className = 'px-4 py-2 bg-slate-800 hover:bg-slate-700 text-slate-200 hover:text-white rounded-xl text-xs font-semibold border border-slate-700 transition';
    if (detail) {
      detail.innerText = 'bluetooth.service 已禁用';
      detail.className = 'text-slate-300 font-mono';
    }
  }
}

async function toggleBluetoothService() {
  return withBusy('btn-bt-toggle', async () => {
    showToast('正在切换蓝牙服务状态...');
    const res = await fetchJson('/api/bluetooth/toggle', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({})
    });
    if (res && res.ok) {
      showToast(res.msg);
      checkBluetoothStatus();
    } else {
      showToast('切换蓝牙失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '切换中...', 'bt.toggle');
}

async function loadLogStatus() {
  const res = await fetchJson('/api/logs/status', {}, { timeout: 15000 });
  if (!res || !res.ok) return;

  if (res.disk) {
    const availGb = ((res.disk.avail_bytes || 0) / 1073741824).toFixed(2);
    const totalGb = ((res.disk.total_bytes || 0) / 1073741824).toFixed(2);
    const usedPct = res.disk.pct !== undefined ? res.disk.pct : (res.disk.used_pct || 0);
    const freePct = (100 - usedPct).toFixed(1);
    if (document.getElementById('log-disk-avail')) {
      document.getElementById('log-disk-avail').innerText = `${availGb} GB / ${totalGb} GB`;
    }
    if (document.getElementById('log-disk-pct')) {
      document.getElementById('log-disk-pct').innerText = `已用 ${usedPct}% (${freePct}% 空闲)`;
    }
  }
  if (res.logs) {
    if (document.getElementById('log-journal-size')) {
      document.getElementById('log-journal-size').innerText = formatBytes(res.logs.journal_bytes || 0);
    }
    if (document.getElementById('log-logcat-size')) {
      document.getElementById('log-logcat-size').innerText = formatBytes(res.logs.logcat_bytes || 0);
    }
    if (document.getElementById('log-apt-size')) {
      document.getElementById('log-apt-size').innerText = formatBytes(res.logs.apt_cache_bytes || 0);
    }
  }
  if (res.policy) {
    const p = res.policy;
    if (document.getElementById('log-last-clean')) {
      document.getElementById('log-last-clean').innerText = '上次巡检: ' + (p.last_clean_time ? p.last_clean_time.split(' ')[1] || p.last_clean_time : '已就绪');
    }
    if (document.getElementById('pol-journal-mb') && p.max_journal_mb) {
      document.getElementById('pol-journal-mb').value = String(p.max_journal_mb);
    }
    if (document.getElementById('pol-ret-days') && p.retention_days) {
      document.getElementById('pol-ret-days').value = String(p.retention_days);
    }
    if (document.getElementById('pol-mihomo-lvl') && p.mihomo_log_level) {
      document.getElementById('pol-mihomo-lvl').value = p.mihomo_log_level;
    }
    if (document.getElementById('pol-auto-clean') && p.auto_clean !== undefined) {
      document.getElementById('pol-auto-clean').checked = !!p.auto_clean;
    }
  }
}

async function cleanLogsNow(target = 'all') {
  return withBusy(null, async () => {
    showToast('正在执行日志与缓存清理...');
    const res = await fetchJson('/api/logs/clean', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ target })
    });
    if (res && res.ok) {
      const freedTxt = res.freed_str || formatBytes(res.freed_bytes || 0);
      showToast(`清理完成！本次释放 ${freedTxt}`);
      loadLogStatus();
      fetchOverview();
    } else {
      showToast('清理失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '清理中...', `logs.clean:${target}`);
}

async function saveLogPolicy() {
  const payload = {
    auto_clean: document.getElementById('pol-auto-clean') ? document.getElementById('pol-auto-clean').checked : true,
    max_journal_mb: parseInt(document.getElementById('pol-journal-mb').value) || 8,
    retention_days: parseInt(document.getElementById('pol-ret-days').value) || 3,
    mihomo_log_level: document.getElementById('pol-mihomo-lvl').value || 'warning'
  };
  return withBusy(null, async () => {
    showToast('正在保存并下发日志守护策略...');
    const res = await fetchJson('/api/logs/policy', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload)
    });
    if (res && res.ok) {
      showToast('日志策略已保存，Mihomo 将在下次加载配置时使用新等级');
      loadLogStatus();
    } else {
      showToast((res?.saved ? '' : '保存策略失败: ') + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '保存中...', 'logs.policy');
}

function _parseDownloadFilename(disposition, fallback = 'u30air-backup.json') {
  if (!disposition || typeof disposition !== 'string') return fallback;
  const mStar = disposition.match(/filename\*\s*=\s*(?:UTF-8''|utf-8'')([^;\r\n]+)/i);
  const mBasic = disposition.match(/filename\s*=\s*"([^"\r\n]+)"|filename\s*=\s*([^;\r\n]+)/i);
  let raw = '';
  if (mStar && mStar[1]) {
    try {
      raw = decodeURIComponent(mStar[1].trim());
    } catch (_) {
      raw = mStar[1].trim();
    }
  } else if (mBasic) {
    raw = (mBasic[1] || mBasic[2] || '').trim();
  }
  const clean = raw
    .replace(/^["']|["']$/g, '')
    .split(/[\\/]/)
    .pop()
    ?.replace(/[\x00-\x1f<>:"|?*]/g, '')
    .trim();
  if (!clean || clean === '.' || clean === '..') return fallback;
  return clean;
}

async function exportBackup() {
  const run = async () => {
    showToast('正在生成并下载配置备份，请妥善保管');
    try {
      const res = await fetch('/api/backup/download', { credentials: 'same-origin', redirect: 'error' });
      if (res.redirected) {
        throw new Error('备份接口发生意外重定向');
      }
      if (res.status === 401) {
        if (typeof handleAuthRequired === 'function') handleAuthRequired(true);
        else window.handleAuthRequired?.(true);
        return;
      }
      if (!res.ok) {
        let errMsg = `HTTP ${res.status}`;
        try {
          const raw = await res.text();
          if (raw) {
            try {
              const parsed = JSON.parse(raw);
              errMsg = parsed?.error || parsed?.detail || parsed?.msg || raw.slice(0, 160);
            } catch (_) {
              errMsg = raw.replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 160) || errMsg;
            }
          }
        } catch (_) {}
        showToast('导出备份失败: ' + errMsg, false);
        return;
      }
      const ctype = String(res.headers?.get?.('content-type') ?? res.headers?.get?.('Content-Type') ?? '').toLowerCase();
      if (ctype && !ctype.includes('application/json')) {
        throw new Error('备份响应格式异常');
      }
      const rawText = await res.text();
      const parsed = JSON.parse(rawText);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        throw new Error('备份内容不是有效的 JSON 对象');
      }
      const filename = _parseDownloadFilename(res.headers?.get?.('Content-Disposition'), 'u30air-backup.json');
      const blob = new Blob([rawText], { type: 'application/json' });
      const url = URL.createObjectURL(blob);
      const link = document.createElement('a');
      link.href = url;
      link.download = filename;
      link.style.display = 'none';
      document.body.appendChild(link);
      link.click();
      link.remove();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    } catch (err) {
      showToast('导出备份失败: ' + (err?.message || String(err)), false);
    }
  };
  return typeof withBusy === 'function' ? withBusy(null, run, '正在导出...', 'backup.download') : run();
}

const backupRevisionKey = 'u30air.backup.revision';
let backupTask = null;

function setBackupTask(task) {
  backupTask = task;
  // The only value retained across reloads is the device's job marker.
  try {
    if (task?.revision) window.sessionStorage.setItem(backupRevisionKey, task.revision);
    else window.sessionStorage.removeItem(backupRevisionKey);
  } catch (_) {}
  const button = document.getElementById('btn-backup-import');
  if (button) button.textContent = task ? '查询恢复结果' : '校验并预览';
}

try {
  const revision = window.sessionStorage.getItem(backupRevisionKey);
  if (revision && /^\d{1,20}$/.test(revision)) setBackupTask({ revision });
} catch (_) {}

function backupStatus(text, ok) {
  const status = document.getElementById('backup-import-status');
  status.textContent = text;
  status.className = ok === false ? 'text-xs text-amber-300' : 'text-xs text-slate-300';
  if (ok !== undefined) showToast(text, ok);
}

async function confirmBackupPlan(text) {
  const dialog = document.getElementById('backup-preview');
  const plan = document.getElementById('backup-plan');
  if (!dialog?.showModal) return confirm(text + '\n确认恢复这些设置吗？连接可能中断。');
  plan.textContent = text;
  dialog.returnValue = '';
  dialog.showModal();
  plan.scrollTop = 0;
  await new Promise(resolve => dialog.addEventListener('close', resolve, { once: true }));
  plan.textContent = '';
  return dialog.returnValue === 'restore';
}

async function followBackupTask() {
  const task = backupTask;
  const deadline = Date.now() + 1800000;
  for (let n = 0; n < 900 && Date.now() < deadline; n++) {
    const result = await apiCall('job.status').catch(() => null);
    if (!result?.ok) break;
    const job = result.job;
    if (job?.kind !== 'backup-import' || !Number.isSafeInteger(job.started) || job.started <= 0 ||
        (task.revision && result.job_revision !== task.revision) ||
        (task.started != null && task.started !== job.started)) {
      setBackupTask(null);
      return backupStatus('恢复任务已变化或无法匹配，结果待核实。请先检查设备设置，勿重复导入。', false);
    }
    task.started = job.started;
    if (job.state === 'running') {
      backupStatus('正在恢复设置，请勿断电或重复导入。');
      await new Promise(resolve => setTimeout(resolve, 2000));
      continue;
    }
    setBackupTask(null);
    if (job.state === 'done' && job.rc === 0) {
      return backupStatus('配置恢复任务已成功完成。', true);
    }
    if (job.state === 'done' && Number.isInteger(job.rc)) {
      return backupStatus(`恢复失败（退出码 ${job.rc}），部分设置可能已生效，请先核对。`, false);
    }
    return backupStatus('恢复可能已中断，结果待核实。请检查设备设置，勿重复导入。', false);
  }
  backupStatus('暂时无法确认恢复结果。重新连接后请查询结果，勿重复导入。', false);
}

async function startBackupImport(file, password) {
  if (!file) return backupStatus('请先选择本机的备份文件。', false);
  if (!file.size || file.size > 4 * 1024 * 1024) return backupStatus('备份文件不能为空或超过 4 MiB。', false);
  const text = new TextDecoder('utf-8', { fatal: true }).decode(await file.arrayBuffer());
  const request = { file: text, skip: 'ssh_keys,password' };
  if (/^MU300-BACKUP-ENCRYPTED 1\r?\n/.test(text)) {
    const size = new TextEncoder().encode(password).length;
    if (size < 8 || size > 256 || /[\x00-\x1f\x7f]/.test(password)) {
      return backupStatus('加密备份需要 8 至 256 字节的单行口令。', false);
    }
    request.passphrase = password;
  } else {
    let data;
    try { data = JSON.parse(text); } catch (_) {}
    if (data?.format !== 'mu300-backup' || data.version !== 1 || !data.sections ||
        typeof data.sections !== 'object' || Array.isArray(data.sections)) {
      return backupStatus('无法识别备份，请选择设备导出的 JSON 或加密 ENC 文件。', false);
    }
  }
  backupStatus('正在校验备份，尚未更改任何设置。');
  const preview = await apiCall('backup.import', { ...request, dry_run: true }, { timeout: 155000 });
  if (!preview?.ok || preview.valid !== true || typeof preview.text !== 'string') {
    if (preview?.status === 413 || preview?.error === 'payload_too_large') {
      return backupStatus('备份编码后的请求超出设备上限，未执行恢复。', false);
    }
    return backupStatus('未通过设备校验，请检查文件、设备型号、口令和连接，未执行恢复。', false);
  }
  if (/^nothing to change$/m.test(preview.text)) return backupStatus('可恢复的设置没有变化，无需执行恢复。');
  if (!/^would\s+/m.test(preview.text)) return backupStatus('无法确认变更清单，未执行恢复。', false);
  if (!await confirmBackupPlan(preview.text)) return backupStatus('已取消，没有更改设备设置。');
  if (preview.job_revision) request.expected_job = preview.job_revision;
  backupStatus('正在提交恢复任务…');
  const started = await apiCall('backup.import', request, { timeout: 155000 }).catch(() => null);
  if (started?.accepted === false || started?.error === 'busy') {
    return backupStatus('设备拒绝了恢复请求，可能有其他任务或配置已变化。请重新校验。', false);
  }
  if (!started?.ok || started.needs_confirmation || started.job !== 'backup-import' ||
      (preview.job_revision && (!started.job_revision || started.job_revision === preview.job_revision))) {
    return backupStatus('无法确认恢复请求是否已受理，请先核对设备设置，勿重复导入。', false);
  }
  setBackupTask({ revision: started.job_revision });
}

async function importBackupFile() {
  return withBusy('btn-backup-import', async () => {
    const input = document.getElementById('backup-file-input');
    const password = document.getElementById('backup-passphrase');
    input.disabled = password.disabled = true;
    try {
      if (!backupTask) {
        const passphrase = password.value;
        password.value = '';
        await startBackupImport(input.files?.[0], passphrase);
        if (backupTask) input.value = '';
      }
      if (backupTask) await followBackupTask();
    } catch (_) {
      backupStatus('无法完成校验或确认恢复结果，请核对文件和设备状态。', false);
    } finally {
      input.disabled = password.disabled = false;
    }
  }, '', 'backup.import');
}

let sysLoaded = {};

function setSysChoice(id, value, label) {
  const el = document.getElementById(id);
  if (!el) return;
  if (label && !Array.from(el.options || []).some(opt => opt.value === value)) {
    el.add(new Option(label, value));
  }
  el.value = value;
  return value;
}

function setLedControl(id, res) {
  const l = res.settings || res.led || res;
  const flags = [l.network, l.wifi, l.battery];
  if (!flags.every(v => typeof v === 'boolean')) return;
  const timeout = Number(l.timeout ?? res.timeout);
  const all = flags.every(Boolean);
  const mode = flags.every(v => !v) && timeout === 0 ? 'off' :
    (all && timeout === 0 ? 'on' : (all && timeout === 60 ? 'breath' : 'custom'));
  return setSysChoice(id, mode, mode === 'custom' ? '自定义灯光（保留当前设置）' : null);
}

async function loadSysTab() {
  const loaded = sysLoaded = {};
  const [system, ttl, led] = await Promise.all(['system.get', 'ttl.get', 'led.get'].map(
    async method => { try { return await apiCall(method); } catch { return null; } }
  ));
  if (loaded !== sysLoaded) return;
  const hn = document.getElementById('sys-hostname');
  if (system?.ok && system.hostname && hn) hn.value = loaded.hostname = system.hostname;
  if (ttl?.ok) {
    const value = ttl.enabled === false || ttl.value === 'off' ? 0 : Number(ttl.ttl ?? ttl.value);
    if (Number.isInteger(value) && value >= 0 && value <= 255) {
      loaded.ttl = setSysChoice('sys-ttl', String(value), `${value}（自定义）`);
    }
  }
  if (led?.ok) loaded.led = setLedControl('sys-led', led);
  for (const [key, id] of [['hostname', 'sys-hostname'], ['ttl', 'sys-ttl'], ['led', 'sys-led']]) {
    const el = document.getElementById(id);
    if (el) el.disabled = loaded[key] == null;
  }
}

async function saveSysBasic() {
  const loaded = sysLoaded;
  const hostname = document.getElementById('sys-hostname')?.value?.trim();
  const ttl = document.getElementById('sys-ttl')?.value;
  const led = document.getElementById('sys-led')?.value;
  const failed = [];
  let saved = 0;
  async function save(key, value, method, payload, label) {
    if (loaded[key] == null || value === loaded[key]) return;
    try {
      const response = await apiCall(method, payload);
      if (!response?.ok) throw new Error(response?.detail || response?.error || '没有响应');
      loaded[key] = value;
      saved++;
    } catch (err) {
      failed.push(`${label}（${err.message}）`);
    }
  }
  if (hostname) await save('hostname', hostname, 'system.hostname', { name: hostname }, '主机名');
  else if (loaded.hostname) failed.push('主机名不能为空');
  if (ttl) await save('ttl', ttl, 'ttl.set', { value: ttl === '0' ? 'off' : ttl }, 'TTL');
  if (['on', 'breath', 'off'].includes(led)) {
    const on = led !== 'off';
    await save('led', led, 'led.set', { network: on, wifi: on, battery: on, timeout: led === 'breath' ? 60 : 0 }, '灯光');
  }
  if (failed.length) showToast(`${saved ? '部分已保存，' : ''}保存失败：${failed.join('、')}`, false);
  else if (saved) showToast('系统基础设定已保存');
  else showToast('没有已加载且已更改的设置', false);
  if (saved) fetchOverview();
}

async function fetchSysLogs() {
  const box = document.getElementById('sys-log-box');
  box.innerText = '正在读取系统日志...';
  const res = await apiCall('logs', { lines: 200 });
  if (res && res.text) {
    box.innerText = res.text;
    box.scrollTop = box.scrollHeight;
  } else {
    box.innerText = '暂无系统日志';
  }
}

async function checkUpdate() {
  const btn = document.getElementById('btn-check-update') || window.event?.target;
  if (btn) {
    btn.disabled = true;
    btn.innerText = '正在检查更新...';
  }
  try {
    const started = await apiCall('update.check');
    if (!started?.ok || started.job !== 'update-check') throw new Error(started?.detail || started?.error || '未启动检查任务');
    let jobStart;
    for (let n = 0; n < 60; n++) {
      const result = await apiCall('job.status');
      const job = result?.job;
      if (!result?.ok || job?.kind !== started.job || (jobStart != null && job.started !== jobStart)) {
        throw new Error('检查任务已变化或无法读取');
      }
      jobStart = job.started;
      if (job.state === 'running') {
        await new Promise(resolve => setTimeout(resolve, 1000));
        continue;
      }
      if (/LOCKED:/.test(job.text || '')) throw new Error('独立维护版本已锁定，在线升级不可用');
      const latest = /^newest release\s+(\S+)/m.exec(job.text || '')?.[1];
      if (job.state !== 'done' || job.rc !== 0 || !latest) throw new Error('检查未完成或未能获取发布版本');
      const status = await apiCall('update.status');
      const current = status?.status?.installed;
      if (!status?.ok || !current) throw new Error('无法确认已安装版本');
      const el = document.getElementById('upd-cur-ver');
      if (el) el.innerText = current;
      const at = new Date(job.ended ? Number(job.ended) * 1000 : Date.now()).toLocaleString();
      showToast(`GitHub · ${at} · ${current === latest ? '当前已是最新版本 ' + current : '已安装 ' + current + '，最新发布 ' + latest}`);
      return;
    }
    throw new Error('检查超时，请稍后重试');
  } catch (e) {
    showToast('无法确认更新：' + e.message, false);
  } finally {
    if (btn) {
      btn.disabled = false;
      btn.innerText = '检查新版更新';
    }
  }
}

window.registerActions({
  quickAction,
  loadPowerTab,
  renderPerfAndIdleControls,
  toggleCpuEcoMode,
  toggleRpsAccel,
  toggleAutoHizDrain,
  triggerHizDrainAction,
  togglePowerOnCharger,
  saveWifiIdlePolicy,
  quickSetLedMode,
  onChargeCapInput,
  applyPowerPreset,
  toggleFullOnceCharge,
  toggleManualChargePause,
  savePowerConfig,
  saveCpuConfig,
  checkBluetoothStatus,
  toggleBluetoothService,
  loadLogStatus,
  cleanLogsNow,
  saveLogPolicy,
  exportBackup,
  importBackupFile,
  loadSysTab,
  saveSysBasic,
  fetchSysLogs,
  checkUpdate
});
