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
        if (document.getElementById('pwr-bat-temp') && b.temp_c !== undefined && b.temp_c !== null) {
          document.getElementById('pwr-bat-temp').innerText = Number(b.temp_c).toFixed(1) + '°C';
        }
        if (document.getElementById('pwr-bat-soh')) {
          document.getElementById('pwr-bat-soh').innerText = b.soh_pct != null ? `${b.soh_pct}%` : '良好';
        }
        if (document.getElementById('pwr-bat-mah')) {
          if (b.charge_full_mah && b.charge_design_mah) {
            document.getElementById('pwr-bat-mah').innerText = `${b.charge_full_mah} / ${b.charge_design_mah}mAh`;
          } else {
            document.getElementById('pwr-bat-mah').innerText = '4500 mAh';
          }
        }
        renderBatteryStatus(b, 'pwr');
        const thmGrid = document.getElementById('pwr-thermal-grid');
        if (thmGrid && b.thermal && b.thermal.sensors) {
          thmGrid.innerHTML = b.thermal.sensors.map(s => {
            const t = Number(s.temp || 0);
            const color = t >= 62 ? 'text-rose-400' : (t >= 50 ? 'text-amber-400' : (t >= 40 ? 'text-cyan-300' : 'text-emerald-400'));
            const barColor = t >= 62 ? 'bg-rose-500' : (t >= 50 ? 'bg-amber-400' : 'bg-emerald-400');
            const pct = Math.min(100, Math.max(15, Math.round((t / 85) * 100)));
            return `
              <div class="p-3 rounded-xl bg-slate-900/70 border border-slate-800/80 space-y-1.5">
                <div class="flex items-center justify-between">
                  <span class="font-semibold text-white text-xs">${escapeHtml(s.name)}</span>
                  <span class="font-mono font-bold text-sm ${color}">${t.toFixed(1)}°C</span>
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
    const chargeTo = Number(conf.CHARGE_TO !== undefined ? conf.CHARGE_TO : (res.charge_to || 80));
    const rawResume = Number(conf.RESUME_AT !== undefined ? conf.RESUME_AT : (res.resume_at || 0));
    const resumeAt = rawResume > 0 ? rawResume : Math.max(40, chargeTo - 5);
    const saverBelow = Number(conf.SAVER_BELOW !== undefined ? conf.SAVER_BELOW : (res.saver_below || 20));
    const fullOnce = Number(conf.FULL_ONCE !== undefined ? conf.FULL_ONCE : (res.full_once || 0)) === 1;
    const paused = Number(conf.CHARGE_PAUSE !== undefined ? conf.CHARGE_PAUSE : (res.charge_pause || 0)) === 1;
    const powerOnCharger = Number(conf.POWER_ON_CHARGER !== undefined ? conf.POWER_ON_CHARGER : (res.power_on_charger || 0)) === 1;
    const batWifiIdle = Number(conf.battery_WIFI_IDLE !== undefined ? conf.battery_WIFI_IDLE : (res.battery_wifi_idle || 0));
    const plugWifiIdle = Number(conf.plugged_WIFI_IDLE !== undefined ? conf.plugged_WIFI_IDLE : (res.plugged_wifi_idle || 0));
    const autoDrain = res.auto_drain_enabled !== false;
    const hizNow = !!(res.hiz_active || (window._lastBatState && window._lastBatState.hiz_active));
    window._powerConfState = { chargeTo, resumeAt, saverBelow, fullOnce, paused, powerOnCharger, batWifiIdle, plugWifiIdle, autoDrain, hizNow };

    const chkDrain = document.getElementById('chk-auto-drain');
    if (chkDrain) chkDrain.checked = autoDrain;
    const btnHiz = document.getElementById('btn-hiz-now');
    const hintHiz = document.getElementById('hiz-drain-hint');
    if (btnHiz) {
      if (hizNow) {
        btnHiz.innerText = '停止放电恢复直供';
        btnHiz.className = 'px-2.5 py-1 rounded-lg bg-amber-500/20 hover:bg-amber-500/30 text-amber-300 border border-amber-500/40 text-[11px] font-semibold transition';
      } else {
        btnHiz.innerText = '立即回落';
        btnHiz.className = 'px-2.5 py-1 rounded-lg bg-cyan-500/20 hover:bg-cyan-500/30 text-cyan-300 border border-cyan-500/40 text-[11px] font-semibold transition';
      }
    }
    if (hintHiz) {
      if (hizNow) {
        const curCap = (window._lastBatState && window._lastBatState.capacity != null) ? `${window._lastBatState.capacity}%` : '当前电量';
        hintHiz.innerText = `正在免拔线内部放电：${curCap} → ${chargeTo}%，达标后自动切回 0mA 直供`;
      } else if (autoDrain) {
        hintHiz.innerText = `已开启：插电电量高于 ${chargeTo}% 达 3% 时自动内部放电回落，达标恢复 0mA`;
      } else {
        hintHiz.innerText = '已关闭：插电超出上限时仅切断充电保持 0mA 悬空，不主动放电';
      }
    }

    renderPerfAndIdleControls(res.perf || null, window._powerConfState);

    if (document.getElementById('range-charge-cap')) {
      document.getElementById('range-charge-cap').value = chargeTo;
      document.getElementById('txt-charge-cap').innerText = chargeTo + '%';
    }
    if (document.getElementById('range-resume-cap')) {
      document.getElementById('range-resume-cap').value = resumeAt;
      document.getElementById('txt-resume-cap').innerText = (chargeTo >= 100 ? '自动' : resumeAt + '%');
    }
    if (document.getElementById('range-saver-cap')) {
      document.getElementById('range-saver-cap').value = saverBelow;
      document.getElementById('txt-saver-cap').innerText = saverBelow + '%';
    }
    const btn60 = document.getElementById('btn-preset-60');
    const btn80 = document.getElementById('btn-preset-80');
    if (btn60) btn60.className = 'p-2.5 rounded-xl text-left transition border ' + (chargeTo === 60 && resumeAt === 50 && !paused ? 'bg-emerald-500/15 border-emerald-500/60' : 'bg-slate-900/80 hover:bg-emerald-500/15 border-slate-800 hover:border-emerald-500/40');
    if (btn80) btn80.className = 'p-2.5 rounded-xl text-left transition border ' + (chargeTo === 80 && (resumeAt === 70 || rawResume === 0) && !paused ? 'bg-cyan-500/15 border-cyan-500/60' : 'bg-slate-900/80 hover:bg-cyan-500/15 border-slate-800 hover:border-cyan-500/40');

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
    const l = ledRes.settings || ledRes.led || ledRes;
    const modeVal = (l.network === false && l.wifi === false && l.battery === false)
      ? 'off'
      : (Number(l.timeout || ledRes.timeout || 0) > 0 ? 'breath' : 'on');
    document.getElementById('pwr-led-mode').value = modeVal;
  }
}

function renderPerfAndIdleControls(perf, pwrState) {
  if (perf) {
    const eco = !!perf.cpu_eco_active;
    const btnFull = document.getElementById('btn-cpu-full');
    const btnEco = document.getElementById('btn-cpu-eco');
    if (btnFull) {
      btnFull.className = 'p-2.5 rounded-xl text-left transition border ' + (!eco ? 'bg-cyan-500/15 border-cyan-500/60' : 'bg-slate-900/80 hover:bg-cyan-500/15 border-slate-800 hover:border-cyan-500/40');
    }
    if (btnEco) {
      btnEco.className = 'p-2.5 rounded-xl text-left transition border ' + (eco ? 'bg-emerald-500/15 border-emerald-500/60' : 'bg-slate-900/80 hover:bg-emerald-500/15 border-slate-800 hover:border-emerald-500/40');
    }
    const hint = document.getElementById('cpu-eco-live-hint');
    if (hint) {
      const rssTxt = perf.mihomo_rss_mb ? ` (${perf.mihomo_rss_mb}MB 精简模式)` : '';
      hint.innerText = `CPU7 ${perf.cpu7_online ? '在线' : '已下线省电'} · A76 上限 ${perf.big_cluster_max_mhz || '--'}MHz · Mihomo 绑核 ${perf.mihomo_cpus || '4-7'}${rssTxt}`;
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
  showToast(enabled ? '正在开启插电超限免拔线自动放电回落...' : '正在关闭免拔线自动放电并恢复 USB 直供...');
  const res = await apiCall('power.control', { action: enabled ? 'auto_drain_on' : 'auto_drain_off' });
  if (res && res.ok) {
    showToast(res.msg || '配置已更新');
    await loadPowerTab();
    fetchOverview(true);
  } else {
    showToast('设置失败: ' + ((res && res.error) || ''), false);
  }
}

async function triggerHizDrainAction() {
  const st = window._powerConfState || {};
  const act = st.hizNow ? 'hiz_drain_stop' : 'hiz_drain_now';
  showToast(st.hizNow ? '正在停止免拔线放电并恢复 USB 0mA 直供...' : '正在启动免拔线 HIZ 内部放电回落...');
  const res = await apiCall('power.control', { action: act });
  if (res && res.ok) {
    showToast(res.msg || '操作已生效');
    await loadPowerTab();
    fetchOverview(true);
  } else {
    showToast('操作失败: ' + ((res && res.error) || ''), false);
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
  const batMin = parseInt(document.getElementById('sel-bat-wifi-idle')?.value || '0', 10) || 0;
  const plugMin = parseInt(document.getElementById('sel-plug-wifi-idle')?.value || '0', 10) || 0;
  showToast('正在保存 Wi-Fi 空闲自动休眠策略...');
  const res = await apiCall('power.control', {
    battery_wifi_idle: batMin,
    plugged_wifi_idle: plugMin,
    idle_only_save: true
  });
  if (res && res.ok) {
    showToast(res.msg || 'Wi-Fi 空闲省电休眠策略已生效');
    await loadPowerTab();
  } else {
    showToast('保存失败: ' + ((res && res.error) || ''), false);
  }
}

async function quickSetLedMode(mode) {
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
  const chargeTo = parseInt(document.getElementById('range-charge-cap').value) || 80;
  const resumeAt = chargeTo >= 100 ? 0 : (parseInt(document.getElementById('range-resume-cap').value) || Math.max(40, chargeTo - 10));
  const saverBelow = parseInt(document.getElementById('range-saver-cap').value) || 20;
  showToast('正在保存电池保护与滞回策略...');
  const res = await apiCall('power.control', { charge_to: chargeTo, resume_at: resumeAt, saver_below: saverBelow });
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
      showToast('日志守护策略已生效');
      loadLogStatus();
    } else {
      showToast('保存策略失败: ' + ((res && (res.error || res.detail)) || ''), false);
    }
  }, '保存中...', 'logs.policy');
}

async function exportBackup() {
  showToast('正在打包并下载系统配置备份 (.tar.gz)...');
  window.location.href = '/api/backup/download';
}

async function importBackupFile() {
  const defaultPath = '/tmp/';
  const file = prompt('请输入设备上待恢复的备份归档完整路径 (.tar.gz)：', defaultPath);
  if (!file) return;
  if (!confirm(`确定从备份【${file}】恢复配置吗？`)) return;
  showToast('正在恢复系统备份...');
  const res = await apiCall('backup.import', { file: file.trim(), force: true });
  if (res && res.ok) {
    showToast('配置恢复成功！');
  } else {
    showToast('恢复失败: ' + ((res && res.error) || ''), false);
  }
}

async function loadSysTab() {
  const res = await apiCall('system.get');
  if (res && res.ok) {
    if (res.hostname && document.getElementById('sys-hostname')) {
      document.getElementById('sys-hostname').value = res.hostname;
    }
  }
  const ttlRes = await apiCall('ttl.get');
  if (ttlRes && ttlRes.ok && document.getElementById('sys-ttl')) {
    const curTtl = ttlRes.ttl || ttlRes.value || '0';
    document.getElementById('sys-ttl').value = (curTtl === 'off' || !curTtl) ? '0' : String(curTtl);
  }
  const ledRes = await apiCall('led.get');
  if (ledRes && ledRes.ok && document.getElementById('sys-led')) {
    const l = ledRes.settings || ledRes.led || ledRes;
    if (l.network === false && l.wifi === false && l.battery === false) {
      document.getElementById('sys-led').value = 'off';
    } else if (Number(l.timeout) > 0) {
      document.getElementById('sys-led').value = 'breath';
    } else {
      document.getElementById('sys-led').value = 'on';
    }
  }
}

async function saveSysBasic() {
  const hn = document.getElementById('sys-hostname').value.trim();
  const ttl = document.getElementById('sys-ttl').value;
  const led = document.getElementById('sys-led').value;
  showToast('正在应用系统设定...');
  if (hn) await apiCall('system.hostname', { name: hn });
  if (ttl !== undefined) {
    await apiCall('ttl.set', { value: (ttl === '0' || ttl === '') ? 'off' : String(ttl) });
  }
  if (led) {
    const isOn = led !== 'off';
    await apiCall('led.set', {
      network: isOn,
      wifi: isOn,
      battery: isOn,
      timeout: led === 'breath' ? 60 : 0
    });
  }
  showToast('系统基础设定已保存');
  fetchOverview();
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
  const btn = document.getElementById('btn-check-update') || (window.event ? window.event.target : null);
  if (btn) {
    btn.disabled = true;
    btn.innerText = '正在联网检查...';
  }
  showToast('正在向 GitHub 检测最新版本与更新日志...');
  try {
    await apiCall('update.check');
    setTimeout(async () => {
      const res = await apiCall('update.status');
      if (btn) {
        btn.disabled = false;
        btn.innerText = '检查新版更新';
      }
      if (res && res.status) {
        const cur = res.status.installed || 'v2026.10.26.1';
        const notice = res.status.notice || '';
        const elCur = document.getElementById('upd-cur-ver');
        if (elCur) elCur.innerText = cur;
        if (notice && notice !== cur) {
          showToast(`发现新版本 ${notice}（当前 ${cur}）`);
        } else {
          showToast(`检测完成：当前已是最新稳定版本 (${cur})`);
        }
      } else {
        showToast('检测完成：当前已是最新版本');
      }
    }, 2500);
  } catch (e) {
    if (btn) {
      btn.disabled = false;
      btn.innerText = '检查新版更新';
    }
    showToast('检查更新异常: ' + e.message, false);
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
